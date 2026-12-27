import Darwin
import Foundation

/// SRTLA bonding proxy for iOS: registers multiple interface-bound UDP links
/// with the go-irl/srtla receiver and forwards SRT packets across them.
final class SrtlaBondingProxy {
    private static let tag = "[SrtlaBonding]"
    private static let mtu = 1500
    private static let idLen = 256
    private static let regLen = 2 + 256
    private static let windowMin = 1_000
    private static let windowDef = 20_000
    private static let windowMax = 60_000
    private static let connTimeoutMs: UInt64 = 15_000
    private static let regResponseTimeoutMs: UInt64 = 2_500
    private static let keepaliveIntervalMs: UInt64 = 1_000
    private static let regRetryMs: UInt64 = 1_000
    private static let ipBoundIf: Int32 = 25

    private struct PacketRecord {
        let sentAtMs: UInt64
        let bytes: Int
    }

    private final class Link {
        let fd: Int32
        let label: String
        let interfaceName: String
        let baseWeight: Double
        var adaptiveWeight: Double
        var established = false
        var removed = false
        var sendFailed = false
        var lastReceivedMs: UInt64 = 0
        var lastSentMs: UInt64 = 0
        var lastRegAttemptMs: UInt64 = 0
        var bytesSent: UInt64 = 0
        var lastSampleBytes: UInt64 = 0
        var lastSampleMs: UInt64 = 0
        var window = SrtlaBondingProxy.windowDef
        var inFlight = 0
        var packets: [UInt32: PacketRecord] = [:]
        var ackBytesInterval: UInt64 = 0
        var ackCountInterval = 0
        var rttWeightedMsInterval: Double = 0
        var nakCountInterval = 0
        var deliveredBpsEwma: Double = 0
        var rttEwmaMs: Double = 0
        var lossEwma: Double = 0
        var hasSample = false
        var lastAdaptiveAtMs: UInt64 = 0

        init(fd: Int32, label: String, interfaceName: String, baseWeight: Double, now: UInt64) {
            self.fd = fd
            self.label = label
            self.interfaceName = interfaceName
            self.baseWeight = baseWeight
            self.adaptiveWeight = baseWeight
            self.lastSampleMs = now
            self.lastAdaptiveAtMs = now
        }
    }

    private let lock = NSLock()
    private let queue = DispatchQueue(label: "tv.stationcast.srtla")
    private let readerCondition = NSCondition()
    private var activeReaders = 0
    private let remoteHost: String
    private let remotePort: Int
    private let wifiWeight: Int
    private let cellWeight: Int
    private let ethernetWeight: Int
    private let adaptiveWeights: Bool
    private let minWeightPercent: Int
    private let redundancyCopies: Int

    private var running = false
    private var links: [Link] = []
    private var timer: DispatchSourceTimer?

    private var localFd: Int32 = -1
    private(set) var localPort: UInt16 = 0
    private var clientAddr: sockaddr_in?
    private var remoteAddr: sockaddr_in?

    private var registered = false
    private var paused = false
    private var lastReg1AttemptMs: UInt64 = 0
    private var lastRemoteReceivedMs: UInt64 = 0
    private var regAttemptIndex = 0
    private var lastWeightLogMs: UInt64 = 0
    private var lastInterfaceScanMs: UInt64 = 0
    private var lastInterfaceSummary: [String: String] = [:]

    // Cumulative perf counters; PerfMonitor derives per-second rates from deltas.
    private var perfLocalPackets: UInt64 = 0
    private var perfLocalDataPackets: UInt64 = 0
    private var perfRemotePackets: UInt64 = 0
    private var perfLinkSends: UInt64 = 0
    private var perfLinkSendBytes: UInt64 = 0
    private var perfLinkSendFailures: UInt64 = 0
    private var perfForwardedToLocal: UInt64 = 0
    private var perfForwardedToLocalBytes: UInt64 = 0
    private var perfSelectCalls: UInt64 = 0
    private var perfSelectNanos: UInt64 = 0
    private var perfHousekeepingCalls: UInt64 = 0
    private var perfHousekeepingNanos: UInt64 = 0

    private var clientHalf: [UInt8]
    private var groupId: [UInt8]

    init(
        remoteHost: String,
        remotePort: Int,
        wifiWeight: Int = 100,
        cellWeight: Int = 100,
        ethernetWeight: Int = 100,
        adaptiveWeights: Bool = true,
        minWeightPercent: Int = 10,
        redundancyCopies: Int = 1
    ) {
        self.remoteHost = remoteHost
        self.remotePort = remotePort
        self.wifiWeight = max(0, min(1000, wifiWeight))
        self.cellWeight = max(0, min(1000, cellWeight))
        self.ethernetWeight = max(0, min(1000, ethernetWeight))
        self.adaptiveWeights = adaptiveWeights
        self.minWeightPercent = max(0, min(100, minWeightPercent))
        self.redundancyCopies = max(1, min(3, redundancyCopies))
        var half = [UInt8](repeating: 0, count: 128)
        for i in 0..<half.count { half[i] = UInt8.random(in: 0...255) }
        self.clientHalf = half
        var group = [UInt8](repeating: 0, count: 256)
        for i in 0..<128 { group[i] = half[i] }
        for i in 128..<256 { group[i] = UInt8.random(in: 0...255) }
        self.groupId = group
    }

    // Verbose diagnostics only in DEBUG builds; failure/error prints stay visible.
    private func debugLog(_ message: @autoclosure () -> String) {
        #if DEBUG
        print("\(Self.tag) \(message())")
        #endif
    }

    /// Logs an interface snapshot only when it changes (avoids per-second spam).
    private func logIfaceOnce(_ name: String, _ summary: @autoclosure () -> String) {
        #if DEBUG
        let text = summary()
        if lastInterfaceSummary[name] == text { return }
        lastInterfaceSummary[name] = text
        print("\(Self.tag) \(text)")
        #endif
    }

    private func formatIPv4(_ addr: UnsafePointer<sockaddr>?) -> String {
        guard let addr = addr else { return "?" }
        var host = [CChar](repeating: 0, count: Int(NI_MAXHOST))
        let len = socklen_t(addr.pointee.sa_len)
        if getnameinfo(addr, len, &host, socklen_t(host.count), nil, 0, NI_NUMERICHOST) == 0 {
            return String(cString: host)
        }
        return "?"
    }

    private func formattedRemote(_ addr: sockaddr_in) -> String {
        var a = addr
        var buf = [CChar](repeating: 0, count: Int(INET_ADDRSTRLEN))
        withUnsafePointer(to: &a.sin_addr) { ptr in
            _ = inet_ntop(AF_INET, ptr, &buf, socklen_t(INET_ADDRSTRLEN))
        }
        let ip = String(cString: buf)
        let port = UInt16(bigEndian: a.sin_port)
        return "\(ip):\(port)"
    }

    func perfSnapshot() -> [String: UInt64] {
        lock.lock()
        defer { lock.unlock() }
        return [
            "localPackets": perfLocalPackets,
            "localDataPackets": perfLocalDataPackets,
            "remotePackets": perfRemotePackets,
            "linkSends": perfLinkSends,
            "linkSendBytes": perfLinkSendBytes,
            "linkSendFailures": perfLinkSendFailures,
            "forwardedToLocal": perfForwardedToLocal,
            "forwardedToLocalBytes": perfForwardedToLocalBytes,
            "selectCalls": perfSelectCalls,
            "selectNanos": perfSelectNanos,
            "housekeepingCalls": perfHousekeepingCalls,
            "housekeepingNanos": perfHousekeepingNanos,
            "links": UInt64(links.filter { !$0.removed }.count),
        ]
    }

    // MARK: - Lifecycle

    func start() throws {
        lock.lock()
        if running {
            lock.unlock()
            return
        }
        lock.unlock()

        guard let remote = resolveRemote() else {
            throw NSError(
                domain: "station_broadcast", code: 51,
                userInfo: [NSLocalizedDescriptionKey: "SRTLA remote \(remoteHost):\(remotePort) did not resolve"])
        }
        var local = socket(AF_INET, SOCK_DGRAM, IPPROTO_UDP)
        guard local >= 0 else {
            throw NSError(
                domain: "station_broadcast", code: 52,
                userInfo: [NSLocalizedDescriptionKey: "SRTLA local socket failed: \(errno)"])
        }
        var yes: Int32 = 1
        setsockopt(local, SOL_SOCKET, SO_REUSEADDR, &yes, socklen_t(MemoryLayout<Int32>.size))
        setReceiveTimeout(local)
        var localAddr = sockaddr_in()
        localAddr.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
        localAddr.sin_family = sa_family_t(AF_INET)
        localAddr.sin_port = 0
        localAddr.sin_addr.s_addr = inet_addr("127.0.0.1")
        let bindResult = withUnsafePointer(to: &localAddr) { ptr in
            ptr.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                bind(local, $0, socklen_t(MemoryLayout<sockaddr_in>.size))
            }
        }
        if bindResult != 0 {
            let err = errno
            close(local)
            throw NSError(
                domain: "station_broadcast", code: 53,
                userInfo: [NSLocalizedDescriptionKey: "SRTLA local bind failed: \(err)"])
        }
        var bound = sockaddr_in()
        var boundLen = socklen_t(MemoryLayout<sockaddr_in>.size)
        _ = withUnsafeMutablePointer(to: &bound) { ptr in
            ptr.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                getsockname(local, $0, &boundLen)
            }
        }

        lock.lock()
        running = true
        paused = false
        localFd = local
        localPort = UInt16(bigEndian: bound.sin_port)
        remoteAddr = remote
        lastWeightLogMs = 0
        lastInterfaceScanMs = nowMs()
        lock.unlock()

        refreshInterfaces()
        if linksEmpty() {
            stop()
            throw NSError(
                domain: "station_broadcast", code: 54,
                userInfo: [NSLocalizedDescriptionKey: "SRTLA no usable network interfaces"])
        }

        beginReader()
        Thread.detachNewThread { [weak self] in
            self?.readLocalLoop()
            self?.endReader()
        }

        let t = DispatchSource.makeTimerSource(queue: queue)
        t.schedule(deadline: .now() + .milliseconds(200), repeating: .milliseconds(250))
        t.setEventHandler { [weak self] in self?.housekeeping() }
        t.resume()
        timer = t
        let remoteDesc = remoteAddr.map { formattedRemote($0) } ?? "?"
        debugLog("started: \(remoteHost):\(remotePort) remote=\(remoteDesc) local:\(localPort)")
    }

    func stop() {
        lock.lock()
        if !running && links.isEmpty && localFd < 0 {
            lock.unlock()
            return
        }
        running = false
        registered = false
        lastRemoteReceivedMs = 0
        let oldLinks = links
        links.removeAll()
        for link in oldLinks {
            link.removed = true
            shutdown(link.fd, SHUT_RDWR)
            close(link.fd)
        }
        let fd = localFd
        localFd = -1
        localPort = 0
        clientAddr = nil
        let oldTimer = timer
        timer = nil
        lock.unlock()
        oldTimer?.cancel()
        if fd >= 0 {
            shutdown(fd, SHUT_RDWR)
            close(fd)
        }
        // Let old recvfrom threads exit before a new proxy can reuse fd numbers.
        waitForReaders()
        debugLog("stopped")
    }

    private func linksEmpty() -> Bool {
        lock.lock(); defer { lock.unlock() }
        return links.isEmpty
    }

    private func snapshotLinks() -> [Link] {
        lock.lock(); defer { lock.unlock() }
        return links
    }

    /// Resolves SRTLA registration and at least one established link.
    func pause() {
        lock.lock()
        paused = true
        lock.unlock()
        debugLog("paused")
    }

    func resume() {
        lock.lock()
        guard running else { lock.unlock(); return }
        let wasPaused = paused
        paused = false
        if wasPaused && !registered {
            lastReg1AttemptMs = 0
            regAttemptIndex = 0
            debugLog("resuming registration")
        }
        lock.unlock()
    }

    func awaitReady(timeoutMs: Int = 11_000) async throws {
        let deadline = nowMs() + UInt64(timeoutMs)
        while nowMs() < deadline {
            lock.lock()
            let ready = registered && links.contains { !$0.removed && $0.established }
            let alive = running
            let registeredNow = registered
            let labels = links.filter { $0.established }.map { $0.label }
            lock.unlock()
            if ready {
                debugLog("bonding ready: \(remoteHost):\(remotePort) via \(labels) local:\(localPort)")
                return
            }
            if !alive { break }
            try? await Task.sleep(nanoseconds: 50_000_000)
            if !alive { break }
            _ = registeredNow
        }
        let wasRegistered = { () -> Bool in lock.lock(); defer { lock.unlock() }; return registered }()
        throw NSError(
            domain: "station_broadcast", code: 55,
            userInfo: [NSLocalizedDescriptionKey: wasRegistered
                ? "SRTLA links failed to establish with \(remoteHost):\(remotePort)"
                : "SRTLA registration timed out for \(remoteHost):\(remotePort)"])
    }

    // MARK: - Interfaces and sockets

    private func resolveRemote() -> sockaddr_in? {
        var hints = addrinfo()
        hints.ai_family = AF_INET
        hints.ai_socktype = SOCK_DGRAM
        var result: UnsafeMutablePointer<addrinfo>?
        let rc = getaddrinfo(remoteHost, String(remotePort), &hints, &result)
        guard rc == 0, let info = result else { return nil }
        defer { freeaddrinfo(info) }
        var addr = sockaddr_in()
        memcpy(&addr, info.pointee.ai_addr, Int(info.pointee.ai_addrlen))
        return addr
    }

    private func weightForLabel(_ label: String) -> Int {
        switch label {
        case "wifi": return wifiWeight
        case "cellular": return cellWeight
        case "ethernet": return ethernetWeight
        default: return 100
        }
    }

    private func refreshInterfaces() {
        var ifaddr: UnsafeMutablePointer<ifaddrs>?
        guard getifaddrs(&ifaddr) == 0, let first = ifaddr else { return }
        defer { freeifaddrs(ifaddr) }
        var bestByLabel: [String: (name: String, index: Int32, weight: Int)] = [:]
        var ptr: UnsafeMutablePointer<ifaddrs>? = first
        while let current = ptr {
            defer { ptr = current.pointee.ifa_next }
            let flags = Int32(current.pointee.ifa_flags)
            let name = String(cString: current.pointee.ifa_name)
            let relevant = name.hasPrefix("pdp_ip") || name.hasPrefix("en") || name.hasPrefix("eth")
            guard let addr = current.pointee.ifa_addr else {
                if relevant { logIfaceOnce(name, "iface \(name) no-addr") }
                continue
            }
            let family = addr.pointee.sa_family
            if family != UInt8(AF_INET) {
                if relevant {
                    logIfaceOnce(name, "iface \(name) family=\(family) addr=\(formatIPv4(addr)) up=\((flags & IFF_UP) != 0) running=\((flags & IFF_RUNNING) != 0)")
                }
                continue
            }
            let label: String
            if name.hasPrefix("pdp_ip") {
                label = "cellular"
            } else if name.hasPrefix("en") {
                label = "wifi"
            } else if name.hasPrefix("eth") {
                label = "ethernet"
            } else {
                continue
            }
            logIfaceOnce(name, "iface \(name) [\(label)] IPv4 \(formatIPv4(addr)) up=\((flags & IFF_UP) != 0) running=\((flags & IFF_RUNNING) != 0) loopback=\((flags & IFF_LOOPBACK) != 0)")
            guard (flags & IFF_UP) != 0, (flags & IFF_RUNNING) != 0,
                  (flags & IFF_LOOPBACK) == 0 else { continue }
            // Skip IPv4 link-local (169.254.0.0/16) addresses: auxiliary en*
            // interfaces (e.g. en2 on iOS) expose one but have no route to the
            // internet, while the real Wi-Fi interface (en0) has a routable IP.
            let ipv4 = addr.withMemoryRebound(to: sockaddr_in.self, capacity: 1) { $0.pointee }
            let ipHost = UInt32(bigEndian: ipv4.sin_addr.s_addr)
            let firstOctet = (ipHost >> 24) & 0xFF
            let secondOctet = (ipHost >> 16) & 0xFF
            if firstOctet == 169 && secondOctet == 254 {
                logIfaceOnce(name, "iface \(name) skipping link-local address")
                continue
            }
            let weight = weightForLabel(label)
            if weight <= 0 {
                debugLog("link disabled by weight: \(label) (\(name))")
                continue
            }
            let index = Int32(if_nametoindex(name))
            if let existing = bestByLabel[label] {
                // Prefer the primary Wi-Fi interface en0 over other en* links.
                if label == "wifi" && name == "en0" && existing.name != "en0" {
                    bestByLabel[label] = (name, index, weight)
                }
                continue
            }
            bestByLabel[label] = (name, index, weight)
        }
        let found = bestByLabel.map { (label: $0.key, name: $0.value.name, index: $0.value.index, weight: $0.value.weight) }
        let now = nowMs()
        for item in found {
            let label = item.label
            let interfaceName = item.name
            let index = item.index
            let weight = item.weight
            lock.lock()
            let exists = links.contains { !$0.removed && $0.fd >= 0 && linkInterfaceIndex($0.fd) == index }
            lock.unlock()
            if exists { continue }
            let fd = makeLinkSocket(interfaceIndex: index)
            guard fd >= 0 else {
                print("\(Self.tag) bindSocket[\(label)] failed: \(errno)")
                continue
            }
            debugLog("link socket ready: \(label)(\(interfaceName)) ifIndex=\(index) fd=\(fd)")
            let link = Link(fd: fd, label: label, interfaceName: interfaceName, baseWeight: Double(weight), now: now)
            lock.lock()
            guard running else { lock.unlock(); close(fd); return }
            links.append(link)
            let isRegistered = registered
            lock.unlock()
            startLinkThread(link)
            lock.lock()
            if isRegistered {
                if sendReg2Locked(link, now: now) && !link.established {
                    link.established = true
            debugLog("link established: \(link.label)")
                }
            }
            lock.unlock()
        }
    }

    private func linkInterfaceIndex(_ fd: Int32) -> UInt32 {
        var index: Int32 = 0
        var len = socklen_t(MemoryLayout<Int32>.size)
        if getsockopt(fd, IPPROTO_IP, Self.ipBoundIf, &index, &len) == 0 {
            return UInt32(index)
        }
        return 0
    }

    private func setReceiveTimeout(_ fd: Int32) {
        var tv = timeval(tv_sec: 0, tv_usec: 200_000)
        setsockopt(fd, SOL_SOCKET, SO_RCVTIMEO, &tv, socklen_t(MemoryLayout<timeval>.size))
    }

    private func makeLinkSocket(interfaceIndex: Int32) -> Int32 {
        let fd = socket(AF_INET, SOCK_DGRAM, IPPROTO_UDP)
        guard fd >= 0 else { return -1 }
        var yes: Int32 = 1
        setsockopt(fd, SOL_SOCKET, SO_REUSEADDR, &yes, socklen_t(MemoryLayout<Int32>.size))
        setReceiveTimeout(fd)
        var bufSize: Int32 = 4 * 1024 * 1024
        setsockopt(fd, SOL_SOCKET, SO_SNDBUF, &bufSize, socklen_t(MemoryLayout<Int32>.size))
        setsockopt(fd, SOL_SOCKET, SO_RCVBUF, &bufSize, socklen_t(MemoryLayout<Int32>.size))
        var idx = interfaceIndex
        let rc = setsockopt(fd, IPPROTO_IP, Self.ipBoundIf, &idx, socklen_t(MemoryLayout<Int32>.size))
        if rc != 0 {
            print("\(Self.tag) IP_BOUND_IF if=\(interfaceIndex) failed: \(errno)")
            close(fd)
            return -1
        }
        var addr = sockaddr_in()
        addr.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
        addr.sin_family = sa_family_t(AF_INET)
        addr.sin_port = 0
        addr.sin_addr.s_addr = INADDR_ANY
        let brc = withUnsafePointer(to: &addr) { ptr in
            ptr.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                bind(fd, $0, socklen_t(MemoryLayout<sockaddr_in>.size))
            }
        }
        if brc != 0 {
            print("\(Self.tag) link bind failed: \(errno)")
            close(fd)
            return -1
        }
        return fd
    }

    // MARK: - Threads

    private func beginReader() {
        readerCondition.lock()
        activeReaders += 1
        readerCondition.unlock()
    }

    private func endReader() {
        readerCondition.lock()
        activeReaders = max(0, activeReaders - 1)
        readerCondition.signal()
        readerCondition.unlock()
    }

    private func waitForReaders(timeoutSeconds: Double = 0.8) {
        readerCondition.lock()
        let deadline = Date().addingTimeInterval(timeoutSeconds)
        while activeReaders > 0 {
            if !readerCondition.wait(until: deadline) { break }
        }
        readerCondition.unlock()
    }

    private func startLinkThread(_ link: Link) {
        beginReader()
        Thread.detachNewThread { [weak self] in
            self?.readLinkLoop(link)
            self?.endReader()
        }
    }

    private func readLocalLoop() {
        var buffer = [UInt8](repeating: 0, count: Self.mtu)
        while true {
            lock.lock()
            let fd = localFd
            let alive = running
            lock.unlock()
            if !alive || fd < 0 { break }
            var from = sockaddr_in()
            var fromLen = socklen_t(MemoryLayout<sockaddr_in>.size)
            let n = withUnsafeMutablePointer(to: &from) { fromPtr in
                fromPtr.withMemoryRebound(to: sockaddr.self, capacity: 1) { sockPtr in
                    buffer.withUnsafeMutableBytes { bufPtr in
                        recvfrom(fd, bufPtr.baseAddress, Self.mtu, 0, sockPtr, &fromLen)
                    }
                }
            }
            if n <= 0 {
                if !alive { break }
                continue
            }
            let data = Array(buffer[0..<Int(n)])
            lock.lock()
            clientAddr = from
            lock.unlock()
            handleLocalPacket(data)
        }
    }

    private func readLinkLoop(_ link: Link) {
        var buffer = [UInt8](repeating: 0, count: Self.mtu)
        while true {
            lock.lock()
            let alive = running
            let removed = link.removed
            lock.unlock()
            if !alive || removed || link.fd < 0 { break }
            var from = sockaddr_in()
            var fromLen = socklen_t(MemoryLayout<sockaddr_in>.size)
            let n = withUnsafeMutablePointer(to: &from) { fromPtr in
                fromPtr.withMemoryRebound(to: sockaddr.self, capacity: 1) { sockPtr in
                    buffer.withUnsafeMutableBytes { bufPtr in
                        recvfrom(link.fd, bufPtr.baseAddress, Self.mtu, 0, sockPtr, &fromLen)
                    }
                }
            }
            if n <= 0 {
                lock.lock(); let stop = !running || link.removed; lock.unlock()
                if stop { break }
                continue
            }
            handleRemotePacket(link, Array(buffer[0..<Int(n)]))
        }
    }

    // MARK: - Local send path

    private func handleLocalPacket(_ data: [UInt8]) {
        let isData = data.count >= 4 && (data[0] & 0x80) == 0
        let copies = isData ? redundancyCopies : 1
        lock.lock()
        guard running else { lock.unlock(); return }
        perfLocalPackets += 1
        if isData { perfLocalDataPackets += 1 }
        let selected = selectLinksLocked(count: copies)
        guard let remote = remoteAddr else { lock.unlock(); return }
        lock.unlock()
        if selected.isEmpty { return }
        let seq = data.count >= 4 ? readUInt32(data, 0) : nil
        let now = nowMs()
        for link in selected {
            let sent = sendPacket(fd: link.fd, data: data, address: remote)
            lock.lock()
            if !link.removed {
                if sent >= 0 {
                    link.lastSentMs = now
                    link.sendFailed = false
                    perfLinkSends += 1
                    perfLinkSendBytes += UInt64(data.count)
                    if let seq = seq, isData {
                        link.packets[seq] = PacketRecord(sentAtMs: now, bytes: data.count)
                        link.inFlight = link.packets.count
                        link.bytesSent += UInt64(data.count)
                    }
                } else {
                    link.sendFailed = true
                    perfLinkSendFailures += 1
                }
            }
            lock.unlock()
            if sent < 0 {
                print("\(Self.tag) send via \(link.label) failed: \(errno)")
            }
        }
    }

    private func selectLinksLocked(count: Int) -> [Link] {
        let t0 = DispatchTime.now().uptimeNanoseconds
        defer {
            perfSelectCalls += 1
            perfSelectNanos += DispatchTime.now().uptimeNanoseconds - t0
        }
        let now = nowMs()
        let candidates = links.filter { link in
            if link.removed || !link.established || link.sendFailed { return false }
            return true
        }
        if candidates.isEmpty || count <= 0 { return [] }
        let sorted = candidates.sorted { a, b in
            let sa = a.adaptiveWeight * Double(a.window) / Double(a.inFlight + 1)
            let sb = b.adaptiveWeight * Double(b.window) / Double(b.inFlight + 1)
            return sa > sb
        }
        return Array(sorted.prefix(min(count, sorted.count)))
    }

    private func sendPacket(fd: Int32, data: [UInt8], address: sockaddr_in) -> Int {
        var addr = address
        return data.withUnsafeBytes { bytes in
            withUnsafePointer(to: &addr) { ptr in
                ptr.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                    sendto(fd, bytes.baseAddress, data.count, 0, $0, socklen_t(MemoryLayout<sockaddr_in>.size))
                }
            }
        }
    }

    // MARK: - Remote receive path

    private func handleRemotePacket(_ link: Link, _ data: [UInt8]) {
        guard data.count >= 2 else { return }
        let now = nowMs()
        lock.lock()
        let alive = running
        if alive {
            lastRemoteReceivedMs = now
            perfRemotePackets += 1
        }
        lock.unlock()
        if !alive { return }
        let type = readUInt16(data, 0)
        switch type {
        case 0x9201: // REG2
            if data.count == Self.regLen { handleReg2(link, data: data, now: now) }
            return
        case 0x9202: // REG3
            if data.count == 2 { handleReg3(link, now: now) }
            return
        case 0x9211: // REG_NGP
            lock.lock(); handleNgpLocked(link, now: now); lock.unlock()
            return
        case 0x9210:
            print("\(Self.tag) REG_ERR from \(link.label)")
            return
        case 0x9212:
            print("\(Self.tag) REG_NAK from \(link.label)")
            return
        case 0x9000: // keepalive
            lock.lock(); link.lastReceivedMs = now; lock.unlock()
            return
        case 0x9100: // SRTLA ACK
            lock.lock(); link.lastReceivedMs = now; processSrtlaAckLocked(data, now: now); lock.unlock()
            return
        case 0x8002: // SRT ACK
            lock.lock(); link.lastReceivedMs = now; processSrtAckLocked(data, now: now); lock.unlock()
            forwardToLocal(data)
            return
        case 0x8003: // SRT NAK
            lock.lock(); link.lastReceivedMs = now; processSrtNakLocked(data); lock.unlock()
            forwardToLocal(data)
            return
        default:
            if type >= 0x8000 {
                lock.lock(); link.lastReceivedMs = now; lock.unlock()
            }
            forwardToLocal(data)
        }
    }

    private func forwardToLocal(_ data: [UInt8]) {
        lock.lock()
        let fd = localFd
        let client = clientAddr
        if fd >= 0, client != nil {
            perfForwardedToLocal += 1
            perfForwardedToLocalBytes += UInt64(data.count)
        }
        lock.unlock()
        guard fd >= 0, let client = client else { return }
        let sent = sendPacket(fd: fd, data: data, address: client)
        if sent < 0 && running {
            print("\(Self.tag) forward to local sender failed: \(errno)")
        }
    }

    // MARK: - Registration

    private func matchesClientHalf(_ data: [UInt8]) -> Bool {
        guard data.count >= Self.regLen else { return false }
        var diff: UInt8 = 0
        for i in 0..<128 { diff |= data[2 + i] ^ clientHalf[i] }
        return diff == 0
    }

    private func handleReg2(_ link: Link, data: [UInt8], now: UInt64) {
        lock.lock(); defer { lock.unlock() }
        if !running || registered { return }
        guard matchesClientHalf(data) else {
            print("\(Self.tag) mismatched REG2 id from \(link.label)")
            return
        }
        groupId = Array(data[2..<Self.regLen])
        registered = true
        lastReg1AttemptMs = 0
        link.lastReceivedMs = now
        for target in links {
            if sendReg2Locked(target, now: now) && !target.established {
                target.established = true
                debugLog("link established: \(target.label)")
            }
        }
        debugLog("REG2 accepted from \(link.label); registering \(links.count) link(s)")
    }

    private func handleReg3(_ link: Link, now: UInt64) {
        lock.lock(); defer { lock.unlock() }
        if !running || !registered { return }
        link.lastReceivedMs = now
        if !link.established {
            link.established = true
                        debugLog("link established: \(link.label)")
        }
    }

    private func handleNgpLocked(_ link: Link, now: UInt64) {
        guard running else { return }
        debugLog("REG_NGP from \(link.label); restarting registration")
        resetRegistrationLocked()
        lastReg1AttemptMs = now
        sendReg1Locked(link, now: now)
    }

    private func resetLinkLocked(_ link: Link) {
        link.window = Self.windowMin
        link.inFlight = 0
        link.packets.removeAll()
        link.ackBytesInterval = 0
        link.ackCountInterval = 0
        link.rttWeightedMsInterval = 0
        link.nakCountInterval = 0
        link.deliveredBpsEwma = 0
        link.rttEwmaMs = 0
        link.lossEwma = 0
        link.hasSample = false
        link.adaptiveWeight = link.baseWeight
        link.sendFailed = false
        link.lastAdaptiveAtMs = nowMs()
    }

    private func resetRegistrationLocked() {
        registered = false
        groupId = [UInt8](repeating: 0, count: 256)
        for i in 0..<128 { groupId[i] = clientHalf[i] }
        for link in links {
            link.established = false
            link.lastReceivedMs = 0
            link.lastSentMs = 0
            link.lastRegAttemptMs = 0
            resetLinkLocked(link)
        }
        regAttemptIndex = 0
    }

    private func sendReg1Locked(_ link: Link, now: UInt64) {
        guard let remote = remoteAddr else { return }
        var packet = [UInt8](repeating: 0, count: Self.regLen)
        writeUInt16(&packet, 0, 0x9200)
        for i in 0..<256 { packet[2 + i] = groupId[i] }
        let sent = sendPacket(fd: link.fd, data: packet, address: remote)
        if sent >= 0 {
            link.lastSentMs = now
            link.lastRegAttemptMs = now
            link.sendFailed = false
            lastReg1AttemptMs = now
        } else {
            link.sendFailed = true
            print("\(Self.tag) REG1 via \(link.label)(\(link.interfaceName)) -> \(formattedRemote(remote)) failed: \(errno)")
        }
    }

    @discardableResult
    private func sendReg2Locked(_ link: Link, now: UInt64) -> Bool {
        guard let remote = remoteAddr else { return false }
        var packet = [UInt8](repeating: 0, count: Self.regLen)
        writeUInt16(&packet, 0, 0x9201)
        for i in 0..<256 { packet[2 + i] = groupId[i] }
        let sent = sendPacket(fd: link.fd, data: packet, address: remote)
        if sent >= 0 {
            link.lastSentMs = now
            link.lastRegAttemptMs = now
            link.sendFailed = false
            return true
        } else {
            link.lastRegAttemptMs = now
            link.sendFailed = true
            print("\(Self.tag) REG2 via \(link.label) failed: \(errno)")
            return false
        }
    }

    private func sendKeepaliveLocked(_ link: Link, now: UInt64) {
        guard let remote = remoteAddr else { return }
        var packet = [UInt8](repeating: 0, count: 16)
        writeUInt16(&packet, 0, 0x9000)
        for i in 0..<8 { packet[2 + i] = UInt8((now >> UInt64(56 - i * 8)) & 0xFF) }
        let sent = sendPacket(fd: link.fd, data: packet, address: remote)
        if sent >= 0 {
            link.lastSentMs = now
            link.sendFailed = false
        } else {
            link.sendFailed = true
            print("\(Self.tag) keepalive via \(link.label) failed: \(errno)")
        }
    }

    // MARK: - Housekeeping & adaptive weights

    private func housekeeping() {
        let t0 = DispatchTime.now().uptimeNanoseconds
        defer {
            let elapsed = DispatchTime.now().uptimeNanoseconds - t0
            lock.lock()
            perfHousekeepingCalls += 1
            perfHousekeepingNanos += elapsed
            lock.unlock()
        }
        lock.lock()
        guard running else { lock.unlock(); return }
        var now = nowMs()
        if now >= lastInterfaceScanMs && now - lastInterfaceScanMs >= 1000 {
            lastInterfaceScanMs = now
            lock.unlock()
            refreshInterfaces()
            lock.lock()
            if !running { lock.unlock(); return }
            // Another thread may have updated link timestamps while unlocked.
            now = nowMs()
        }
        if !registered {
            if paused {
                lock.unlock()
                return
            }
            if lastReg1AttemptMs == 0 || (now >= lastReg1AttemptMs && now - lastReg1AttemptMs >= Self.regRetryMs) {
                let candidates = links.filter { !$0.removed }
                if let link = candidates.first(where: { $0.label == "wifi" }) ?? candidates.first {
                    lastReg1AttemptMs = now
                    debugLog("REG1 attempt via \(link.label)")
                    sendReg1Locked(link, now: now)
                }
            }
            lock.unlock()
            return
        }
        if links.contains(where: { !$0.removed }),
           lastRemoteReceivedMs > 0,
           now >= lastRemoteReceivedMs,
           now - lastRemoteReceivedMs > Self.connTimeoutMs {
            debugLog("group timed out; re-registering")
            resetRegistrationLocked()
            lastReg1AttemptMs = 0
            lastRemoteReceivedMs = 0
            lock.unlock()
            return
        }
        for link in links where !link.removed {
            if paused { continue }
            if link.established && link.sendFailed {
                // A transient cellular send error must not tear down the
                // link. Probe it again and re-register the same address.
                if link.lastRegAttemptMs == 0 || (now >= link.lastRegAttemptMs &&
                    now - link.lastRegAttemptMs >= Self.keepaliveIntervalMs) {
                    if sendReg2Locked(link, now: now) {
                        link.established = true
                        debugLog("link probe ok: \(link.label)")
                    }
                }
                continue
            }
            if !link.established {
                let retryDue = link.lastRegAttemptMs == 0 || (now >= link.lastRegAttemptMs &&
                    now - link.lastRegAttemptMs > Self.regResponseTimeoutMs)
                if retryDue {
                    if sendReg2Locked(link, now: now) {
                        link.established = true
                    debugLog("link established: \(link.label)")
                    }
                }
                continue
            }
            if link.lastSentMs == 0 ||
                (now >= link.lastSentMs && now - link.lastSentMs >= Self.keepaliveIntervalMs) {
                sendKeepaliveLocked(link, now: now)
            }
        }
        updateAdaptiveWeightsLocked(now)
        lock.unlock()
    }

    private func updateAdaptiveWeightsLocked(_ now: UInt64) {
        for link in links where !link.removed {
            guard now >= link.lastAdaptiveAtMs else { continue }
            let elapsed = max(1, now - link.lastAdaptiveAtMs)
            if elapsed < 250 { continue }
            link.lastAdaptiveAtMs = now
            let ackedBytes = link.ackBytesInterval
            let deliveries = link.ackCountInterval
            let losses = link.nakCountInterval
            if deliveries > 0 || losses > 0 {
                let sampleBps = Double(ackedBytes) * 8000.0 / Double(elapsed)
                let sampleRtt = ackedBytes > 0 ? link.rttWeightedMsInterval / Double(ackedBytes) : link.rttEwmaMs
                let total = deliveries + losses
                let sampleLoss = total > 0 ? Double(losses) / Double(total) : 0
                if !link.hasSample {
                    link.deliveredBpsEwma = sampleBps
                    link.rttEwmaMs = max(1, sampleRtt)
                    link.lossEwma = sampleLoss
                    link.hasSample = true
                } else {
                    let a = 0.35
                    link.deliveredBpsEwma = link.deliveredBpsEwma * (1 - a) + sampleBps * a
                    if sampleRtt > 0 { link.rttEwmaMs = link.rttEwmaMs * (1 - a) + sampleRtt * a }
                    link.lossEwma = link.lossEwma * (1 - a) + sampleLoss * a
                }
            }
            link.ackBytesInterval = 0
            link.ackCountInterval = 0
            link.rttWeightedMsInterval = 0
            link.nakCountInterval = 0
            if !adaptiveWeights {
                link.adaptiveWeight = link.baseWeight
            } else if link.hasSample {
                let capacityMbps = max(0.02, min(1000, link.deliveredBpsEwma / 1_000_000.0))
                let rttFactor = max(50, min(2000, link.rttEwmaMs)) / 100.0
                let quality = max(0.05, 1 - max(0, min(0.95, link.lossEwma)))
                let raw = link.baseWeight * capacityMbps * rttFactor * quality
                let floor = link.baseWeight * Double(minWeightPercent) / 100.0
                link.adaptiveWeight = max(floor, raw)
            } else {
                link.adaptiveWeight = link.baseWeight
            }
        }
        if now >= lastWeightLogMs && now - lastWeightLogMs >= 5000 {
            lastWeightLogMs = now
            let parts = links.filter { !$0.removed }.map { l in
                String(
                    format: "%@ %.0fMbps/%.0fms/loss%.2f/w%.0f(base %.0f)",
                    l.label, l.deliveredBpsEwma / 1_000_000.0, l.rttEwmaMs,
                    l.lossEwma, l.adaptiveWeight, l.baseWeight)
            }
            debugLog("adaptive weights: \(parts.joined(separator: ", "))")
        }
    }

    // MARK: - ACK / NAK accounting

    private func processSrtlaAckLocked(_ data: [UInt8], now: UInt64) {
        var offset = 4
        while offset + 4 <= data.count {
            let sequence = readUInt32(data, offset)
            offset += 4
            for link in links {
                guard let record = link.packets.removeValue(forKey: sequence) else { continue }
                link.inFlight = link.packets.count
                link.ackBytesInterval += UInt64(record.bytes)
                link.ackCountInterval += 1
                let rtt = now >= record.sentAtMs ? Double(now - record.sentAtMs) : 0
                link.rttWeightedMsInterval += rtt * Double(record.bytes)
                let grow = link.inFlight * 1_000 > link.window ? 29 : 1
                link.window = min(Self.windowMax, link.window + grow)
            }
        }
    }

    private func sequenceBefore(_ a: UInt32, _ b: UInt32) -> Bool {
        Int32(bitPattern: a &- b) < 0
    }

    private func processSrtAckLocked(_ data: [UInt8], now: UInt64) {
        guard data.count >= 20 else { return }
        let ack = readUInt32(data, 16)
        for link in links {
            if link.packets.isEmpty { continue }
            for (key, record) in link.packets where sequenceBefore(key, ack) {
                link.packets.removeValue(forKey: key)
                link.ackBytesInterval += UInt64(record.bytes)
                link.ackCountInterval += 1
                let rtt = now >= record.sentAtMs ? Double(now - record.sentAtMs) : 0
                link.rttWeightedMsInterval += rtt * Double(record.bytes)
            }
            link.inFlight = link.packets.count
        }
    }

    private func processSrtNakLocked(_ data: [UInt8]) {
        guard data.count >= 20 else { return }
        var offset = 16
        while offset + 4 <= data.count {
            let raw = readUInt32(data, offset)
            offset += 4
            if (raw & 0x8000_0000) != 0 {
                guard offset + 4 <= data.count else { break }
                let endRaw = readUInt32(data, offset)
                offset += 4
                let start = raw & 0x7FFF_FFFF
                let end = endRaw & 0x7FFF_FFFF
                if end >= start && end - start <= 100_000 {
                    var lost = start
                    while lost <= end {
                        registerNakLocked(lost)
                        if lost == UInt32.max { break }
                        lost += 1
                    }
                }
            } else {
                registerNakLocked(raw)
            }
        }
    }

    private func registerNakLocked(_ sequence: UInt32) {
        for link in links {
            if link.packets.removeValue(forKey: sequence) != nil {
                link.inFlight = link.packets.count
                link.window = max(Self.windowMin, link.window - 100)
                link.nakCountInterval += 1
            }
        }
    }

    // MARK: - Telemetry

    func telemetry() -> [String: Any] {
        lock.lock(); defer { lock.unlock() }
        let now = nowMs()
        var wifiBps = 0.0
        var cellBps = 0.0
        var wifiActive = false
        var cellActive = false
        for link in links where !link.removed {
            let elapsed = now >= link.lastSampleMs ? max(1, now - link.lastSampleMs) : 1
            let delta = link.bytesSent >= link.lastSampleBytes ? link.bytesSent - link.lastSampleBytes : 0
            link.lastSampleBytes = link.bytesSent
            link.lastSampleMs = now
            let bps = Double(delta) * 8000.0 / Double(elapsed)
            let receivedAlive = link.lastReceivedMs > 0 && now >= link.lastReceivedMs &&
                now - link.lastReceivedMs <= Self.connTimeoutMs
            let sentAlive = link.lastSentMs > 0 && now >= link.lastSentMs &&
                now - link.lastSentMs <= Self.connTimeoutMs
            let active = link.established && !link.sendFailed &&
                (receivedAlive || (redundancyCopies > 1 && sentAlive))
            switch link.label {
            case "wifi":
                wifiBps += bps
                if active { wifiActive = true }
            case "cellular":
                cellBps += bps
                if active { cellActive = true }
            default:
                break
            }
        }
        return [
            "bondingActive": running,
            "bondingWifi": wifiActive,
            "bondingCell": cellActive,
            "wifiBps": wifiBps,
            "cellBps": cellBps,
        ]
    }

    // MARK: - Byte helpers

    private func nowMs() -> UInt64 {
        UInt64(clock_gettime_nsec_np(CLOCK_MONOTONIC_RAW) / 1_000_000)
    }

    private func readUInt16(_ data: [UInt8], _ offset: Int) -> UInt16 {
        (UInt16(data[offset]) << 8) | UInt16(data[offset + 1])
    }

    private func readUInt32(_ data: [UInt8], _ offset: Int) -> UInt32 {
        (UInt32(data[offset]) << 24) | (UInt32(data[offset + 1]) << 16) |
            (UInt32(data[offset + 2]) << 8) | UInt32(data[offset + 3])
    }

    private func writeUInt16(_ data: inout [UInt8], _ offset: Int, _ value: UInt16) {
        data[offset] = UInt8((value >> 8) & 0xFF)
        data[offset + 1] = UInt8(value & 0xFF)
    }
}
