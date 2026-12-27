package tv.stationcast.station_broadcast

import android.os.SystemClock
import android.util.Log
import java.io.File
import java.util.Locale
import java.util.concurrent.atomic.LongAdder
import kotlinx.coroutines.CoroutineScope
import kotlinx.coroutines.Dispatchers
import kotlinx.coroutines.Job
import kotlinx.coroutines.delay
import kotlinx.coroutines.isActive
import kotlinx.coroutines.launch

/**
 * On-device profiler used to decide where CPU/heat actually goes before
 * optimizing a subsystem (e.g. deciding whether a Rust port is worth it).
 *
 * Every 5 s it logs one `[Perf]` line with:
 *  - process CPU % and the top threads by CPU % (from /proc/self/task/<tid>/stat)
 *  - process RSS / peak RSS (from /proc/self/status)
 *  - subsystem cost: histogram ms/tick & Hz, audio-probe ms/tick & Hz,
 *    SRTLA packet/s, sends/s, output Mbps, scheduling ms and housekeeping ms.
 *
 * Overhead: one /proc scan per 5 s plus a few atomic counters in hot paths.
 */
object PerfMonitor {
    private const val TAG = "Perf"
    private const val SAMPLE_INTERVAL_MS = 5_000L
    private const val CLK_TCK = 100.0 // Android USER_HZ is fixed at 100.

    private var job: Job? = null
    private var lastSampleAtMs = 0L
    private var lastProcessTicks = 0L
    private var lastThreadTicks = HashMap<Int, Pair<String, Long>>()

    private val histTicks = LongAdder()
    private val histNanos = LongAdder()
    private val audioCalls = LongAdder()
    private val audioNanos = LongAdder()

    private var lastHistTicks = 0L
    private var lastHistNanos = 0L
    private var lastAudioCalls = 0L
    private var lastAudioNanos = 0L

    @Volatile
    private var bondingProxy: SrtlaBondingProxy? = null

    @Volatile
    private var lastProxySnapshot: Map<String, Long>? = null

    @Volatile
    private var streamingFlag: Boolean = false
    private val streaming: Boolean get() = streamingFlag

    fun start(scope: CoroutineScope, enabled: Boolean = true) {
        if (!enabled) return
        if (job?.isActive == true) return
        lastSampleAtMs = SystemClock.elapsedRealtime()
        lastProcessTicks = readProcessCpuTicks()
        lastThreadTicks = readThreadTicks()
        lastHistTicks = histTicks.sum()
        lastHistNanos = histNanos.sum()
        lastAudioCalls = audioCalls.sum()
        lastAudioNanos = audioNanos.sum()
        lastProxySnapshot = null
        job = scope.launch(Dispatchers.IO) {
            while (isActive) {
                delay(SAMPLE_INTERVAL_MS)
                runCatching { sample() }
            }
        }
    }

    fun stop() {
        job?.cancel()
        job = null
        bondingProxy = null
        lastProxySnapshot = null
    }

    fun setBondingProxy(proxy: SrtlaBondingProxy?) {
        bondingProxy = proxy
        lastProxySnapshot = null
    }

    fun setStreaming(value: Boolean) {
        streamingFlag = value
    }

    /** Wall time of one histogram tick (PixelCopy + luma loop). */
    fun recordHistogramTick(durationNanos: Long) {
        histTicks.increment()
        histNanos.add(durationNanos)
    }

    /** Wall time of one audio-probe read + RMS pass. */
    fun recordAudioProbeRead(durationNanos: Long) {
        audioCalls.increment()
        audioNanos.add(durationNanos)
    }

    private fun sample() {
        val now = SystemClock.elapsedRealtime()
        val elapsedMs = (now - lastSampleAtMs).coerceAtLeast(1L)
        val elapsedSec = elapsedMs / 1000.0
        lastSampleAtMs = now

        val processTicks = readProcessCpuTicks()
        val processDelta = (processTicks - lastProcessTicks).coerceAtLeast(0L)
        lastProcessTicks = processTicks
        val cpuPct = processDelta / CLK_TCK / elapsedSec * 100.0

        val threads = readThreadTicks()
        val top = ArrayList<Pair<String, Double>>()
        for ((tid, entry) in threads) {
            val prev = lastThreadTicks[tid]
            val prevTicks = prev?.second ?: entry.second
            val delta = (entry.second - prevTicks).coerceAtLeast(0L)
            if (delta > 0L) {
                top.add(entry.first to (delta / CLK_TCK / elapsedSec * 100.0))
            }
        }
        lastThreadTicks = threads
        top.sortByDescending { it.second }
        val topStr = top.take(6).joinToString(", ") { (name, pct) ->
            "$name=${fmt(pct)}%"
        }

        val (rssMb, peakMb) = readMemoryMb()

        val hTicks = histTicks.sum()
        val hNanos = histNanos.sum()
        val hTickDelta = (hTicks - lastHistTicks).coerceAtLeast(0L)
        val hNanoDelta = (hNanos - lastHistNanos).coerceAtLeast(0L)
        lastHistTicks = hTicks
        lastHistNanos = hNanos
        val histHz = hTickDelta / elapsedSec
        val histMs = if (hTickDelta > 0) hNanoDelta / hTickDelta / 1_000_000.0 else 0.0

        val aCalls = audioCalls.sum()
        val aNanos = audioNanos.sum()
        val aCallDelta = (aCalls - lastAudioCalls).coerceAtLeast(0L)
        val aNanoDelta = (aNanos - lastAudioNanos).coerceAtLeast(0L)
        lastAudioCalls = aCalls
        lastAudioNanos = aNanos
        val audioHz = aCallDelta / elapsedSec
        val audioMs = if (aCallDelta > 0) aNanoDelta / aCallDelta / 1_000_000.0 else 0.0

        val line =
            "[Perf] streaming=$streaming cpu=${fmt(cpuPct)}% rss=${fmt(rssMb)}MB peak=${fmt(peakMb)}MB " +
                "hist=${fmt(histMs)}ms@${fmt(histHz)}Hz audioProbe=${fmt(audioMs)}ms@${fmt(audioHz)}Hz " +
                "${srtlaMetrics(elapsedSec)} threads=[$topStr]"
        Log.d(TAG, line)
    }

    private fun srtlaMetrics(elapsedSec: Double): String {
        val proxy = bondingProxy
        if (proxy == null) return "srtla=off"
        val cur = proxy.perfSnapshot()
        val prev = lastProxySnapshot
        lastProxySnapshot = cur
        fun rate(key: String): Double {
            val c = cur[key] ?: 0L
            val p = prev?.get(key) ?: c
            return (c - p).coerceAtLeast(0L) / elapsedSec
        }
        fun delta(key: String): Double {
            val c = cur[key] ?: 0L
            val p = prev?.get(key) ?: c
            return (c - p).coerceAtLeast(0L).toDouble()
        }
        val selCalls = delta("selectCalls")
        val selMs = if (selCalls > 0) delta("selectNanos") / selCalls / 1_000_000.0 else 0.0
        val hkCalls = delta("housekeepingCalls")
        val hkMs = if (hkCalls > 0) delta("housekeepingNanos") / hkCalls / 1_000_000.0 else 0.0
        return "srtla={links=${cur["links"] ?: 0L},in=${fmt(rate("localPackets"))}pkt/s," +
            "sends=${fmt(rate("linkSends"))}/s,out=${fmt(rate("linkSendBytes") * 8.0 / 1_000_000.0)}Mbps," +
            "sel=${fmt(selMs)}ms,hk=${fmt(hkMs)}ms}"
    }

    private fun readProcessCpuTicks(): Long {
        return try {
            parseStatTicks(File("/proc/self/stat").readText()) ?: 0L
        } catch (_: Throwable) {
            0L
        }
    }

    private fun readThreadTicks(): HashMap<Int, Pair<String, Long>> {
        val result = HashMap<Int, Pair<String, Long>>()
        try {
            val tasks = File("/proc/self/task").listFiles() ?: return result
            for (dir in tasks) {
                val tid = dir.name.toIntOrNull() ?: continue
                try {
                    val stat = File(dir, "stat").readText()
                    val open = stat.indexOf('(')
                    val close = stat.lastIndexOf(')')
                    if (open < 0 || close < open) continue
                    val name = stat.substring(open + 1, close)
                    val ticks = parseStatTicks(stat) ?: continue
                    result[tid] = name to ticks
                } catch (_: Throwable) {
                    // Thread exited between listing and reading; ignore.
                }
            }
        } catch (_: Throwable) {
        }
        return result
    }

    private fun parseStatTicks(stat: String): Long? {
        val close = stat.lastIndexOf(')')
        if (close < 0) return null
        val rest = stat.substring(close + 1).trim().split(' ')
        // rest[0] = state (field 3); utime = field 14 -> index 11, stime = field 15 -> index 12.
        if (rest.size < 13) return null
        val utime = rest[11].toLongOrNull() ?: return null
        val stime = rest[12].toLongOrNull() ?: return null
        return utime + stime
    }

    private fun readMemoryMb(): Pair<Double, Double> {
        var rssKb = 0L
        var hwmKb = 0L
        try {
            File("/proc/self/status").forEachLine { line ->
                when {
                    line.startsWith("VmRSS:") -> {
                        rssKb = line.filter { it.isDigit() }.toLongOrNull() ?: rssKb
                    }
                    line.startsWith("VmHWM:") -> {
                        hwmKb = line.filter { it.isDigit() }.toLongOrNull() ?: hwmKb
                    }
                }
            }
        } catch (_: Throwable) {
        }
        return rssKb / 1024.0 to hwmKb / 1024.0
    }

    private fun fmt(v: Double): String = String.format(Locale.US, "%.1f", v)
}
