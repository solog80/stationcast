package tv.stationcast.station_broadcast

import android.content.Context
import android.content.pm.ApplicationInfo
import android.net.ConnectivityManager
import android.net.Network
import android.net.NetworkCapabilities
import android.net.NetworkRequest
import android.os.SystemClock
import android.util.Log
import java.io.IOException
import java.net.DatagramPacket
import java.net.DatagramSocket
import java.net.Inet4Address
import java.net.InetAddress
import java.net.InetSocketAddress
import java.security.SecureRandom
import java.util.concurrent.Executors
import java.util.concurrent.ScheduledExecutorService
import java.util.concurrent.TimeUnit
import kotlinx.coroutines.delay
import kotlin.math.pow

class SrtlaBondingProxy(
    private val context: Context,
    private val remoteHost: String,
    private val remotePort: Int,
    private val wifiWeight: Int = 100,
    private val cellWeight: Int = 100,
    private val ethernetWeight: Int = 100,
    private val adaptiveWeights: Boolean = true,
    private val minWeightPercent: Int = 10,
    private val redundancyCopies: Int = 1,
) {
    private companion object {
        const val TAG = "[SrtlaBonding]"
        const val MTU = 1500
        const val ID_LEN = 256
        const val REG_LEN = 2 + ID_LEN
        const val WINDOW_MIN = 4_000
        const val WINDOW_DEF = 20_000
        const val WINDOW_MAX = 60_000
        const val CONN_TIMEOUT_MS = 4_000L
        const val REG_RESPONSE_TIMEOUT_MS = 8_000L
        const val KEEPALIVE_INTERVAL_MS = 1_000L
        const val REG_RETRY_MS = 1_000L
        const val SRT_TYPE_ACK = 0x8002
        const val SRT_TYPE_NAK = 0x8003
        const val SRTLA_KEEPALIVE = 0x9000
        const val SRTLA_ACK = 0x9100
        const val SRTLA_REG1 = 0x9200
        const val SRTLA_REG2 = 0x9201
        const val SRTLA_REG3 = 0x9202
        const val SRTLA_REG_ERR = 0x9210
        const val SRTLA_REG_NGP = 0x9211
        const val SRTLA_REG_NAK = 0x9212

        // Enhanced scheduler (ported from srtla_send enhanced mode)
        const val NAK_HALF_LIFE_MS = 2_000.0
        const val NAK_MAX_PENALTY = 0.5
        const val NAK_STARTUP_GRACE_MS = 30_000L
        const val NAK_STARTUP_PENALTY = 0.02
        const val NAK_BURST_THRESHOLD = 5
        const val NAK_BURST_MAX_AGE_MS = 3_000L
        const val NAK_BURST_PENALTY = 0.7
        const val SCORE_HYSTERESIS = 1.10
        const val STALL_MIN_IN_FLIGHT = 32
        const val STALL_PAYLOAD_THRESHOLD = 50
        const val STALL_MIN_STALE_MS = 1_500L
        const val STALL_MAX_STALE_MS = 3_000L
        const val STALL_PAYLOAD_STALE_MS = 1_500L
        const val STALL_PROBE_EVERY = 100L
        const val STALL_REJOIN_DWELL_MULT = 2L
        const val STALL_REJOIN_BACKOFF_MAX = 16
        const val PRIMARY_LOG_INTERVAL_MS = 2_000L
    }

    private data class PacketRecord(val sentAtMs: Long, val bytes: Int)

    private class Link(
        val network: Network,
        val label: String,
        val socket: DatagramSocket,
        val baseWeight: Double,
    ) {
        var established = false
        var removed = false
        var sendFailed = false
        var lastReceivedMs = 0L
        var lastSentMs = 0L
        var lastRegAttemptMs = 0L
        var lastWindowGrowMs = SystemClock.elapsedRealtime()
        var lastKeepaliveMs = 0L
        var bytesSent = 0L
        var lastSampleBytes = 0L
        var lastSampleMs = SystemClock.elapsedRealtime()
        var window = WINDOW_DEF
        var inFlight = 0
        var adaptiveWeight = baseWeight
        val createdAtMs = SystemClock.elapsedRealtime()
        val packets = HashMap<Int, PacketRecord>()
        var ackBytesInterval = 0L
        var ackCountInterval = 0
        var rttWeightedMsInterval = 0.0
        var nakCountInterval = 0
        var deliveredBpsEwma = 0.0
        var rttEwmaMs = 0.0
        var lossEwma = 0.0
        var hasSample = false
        var lastAdaptiveAtMs = SystemClock.elapsedRealtime()
        var qualityMultiplier = 1.0
        var nakPenalty = 0.0
        var nakPenaltyAtMs = 0L
        val nakTimes = ArrayDeque<Long>()
        var lastProofMs = 0L
        var payloadSinceProof = 0
        var stalled = false
        var stalledSinceMs = 0L
        var rejoinProofSinceMs = 0L
        var rejoinDwellMs = 0L
        var rejoinBackoff = 1
        val forwardPacket = DatagramPacket(ByteArray(MTU), MTU)
    }

    private val lock = Any()
    private val random = SecureRandom()
    private val clientHalf = ByteArray(ID_LEN / 2).also { random.nextBytes(it) }
    private val groupId = ByteArray(ID_LEN).also {
        random.nextBytes(it)
        System.arraycopy(clientHalf, 0, it, 0, ID_LEN / 2)
    }
    private val links = ArrayList<Link>()
    private val callbacks = ArrayList<ConnectivityManager.NetworkCallback>()

    @Volatile
    private var running = false

    @Volatile
    private var remoteAddress: InetAddress? = null

    @Volatile
    private var localSocket: DatagramSocket? = null

    @Volatile
    private var clientAddress: InetSocketAddress? = null

    private var listenerThread: Thread? = null
    private var scheduler: ScheduledExecutorService? = null
    private var registered = false
    private var lastReg1AttemptMs = 0L
    private var regAttemptIndex = 0
    private var lastWeightLogMs = 0L
    private var lastPrimaryLogMs = 0L
    private var primaryLink: Link? = null
    private val packetOwners = HashMap<Int, MutableSet<Link>>()
    private val seenNakStamps = HashMap<Long, Long>()
    private var dataPacketCounter = 0L
    private val localSendPacket = DatagramPacket(ByteArray(MTU), MTU)

    // Cumulative perf counters; PerfMonitor derives per-second rates from deltas.
    private val perfLocalPackets = java.util.concurrent.atomic.LongAdder()
    private val perfLocalDataPackets = java.util.concurrent.atomic.LongAdder()
    private val perfRemotePackets = java.util.concurrent.atomic.LongAdder()
    private val perfLinkSends = java.util.concurrent.atomic.LongAdder()
    private val perfLinkSendBytes = java.util.concurrent.atomic.LongAdder()
    private val perfLinkSendFailures = java.util.concurrent.atomic.LongAdder()
    private val perfForwardedToLocal = java.util.concurrent.atomic.LongAdder()
    private val perfForwardedToLocalBytes = java.util.concurrent.atomic.LongAdder()
    private val perfSelectCalls = java.util.concurrent.atomic.LongAdder()
    private val perfSelectNanos = java.util.concurrent.atomic.LongAdder()
    private val perfHousekeepingCalls = java.util.concurrent.atomic.LongAdder()
    private val perfHousekeepingNanos = java.util.concurrent.atomic.LongAdder()

    var localPort: Int = 0
        private set

    fun perfSnapshot(): Map<String, Long> = mapOf(
        "localPackets" to perfLocalPackets.sum(),
        "localDataPackets" to perfLocalDataPackets.sum(),
        "remotePackets" to perfRemotePackets.sum(),
        "linkSends" to perfLinkSends.sum(),
        "linkSendBytes" to perfLinkSendBytes.sum(),
        "linkSendFailures" to perfLinkSendFailures.sum(),
        "forwardedToLocal" to perfForwardedToLocal.sum(),
        "forwardedToLocalBytes" to perfForwardedToLocalBytes.sum(),
        "selectCalls" to perfSelectCalls.sum(),
        "selectNanos" to perfSelectNanos.sum(),
        "housekeepingCalls" to perfHousekeepingCalls.sum(),
        "housekeepingNanos" to perfHousekeepingNanos.sum(),
        "links" to synchronized(lock) { links.count { !it.removed } }.toLong(),
    )

    private val connectivityManager: ConnectivityManager?
        get() = context.getSystemService(ConnectivityManager::class.java)

    // Diagnostics are enabled only in debuggable (debug/profile) builds so
    // release logcat stays quiet. Warnings/errors still log via Log.w/Log.e.
    private val debugLogs =
        (context.applicationInfo.flags and ApplicationInfo.FLAG_DEBUGGABLE) != 0

    private inline fun logD(message: () -> String) {
        if (debugLogs) Log.d(TAG, message())
    }

    private inline fun logI(message: () -> String) {
        if (debugLogs) Log.i(TAG, message())
    }

    fun start() {
        synchronized(lock) {
            if (running) return
            running = true
        }
        try {
            val resolved = InetAddress.getAllByName(remoteHost)
            remoteAddress = resolved.firstOrNull { it is Inet4Address } ?: resolved.first()

            val socket = DatagramSocket(null).apply {
                reuseAddress = false
                bind(InetSocketAddress(InetAddress.getByAddress(byteArrayOf(127, 0, 0, 1)), 0))
            }
            localSocket = socket
            localPort = socket.localPort

            listenerThread = Thread({ readLocal(socket) }, "SrtlaLocal").apply {
                isDaemon = true
                start()
            }
            scheduler = Executors.newSingleThreadScheduledExecutor { runnable ->
                Thread(runnable, "SrtlaHousekeeping").apply { isDaemon = true }
            }.also {
                it.scheduleAtFixedRate({ housekeeping() }, 200, 250, TimeUnit.MILLISECONDS)
            }

            requestNetworks()
        } catch (t: Throwable) {
            stop()
            throw if (t is IOException) t else IOException("SRTLA start failed: ${t.message}", t)
        }
    }

    suspend fun awaitReady(timeoutMs: Long = 11_000L) {
        val deadline = SystemClock.elapsedRealtime() + timeoutMs
        while (SystemClock.elapsedRealtime() < deadline) {
            val ready = synchronized(lock) {
                registered && links.any { !it.removed && it.established }
            }
            if (ready) {
                val linkList = synchronized(lock) { links.filter { it.established }.map { it.label } }
                logI { "bonding ready: $remoteHost:$remotePort via $linkList local:$localPort" }
                return
            }
            if (!running) break
            delay(50)
        }
        val registeredNow = synchronized(lock) { registered }
        stop()
        throw IOException(
            if (registeredNow) "SRTLA links failed to establish with $remoteHost:$remotePort"
            else "SRTLA registration timed out for $remoteHost:$remotePort"
        )
    }

    fun linkTelemetry(): Map<String, Any?> = synchronized(lock) {
        val now = SystemClock.elapsedRealtime()
        var wifiBps = 0.0
        var cellBps = 0.0
        var ethernetBps = 0.0
        var wifiActive = false
        var cellActive = false
        var ethernetActive = false
        for (link in links) {
            if (link.removed) continue
            val elapsed = (now - link.lastSampleMs).coerceAtLeast(1L)
            val delta = (link.bytesSent - link.lastSampleBytes).coerceAtLeast(0L)
            link.lastSampleBytes = link.bytesSent
            link.lastSampleMs = now
            val bps = delta * 8_000.0 / elapsed
            val receivedAlive = link.lastReceivedMs > 0 && now - link.lastReceivedMs <= CONN_TIMEOUT_MS
            val sentAlive = link.lastSentMs > 0 && now - link.lastSentMs <= CONN_TIMEOUT_MS
            val active = link.established && !link.sendFailed &&
                (receivedAlive || (redundancyCopies > 1 && sentAlive))
            when (link.label) {
                "wifi" -> {
                    wifiBps += bps
                    if (active) wifiActive = true
                }
                "cellular" -> {
                    cellBps += bps
                    if (active) cellActive = true
                }
                "ethernet" -> {
                    ethernetBps += bps
                    if (active) ethernetActive = true
                }
            }
        }
        mapOf(
            "wifi" to wifiActive,
            "cellular" to cellActive,
            "ethernet" to ethernetActive,
            "wifiBps" to wifiBps,
            "cellBps" to cellBps,
            "ethernetBps" to ethernetBps,
        )
    }

    fun stop() {
        val cbs: List<ConnectivityManager.NetworkCallback>
        val sockets: List<DatagramSocket>
        val listener: DatagramSocket?
        val localThread: Thread?
        val currentScheduler: ScheduledExecutorService?
        synchronized(lock) {
            if (!running && links.isEmpty() && callbacks.isEmpty() && localSocket == null) return
            running = false
            cbs = callbacks.toList()
            callbacks.clear()
            sockets = links.map { it.socket }
            links.forEach { it.removed = true }
            links.clear()
            listener = localSocket
            localSocket = null
            localThread = listenerThread
            listenerThread = null
            currentScheduler = scheduler
            scheduler = null
            registered = false
            lastReg1AttemptMs = 0
            clientAddress = null
            primaryLink = null
            packetOwners.clear()
            seenNakStamps.clear()
            dataPacketCounter = 0L
        }
        cbs.forEach { callback ->
            runCatching { connectivityManager?.unregisterNetworkCallback(callback) }
        }
        sockets.forEach { socket -> runCatching { socket.close() } }
        runCatching { listener?.close() }
        currentScheduler?.shutdownNow()
        localThread?.interrupt()
        logI { "stopped" }
    }

    private fun requestNetworks() {
        val cm = connectivityManager ?: throw IOException("ConnectivityManager unavailable")
        val transports = intArrayOf(
            NetworkCapabilities.TRANSPORT_CELLULAR,
            NetworkCapabilities.TRANSPORT_WIFI,
            NetworkCapabilities.TRANSPORT_ETHERNET,
        )
        for ((index, transport) in transports.withIndex()) {
            val label = when (transport) {
                NetworkCapabilities.TRANSPORT_CELLULAR -> "cellular"
                NetworkCapabilities.TRANSPORT_WIFI -> "wifi"
                else -> "ethernet"
            }
            val callback = object : ConnectivityManager.NetworkCallback() {
                override fun onAvailable(network: Network) {
                    addLink(network, label)
                }

                override fun onCapabilitiesChanged(network: Network, caps: NetworkCapabilities) {
                    if (caps.hasCapability(NetworkCapabilities.NET_CAPABILITY_INTERNET) &&
                        caps.hasCapability(NetworkCapabilities.NET_CAPABILITY_VALIDATED)
                    ) {
                        addLink(network, label)
                    }
                }

                override fun onLost(network: Network) {
                    removeLink(network)
                }
            }
            synchronized(lock) { callbacks.add(callback) }
            val request = NetworkRequest.Builder()
                .addTransportType(transport)
                .addCapability(NetworkCapabilities.NET_CAPABILITY_INTERNET)
                .build()
            try {
                cm.requestNetwork(request, callback)
            } catch (t: Throwable) {
                synchronized(lock) { callbacks.remove(callback) }
                Log.w(TAG, "requestNetwork[$label] failed: ${t.message}")
            }
        }
    }

    private fun isInternetValidated(network: Network): Boolean {
        val caps = connectivityManager?.getNetworkCapabilities(network) ?: return false
        return caps.hasCapability(NetworkCapabilities.NET_CAPABILITY_INTERNET) &&
            caps.hasCapability(NetworkCapabilities.NET_CAPABILITY_VALIDATED)
    }

    private fun weightForLabel(label: String): Int = when (label) {
        "wifi" -> wifiWeight
        "cellular" -> cellWeight
        "ethernet" -> ethernetWeight
        else -> 100
    }

    private fun addLink(network: Network, label: String) {
        val resolvedLabel = resolveLabel(network, label)
        val baseWeight = weightForLabel(resolvedLabel)
        if (baseWeight <= 0) {
            logI { "link disabled by weight: $resolvedLabel" }
            return
        }
        if (!isInternetValidated(network)) {
            logD { "skip non-validated link: $resolvedLabel" }
            return
        }
        val alreadyLinked = synchronized(lock) {
            !running || links.any {
                it.network.networkHandle == network.networkHandle ||
                    (!it.removed && it.label == resolvedLabel)
            }
        }
        if (alreadyLinked) return
        val socket = try {
            DatagramSocket().apply {
                try {
                    network.bindSocket(this)
                } catch (t: Throwable) {
                    close()
                    throw t
                }
                runCatching { sendBufferSize = 4 * 1024 * 1024 }
                runCatching { receiveBufferSize = 4 * 1024 * 1024 }
            }
        } catch (t: Throwable) {
            Log.w(TAG, "bindSocket[$label] failed: ${t.message}")
            return
        }
        val link = Link(network, resolvedLabel, socket, baseWeight.toDouble())
        val accepted = synchronized(lock) {
            when {
                !running -> false
                links.any { it.network.networkHandle == network.networkHandle } -> false
                links.any { !it.removed && it.label == resolvedLabel } -> {
                    logI { "duplicate $resolvedLabel link ignored" }
                    false
                }
                else -> {
                    links.add(link)
                    logI { "link added: $resolvedLabel handle=${network.networkHandle}" }
                    true
                }
            }
        }
        if (!accepted) {
            runCatching { socket.close() }
            return
        }
        Thread({ readLink(link) }, "SrtlaLink-$label").apply {
            isDaemon = true
            start()
        }
        synchronized(lock) {
            if (!running || link.removed) return
            val now = SystemClock.elapsedRealtime()
            if (registered) {
                sendReg2Locked(link, now)
            } else if (lastReg1AttemptMs == 0L || now - lastReg1AttemptMs >= REG_RETRY_MS) {
                sendReg1Locked(link, now)
            }
        }
    }

    private fun resolveLabel(network: Network, fallback: String): String {
        val caps = connectivityManager?.getNetworkCapabilities(network) ?: return fallback
        return when {
            caps.hasTransport(NetworkCapabilities.TRANSPORT_CELLULAR) -> "cellular"
            caps.hasTransport(NetworkCapabilities.TRANSPORT_WIFI) -> "wifi"
            caps.hasTransport(NetworkCapabilities.TRANSPORT_ETHERNET) -> "ethernet"
            else -> fallback
        }
    }

    private fun removeLink(network: Network) {
        val removed = ArrayList<Link>()
        synchronized(lock) {
            val iterator = links.iterator()
            while (iterator.hasNext()) {
                val link = iterator.next()
                if (link.network.networkHandle == network.networkHandle) {
                    link.removed = true
                    iterator.remove()
                    removed.add(link)
                }
            }
        }
        synchronized(lock) {
            if (removed.any { it === primaryLink }) primaryLink = null
        }
        removed.forEach { link ->
            logI { "link lost: ${link.label}" }
            runCatching { link.socket.close() }
        }
    }

    private fun readLocal(socket: DatagramSocket) {
        val buffer = ByteArray(MTU)
        val packet = DatagramPacket(buffer, buffer.size)
        while (running && !socket.isClosed) {
            try {
                packet.setData(buffer)
                socket.receive(packet)
                if (packet.length > 0) {
                    val addr = packet.address
                    val port = packet.port
                    val current = clientAddress
                    if (current == null || current.port != port || current.address != addr) {
                        synchronized(lock) {
                            clientAddress = InetSocketAddress(addr, port)
                        }
                    }
                    handleLocalPacket(buffer, packet.length)
                }
            } catch (t: Throwable) {
                if (!running || socket.isClosed) break
            }
        }
    }

    private fun readLink(link: Link) {
        val buffer = ByteArray(MTU)
        val packet = DatagramPacket(buffer, buffer.size)
        while (running && !link.removed && !link.socket.isClosed) {
            try {
                packet.setData(buffer)
                link.socket.receive(packet)
                if (packet.length > 0) {
                    handleRemotePacket(link, buffer, packet.length)
                }
            } catch (t: Throwable) {
                if (!running || link.removed || link.socket.isClosed) break
            }
        }
    }

    private fun handleLocalPacket(data: ByteArray, size: Int) {
        val isData = size >= 4 && (data[0].toInt() and 0x80) == 0
        val copies = if (isData) redundancyCopies.coerceAtLeast(1) else 1
        perfLocalPackets.increment()
        if (isData) perfLocalDataPackets.increment()
        val targets = synchronized(lock) {
            if (!running) emptyList()
            else {
                val selected = selectLinksLocked(copies, mutatePrimary = isData)
                if (!isData || selected.isEmpty()) {
                    selected
                } else {
                    val stalledProbe = links.filter { candidate ->
                        !candidate.removed && candidate.established && !candidate.sendFailed &&
                            candidate.stalled && selected.none { it === candidate }
                    }
                    var probes = emptyList<Link>()
                    if (stalledProbe.isNotEmpty()) {
                        dataPacketCounter++
                        if (dataPacketCounter % STALL_PROBE_EVERY == 0L) probes = stalledProbe
                    }
                    selected + probes
                }
            }
        }
        if (targets.isEmpty()) return
        val remote = remoteAddress ?: return
        val sn = if (size >= 4) readIntBE(data, 0) else -1
        val now = SystemClock.elapsedRealtime()
        val sendPacket = localSendPacket
        sendPacket.setData(data, 0, size)
        sendPacket.setAddress(remote)
        sendPacket.setPort(remotePort)
        for (link in targets) {
            try {
                link.socket.send(sendPacket)
                synchronized(lock) {
                    if (link.removed) continue
                    link.lastSentMs = now
                    link.sendFailed = false
                    perfLinkSends.increment()
                    perfLinkSendBytes.add(size.toLong())
                    if (sn >= 0) {
                        recordPacketLocked(link, sn, size, now)
                        link.bytesSent += size.toLong()
                        link.payloadSinceProof++
                    }
                }
            } catch (t: Throwable) {
                perfLinkSendFailures.increment()
                synchronized(lock) {
                    if (!link.removed) link.sendFailed = true
                }
                Log.w(TAG, "send via ${link.label} failed: ${t.message}")
            }
        }
    }

    private fun selectLinksLocked(count: Int, mutatePrimary: Boolean = true): List<Link> {
        val t0 = System.nanoTime()
        try {
            return selectLinksLockedInner(count, mutatePrimary)
        } finally {
            perfSelectCalls.increment()
            perfSelectNanos.add(System.nanoTime() - t0)
        }
    }

    private fun selectLinksLockedInner(count: Int, mutatePrimary: Boolean = true): List<Link> {
        val now = SystemClock.elapsedRealtime()
        val candidates = links.filter { link ->
            if (link.removed || !link.established || link.sendFailed) return@filter false
            val receivedAlive = link.lastReceivedMs > 0 &&
                now - link.lastReceivedMs <= CONN_TIMEOUT_MS
            val sentAlive = link.lastSentMs > 0 &&
                now - link.lastSentMs <= CONN_TIMEOUT_MS
            receivedAlive || (redundancyCopies > 1 && sentAlive)
        }
        if (candidates.isEmpty() || count <= 0) return emptyList()
        val healthy = candidates.filter { !it.stalled }
        val pool = if (healthy.isNotEmpty()) healthy else candidates
        val scored = pool.map { link -> link to scoreLocked(link, now) }
            .sortedByDescending { it.second }
        if (count == 1) {
            val current = primaryLink?.takeIf { link -> pool.any { it === link } }
            if (!mutatePrimary) {
                if (current != null) return listOf(current)
                // Pin the first control packet (SRT handshake/ACK) to a link so
                // handshake traffic doesn't hop between interfaces before the
                // first media packet establishes the primary link.
                val chosen = scored.first().first
                primaryLink = chosen
                return listOf(chosen)
            }
            val chosen = if (current != null) {
                val currentScore = scored.firstOrNull { it.first === current }?.second
                    ?: scoreLocked(current, now)
                val best = scored.first()
                if (best.first !== current && best.second > currentScore * SCORE_HYSTERESIS) {
                    best.first
                } else {
                    current
                }
            } else {
                scored.first().first
            }
            if (primaryLink !== chosen) {
                if (debugLogs && now - lastPrimaryLogMs >= PRIMARY_LOG_INTERVAL_MS) {
                    lastPrimaryLogMs = now
                    logD {
                        "primary link -> ${chosen.label} (window=${chosen.window} " +
                            "inFlight=${chosen.inFlight} q=${"%.2f".format(java.util.Locale.US, chosen.qualityMultiplier)})"
                    }
                }
            }
            primaryLink = chosen
            return listOf(chosen)
        }
        primaryLink = scored.first().first
        return scored.take(count.coerceAtMost(scored.size)).map { it.first }
    }

    private fun scoreLocked(link: Link, now: Long): Double {
        val quality = qualityMultiplierLocked(link, now)
        link.qualityMultiplier = quality
        return link.adaptiveWeight * link.window.toDouble() / (link.inFlight + 1).toDouble() * quality
    }

    private fun decayedNakPenaltyLocked(link: Link, now: Long): Double {
        if (link.nakPenalty <= 0.0 || link.nakPenaltyAtMs == 0L) return 0.0
        val elapsed = (now - link.nakPenaltyAtMs).coerceAtLeast(0L)
        return link.nakPenalty * 0.5.pow(elapsed.toDouble() / NAK_HALF_LIFE_MS)
    }

    private fun qualityMultiplierLocked(link: Link, now: Long): Double {
        val penalty = decayedNakPenaltyLocked(link, now)
        while (link.nakTimes.isNotEmpty() && now - link.nakTimes.first() > NAK_BURST_MAX_AGE_MS) {
            link.nakTimes.removeFirst()
        }
        var quality = 1.0 - penalty
        if (link.nakTimes.size >= NAK_BURST_THRESHOLD) quality *= NAK_BURST_PENALTY
        return quality.coerceIn(0.05, 1.0)
    }

    private fun applyNakPenaltyLocked(link: Link, now: Long) {
        if (link.removed) return
        val inGrace = now - link.createdAtMs < NAK_STARTUP_GRACE_MS
        val decayed = decayedNakPenaltyLocked(link, now)
        val target = if (inGrace) NAK_STARTUP_PENALTY else NAK_MAX_PENALTY
        link.nakPenalty = maxOf(decayed, target).coerceAtMost(NAK_MAX_PENALTY)
        link.nakPenaltyAtMs = now
        link.nakTimes.addLast(now)
        while (link.nakTimes.isNotEmpty() && now - link.nakTimes.first() > NAK_BURST_MAX_AGE_MS) {
            link.nakTimes.removeFirst()
        }
        if (link.nakTimes.size == NAK_BURST_THRESHOLD) {
            logD { "NAK burst on ${link.label}: ${link.nakTimes.size} in window" }
        }
    }

    private fun staleWindowMs(link: Link): Long {
        if (link.rttEwmaMs <= 0.0) return STALL_MAX_STALE_MS
        return (link.rttEwmaMs * 4.0).toLong().coerceIn(STALL_MIN_STALE_MS, STALL_MAX_STALE_MS)
    }

    private fun markProofLocked(link: Link, now: Long) {
        link.lastReceivedMs = now
        link.lastProofMs = now
        link.payloadSinceProof = 0
        if (!link.stalled) return
        if (link.rejoinProofSinceMs == 0L) {
            link.rejoinProofSinceMs = now
        }
        val dwell = link.rejoinDwellMs.coerceAtLeast(1L)
        if (now - link.rejoinProofSinceMs >= dwell) {
            link.stalled = false
            link.stalledSinceMs = 0L
            link.rejoinProofSinceMs = 0L
            link.rejoinDwellMs = 0L
            link.rejoinBackoff = 1
            logI { "link recovered from stall: ${link.label}" }
        }
    }

    private fun updateStallStatesLocked(now: Long) {
        val establishedLinks = links.filter { !it.removed && it.established && !it.sendFailed }
        for (link in establishedLinks) {
            if (link.lastProofMs == 0L) link.lastProofMs = link.createdAtMs
            if (link.stalled) {
                val proofGapLimit = maxOf(staleWindowMs(link), KEEPALIVE_INTERVAL_MS * 2)
                if (link.rejoinProofSinceMs > 0L && now - link.lastProofMs > proofGapLimit) {
                    link.rejoinProofSinceMs = 0L
                    link.rejoinDwellMs = (link.rejoinDwellMs * 2L)
                        .coerceAtMost(staleWindowMs(link) * STALL_REJOIN_DWELL_MULT * STALL_REJOIN_BACKOFF_MAX)
                    link.rejoinBackoff = (link.rejoinBackoff * 2).coerceAtMost(STALL_REJOIN_BACKOFF_MAX)
                }
                continue
            }
            val proofAge = now - link.lastProofMs
            val window = staleWindowMs(link)
            val payloadOwes = link.payloadSinceProof >= STALL_PAYLOAD_THRESHOLD
            val staleThreshold = if (payloadOwes) maxOf(window, STALL_PAYLOAD_STALE_MS) else window
            val owes = link.inFlight >= STALL_MIN_IN_FLIGHT || payloadOwes
            if (!owes || proofAge < staleThreshold) continue
            val hasHealthyOther = establishedLinks.any { other ->
                other !== link && !other.stalled
            }
            if (!hasHealthyOther) continue
            link.stalled = true
            link.stalledSinceMs = now
            link.rejoinProofSinceMs = 0L
            link.rejoinDwellMs = window * STALL_REJOIN_DWELL_MULT
            logI {
                "link stalled: ${link.label} proofAge=${proofAge}ms inFlight=${link.inFlight} " +
                    "payloadSinceProof=${link.payloadSinceProof}"
            }
        }
    }

    private fun selectLinkLocked(): Link? = selectLinksLocked(1).firstOrNull()

    private fun handleRemotePacket(link: Link, data: ByteArray, size: Int) {
        if (size < 2) return
        perfRemotePackets.increment()
        val type = readU16BE(data, 0)
        val now = SystemClock.elapsedRealtime()
        when (type) {
            SRTLA_REG2 -> {
                if (size == REG_LEN) handleReg2(link, data, now)
                return
            }
            SRTLA_REG3 -> {
                if (size == 2) handleReg3(link, now)
                return
            }
            SRTLA_REG_NGP -> {
                handleNgp(link, now)
                return
            }
            SRTLA_REG_ERR -> {
                Log.w(TAG, "REG_ERR from ${link.label}")
                return
            }
            SRTLA_REG_NAK -> {
                Log.e(TAG, "REG_NAK from ${link.label}")
                return
            }
            SRTLA_KEEPALIVE -> {
                synchronized(lock) { markProofLocked(link, now) }
                return
            }
            SRTLA_ACK -> {
                synchronized(lock) {
                    markProofLocked(link, now)
                    processSrtlaAckLocked(data, size)
                }
                return
            }
            SRT_TYPE_ACK -> {
                synchronized(lock) {
                    link.lastReceivedMs = now
                    processSrtAckLocked(data, size, now)
                }
                forwardToLocal(link, data, size)
                return
            }
            SRT_TYPE_NAK -> {
                synchronized(lock) {
                    link.lastReceivedMs = now
                    processSrtNakLocked(data, size, now)
                }
                forwardToLocal(link, data, size)
                return
            }
        }
        if (type >= 0x8000) {
            synchronized(lock) { link.lastReceivedMs = now }
        }
        forwardToLocal(link, data, size)
    }

    private fun handleReg2(link: Link, data: ByteArray, now: Long) {
        synchronized(lock) {
            if (!running || registered) return
            if (!matchesClientHalf(data)) {
                Log.w(TAG, "mismatched REG2 id from ${link.label}")
                return
            }
            System.arraycopy(data, 2, groupId, 0, ID_LEN)
            registered = true
            lastReg1AttemptMs = 0
            link.lastReceivedMs = now
            link.lastProofMs = now
            links.forEach { target ->
                target.lastProofMs = now
                sendReg2Locked(target, now)
            }
            logI { "REG2 accepted from ${link.label}; registering ${links.size} link(s)" }
        }
    }

    private fun handleReg3(link: Link, now: Long) {
        synchronized(lock) {
            if (!running || !registered) return
            link.lastReceivedMs = now
            link.lastProofMs = now
            link.payloadSinceProof = 0
            if (!link.established) {
                link.established = true
                logI { "link established: ${link.label}" }
            }
        }
    }

    private fun handleNgp(link: Link, now: Long) {
        synchronized(lock) {
            if (!running) return
            logI { "REG_NGP from ${link.label}; restarting registration" }
            resetRegistrationLocked()
            lastReg1AttemptMs = now
            sendReg1Locked(link, now)
        }
    }

    private fun matchesClientHalf(data: ByteArray): Boolean {
        var diff = 0
        for (i in 0 until ID_LEN / 2) {
            diff = diff or (data[2 + i].toInt() xor clientHalf[i].toInt())
        }
        return diff == 0
    }

    private fun resetRegistrationLocked() {
        registered = false
        groupId.fill(0)
        System.arraycopy(clientHalf, 0, groupId, 0, ID_LEN / 2)
        for (link in links) {
            link.established = false
            link.lastReceivedMs = 0L
            link.lastSentMs = 0L
            link.lastRegAttemptMs = 0L
            resetLinkAdaptiveLocked(link)
        }
        regAttemptIndex = 0
        primaryLink = null
        packetOwners.clear()
        seenNakStamps.clear()
        dataPacketCounter = 0L
    }

    private fun resetLinkAdaptiveLocked(link: Link) {
        link.window = WINDOW_DEF
        link.lastWindowGrowMs = SystemClock.elapsedRealtime()
        link.lastKeepaliveMs = 0L
        link.inFlight = 0
        link.packets.clear()
        link.ackBytesInterval = 0L
        link.ackCountInterval = 0
        link.rttWeightedMsInterval = 0.0
        link.nakCountInterval = 0
        link.deliveredBpsEwma = 0.0
        link.rttEwmaMs = 0.0
        link.lossEwma = 0.0
        link.hasSample = false
        link.adaptiveWeight = link.baseWeight
        link.lastAdaptiveAtMs = SystemClock.elapsedRealtime()
        link.sendFailed = false
        link.qualityMultiplier = 1.0
        link.nakPenalty = 0.0
        link.nakPenaltyAtMs = 0L
        link.nakTimes.clear()
        link.lastProofMs = 0L
        link.payloadSinceProof = 0
        link.stalled = false
        link.stalledSinceMs = 0L
        link.rejoinProofSinceMs = 0L
        link.rejoinDwellMs = 0L
        link.rejoinBackoff = 1
    }

    private fun sendReg1Locked(link: Link, now: Long) {
        val remote = remoteAddress ?: return
        val packet = ByteArray(REG_LEN)
        writeU16BE(packet, 0, SRTLA_REG1)
        System.arraycopy(groupId, 0, packet, 2, ID_LEN)
        try {
            link.socket.send(DatagramPacket(packet, packet.size, remote, remotePort))
            link.lastSentMs = now
            link.lastRegAttemptMs = now
            link.sendFailed = false
            lastReg1AttemptMs = now
        } catch (t: Throwable) {
            link.sendFailed = true
            Log.w(TAG, "REG1 via ${link.label} failed: ${t.message}")
        }
    }

    private fun sendReg2Locked(link: Link, now: Long) {
        val remote = remoteAddress ?: return
        val packet = ByteArray(REG_LEN)
        writeU16BE(packet, 0, SRTLA_REG2)
        System.arraycopy(groupId, 0, packet, 2, ID_LEN)
        try {
            link.socket.send(DatagramPacket(packet, packet.size, remote, remotePort))
            link.lastSentMs = now
            link.lastRegAttemptMs = now
            link.sendFailed = false
        } catch (t: Throwable) {
            link.sendFailed = true
            Log.w(TAG, "REG2 via ${link.label} failed: ${t.message}")
        }
    }

    private fun sendKeepaliveLocked(link: Link, now: Long) {
        val remote = remoteAddress ?: return
        link.lastKeepaliveMs = now
        val packet = ByteArray(16)
        writeU16BE(packet, 0, SRTLA_KEEPALIVE)
        writeLongBE(packet, 2, now)
        try {
            link.socket.send(DatagramPacket(packet, packet.size, remote, remotePort))
            link.lastSentMs = now
            if (link.sendFailed) {
                link.sendFailed = false
                logI { "link probe ok: ${link.label}" }
            }
        } catch (t: Throwable) {
            link.sendFailed = true
            Log.w(TAG, "keepalive via ${link.label} failed: ${t.message}")
        }
    }

    private fun housekeeping() {
        val t0 = System.nanoTime()
        try {
            housekeepingInner()
        } finally {
            perfHousekeepingCalls.increment()
            perfHousekeepingNanos.add(System.nanoTime() - t0)
        }
    }

    private fun housekeepingInner() {
        synchronized(lock) {
            if (!running) return
            val now = SystemClock.elapsedRealtime()
            if (!registered) {
                if (now - lastReg1AttemptMs >= REG_RETRY_MS) {
                    val candidates = links.filter { !it.removed }
                    if (candidates.isEmpty()) return
                    val link = candidates[regAttemptIndex % candidates.size]
                    regAttemptIndex++
                    lastReg1AttemptMs = now
                    logD { "REG1 attempt via ${link.label}" }
                    sendReg1Locked(link, now)
                }
                return
            }
            for (link in links) {
                if (link.removed) continue
                val receivedStale = link.lastReceivedMs > 0 && now - link.lastReceivedMs > CONN_TIMEOUT_MS
                val sentAlive = link.lastSentMs > 0 && now - link.lastSentMs <= CONN_TIMEOUT_MS
                val timedOut = link.sendFailed ||
                    (receivedStale && !(redundancyCopies > 1 && sentAlive))
                val awaitingReg = link.lastReceivedMs == 0L &&
                    link.lastRegAttemptMs > 0L &&
                    now - link.lastRegAttemptMs > REG_RESPONSE_TIMEOUT_MS
                if (timedOut || awaitingReg) {
                    val wasEstablished = link.established
                    link.established = false
                    link.lastReceivedMs = 0L
                    link.lastSentMs = 0L
                    resetLinkAdaptiveLocked(link)
                    sendReg2Locked(link, now)
                    if (wasEstablished) logI { "link timed out, re-registering: ${link.label}" }
                } else if (link.established && now - link.lastKeepaliveMs >= KEEPALIVE_INTERVAL_MS) {
                    sendKeepaliveLocked(link, now)
                }
            }
            updateStallStatesLocked(now)
            updateAdaptiveWeightsLocked(now)
        }
    }

    private fun updateAdaptiveWeightsLocked(now: Long) {
        for (link in links) {
            if (link.removed) continue
            val elapsed = (now - link.lastAdaptiveAtMs).coerceAtLeast(1L)
            if (elapsed < 250L) continue
            link.lastAdaptiveAtMs = now
            val ackedBytes = link.ackBytesInterval
            val deliveries = link.ackCountInterval
            val losses = link.nakCountInterval
            if (deliveries > 0 || losses > 0) {
                val sampleBps = ackedBytes * 8000.0 / elapsed.toDouble()
                val sampleRtt = if (ackedBytes > 0) {
                    link.rttWeightedMsInterval / ackedBytes.toDouble()
                } else {
                    link.rttEwmaMs
                }
                val total = deliveries + losses
                val sampleLoss = if (total > 0) losses.toDouble() / total.toDouble() else 0.0
                if (!link.hasSample) {
                    link.deliveredBpsEwma = sampleBps
                    link.rttEwmaMs = sampleRtt.coerceAtLeast(1.0)
                    link.lossEwma = sampleLoss
                    link.hasSample = true
                } else {
                    val a = 0.35
                    link.deliveredBpsEwma = link.deliveredBpsEwma * (1.0 - a) + sampleBps * a
                    link.rttEwmaMs = if (sampleRtt > 0) {
                        link.rttEwmaMs * (1.0 - a) + sampleRtt * a
                    } else {
                        link.rttEwmaMs
                    }
                    link.lossEwma = link.lossEwma * (1.0 - a) + sampleLoss * a
                }
            }
            link.ackBytesInterval = 0L
            link.ackCountInterval = 0
            link.rttWeightedMsInterval = 0.0
            link.nakCountInterval = 0

            link.qualityMultiplier = qualityMultiplierLocked(link, now)

            // Time-based window recovery for healthy links: an unused or
            // lightly used link can have no ACK sample or only a few
            // deliveries, so recover its window whenever there has been no
            // recent NAK burst and proof is fresh.
            val proofFresh = link.lastProofMs > 0L &&
                now - link.lastProofMs <= staleWindowMs(link)
            if (!link.stalled && proofFresh && link.nakTimes.isEmpty() &&
                now - link.lastWindowGrowMs >= 1_000L) {
                link.lastWindowGrowMs = now
                link.window = minOf(WINDOW_MAX, link.window + 2_000)
            }

            if (!adaptiveWeights) {
                link.adaptiveWeight = link.baseWeight
            } else if (link.hasSample) {
                // Capacity share only; NAK quality is applied separately in
                // scoreLocked so RTT is not double-counted.
                val capacityMbps = (link.deliveredBpsEwma / 1_000_000.0).coerceIn(0.02, 1000.0)
                val quality = (1.0 - link.lossEwma.coerceIn(0.0, 0.95)).coerceAtLeast(0.05)
                val rawWeight = link.baseWeight * capacityMbps * quality
                val floor = link.baseWeight * (minWeightPercent.coerceIn(0, 100) / 100.0)
                link.adaptiveWeight = maxOf(floor, rawWeight)
            } else {
                link.adaptiveWeight = link.baseWeight
            }
        }
        if (now - lastWeightLogMs >= 5000L) {
            lastWeightLogMs = now
            val summary = links.filter { !it.removed }.joinToString(", ") { l ->
                "%s %.0fMbps/%.0fms/loss%.2f/w%.0f(base %.0f/q%.2f/nak%d%s)".format(
                    java.util.Locale.US,
                    l.label,
                    l.deliveredBpsEwma / 1_000_000.0,
                    l.rttEwmaMs,
                    l.lossEwma,
                    l.adaptiveWeight,
                    l.baseWeight,
                    qualityMultiplierLocked(l, now),
                    l.nakTimes.size,
                    if (l.stalled) "/STALLED" else ""
                )
            }
            logD {
                "adaptive weights (${if (adaptiveWeights) "adaptive" else "fixed"}): $summary"
            }
        }
    }

    private fun forwardToLocal(link: Link, data: ByteArray, size: Int) {
        val socket = localSocket ?: return
        val address = synchronized(lock) { clientAddress } ?: return
        try {
            val packet = link.forwardPacket
            packet.setData(data, 0, size)
            packet.setAddress(address.address)
            packet.setPort(address.port)
            socket.send(packet)
            perfForwardedToLocal.increment()
            perfForwardedToLocalBytes.add(size.toLong())
        } catch (t: Throwable) {
            if (running) Log.w(TAG, "forward to local sender failed: ${t.message}")
        }
    }

    private fun recordPacketLocked(link: Link, sequence: Int, bytes: Int, now: Long) {
        if (redundancyCopies == 1) {
            for (other in links) {
                if (other !== link && other.packets.remove(sequence) != null) {
                    other.inFlight = other.packets.size
                    removePacketOwnerLocked(sequence, other)
                }
            }
        }
        link.packets[sequence] = PacketRecord(now, bytes)
        link.inFlight = link.packets.size
        packetOwners.getOrPut(sequence) { mutableSetOf() }.add(link)
    }

    private fun removePacketOwnerLocked(sequence: Int, link: Link) {
        val owners = packetOwners[sequence] ?: return
        owners.remove(link)
        if (owners.isEmpty()) packetOwners.remove(sequence)
    }

    private fun processSrtlaAckLocked(data: ByteArray, size: Int) {
        val now = SystemClock.elapsedRealtime()
        var offset = 4
        while (offset + 4 <= size) {
            val sequence = readIntBE(data, offset)
            offset += 4
            for (link in links) {
                val record = link.packets.remove(sequence) ?: continue
                link.inFlight = link.packets.size
                link.ackBytesInterval += record.bytes.toLong()
                link.ackCountInterval++
                val rtt = (now - record.sentAtMs).coerceAtLeast(0L).toDouble()
                link.rttWeightedMsInterval += rtt * record.bytes.toDouble()
                removePacketOwnerLocked(sequence, link)
                // Grow only the link that actually acknowledged this packet.
                link.window = minOf(
                    WINDOW_MAX,
                    link.window + if (link.inFlight * 1_000 > link.window) 29 else 1
                )
            }
        }
    }

    private fun sequenceBefore(a: Int, b: Int): Boolean = (a - b) < 0

    private fun processSrtAckLocked(data: ByteArray, size: Int, now: Long) {
        if (size < 20) return
        val ack = readIntBE(data, 16)
        for (link in links) {
            if (link.packets.isEmpty()) continue
            var acknowledged = false
            val iterator = link.packets.entries.iterator()
            while (iterator.hasNext()) {
                val entry = iterator.next()
                if (sequenceBefore(entry.key, ack)) {
                    val record = entry.value
                    link.ackBytesInterval += record.bytes.toLong()
                    link.ackCountInterval++
                    val rtt = (now - record.sentAtMs).coerceAtLeast(1L).toDouble()
                    link.rttWeightedMsInterval += rtt * record.bytes.toDouble()
                    removePacketOwnerLocked(entry.key, link)
                    iterator.remove()
                    acknowledged = true
                }
            }
            link.inFlight = link.packets.size
            if (acknowledged) {
                // A cumulative SRT ACK for a packet this link carried is
                // delivery proof even if the ACK itself arrived over another
                // link (go-irl broadcasts ACKs to all links).
                markProofLocked(link, now)
            }
        }
    }

    private fun processSrtNakLocked(data: ByteArray, size: Int, now: Long) {
        if (size < 20) return
        // go-irl broadcasts SRT ACKs/NAKs to every SRTLA link. Deduplicate
        // identical NAK packets by the SRT control timestamp.
        val stamp = readIntBE(data, 8).toLong() and 0xffffffffL
        if (stamp != 0L) {
            seenNakStamps.entries.removeIf { now - it.value > 2_000L }
            if (seenNakStamps.containsKey(stamp)) return
            seenNakStamps[stamp] = now
        }
        val affected = HashSet<Link>()
        val penalized = HashSet<Link>()
        var offset = 16
        while (offset + 4 <= size) {
            val raw = readIntBE(data, offset)
            offset += 4
            if (raw and Int.MIN_VALUE != 0) {
                if (offset + 4 > size) break
                val endRaw = readIntBE(data, offset)
                offset += 4
                val start = (raw and Int.MAX_VALUE).toLong()
                val end = (endRaw and Int.MAX_VALUE).toLong()
                if (end >= start && end - start <= 100_000L) {
                    var lost = start
                    while (lost <= end) {
                        registerNakLocked(lost.toInt(), affected, penalized)
                        lost++
                    }
                }
            } else {
                registerNakLocked(raw, affected, penalized)
            }
        }
        for (link in affected) {
            if (link.removed) continue
            link.window = maxOf(WINDOW_MIN, link.window - 100)
        }
        for (link in penalized) {
            applyNakPenaltyLocked(link, now)
        }
    }

    private fun registerNakLocked(
        sequence: Int,
        affected: MutableSet<Link>,
        penalized: MutableSet<Link>,
    ) {
        val owners = packetOwners.remove(sequence)?.toList().orEmpty()
        for (link in links) {
            link.packets.remove(sequence) ?: continue
            link.inFlight = link.packets.size
            link.nakCountInterval++
            affected.add(link)
        }
        if (owners.size == 1) {
            penalized.add(owners.first())
        }
        // Unknown or multi-owner attribution is left neutral; blaming the
        // primary link poisoned whichever link happened to be selected when a
        // stale/broadcast NAK arrived.
    }

    private fun readU16BE(data: ByteArray, offset: Int): Int =
        ((data[offset].toInt() and 0xFF) shl 8) or (data[offset + 1].toInt() and 0xFF)

    private fun readIntBE(data: ByteArray, offset: Int): Int =
        ((data[offset].toInt() and 0xFF) shl 24) or
            ((data[offset + 1].toInt() and 0xFF) shl 16) or
            ((data[offset + 2].toInt() and 0xFF) shl 8) or
            (data[offset + 3].toInt() and 0xFF)

    private fun writeU16BE(data: ByteArray, offset: Int, value: Int) {
        data[offset] = ((value ushr 8) and 0xFF).toByte()
        data[offset + 1] = (value and 0xFF).toByte()
    }

    private fun writeLongBE(data: ByteArray, offset: Int, value: Long) {
        for (i in 0 until 8) {
            data[offset + i] = ((value ushr (56 - i * 8)) and 0xFF).toByte()
        }
    }
}
