import Darwin
import Foundation

/// On-device profiler used to decide where CPU/heat actually goes before
/// optimizing a subsystem (e.g. deciding whether a Rust port is worth it).
///
/// Every 5 s it prints one `[Perf]` line with:
///  - process CPU % and the top threads by CPU % (Mach thread info)
///  - resident memory / physical footprint (task_vm_info)
///  - subsystem cost: histogram ms/tick & Hz, audio-level ms/tick & Hz,
///    SRTLA packet/s, sends/s, output Mbps, scheduling ms and housekeeping ms.
final class PerfMonitor {
    static let shared = PerfMonitor()

    private let queue = DispatchQueue(label: "tv.stationcast.perf")
    private let counterLock = NSLock()
    private var timer: DispatchSourceTimer?

    private var lastSampleUptimeNs: UInt64 = 0
    private var lastTaskCpuUs: UInt64 = 0
    private var lastThreadCpuUs: [UInt64: (name: String, cpuUs: UInt64)] = [:]

    private var histTicks: UInt64 = 0
    private var histNanos: UInt64 = 0
    private var audioTicks: UInt64 = 0
    private var audioNanos: UInt64 = 0

    private var lastHistTicks: UInt64 = 0
    private var lastHistNanos: UInt64 = 0
    private var lastAudioTicks: UInt64 = 0
    private var lastAudioNanos: UInt64 = 0

    private var bondingProxy: SrtlaBondingProxy?
    private var lastProxySnapshot: [String: UInt64]?

    private let streamingLock = NSLock()
    private var _streaming = false
    var streaming: Bool {
        get {
            streamingLock.lock()
            defer { streamingLock.unlock() }
            return _streaming
        }
        set {
            streamingLock.lock()
            _streaming = newValue
            streamingLock.unlock()
        }
    }

    private init() {}

    func start() {
        #if !DEBUG
        return
        #endif
        queue.sync {
            if timer != nil { return }
            lastSampleUptimeNs = DispatchTime.now().uptimeNanoseconds
            lastTaskCpuUs = Self.taskCpuMicros()
            lastThreadCpuUs = Self.threadCpuMicros()
            counterLock.lock()
            lastHistTicks = histTicks
            lastHistNanos = histNanos
            lastAudioTicks = audioTicks
            lastAudioNanos = audioNanos
            counterLock.unlock()
            lastProxySnapshot = nil
            let t = DispatchSource.makeTimerSource(queue: queue)
            t.schedule(deadline: .now() + .seconds(5), repeating: .seconds(5))
            t.setEventHandler { [weak self] in self?.sample() }
            t.resume()
            timer = t
        }
    }

    func stop() {
        queue.sync {
            timer?.cancel()
            timer = nil
            counterLock.lock()
            bondingProxy = nil
            counterLock.unlock()
            lastProxySnapshot = nil
        }
    }

    func setBondingProxy(_ proxy: SrtlaBondingProxy?) {
        counterLock.lock()
        bondingProxy = proxy
        counterLock.unlock()
        queue.async { [weak self] in self?.lastProxySnapshot = nil }
    }

    func recordHistogramTick(durationNanos: UInt64) {
        counterLock.lock()
        histTicks += 1
        histNanos += durationNanos
        counterLock.unlock()
    }

    func recordAudioTick(durationNanos: UInt64) {
        counterLock.lock()
        audioTicks += 1
        audioNanos += durationNanos
        counterLock.unlock()
    }

    private func sample() {
        let nowNs = DispatchTime.now().uptimeNanoseconds
        let elapsedNs = max(1, nowNs - lastSampleUptimeNs)
        lastSampleUptimeNs = nowNs
        let elapsedSec = Double(elapsedNs) / 1_000_000_000.0

        let taskCpu = Self.taskCpuMicros()
        let taskDelta = taskCpu >= lastTaskCpuUs ? taskCpu - lastTaskCpuUs : 0
        lastTaskCpuUs = taskCpu
        let cpuPct = Double(taskDelta) / 1_000_000.0 / elapsedSec * 100.0

        let threads = Self.threadCpuMicros()
        var top: [(name: String, pct: Double)] = []
        for (id, info) in threads {
            let prev = lastThreadCpuUs[id]?.cpuUs ?? info.cpuUs
            let delta = info.cpuUs >= prev ? info.cpuUs - prev : 0
            if delta > 0 {
                top.append((info.name, Double(delta) / 1_000_000.0 / elapsedSec * 100.0))
            }
        }
        lastThreadCpuUs = threads
        top.sort { $0.pct > $1.pct }
        let topStr = top.prefix(6).map { "\($0.name)=\(fmt($0.pct))%" }.joined(separator: ", ")

        let mem = Self.memoryMb()

        counterLock.lock()
        let hTicks = histTicks
        let hNanos = histNanos
        let aTicks = audioTicks
        let aNanos = audioNanos
        let proxy = bondingProxy
        counterLock.unlock()

        let hTickDelta = hTicks >= lastHistTicks ? hTicks - lastHistTicks : 0
        let hNanoDelta = hNanos >= lastHistNanos ? hNanos - lastHistNanos : 0
        lastHistTicks = hTicks
        lastHistNanos = hNanos
        let histHz = Double(hTickDelta) / elapsedSec
        let histMs = hTickDelta > 0 ? Double(hNanoDelta) / Double(hTickDelta) / 1_000_000.0 : 0.0

        let aTickDelta = aTicks >= lastAudioTicks ? aTicks - lastAudioTicks : 0
        let aNanoDelta = aNanos >= lastAudioNanos ? aNanos - lastAudioNanos : 0
        lastAudioTicks = aTicks
        lastAudioNanos = aNanos
        let audioHz = Double(aTickDelta) / elapsedSec
        let audioMs = aTickDelta > 0 ? Double(aNanoDelta) / Double(aTickDelta) / 1_000_000.0 : 0.0

        var srtlaStr = "srtla=off"
        if let proxy = proxy {
            let cur = proxy.perfSnapshot()
            let prev = lastProxySnapshot
            lastProxySnapshot = cur
            func rate(_ key: String) -> Double {
                let c = cur[key] ?? 0
                let p = prev?[key] ?? c
                return Double(c >= p ? c - p : 0) / elapsedSec
            }
            func delta(_ key: String) -> Double {
                let c = cur[key] ?? 0
                let p = prev?[key] ?? c
                return Double(c >= p ? c - p : 0)
            }
            let selCalls = delta("selectCalls")
            let selMs = selCalls > 0 ? delta("selectNanos") / selCalls / 1_000_000.0 : 0.0
            let hkCalls = delta("housekeepingCalls")
            let hkMs = hkCalls > 0 ? delta("housekeepingNanos") / hkCalls / 1_000_000.0 : 0.0
            let linksCount = cur["links"] ?? 0
            let inRate = fmt(rate("localPackets"))
            let sendsRate = fmt(rate("linkSends"))
            let outMbps = fmt(rate("linkSendBytes") * 8.0 / 1_000_000.0)
            let selStr = fmt(selMs)
            let hkStr = fmt(hkMs)
            srtlaStr = "srtla={links=\(linksCount),in=\(inRate)pkt/s,sends=\(sendsRate)/s,out=\(outMbps)Mbps,sel=\(selStr)ms,hk=\(hkStr)ms}"
        }

        let cpuStr = fmt(cpuPct)
        let rssStr = fmt(mem.rss)
        let footStr = fmt(mem.footprint)
        let histStr = fmt(histMs)
        let histHzStr = fmt(histHz)
        let audioStr = fmt(audioMs)
        let audioHzStr = fmt(audioHz)
        #if DEBUG
        let line = "[Perf] streaming=\(streaming) cpu=\(cpuStr)% rss=\(rssStr)MB footprint=\(footStr)MB hist=\(histStr)ms@\(histHzStr)Hz audioLevel=\(audioStr)ms@\(audioHzStr)Hz \(srtlaStr) threads=[\(topStr)]"
        print(line)
        #endif
    }

    private func fmt(_ v: Double) -> String { String(format: "%.1f", v) }

    private static func taskCpuMicros() -> UInt64 {
        var ru = rusage()
        guard getrusage(RUSAGE_SELF, &ru) == 0 else { return 0 }
        let user = UInt64(ru.ru_utime.tv_sec) * 1_000_000 + UInt64(ru.ru_utime.tv_usec)
        let sys = UInt64(ru.ru_stime.tv_sec) * 1_000_000 + UInt64(ru.ru_stime.tv_usec)
        return user + sys
    }

    private static func threadCpuMicros() -> [UInt64: (name: String, cpuUs: UInt64)] {
        var result: [UInt64: (name: String, cpuUs: UInt64)] = [:]
        var threadList: thread_act_array_t?
        var threadCount: mach_msg_type_number_t = 0
        guard task_threads(mach_task_self_, &threadList, &threadCount) == KERN_SUCCESS,
              let threads = threadList else { return result }
        defer {
            for i in 0..<Int(threadCount) {
                mach_port_deallocate(mach_task_self_, threads[i])
            }
            let size = vm_size_t(Int(threadCount) * MemoryLayout<thread_t>.stride)
            vm_deallocate(mach_task_self_, vm_address_t(bitPattern: threadList), size)
        }
        for i in 0..<Int(threadCount) {
            let thread = threads[i]
            var basic = thread_basic_info_data_t()
            var basicCount = mach_msg_type_number_t(
                MemoryLayout<thread_basic_info_data_t>.size / MemoryLayout<natural_t>.size)
            let kr = withUnsafeMutablePointer(to: &basic) { ptr in
                ptr.withMemoryRebound(to: integer_t.self, capacity: Int(basicCount)) { intPtr in
                    thread_info(thread, thread_flavor_t(THREAD_BASIC_INFO), intPtr, &basicCount)
                }
            }
            if kr != KERN_SUCCESS { continue }
            var ident = thread_identifier_info_data_t()
            var identCount = mach_msg_type_number_t(
                MemoryLayout<thread_identifier_info_data_t>.size / MemoryLayout<natural_t>.size)
            let ikr = withUnsafeMutablePointer(to: &ident) { ptr in
                ptr.withMemoryRebound(to: integer_t.self, capacity: Int(identCount)) { intPtr in
                    thread_info(thread, thread_flavor_t(THREAD_IDENTIFIER_INFO), intPtr, &identCount)
                }
            }
            let tid = ikr == KERN_SUCCESS ? ident.thread_id : UInt64(thread)
            let userUs = UInt64(basic.user_time.seconds) * 1_000_000 + UInt64(basic.user_time.microseconds)
            let sysUs = UInt64(basic.system_time.seconds) * 1_000_000 + UInt64(basic.system_time.microseconds)
            result[tid] = (name: threadName(thread: thread), cpuUs: userUs + sysUs)
        }
        return result
    }

    private static func threadName(thread: thread_t) -> String {
        if let pthread = pthread_from_mach_thread_np(thread) {
            var buf = [CChar](repeating: 0, count: 64)
            let rc = pthread_getname_np(pthread, &buf, buf.count)
            if rc == 0 {
                let name = buf.withUnsafeBufferPointer { String(cString: $0.baseAddress!) }
                if !name.isEmpty { return name }
            }
        }
        return "thread"
    }

    private static func memoryMb() -> (rss: Double, footprint: Double) {
        var info = task_vm_info_data_t()
        var count = mach_msg_type_number_t(
            MemoryLayout<task_vm_info_data_t>.size / MemoryLayout<natural_t>.size)
        let kr = withUnsafeMutablePointer(to: &info) { ptr in
            ptr.withMemoryRebound(to: integer_t.self, capacity: Int(count)) { intPtr in
                task_info(mach_task_self_, task_flavor_t(TASK_VM_INFO), intPtr, &count)
            }
        }
        guard kr == KERN_SUCCESS else { return (0, 0) }
        return (
            Double(info.resident_size) / 1_048_576.0,
            Double(info.phys_footprint) / 1_048_576.0
        )
    }
}
