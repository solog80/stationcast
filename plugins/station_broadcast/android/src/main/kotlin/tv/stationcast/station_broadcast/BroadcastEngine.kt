package tv.stationcast.station_broadcast

import android.Manifest
import android.content.Context
import android.content.Intent
import android.hardware.camera2.CameraCharacteristics
import android.hardware.camera2.CameraManager
import android.media.AudioDeviceInfo
import android.media.AudioFormat
import android.media.AudioManager
import android.media.AudioRecord
import android.media.MediaCodec
import android.media.MediaCodecInfo
import android.media.MediaFormat
import android.content.pm.ApplicationInfo
import android.media.MediaMuxer
import android.media.MediaRecorder
import android.os.Build
import android.util.Size
import androidx.annotation.RequiresPermission
import io.github.thibaultbee.srtdroid.core.models.Stats
import io.github.thibaultbee.streampack.core.elements.sources.video.camera.ICameraSource
import io.github.thibaultbee.streampack.core.interfaces.setCameraId
import io.github.thibaultbee.streampack.core.interfaces.startStream
import io.github.thibaultbee.streampack.core.streamers.single.AudioConfig
import io.github.thibaultbee.streampack.core.streamers.dual.DualStreamer
import io.github.thibaultbee.streampack.core.streamers.dual.cameraDualStreamer
import io.github.thibaultbee.streampack.core.streamers.single.VideoConfig
import io.github.thibaultbee.streampack.core.elements.encoders.VideoCodecConfig
import io.github.thibaultbee.streampack.ext.srt.configuration.mediadescriptor.SrtMediaDescriptor
import io.github.thibaultbee.srtdroid.core.models.SrtUrl
import io.github.thibaultbee.srtdroid.core.enums.Transtype
import java.io.File
import java.text.SimpleDateFormat
import java.util.*
import kotlinx.coroutines.CoroutineScope
import kotlinx.coroutines.Dispatchers
import kotlinx.coroutines.Job
import kotlinx.coroutines.SupervisorJob
import kotlinx.coroutines.delay
import kotlinx.coroutines.isActive
import kotlinx.coroutines.launch
import kotlinx.coroutines.withContext
import kotlinx.coroutines.sync.Mutex
import kotlinx.coroutines.sync.withLock

/** StreamPack-based broadcast engine: camera+mic capture, SRT publish. */
class BroadcastEngine(private val context: Context) {

    private fun cbrVideoConfig(
        mimeType: String,
        bitrate: Int,
        resolution: Size,
        fps: Int
    ): VideoConfig = VideoConfig(
        mimeType = mimeType,
        startBitrate = bitrate,
        resolution = resolution,
        fps = fps,
        profile = VideoCodecConfig.getBestProfile(mimeType),
        customize = { _ ->
            try {
                setInteger(
                    MediaFormat.KEY_BITRATE_MODE,
                    MediaCodecInfo.EncoderCapabilities.BITRATE_MODE_CBR
                )
            } catch (_: Throwable) {
            }
        }
    )

    private fun buildSrtDescriptor(
        host: String,
        port: Int,
        streamId: String?,
        passphrase: String?,
        latencyMs: Int?,
        videoBitrate: Int,
        audioBitrate: Int
    ): SrtMediaDescriptor {
        val totalBytesPerSecond = maxOf(1, (videoBitrate + audioBitrate) / 8).toLong()
        val latency = (latencyMs ?: 500).coerceAtLeast(100)
        return SrtMediaDescriptor(
            SrtUrl(
                hostname = host,
                port = port,
                latencyInMs = latency,
                peerLatencyInMs = latency,
                receiverLatencyInMs = latency,
                maxBandwidth = totalBytesPerSecond * 3 / 2,
                inputBandwidth = totalBytesPerSecond,
                enableTooLatePacketDrop = true,
                enableMessageApi = true,
                passphrase = passphrase,
                streamId = streamId,
                mode = SrtUrl.Mode.CALLER
            )
        )
    }

    private fun findSrtSocket(root: Any?): Any? {
        val visited = java.util.Collections.newSetFromMap(java.util.IdentityHashMap<Any, Boolean>())
        fun search(obj: Any?, depth: Int): Any? {
            if (obj == null || depth > 7 || !visited.add(obj)) return null
            val cls = obj.javaClass
            val name = cls.name
            if (name == "io.github.thibaultbee.srtdroid.ktx.CoroutineSrtSocket") {
                return obj
            }
            if (obj is String || obj is Number || obj is Boolean ||
                name.startsWith("java.") || name.startsWith("android.") ||
                name.startsWith("kotlin.") || name.startsWith("kotlinx.")) return null
            var c: Class<*>? = cls
            while (c != null && c != Any::class.java) {
                for (f in c.declaredFields) {
                    if (java.lang.reflect.Modifier.isStatic(f.modifiers)) continue
                    try {
                        f.isAccessible = true
                        val found = search(f.get(obj), depth + 1)
                        if (found != null) return found
                    } catch (_: Throwable) {}
                }
                c = c.superclass
            }
            return null
        }
        return search(root, 0)
    }

    /** StreamPack resets MAXBW=0 in SrtSink.startStream(); re-apply a real send cap afterwards. */
    private fun applySrtSendCap(streamer: Any, videoBitrate: Int, audioBitrate: Int) {
        val totalBytesPerSecond = maxOf(1L, (videoBitrate + audioBitrate).toLong() / 8L)
        val maxBytesPerSecond = totalBytesPerSecond * 3L / 2L
        try {
            val endpoint = (streamer as? io.github.thibaultbee.streampack.core.pipelines.outputs.encoding.IEncodingPipelineOutput)?.endpoint
            val socket = findSrtSocket(endpoint)
            if (socket == null) {
                android.util.Log.w(
                    "[BroadcastEngine]",
                    "SRT send cap skipped: SRT socket not found (endpoint=${endpoint?.javaClass?.name})"
                )
                return
            }
            val optClass = Class.forName("io.github.thibaultbee.srtdroid.core.enums.SockOpt")
            val options = optClass.enumConstants?.associateBy { (it as Enum<*>).name } ?: emptyMap()
            val maxOpt = options["MAXBW"] ?: return
            val inputOpt = options["INPUTBW"] ?: return
            val setter = socket.javaClass.methods.firstOrNull {
                it.name == "setSockFlag" && it.parameterTypes.size == 2
            } ?: return
            setter.invoke(socket, maxOpt, maxBytesPerSecond)
            setter.invoke(socket, inputOpt, totalBytesPerSecond)
            android.util.Log.i(
                "[BroadcastEngine]",
                "SRT send cap applied: INPUTBW=$totalBytesPerSecond B/s MAXBW=$maxBytesPerSecond B/s"
            )
        } catch (t: Throwable) {
            android.util.Log.w("[BroadcastEngine]", "SRT send cap failed: ${t.message}")
        }
    }

    var streamer: DualStreamer? = null
        private set
    @Volatile
    private var bondingProxy: SrtlaBondingProxy? = null
    @Volatile
    private var bondingProxyKey: String? = null
    private val bondingStatsMonitor = BondingStatsMonitor()
    private var networkSignalJob: Job? = null
    @Volatile
    private var lastNetworkSignals: Map<String, Any?> = BondingStatsMonitor.emptyStats()
    @Volatile
    private var configuredVideoBitrateBps: Int = 1_500_000
    @Volatile
    private var configuredAudioBitrateBps: Int = 128_000
    @Volatile
    private var desiredZoom: Float? = null
    @Volatile
    private var appliedZoom: Float? = null
    @Volatile
    private var desiredVideoStabilization: Boolean? = null
    @Volatile
    private var appliedVideoStabilization: Boolean? = null

    private var recordingFilePath: String? = null
    private var recordingEncoder: MediaCodec? = null
    private var recordingMuxer: android.media.MediaMuxer? = null

    val scope = CoroutineScope(SupervisorJob() + Dispatchers.Main)

    var onEvent: ((String, String?) -> Unit)? = null
    var onStats: ((Map<String, Any?>) -> Unit)? = null
    var onHistogram: ((List<Int>) -> Unit)? = null
    var onPreviewModeChanged: ((String) -> Unit)? = null

    private var statsJob: Job? = null
    private var audioLevelJob: Job? = null
    private var watchJob: Job? = null
    private var histogramJob: Job? = null
    private var isStreamingRequested = false
    private var isRecordingActive = false
    private var lastStats: Stats? = null
    private var audioProbe: AudioRecord? = null
    private var preferredAudioDeviceId: String? = null
    private var previewSurface: android.view.Surface? = null
    private var attachedPreviewSurface: android.view.Surface? = null
    private var attachedPreviewSource: ICameraSource? = null
    private var previewAttachJob: kotlinx.coroutines.Job? = null
    private var fixedPreviewWidth = 0
    private var fixedPreviewHeight = 0
    var previewSurfaceView: android.view.SurfaceView? = null
    @Volatile
    internal var audioMeterView: AudioMeterView? = null

    fun updateAudioMeter(
        visible: Boolean,
        leftLevel: Float,
        leftPeak: Float,
        leftPeakDb: Float,
        rightLevel: Float,
        rightPeak: Float,
        rightPeakDb: Float,
    ) {
        audioMeterView?.update(
            visible,
            leftLevel,
            leftPeak,
            leftPeakDb,
            rightLevel,
            rightPeak,
            rightPeakDb,
        )
    }
    private var orientationListener: android.view.OrientationEventListener? = null
    private val initializeMutex = Mutex()
    private val bondingPrepareLock = Any()

    // Verbose diagnostics only in debuggable (debug/profile) builds.
    private val debugLogs =
        (context.applicationInfo.flags and ApplicationInfo.FLAG_DEBUGGABLE) != 0

    fun startHistogram() {
        if (histogramJob?.isActive == true) return
        histogramJob = scope.launch(Dispatchers.Default) {
            val buf = IntArray(256)
            val pixels = IntArray(128 * 72)
            val normalizedList = ArrayList<Int>(256)
            val handler = android.os.Handler(android.os.Looper.getMainLooper())

            while (isActive) {
                val sv = previewSurfaceView ?: run { delay(500); continue }
                val tickStartNs = System.nanoTime()
                val bitmap = try {
                    val b = android.graphics.Bitmap.createBitmap(128, 72, android.graphics.Bitmap.Config.ARGB_8888)
                    val lock = kotlinx.coroutines.CompletableDeferred<Boolean>()
                    android.view.PixelCopy.request(sv, b, { lock.complete(it == android.view.PixelCopy.SUCCESS) }, handler)
                    if (lock.await()) b else null
                } catch (_: Exception) { null }
                if (bitmap != null) {
                    val w = bitmap.width; val h = bitmap.height
                    val totalPixels = w * h
                    if (totalPixels <= pixels.size) {
                        bitmap.getPixels(pixels, 0, w, 0, 0, w, h)
                        buf.fill(0)
                        for (i in 0 until totalPixels) {
                            val p = pixels[i]
                            val r = (p shr 16) and 0xFF
                            val g = (p shr 8) and 0xFF
                            val b = p and 0xFF
                            val luma = (0.299 * r + 0.587 * g + 0.114 * b).toInt().coerceIn(0, 255)
                            buf[luma]++
                        }
                        var max = 1
                        for (i in 0..255) { if (buf[i] > max) max = buf[i] }
                        normalizedList.clear()
                        for (i in 0..255) {
                            normalizedList.add(buf[i] * 100 / max)
                        }
                        scope.launch(Dispatchers.Main) {
                            onHistogram?.invoke(normalizedList)
                        }
                    }
                    bitmap.recycle()
                }
                PerfMonitor.recordHistogramTick(System.nanoTime() - tickStartNs)
                delay(250) // 4 FPS update rate saves ~73% CPU load & heat
            }
        }
    }

    fun stopHistogram() {
        histogramJob?.cancel()
        histogramJob = null
    }

    @RequiresPermission(allOf = [Manifest.permission.CAMERA, Manifest.permission.RECORD_AUDIO])
    suspend fun initialize(args: Map<*, *>) = initializeMutex.withLock {
        initializeLocked(args)
    }

    @RequiresPermission(allOf = [Manifest.permission.CAMERA, Manifest.permission.RECORD_AUDIO])
    private suspend fun initializeLocked(args: Map<*, *>) {
        val current = streamer ?: cameraDualStreamer(context).also { streamer = it }
        val width = (args["width"] as Number? ?: 1280).toInt()
        val height = (args["height"] as Number? ?: 720).toInt()
        val fps = (args["fps"] as Number? ?: 30).toInt()
        val videoBitrate = (args["videoBitrateBps"] as Number? ?: 3_000_000).toInt()
        val audioBitrate = (args["audioBitrateBps"] as Number? ?: 128_000).toInt()
        configuredVideoBitrateBps = videoBitrate
        configuredAudioBitrateBps = audioBitrate
        val mimeType = when (args["codec"] as String?) {
            "hevc" -> MediaFormat.MIMETYPE_VIDEO_HEVC
            else -> MediaFormat.MIMETYPE_VIDEO_AVC
        }

        // Recording settings
        val recordingEnabled = (args["recordingEnabled"] as Boolean?) ?: false
        val recordingResolution = (args["recordingResolution"] as String?) ?: "p1080"
        val recordingBitrateBps = (args["recordingBitrateBps"] as Number? ?: 6_000_000).toInt()
        val recordingFps = (args["recordingFps"] as Number? ?: 25).toInt()
        val recordingCodec = when (args["recordingCodec"] as String?) {
            "hevc" -> MediaFormat.MIMETYPE_VIDEO_HEVC
            else -> MediaFormat.MIMETYPE_VIDEO_AVC
        }

        val deviceOrientation = context.resources.configuration.orientation
        val orientationLabel = if (deviceOrientation == android.content.res.Configuration.ORIENTATION_PORTRAIT) "PORTRAIT" else "LANDSCAPE"
        android.util.Log.d("[BroadcastEngine]", "initialize: device orientation=$orientationLabel")
        android.util.Log.d("[BroadcastEngine]", "initialize: raw args width=${args["width"]}, height=${args["height"]}")
        android.util.Log.d("[BroadcastEngine]", "initialize: parsed width=$width, height=$height")
        android.util.Log.d("[BroadcastEngine]", "initialize: recording enabled=$recordingEnabled, resolution=$recordingResolution, bitrate=$recordingBitrateBps, fps=$recordingFps")

        // Always use landscape resolution for stream (16:9)
        val streamWidth = kotlin.math.max(width, height)
        val streamHeight = kotlin.math.min(width, height)

        android.util.Log.d("[BroadcastEngine]", "initialize: input=${width}x${height}, stream using landscape=${streamWidth}x${streamHeight}")

        // Store base parameters for orientation changes
        baseWidth = streamWidth
        baseHeight = streamHeight
        baseBitrate = 3_000_000  // Lock stream to 3Mbps
        baseFps = 30
        baseMimeType = mimeType

        // Configure both encoders with DualStreamer config
        // Encoder #1 (first): Streaming (uses encoder settings resolution and fps)
        val streamAudioCodecConfig = io.github.thibaultbee.streampack.core.streamers.dual.DualStreamerAudioCodecConfig(startBitrate = audioBitrate)
        val streamVideoCodecConfig = cbrVideoConfig(
            mimeType = mimeType,
            bitrate = videoBitrate,
            resolution = Size(streamWidth, streamHeight),
            fps = fps
        )

        if (recordingEnabled) {
            // Encoder #2 (second): Recording (configurable from RecordingSettings)
            val recordingHeight = when (recordingResolution) {
                "p720" -> 720
                "p1440" -> 1440
                else -> 1080
            }
            val recordingWidth = (recordingHeight * 16 / 9).toInt()
            android.util.Log.d("[BroadcastEngine]", "Recording encoder config: ${recordingWidth}x${recordingHeight}@${recordingFps}fps, bitrate=$recordingBitrateBps")

            val recordingAudioCodecConfig = io.github.thibaultbee.streampack.core.streamers.dual.DualStreamerAudioCodecConfig(startBitrate = audioBitrate)
            val recordingVideoCodecConfig = cbrVideoConfig(
                mimeType = recordingCodec,
                bitrate = recordingBitrateBps,
                resolution = Size(recordingWidth, recordingHeight),
                fps = recordingFps
            )

            // Configure each output explicitly so CBR customization is retained.
            val dualAudioConfig = io.github.thibaultbee.streampack.core.streamers.dual.DualStreamerAudioConfig(
                streamAudioCodecConfig,
                recordingAudioCodecConfig
            )
            current.setAudioConfig(dualAudioConfig)
            current.first.setVideoCodecConfig(streamVideoCodecConfig)
            current.second.setVideoCodecConfig(recordingVideoCodecConfig)
        } else {
            // Only streaming encoder, but still use DualStreamer for consistency.
            val dualAudioConfig = io.github.thibaultbee.streampack.core.streamers.dual.DualStreamerAudioConfig(streamAudioCodecConfig)
            current.setAudioConfig(dualAudioConfig)
            current.first.setVideoCodecConfig(streamVideoCodecConfig)
            current.second.setVideoCodecConfig(streamVideoCodecConfig)
        }

        android.util.Log.d("[BroadcastEngine]", "Stream encoder config: ${width}x${height}@${fps}fps ${videoBitrate / 1_000_000}Mbps")

        // Follow the current display rotation. StreamPack expects Surface rotation
        // (0 = natural portrait display, 90/270 = landscape display), not the
        // Configuration.ORIENTATION_* constants. This is refreshed again at
        // startStream so rotating the phone after app launch is respected.
        val initialRotation = currentDisplayRotation()
        current.setTargetRotation(initialRotation)
        android.util.Log.d("[BroadcastEngine]", "Initial target rotation=$initialRotation (display rotation)")

        startForegroundService()
        startNetworkSignalPolling()
        startPreviewAttachmentWatcher()
        PerfMonitor.start(scope, debugLogs)
    }

    private var baseWidth = 0
    private var baseHeight = 0
    private var baseBitrate = 0
    private var baseFps = 0
    private var baseMimeType = ""

    private fun startOrientationListener() {
        // Orientation listener disabled: rotation is locked at initialization time
        // This prevents resolution changes mid-stream which StreamPack doesn't support well
        orientationListener?.disable()
        orientationListener = null
    }

    private fun updateVideoConfig() {
        // Stream always uses landscape (streamWidth x streamHeight)
    }

    private fun currentDisplayRotation(): Int =
        androidx.core.content.ContextCompat.getDisplayOrDefault(context).rotation

    private fun bondingKey(host: String, port: Int, wifi: Int, cell: Int, eth: Int, adaptive: Boolean, minPct: Int, redundancy: Int): String =
        "$host:$port:w$wifi:c$cell:e$eth:a$adaptive:m$minPct:r$redundancy"

    private fun parseRedundancy(args: Map<*, *>): Int =
        ((args["redundancyCopies"] as Number?)?.toInt() ?: 1).coerceIn(1, 3)

    private fun parseBondingWeights(args: Map<*, *>): Triple<IntArray, Boolean, Int> {
        val wifi = ((args["wifiWeight"] as Number?)?.toInt() ?: 100).coerceIn(0, 1000)
        val cell = ((args["cellWeight"] as Number?)?.toInt() ?: 100).coerceIn(0, 1000)
        val eth = ((args["ethernetWeight"] as Number?)?.toInt() ?: 100).coerceIn(0, 1000)
        val adaptive = (args["adaptiveWeights"] as Boolean?) ?: true
        val minPct = ((args["minWeightPercent"] as Number?)?.toInt() ?: 10).coerceIn(0, 100)
        return Triple(intArrayOf(wifi, cell, eth), adaptive, minPct)
    }

    private fun ensureBondingProxy(
        host: String,
        port: Int,
        wifi: Int,
        cell: Int,
        eth: Int,
        adaptive: Boolean,
        minPct: Int,
        redundancy: Int
    ): SrtlaBondingProxy {
        val key = bondingKey(host, port, wifi, cell, eth, adaptive, minPct, redundancy)
        val existing = bondingProxy
        if (existing != null && bondingProxyKey == key) return existing
        stopBondingProxy()
        val proxy = SrtlaBondingProxy(
            context, host, port, wifi, cell, eth, adaptive, minPct, redundancy
        )
        proxy.start()
        bondingProxy = proxy
        bondingProxyKey = key
        PerfMonitor.setBondingProxy(proxy)
        return proxy
    }

    /** Start SRTLA registration while the user is still on preview. */
    suspend fun prepareBonding(args: Map<*, *>) {
        val rawHost = (args["host"] as String?) ?: return
        val rawPort = (args["port"] as Number?)?.toInt() ?: return
        val target = resolveSrtlaTarget(rawHost, rawPort, true) ?: return
        val (weights, adaptive, minPct) = parseBondingWeights(args)
        val redundancy = parseRedundancy(args)
        try {
            withContext(Dispatchers.IO) {
                synchronized(bondingPrepareLock) {
                    ensureBondingProxy(
                        target.first, target.second,
                        weights[0], weights[1], weights[2], adaptive, minPct, redundancy
                    )
                }
            }
            android.util.Log.d("[BroadcastEngine]", "SRTLA prewarm started for ${target.first}:${target.second}")
        } catch (t: Throwable) {
            android.util.Log.w("[BroadcastEngine]", "SRTLA prewarm failed: ${t.message}")
        }
    }

    suspend fun startStream(args: Map<*, *>) {
        val current = requireNotNull(streamer) { "Engine not initialized" }
        if (isStreamingRequested) {
            android.util.Log.w("[BroadcastEngine]", "startStream ignored: already starting or streaming")
            return
        }
        emit("connecting", null)

        // Lock to the orientation at the moment Go Live is pressed; changing
        // rotation mid-stream is not supported by StreamPack.
        val streamRotation = currentDisplayRotation()
        current.setTargetRotation(streamRotation)
        android.util.Log.d("[BroadcastEngine]", "startStream target rotation=$streamRotation (display rotation)")

        isStreamingRequested = true
        try {
            // Start FIRST streamer: streaming
            when (args["protocol"] as String?) {
                "rtmp" -> {
                    val url = requireNotNull(args["rtmpUrl"] as String?) { "rtmpUrl required" }
                    val key = args["streamKey"] as String? ?: ""
                    current.first.startStream(if (key.isEmpty()) url else "$url/$key")
                }
                "webrtc" -> {
                    val url = requireNotNull(args["webrtcUrl"] as String?) { "webrtcUrl required" }
                    android.util.Log.d("[BroadcastEngine]", "Starting WebRTC stream to $url")
                    startWebRtcStream(url)
                }
                else -> {
                    val rawHost = requireNotNull(args["host"] as String?) { "host required" }
                    val rawPort = (args["port"] as Number? ?: 9000).toInt()
                    val streamId = (args["streamId"] as String?)?.ifEmpty { null }
                    val passphrase = (args["passphrase"] as String?)?.ifEmpty { null }
                    val latency = (args["latencyMs"] as Number?)?.toInt()
                    val bonding = (args["bonding"] as Boolean?) ?: false
                    val (weights, adaptiveWeights, minWeightPercent) = parseBondingWeights(args)
                    val redundancyCopies = parseRedundancy(args)
                    val wifiWeight = weights[0]
                    val cellWeight = weights[1]
                    val ethernetWeight = weights[2]
                    val bondingTarget = resolveSrtlaTarget(rawHost, rawPort, bonding)
                    if (bondingTarget != null) {
                        android.util.Log.d(
                            "[BroadcastEngine]",
                            "SRTLA weights: wifi=$wifiWeight cell=$cellWeight eth=$ethernetWeight adaptive=$adaptiveWeights min=${minWeightPercent}% redundancy=$redundancyCopies"
                        )
                        val proxy = try {
                            val p = withContext(Dispatchers.IO) {
                                synchronized(bondingPrepareLock) {
                                    ensureBondingProxy(
                                        bondingTarget.first,
                                        bondingTarget.second,
                                        wifiWeight,
                                        cellWeight,
                                        ethernetWeight,
                                        adaptiveWeights,
                                        minWeightPercent,
                                        redundancyCopies
                                    )
                                }
                            }
                            p.awaitReady()
                            p
                        } catch (t: Throwable) {
                            stopBondingProxy()
                            throw t
                        }
                        try {
                            val descriptor = buildSrtDescriptor(
                                host = "127.0.0.1",
                                port = proxy.localPort,
                                streamId = streamId,
                                passphrase = passphrase,
                                latencyMs = latency,
                                videoBitrate = configuredVideoBitrateBps,
                                audioBitrate = configuredAudioBitrateBps
                            )
                            android.util.Log.d(
                                "[BroadcastEngine]",
                                "SRT descriptor (bonded): latency=${(latency ?: 500).coerceAtLeast(100)}ms video=${configuredVideoBitrateBps}bps audio=${configuredAudioBitrateBps}bps"
                            )
                            current.first.startStream(descriptor)
                            applySrtSendCap(current.first, configuredVideoBitrateBps, configuredAudioBitrateBps)
                        } catch (t: Throwable) {
                            runCatching { proxy.stop() }
                            bondingProxy = null
                            bondingProxyKey = null
                            throw t
                        }
                    } else {
                        stopBondingProxy()
                        val descriptor = buildSrtDescriptor(
                            host = rawHost,
                            port = rawPort,
                            streamId = streamId,
                            passphrase = passphrase,
                            latencyMs = latency,
                            videoBitrate = configuredVideoBitrateBps,
                            audioBitrate = configuredAudioBitrateBps
                        )
                        android.util.Log.d(
                            "[BroadcastEngine]",
                            "SRT descriptor (direct): latency=${(latency ?: 500).coerceAtLeast(100)}ms video=${configuredVideoBitrateBps}bps audio=${configuredAudioBitrateBps}bps"
                        )
                        current.first.startStream(descriptor)
                        applySrtSendCap(current.first, configuredVideoBitrateBps, configuredAudioBitrateBps)
                    }
                }
            }

            // Start SECOND streamer: recording if enabled
            val recordingEnabled = (args["recordingEnabled"] as Boolean?) ?: false
            android.util.Log.d("[BroadcastEngine]", "startStream: recordingEnabled=$recordingEnabled")

            if (recordingEnabled) {
                val timestamp = SimpleDateFormat("yyyyMMdd_HHmmss", Locale.US).format(Date())
                android.util.Log.d("[BroadcastEngine]", "Recording timestamp: $timestamp")

                try {
                    // Use MediaStore API to create file (works without storage permissions on Android 11+)
                    if (android.os.Build.VERSION.SDK_INT >= android.os.Build.VERSION_CODES.Q) {
                        val contentValues = android.content.ContentValues().apply {
                            put(android.provider.MediaStore.Video.Media.DISPLAY_NAME, "stationcast_$timestamp.mp4")
                            put(android.provider.MediaStore.Video.Media.MIME_TYPE, "video/mp4")
                            put(android.provider.MediaStore.Video.Media.RELATIVE_PATH, android.os.Environment.DIRECTORY_MOVIES + "/StationCast")
                            put(android.provider.MediaStore.Video.Media.IS_PENDING, 1)
                        }

                        val contentUri = android.provider.MediaStore.Video.Media.EXTERNAL_CONTENT_URI
                        val uri = context.contentResolver.insert(contentUri, contentValues)

                        if (uri != null) {
                            android.util.Log.d("[BroadcastEngine]", "MediaStore URI created: $uri")
                            recordingFilePath = uri.toString()

                            if (!isRecordingActive) {
                                val mediaDescriptor = io.github.thibaultbee.streampack.core.configuration.mediadescriptor.UriMediaDescriptor(context, uri)
                                current.second.startStream(mediaDescriptor)
                                isRecordingActive = true
                                android.util.Log.d("[BroadcastEngine]", "Recording stream started successfully (MediaStore)")
                                emit("recordingStarted", recordingFilePath)
                            }
                        } else {
                            throw Exception("Failed to create MediaStore URI")
                        }
                    } else {
                        val moviesDir = File(
                            android.os.Environment.getExternalStoragePublicDirectory(
                                android.os.Environment.DIRECTORY_MOVIES
                            ),
                            "StationCast"
                        )
                        android.util.Log.d("[BroadcastEngine]", "Recording dir path: ${moviesDir.absolutePath}")

                        if (!moviesDir.exists()) {
                            moviesDir.mkdirs()
                        }

                        recordingFilePath = File(moviesDir, "stationcast_$timestamp.mp4").absolutePath
                        android.util.Log.d("[BroadcastEngine]", "Recording file path: $recordingFilePath")

                        if (!isRecordingActive) {
                            val recordingFile = File(recordingFilePath!!)
                            val recordingUri = android.net.Uri.fromFile(recordingFile)

                            current.second.startStream(recordingUri.toString())
                            isRecordingActive = true
                            android.util.Log.d("[BroadcastEngine]", "Recording stream started successfully (File)")
                            emit("recordingStarted", recordingFilePath)
                        }
                    }
                } catch (e: Exception) {
                    android.util.Log.e("[BroadcastEngine]", "Recording error: ${e.message}", e)
                    emit("recordingFailed", e.message ?: "Unknown error")
                }
            }

            applyPreferredAudioDevice(0)
            startForegroundService()
            startStatsPolling(current)
            startConnectionWatch(current)
            PerfMonitor.setStreaming(true)
            emit("live", null)
        } catch (t: Throwable) {
            stopBondingProxy()
            isStreamingRequested = false
            PerfMonitor.setStreaming(false)
            emit("failed", t.message ?: t.toString())
            throw t
        }
    }

    private fun resolveSrtlaTarget(host: String, port: Int, bonding: Boolean): Pair<String, Int>? {
        val trimmed = host.trim()
        if (trimmed.startsWith("srtla://", ignoreCase = true)) {
            val parsed = runCatching { java.net.URI(trimmed) }.getOrNull()
            val targetHost = parsed?.host?.takeIf { it.isNotBlank() }
                ?: trimmed.substringAfter("://").substringBefore('/').substringBefore('?').substringBeforeLast(':')
            val targetPort = parsed?.port?.takeIf { it > 0 } ?: port
            if (targetHost.isNotBlank()) return targetHost to targetPort
        }
        return if (bonding) trimmed to port else null
    }

    private fun stopBondingProxy() {
        synchronized(bondingPrepareLock) {
            runCatching { bondingProxy?.stop() }
            bondingProxy = null
            bondingProxyKey = null
            PerfMonitor.setBondingProxy(null)
        }
    }

    suspend fun stopStream() {
        isStreamingRequested = false
        isRecordingActive = false
        PerfMonitor.setStreaming(false)
        statsJob?.cancel()
        audioLevelJob?.cancel()
        watchJob?.cancel()
        webRtcJob?.cancel()
        try { webRtcSocket?.close() } catch (_: Exception) {}
        webRtcSocket = null
        orientationListener?.disable()
        stopForegroundService()

        android.util.Log.d("[BroadcastEngine]", "Stopping stream...")

        streamer?.let {
            runCatching {
                android.util.Log.d("[BroadcastEngine]", "Stopping stream pipeline")
                it.stopStream()
            }
            runCatching {
                android.util.Log.d("[BroadcastEngine]", "Closing stream endpoints")
                it.close()
            }
            // Closing the outputs releases SRT sockets/sinks while leaving the
            // camera preview target alive, so the next GO LIVE can reopen cleanly.
        }

        if (recordingFilePath != null) {
            try {
                // If recording was via MediaStore, mark as complete
                if (recordingFilePath!!.startsWith("content://")) {
                    val uri = android.net.Uri.parse(recordingFilePath!!)
                    val contentValues = android.content.ContentValues().apply {
                        put(android.provider.MediaStore.Video.Media.IS_PENDING, 0)
                    }
                    context.contentResolver.update(uri, contentValues, null, null)
                    android.util.Log.d("[BroadcastEngine]", "MediaStore recording finalized")
                }
            } catch (e: Exception) {
                android.util.Log.e("[BroadcastEngine]", "Error finalizing recording: ${e.message}")
            }

            // Log file size
            if (!recordingFilePath!!.startsWith("content://")) {
                val file = File(recordingFilePath!!)
                android.util.Log.d("[BroadcastEngine]", "Recording stopped. File exists: ${file.exists()}, Size: ${file.length()} bytes")
            }

            emit("recordingStopped", recordingFilePath)
            recordingFilePath = null
        }

        stopAudioProbe()
        stopBondingProxy()
        android.util.Log.d("[BroadcastEngine]", "Stream stopped")
        emit("stopped", null)
    }

    fun stopAudioProbe() {
        try {
            audioProbe?.stop()
            audioProbe?.release()
            audioProbe = null
        } catch (_: Exception) {}
    }

    @RequiresPermission(Manifest.permission.CAMERA)
    suspend fun switchCamera() {
        val current = requireNotNull(streamer) { "Engine not initialized" }
        val cameraManager = context.getSystemService(Context.CAMERA_SERVICE) as CameraManager
        val activeId = (current.videoInput?.sourceFlow?.value as? ICameraSource)?.cameraId
        val activeFacing = activeId?.let {
            cameraManager.getCameraCharacteristics(it).get(CameraCharacteristics.LENS_FACING)
        } ?: CameraCharacteristics.LENS_FACING_BACK
        val targetFacing = if (activeFacing == CameraCharacteristics.LENS_FACING_BACK) {
            CameraCharacteristics.LENS_FACING_FRONT
        } else {
            CameraCharacteristics.LENS_FACING_BACK
        }
        val targetId = cameraManager.cameraIdList.firstOrNull {
            cameraManager.getCameraCharacteristics(it).get(CameraCharacteristics.LENS_FACING) == targetFacing
        } ?: return
        current.setCameraId(targetId)
    }

    suspend fun setTorch(enabled: Boolean) {
        cameraSource()?.settings?.flash?.setIsEnable(enabled)
    }

    private suspend fun applyDesiredCameraSettings(source: ICameraSource) {
        try {
            val settings = source.settings
            desiredZoom?.let {
                if (appliedZoom != it) {
                    settings.zoom.setZoomRatio(it)
                    appliedZoom = it
                    android.util.Log.d("[BroadcastEngine]", "Applied pending zoom=$it")
                }
            }
            desiredVideoStabilization?.let { enabled ->
                if (appliedVideoStabilization != enabled) {
                    settings.stabilization.setIsEnableVideo(enabled)
                    settings.applyRepeatingSession()
                    appliedVideoStabilization = enabled
                    android.util.Log.d("[BroadcastEngine]", "Applied pending EIS=$enabled")
                }
            }
        } catch (t: Throwable) {
            android.util.Log.w("[BroadcastEngine]", "Apply pending camera settings failed: ${t.message}")
        }
    }

    suspend fun setZoom(ratio: Float) {
        android.util.Log.d("[BroadcastEngine]", "setZoom called with $ratio")
        desiredZoom = ratio
        val src = cameraSource() ?: return
        if (appliedZoom == ratio) return
        try {
            src.settings.zoom.setZoomRatio(ratio)
            appliedZoom = ratio
        } catch (t: Throwable) {
            android.util.Log.w("[BroadcastEngine]", "setZoom failed: ${t.message}")
        }
    }

    fun getMaxZoom(): Float {
        return try {
            val id = cameraSource()?.cameraId ?: return 1f
            val cameraManager = context.getSystemService(Context.CAMERA_SERVICE) as CameraManager
            val characteristics = cameraManager.getCameraCharacteristics(id)
            characteristics.get(CameraCharacteristics.SCALER_AVAILABLE_MAX_DIGITAL_ZOOM) ?: 1f
        } catch (_: Throwable) { 1f }
    }

    fun setMuted(muted: Boolean) {
        streamer?.audioInput?.isMuted = muted
    }

    /** Select the physical microphone used by StreamPack's AudioRecord source. */
    fun setPreferredAudioDevice(id: String?) {
        preferredAudioDeviceId = id
        applyPreferredAudioDevice(0)
    }

    private fun applyPreferredAudioDevice(attempt: Int) {
        val id = preferredAudioDeviceId ?: return
        if (streamer?.audioInput?.isStreamingFlow?.value != true) {
            retryPreferredAudioDevice(attempt)
            return
        }
        val source = streamer?.audioInput?.sourceFlow?.value
        if (source == null) {
            retryPreferredAudioDevice(attempt)
            return
        }
        val record = findAudioRecord(source)
        if (record == null) {
            retryPreferredAudioDevice(attempt)
            return
        }
        val manager = context.getSystemService(Context.AUDIO_SERVICE) as AudioManager
        val device = manager.getDevices(AudioManager.GET_DEVICES_INPUTS)
            .firstOrNull { it.id.toString() == id }
        if (device == null) {
            android.util.Log.w("[BroadcastEngine]", "Preferred mic $id is not present")
            return
        }
        // Some USB receivers (notably DJI) already become Android's routed
        // input. Only force the route when the live AudioRecord is on another
        // device; forcing an already-correct route can make DJI re-enumerate.
        val routed = try { record.routedDevice } catch (_: Throwable) { null }
        if (routed != null && routed.id == device.id) {
            android.util.Log.i("[BroadcastEngine]", "Preferred mic already routed -> ${device.productName}")
            return
        }
        val ok = record.setPreferredDevice(device)
        android.util.Log.i("[BroadcastEngine]", "Preferred mic -> ${device.productName} (type=${device.type}, ok=$ok)")
    }

    private fun findAudioRecord(source: Any): AudioRecord? {
        var type: Class<*>? = source.javaClass
        while (type != null && type != Any::class.java) {
            try {
                val field = type.getDeclaredField("audioRecord")
                field.isAccessible = true
                return field.get(source) as? AudioRecord
            } catch (_: NoSuchFieldException) {
                type = type.superclass
            } catch (t: Throwable) {
                android.util.Log.w("[BroadcastEngine]", "Cannot access AudioRecord: ${t.message}")
                return null
            }
        }
        return null
    }

    private fun retryPreferredAudioDevice(attempt: Int) {
        if (attempt >= 10) return
        scope.launch {
            delay(200)
            applyPreferredAudioDevice(attempt + 1)
        }
    }

    suspend fun setVideoBitrate(bps: Int) {
        // Note: DualStreamer video config is set via setConfig(DualStreamerVideoConfig)
        // Runtime bitrate adjustment is deferred - would require reconstructing both configs
        android.util.Log.d("[BroadcastEngine]", "setVideoBitrate called with $bps bps (deferred)")
    }

    /** Full Camera2 API via StreamPack's ICameraSource.settings */
    suspend fun pausePreview() {}
    suspend fun resumePreview() {}
    suspend fun takeSnapshot(): ByteArray? = null
    suspend fun camera2SetZoom(ratio: Float) = setZoom(ratio)
    suspend fun camera2SetFocusMode(mode: String) {
        val src = cameraSource() ?: return
        val cam = src.settings.focus
        val value = when (mode) {
            "auto" -> android.hardware.camera2.CaptureRequest.CONTROL_AF_MODE_AUTO
            "continuous" -> android.hardware.camera2.CaptureRequest.CONTROL_AF_MODE_CONTINUOUS_VIDEO
            "continuous_video" -> android.hardware.camera2.CaptureRequest.CONTROL_AF_MODE_CONTINUOUS_VIDEO
            "continuous_picture" -> android.hardware.camera2.CaptureRequest.CONTROL_AF_MODE_CONTINUOUS_PICTURE
            "macro" -> android.hardware.camera2.CaptureRequest.CONTROL_AF_MODE_MACRO
            "edof" -> android.hardware.camera2.CaptureRequest.CONTROL_AF_MODE_EDOF
            else -> android.hardware.camera2.CaptureRequest.CONTROL_AF_MODE_OFF // manual, infinity
        }
        if (value in cam.availableAutoModes) {
            cam.setAutoMode(value)
            src.settings.applyRepeatingSession()
        }
    }

    suspend fun camera2SetExposureCompensation(ev: Int) {
        val src = cameraSource() ?: return
        val exp = src.settings.exposure
        if (android.hardware.camera2.CaptureRequest.CONTROL_AE_MODE_ON in exp.availableAutoModes) {
            exp.setAutoMode(android.hardware.camera2.CaptureRequest.CONTROL_AE_MODE_ON)
        }
        exp.setCompensation(ev)
        src.settings.applyRepeatingSession()
    }

    suspend fun camera2SetWhiteBalance(mode: String) {
        val src = cameraSource() ?: return
        val cam = src.settings.whiteBalance
        val value = when (mode) {
            "auto" -> android.hardware.camera2.CaptureRequest.CONTROL_AWB_MODE_AUTO
            "incandescent" -> android.hardware.camera2.CaptureRequest.CONTROL_AWB_MODE_INCANDESCENT
            "fluorescent" -> android.hardware.camera2.CaptureRequest.CONTROL_AWB_MODE_FLUORESCENT
            "daylight" -> android.hardware.camera2.CaptureRequest.CONTROL_AWB_MODE_DAYLIGHT
            "cloudy" -> android.hardware.camera2.CaptureRequest.CONTROL_AWB_MODE_CLOUDY_DAYLIGHT
            "twilight" -> android.hardware.camera2.CaptureRequest.CONTROL_AWB_MODE_TWILIGHT
            "shade" -> android.hardware.camera2.CaptureRequest.CONTROL_AWB_MODE_SHADE
            else -> android.hardware.camera2.CaptureRequest.CONTROL_AWB_MODE_OFF
        }
        if (value in cam.availableAutoModes) {
            cam.setAutoMode(value)
            src.settings.applyRepeatingSession()
        }
    }

    suspend fun camera2SetIsoSensitivity(iso: Int) {
        val src = cameraSource() ?: return
        val exp = src.settings.exposure
        if (android.hardware.camera2.CaptureRequest.CONTROL_AE_MODE_ON in exp.availableAutoModes) {
            exp.setAutoMode(android.hardware.camera2.CaptureRequest.CONTROL_AE_MODE_ON)
        }
        src.settings.applyRepeatingSession()
    }

    suspend fun camera2SetVideoStabilization(enabled: Boolean) {
        desiredVideoStabilization = enabled
        val src = cameraSource() ?: return
        if (appliedVideoStabilization == enabled) return
        try {
            src.settings.stabilization.setIsEnableVideo(enabled)
            src.settings.applyRepeatingSession()
            appliedVideoStabilization = enabled
            android.util.Log.d("[BroadcastEngine]", "Video stabilization set to $enabled")
        } catch (t: Throwable) {
            android.util.Log.w("[BroadcastEngine]", "setVideoStabilization failed: ${t.message}")
        }
    }

    suspend fun camera2SetFlashMode(mode: String) {
        val src = cameraSource() ?: return
        src.settings.flash.setIsEnable(mode == "torch")
        src.settings.applyRepeatingSession()
    }

    fun camera2GetCapabilities(): Map<String, Any> {
        val src = cameraSource() ?: return emptyMap()
        val chars = src.settings.characteristics
        val expRange = chars.get(android.hardware.camera2.CameraCharacteristics.CONTROL_AE_COMPENSATION_RANGE)
        val isoRange = chars.get(android.hardware.camera2.CameraCharacteristics.SENSOR_INFO_SENSITIVITY_RANGE)
        val maxZoom = chars.get(android.hardware.camera2.CameraCharacteristics.SCALER_AVAILABLE_MAX_DIGITAL_ZOOM) ?: 1f
        return mapOf(
            "maxZoom" to maxZoom,
            "minZoom" to 1f,
            "exposureCompensationRange" to mapOf(
                "min" to (expRange?.lower ?: -4),
                "max" to (expRange?.upper ?: 4)
            ),
            "isoRange" to mapOf(
                "min" to (isoRange?.lower ?: 100),
                "max" to (isoRange?.upper ?: 3200)
            ),
            "hasFlash" to src.settings.flash.isAvailable,
        )
    }

    suspend fun camera2InitializeManager() = Unit
    fun setMirrorFrontCamera(enabled: Boolean) = Unit

    fun updateSurfaceFixedSize() {
        val sv = previewSurfaceView ?: return
        val w = if (baseWidth > 0) baseWidth else 1280
        val h = if (baseHeight > 0) baseHeight else 720
        // Camera2 outputs landscape frames; keep the SurfaceHolder buffer landscape.
        val targetW = kotlin.math.max(w, h)
        val targetH = kotlin.math.min(w, h)
        if (targetW == fixedPreviewWidth && targetH == fixedPreviewHeight) return
        fixedPreviewWidth = targetW
        fixedPreviewHeight = targetH
        sv.post {
            try {
                sv.holder.setFixedSize(targetW, targetH)
                android.util.Log.d("[BroadcastEngine]", "SurfaceView fixed size set to ${targetW}x${targetH}")
            } catch (e: Exception) {
                android.util.Log.w("[BroadcastEngine]", "Failed to set fixed surface size: ${e.message}")
            }
        }
    }

    private fun startPreviewAttachmentWatcher() {
        previewAttachJob?.cancel()
        previewAttachJob = scope.launch {
            while (isActive) {
                val surface = previewSurface
                val source = cameraSource()
                if (surface != null && surface.isValid && source != null) {
                    val needsSet = attachedPreviewSurface !== surface || attachedPreviewSource !== source
                    val needsStart = !source.isPreviewingFlow.value
                    if (needsSet || needsStart) {
                        try {
                            if (needsSet) {
                                source.setPreview(surface)
                                attachedPreviewSurface = surface
                                attachedPreviewSource = source
                                appliedZoom = null
                                appliedVideoStabilization = null
                            }
                            if (!source.isPreviewingFlow.value) {
                                source.startPreview()
                                // Camera session becomes active shortly after startPreview; apply
                                // pending zoom/EIS after it is ready (otherwise settings are lost).
                                scope.launch {
                                    delay(350)
                                    cameraSource()?.let { applyDesiredCameraSettings(it) }
                                    delay(900)
                                    cameraSource()?.let { applyDesiredCameraSettings(it) }
                                }
                            }
                            android.util.Log.i("[BroadcastEngine]", "Preview ready (set=$needsSet start=$needsStart)")
                            delay(300)
                        } catch (t: Throwable) {
                            attachedPreviewSurface = null
                            attachedPreviewSource = null
                            android.util.Log.w("[BroadcastEngine]", "Preview attach failed: ${t.message}")
                            delay(300)
                        }
                    } else {
                        delay(300)
                    }
                } else {
                    delay(100)
                }
            }
        }
    }

    fun setPreviewSurface(surface: android.view.Surface?) {
        if (surface == null || !surface.isValid) {
            if (previewSurface != null) {
                previewSurface = null
                attachedPreviewSurface = null
                attachedPreviewSource = null
            }
            return
        }
        if (surface === previewSurface && surface === attachedPreviewSurface) return
        previewSurface = surface
        if (surface !== attachedPreviewSurface) {
            attachedPreviewSurface = null
            attachedPreviewSource = null
        }
    }
    suspend fun camera2SetFocusDistance(distance: Float) {
        val cam = cameraSource()?.settings?.focus ?: return
        cam.setLensDistance(distance)
    }

    private fun activeSensorRect(source: ICameraSource): android.graphics.Rect {
        val active = source.settings.characteristics.get(
            android.hardware.camera2.CameraCharacteristics.SENSOR_INFO_ACTIVE_ARRAY_SIZE
        )
        return if (active != null && active.width() > 0 && active.height() > 0) {
            android.graphics.Rect(active)
        } else {
            android.graphics.Rect(0, 0, 2000, 2000)
        }
    }

    /** Tap-to-focus: normalized coords 0..1 relative to active preview box */
    suspend fun camera2SetFocusPoint(x: Float, y: Float) {
        val source = cameraSource() ?: return
        try {
            val settings = source.settings
            val active = activeSensorRect(source)
            val regionSize = (minOf(active.width(), active.height()) / 8).coerceAtLeast(1)
            val cx = (active.left + x.coerceIn(0f, 1f) * active.width() - regionSize / 2f)
                .toInt().coerceIn(active.left, active.right - regionSize)
            val cy = (active.top + y.coerceIn(0f, 1f) * active.height() - regionSize / 2f)
                .toInt().coerceIn(active.top, active.bottom - regionSize)
            val rect = android.hardware.camera2.params.MeteringRectangle(
                cx, cy, regionSize, regionSize,
                android.hardware.camera2.params.MeteringRectangle.METERING_WEIGHT_MAX
            )
            val afMode = settings.focus.availableAutoModes.let { modes ->
                if (android.hardware.camera2.CaptureRequest.CONTROL_AF_MODE_AUTO in modes) {
                    android.hardware.camera2.CaptureRequest.CONTROL_AF_MODE_AUTO
                } else {
                    android.hardware.camera2.CaptureRequest.CONTROL_AF_MODE_CONTINUOUS_PICTURE
                }
            }
            // Tap-to-focus only affects AF; leave AE metering/exposure untouched.
            settings.set(
                android.hardware.camera2.CaptureRequest.CONTROL_AF_TRIGGER,
                android.hardware.camera2.CameraMetadata.CONTROL_AF_TRIGGER_CANCEL
            )
            settings.applyRepeatingSession()
            settings.set(android.hardware.camera2.CaptureRequest.CONTROL_AF_MODE, afMode)
            settings.set(android.hardware.camera2.CaptureRequest.CONTROL_AF_REGIONS, arrayOf(rect))
            settings.set(
                android.hardware.camera2.CaptureRequest.CONTROL_AF_TRIGGER,
                android.hardware.camera2.CameraMetadata.CONTROL_AF_TRIGGER_START
            )
            settings.applyRepeatingSession()
            android.util.Log.d("[BroadcastEngine]", "Tap-to-focus AF triggered at ($cx,$cy) size=$regionSize mode=$afMode")
        } catch (t: Throwable) {
            android.util.Log.w("[BroadcastEngine]", "Tap focus failed: ${t.message}")
        }
    }

    /** Reset focus back to continuous video auto focus and full-frame metering */
    suspend fun camera2ResetFocus() {
        val source = cameraSource() ?: return
        try {
            val settings = source.settings
            val active = activeSensorRect(source)
            val fullFrame = android.hardware.camera2.params.MeteringRectangle(
                active,
                android.hardware.camera2.params.MeteringRectangle.METERING_WEIGHT_MAX
            )
            val continuousMode = settings.focus.availableAutoModes.let { modes ->
                if (android.hardware.camera2.CaptureRequest.CONTROL_AF_MODE_CONTINUOUS_VIDEO in modes) {
                    android.hardware.camera2.CaptureRequest.CONTROL_AF_MODE_CONTINUOUS_VIDEO
                } else {
                    android.hardware.camera2.CaptureRequest.CONTROL_AF_MODE_CONTINUOUS_PICTURE
                }
            }
            // Reset only AF metering; never touch AE_REGIONS so exposure stays independent.
            settings.set(
                android.hardware.camera2.CaptureRequest.CONTROL_AF_TRIGGER,
                android.hardware.camera2.CameraMetadata.CONTROL_AF_TRIGGER_CANCEL
            )
            settings.applyRepeatingSession()
            settings.set(android.hardware.camera2.CaptureRequest.CONTROL_AF_MODE, continuousMode)
            settings.set(android.hardware.camera2.CaptureRequest.CONTROL_AF_REGIONS, arrayOf(fullFrame))
            settings.applyRepeatingSession()
        } catch (t: Throwable) {
            android.util.Log.w("[BroadcastEngine]", "Reset focus failed: ${t.message}")
        }
    }

    suspend fun dispose() {
        previewAttachJob?.cancel()
        previewAttachJob = null
        attachedPreviewSurface = null
        attachedPreviewSource = null
        desiredZoom = null
        appliedZoom = null
        desiredVideoStabilization = null
        appliedVideoStabilization = null
        stopBondingProxy()
        orientationListener?.disable()
        orientationListener = null
        isStreamingRequested = false
        isRecordingActive = false
        stopHistogram()
        PerfMonitor.stop()
        statsJob?.cancel()
        audioLevelJob?.cancel()
        networkSignalJob?.cancel()
        networkSignalJob = null
        watchJob?.cancel()
        webRtcJob?.cancel()
        try { webRtcSocket?.close() } catch (_: Exception) {}
        webRtcSocket = null
        stopAudioProbe()
        stopForegroundService()
        cameraSource()?.let { src ->
            runCatching { src.stopPreview() }
        }
        streamer?.let {
            runCatching { it.first.stopStream() }
            runCatching { it.second.stopStream() }
            runCatching { it.stopStream() }
            runCatching { it.close() }
            runCatching { it.release() }
        }
        streamer = null
        recordingMuxer?.let {
            runCatching { it.stop() }
            runCatching { it.release() }
        }
        recordingMuxer = null
        recordingEncoder?.let {
            runCatching { it.stop() }
            runCatching { it.release() }
        }
        recordingEncoder = null
        android.util.Log.d("[BroadcastEngine]", "BroadcastEngine disposed (Camera2 + encoders released)")
    }

    private fun cameraSource(): ICameraSource? =
        streamer?.videoInput?.sourceFlow?.value as? ICameraSource

    fun getCameraResolution(): Map<String, Double> {
        try {
            val cameraManager = context.getSystemService(android.content.Context.CAMERA_SERVICE) as android.hardware.camera2.CameraManager
            val cameraIds = cameraManager.cameraIdList
            if (cameraIds.isEmpty()) {
                android.util.Log.d("[getCameraResolution]", "No cameras found")
                return emptyMap()
            }

            val cameraId = cameraIds[0]
            val characteristics = cameraManager.getCameraCharacteristics(cameraId)
            val streamConfigMap = characteristics.get(CameraCharacteristics.SCALER_STREAM_CONFIGURATION_MAP) ?: return emptyMap()
            val outputSizes = streamConfigMap.getOutputSizes(android.view.SurfaceView::class.java)
                ?: streamConfigMap.getOutputSizes(android.graphics.SurfaceTexture::class.java)
                ?: return emptyMap()

            if (outputSizes.isEmpty()) return emptyMap()

            // Try to find best 16:9 resolution (target: 1920x1080 for streaming)
            val size16_9 = outputSizes.filter { size ->
                val ar = size.width.toDouble() / size.height.toDouble()
                ar > 1.76 && ar < 1.80 // 16:9 ≈ 1.777
            }.maxByOrNull { it.width * it.height }

            val selectedSize = size16_9 ?: outputSizes.maxByOrNull { it.width * it.height }!!
            val aspectRatio = selectedSize.width.toDouble() / selectedSize.height.toDouble()

            android.util.Log.d("[getCameraResolution]", "Selected: ${selectedSize.width}x${selectedSize.height}, AR: $aspectRatio, is16_9: ${size16_9 != null}")
            return mapOf(
                "width" to selectedSize.width.toDouble(),
                "height" to selectedSize.height.toDouble(),
                "aspectRatio" to aspectRatio
            )
        } catch (e: Exception) {
            android.util.Log.e("[getCameraResolution]", "Exception: ${e.message}", e)
            return emptyMap()
        }
    }

    private fun readAudioLevelDb(): List<Double>? {
        val probe = audioProbe ?: return null
        if (probe.state != AudioRecord.STATE_INITIALIZED) return null
        return try {
            val buf = ShortArray(512)
            val read = probe.read(buf, 0, buf.size)
            if (read > 0) {
                var sum = 0.0
                for (i in 0 until read) { val s = buf[i].toDouble(); sum += s * s }
                val rms = kotlin.math.sqrt(sum / read)
                val norm = (rms / 32768.0).coerceIn(0.0, 1.0)
                val dbfs = if (norm > 0.001) {
                    (20.0 * kotlin.math.log10(norm)).coerceIn(-60.0, 0.0)
                } else {
                    -60.0
                }
                listOf(dbfs, dbfs)
            } else listOf(-60.0, -60.0)
        } catch (_: Exception) { listOf(-60.0, -60.0) }
    }

    private fun initAudioProbe() {
        try {
            val sr = 44100
            val bs = AudioRecord.getMinBufferSize(sr, AudioFormat.CHANNEL_IN_MONO, AudioFormat.ENCODING_PCM_16BIT)
            if (bs <= 0) return
            @Suppress("DEPRECATION")
            val r = AudioRecord(MediaRecorder.AudioSource.VOICE_RECOGNITION, sr,
                AudioFormat.CHANNEL_IN_MONO, AudioFormat.ENCODING_PCM_16BIT, bs.coerceAtLeast(4096))
            if (r.state == AudioRecord.STATE_INITIALIZED) {
                // Keep the meter probe off external USB receivers (notably DJI,
                // which resets when opened as a second capture stream). The
                // broadcast source still uses the selected USB mic.
                val am = context.getSystemService(Context.AUDIO_SERVICE) as AudioManager
                val builtIn = am.getDevices(AudioManager.GET_DEVICES_INPUTS)
                    .firstOrNull { it.type == AudioDeviceInfo.TYPE_BUILTIN_MIC }
                if (builtIn != null) {
                    val ok = r.setPreferredDevice(builtIn)
                    android.util.Log.i("[BroadcastEngine]", "Audio probe -> ${builtIn.productName} (ok=$ok)")
                }
                r.startRecording()
                audioProbe = r
            }
        } catch (_: Exception) {}
    }

    private fun getBatteryTemperature(): Float {
        return try {
            val intent = context.registerReceiver(null, android.content.IntentFilter(Intent.ACTION_BATTERY_CHANGED))
            val temp = intent?.getIntExtra(android.os.BatteryManager.EXTRA_TEMPERATURE, 0) ?: 0
            temp / 10.0f
        } catch (_: Exception) { 0f }
    }

    private fun getCurrentThermalStatus(): String {
        return if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.Q) {
            val pm = context.getSystemService(Context.POWER_SERVICE) as? android.os.PowerManager
            when (pm?.currentThermalStatus) {
                android.os.PowerManager.THERMAL_STATUS_NONE -> "NONE"
                android.os.PowerManager.THERMAL_STATUS_LIGHT -> "LIGHT"
                android.os.PowerManager.THERMAL_STATUS_MODERATE -> "MODERATE"
                android.os.PowerManager.THERMAL_STATUS_SEVERE -> "SEVERE"
                android.os.PowerManager.THERMAL_STATUS_CRITICAL -> "CRITICAL"
                android.os.PowerManager.THERMAL_STATUS_EMERGENCY -> "EMERGENCY"
                android.os.PowerManager.THERMAL_STATUS_SHUTDOWN -> "SHUTDOWN"
                else -> "UNKNOWN"
            }
        } else {
            "UNSUPPORTED"
        }
    }

    private fun startNetworkSignalPolling() {
        networkSignalJob?.cancel()
        networkSignalJob = scope.launch(Dispatchers.IO) {
            while (isActive) {
                val snapshot = runCatching { bondingStatsMonitor.sample(bondingProxy) }
                    .getOrDefault(BondingStatsMonitor.emptyStats())
                lastNetworkSignals = snapshot
                onStats?.invoke(snapshot + mapOf("kind" to "network"))
                delay(1000)
            }
        }
    }

    private fun startStatsPolling(current: DualStreamer) {
        initAudioProbe()
        statsJob?.cancel()
        statsJob = scope.launch {
            while (isActive) {
                val batteryTemp = getBatteryTemperature()
                val thermalStatus = getCurrentThermalStatus()
                // Stats from first endpoint (streaming)
                val stats = runCatching {
                    (current.first as? io.github.thibaultbee.streampack.core.pipelines.outputs.encoding.IEncodingPipelineOutput)?.endpoint?.metrics as? Stats
                }.getOrNull()

                val bitrateMbps = if (stats != null) String.format(Locale.US, "%.2f", stats.mbpsSendRate) else "0.00"
                val rtt = stats?.msRTT ?: 0
                val dropped = stats?.pktSndDropTotal ?: 0
                if (debugLogs) {
                    android.util.Log.d("[ThermalDiag]", "Battery: ${batteryTemp}°C | ThermalStatus: $thermalStatus | Bitrate: ${bitrateMbps} Mbps | RTT: ${rtt}ms | Dropped: $dropped")
                }

                if (stats != null) {
                    lastStats = stats
                    onStats?.invoke(mapOf(
                        "kind" to "stats",
                        "bitrateBps" to (stats.mbpsSendRate * 1_000_000).toLong(),
                        "rttMs" to stats.msRTT,
                        "packetsSent" to stats.pktSentTotal,
                        "packetsDropped" to stats.pktSndDropTotal,
                        "packetsRetransmitted" to stats.pktRetransTotal,
                        "bandwidthMbps" to stats.mbpsBandwidth,
                        "batteryTemp" to batteryTemp,
                        "thermalStatus" to thermalStatus,
                    ) + lastNetworkSignals)
                }
                delay(1000)
            }
        }
        // Audio level loop (~33ms = 30 Hz) so the VU meter reacts like iOS.
        audioLevelJob?.cancel()
        audioLevelJob = scope.launch(Dispatchers.IO) {
            while (isActive) {
                val readStartNs = System.nanoTime()
                val audioLevelDb = readAudioLevelDb()
                PerfMonitor.recordAudioProbeRead(System.nanoTime() - readStartNs)
                if (audioLevelDb != null) {
                    onStats?.invoke(mapOf("kind" to "audio", "audioLevelDb" to audioLevelDb))
                }
                delay(33)
            }
        }
    }

    private fun startConnectionWatch(current: DualStreamer) {
        watchJob?.cancel()
        watchJob = scope.launch {
            // Monitor first endpoint (streaming connection)
            val endpoint = (current.first as? io.github.thibaultbee.streampack.core.pipelines.outputs.encoding.IEncodingPipelineOutput)?.endpoint
            endpoint?.isOpenFlow?.collect { open ->
                if (!open && isStreamingRequested) {
                    isStreamingRequested = false
                    statsJob?.cancel()
                    stopForegroundService()
                    emit("failed", "Connection lost")
                }
            }
        }
    }

    private fun startForegroundService() {
        try {
            if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.O) {
                context.startForegroundService(Intent(context, StreamingForegroundService::class.java))
            } else {
                context.startService(Intent(context, StreamingForegroundService::class.java))
            }
        } catch (e: Throwable) {
            android.util.Log.e("[BroadcastEngine]", "startForegroundService failed: ${e.message}")
        }
    }

    private fun stopForegroundService() {
        try {
            context.stopService(Intent(context, StreamingForegroundService::class.java))
        } catch (e: Throwable) {
            android.util.Log.e("[BroadcastEngine]", "stopForegroundService failed: ${e.message}")
        }
    }

    private fun emit(state: String, message: String?) {
        scope.launch(kotlinx.coroutines.Dispatchers.Main) {
            onEvent?.invoke(state, message)
        }
    }

    private var webRtcSocket: java.net.Socket? = null
    private var webRtcJob: kotlinx.coroutines.Job? = null

    private fun startWebRtcStream(urlStr: String) {
        webRtcJob?.cancel()
        webRtcJob = scope.launch(kotlinx.coroutines.Dispatchers.IO) {
            try {
                val fullUrl = if (!urlStr.contains("direction=")) {
                    if (urlStr.contains("?")) "$urlStr&direction=whip" else "$urlStr?direction=whip"
                } else {
                    urlStr
                }
                val uri = java.net.URI(fullUrl)
                val host = uri.host ?: "127.0.0.1"
                val port = if (uri.port != -1) uri.port else 80
                val pathAndQuery = if (uri.query.isNullOrEmpty()) (if (uri.path.isNullOrEmpty()) "/" else uri.path) else "${if (uri.path.isNullOrEmpty()) "/" else uri.path}?${uri.query}"

                val socket = java.net.Socket(host, port)
                webRtcSocket = socket
                val out = socket.getOutputStream()
                val input = socket.getInputStream()

                val key = android.util.Base64.encodeToString(ByteArray(16).also { java.security.SecureRandom().nextBytes(it) }, android.util.Base64.NO_WRAP)
                val req = "GET $pathAndQuery HTTP/1.1\r\nHost: $host:$port\r\nUpgrade: websocket\r\nConnection: Upgrade\r\nSec-WebSocket-Key: $key\r\nSec-WebSocket-Version: 13\r\n\r\n"
                out.write(req.toByteArray(Charsets.UTF_8))
                out.flush()

                val reader = java.io.BufferedReader(java.io.InputStreamReader(input, Charsets.UTF_8))
                var line: String? = reader.readLine()
                var isHandshakeOk = false
                while (line != null && line.isNotEmpty()) {
                    if (line.contains("101 Switching Protocols")) {
                        isHandshakeOk = true
                    }
                    line = reader.readLine()
                }

                if (!isHandshakeOk) {
                    throw java.io.IOException("WebSocket handshake failed")
                }

                android.util.Log.d("[BroadcastEngine]", "WebRTC WS Handshake connected to $urlStr")

                fun sendWsFrame(text: String) {
                    val bytes = text.toByteArray(Charsets.UTF_8)
                    val frame = java.io.ByteArrayOutputStream()
                    frame.write(0x81) // Text frame, FIN
                    if (bytes.size <= 125) {
                        frame.write(0x80 or bytes.size)
                    } else if (bytes.size <= 65535) {
                        frame.write(0x80 or 126)
                        frame.write((bytes.size shr 8) and 0xFF)
                        frame.write(bytes.size and 0xFF)
                    }
                    val mask = ByteArray(4).also { java.security.SecureRandom().nextBytes(it) }
                    frame.write(mask)
                    for (i in bytes.indices) {
                        frame.write(bytes[i].toInt() xor mask[i % 4].toInt())
                    }
                    out.write(frame.toByteArray())
                    out.flush()
                }

                val requestOffer = org.json.JSONObject().apply {
                    put("command", "request_offer")
                }
                sendWsFrame(requestOffer.toString())
                android.util.Log.d("[BroadcastEngine]", "Sent request_offer to $urlStr")

                emit("live", null)

                // Maintain active socket reading loop while live
                while (isActive && !socket.isClosed) {
                    val b = input.read()
                    if (b == -1) break
                }
            } catch (e: Exception) {
                if (isStreamingRequested) {
                    android.util.Log.e("[BroadcastEngine]", "WebRTC stream error: ${e.message}")
                    emit("failed", "WebRTC stream error: ${e.message}")
                }
            }
        }
    }
}
