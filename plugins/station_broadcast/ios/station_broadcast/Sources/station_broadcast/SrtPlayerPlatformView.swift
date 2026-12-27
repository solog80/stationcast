import AVFoundation
import Flutter
import HaishinKit
import SRTHaishinKit
import UIKit

final class SrtPlayerContainerView: UIView {
    weak var content: UIView?

    override func layoutSubviews() {
        super.layoutSubviews()
        if let content, content.frame != bounds {
            content.frame = bounds
        }
    }
}

final class SrtPlayerPlatformView: NSObject, FlutterPlatformView {
    private let container: SrtPlayerContainerView
    private let viewId: Int64
    private var methodChannel: FlutterMethodChannel?
    private var connection: SRTConnection?
    private var stream: SRTStream?
    private var started = false
    private var audioOutput: AudioPlaybackOutput?
    private var _muted = false

    init(frame: CGRect, viewId: Int64, args: [String: Any?], binaryMessenger: FlutterBinaryMessenger) {
        self.viewId = viewId
        container = SrtPlayerContainerView(frame: frame)
        container.backgroundColor = .black
        super.init()

        setupMethodChannel(binaryMessenger: binaryMessenger)

        let url = args["url"] as? String ?? ""
        startPlayback(url: url, frame: frame)
    }

    func view() -> UIView { container }

    private func setupMethodChannel(binaryMessenger: FlutterBinaryMessenger) {
        methodChannel = FlutterMethodChannel(
            name: "tv.stationcast/srt_player_\(viewId)",
            binaryMessenger: binaryMessenger
        )
        methodChannel?.setMethodCallHandler { [weak self] call, result in
            self?.handleMethodCall(call, result: result)
        }
    }

    private func handleMethodCall(_ call: FlutterMethodCall, result: @escaping FlutterResult) {
        switch call.method {
        case "setVolume":
            if let args = call.arguments as? [String: Any], let volume = args["volume"] as? Double {
                _muted = volume == 0
                audioOutput?.setMuted(_muted)
            }
            result(nil)
        default:
            result(FlutterMethodNotImplemented)
        }
    }

    private func startPlayback(url: String, frame: CGRect) {
        guard !started else { return }
        started = true

        let hkView = MTHKView(frame: container.bounds)
        hkView.videoGravity = .resizeAspect
        hkView.autoresizingMask = [.flexibleWidth, .flexibleHeight]
        container.content = hkView
        container.addSubview(hkView)
        print("[SrtPlayer] start url=\(sanitizedUrl(url)) frame=\(container.bounds)")
        DispatchQueue.main.asyncAfter(deadline: .now() + 3) { [weak self, weak hkView] in
            guard let self, let hkView else { return }
            print("[SrtPlayer] view frame=\(hkView.frame) bounds=\(hkView.bounds) drawable=\(hkView.drawableSize) window=\(hkView.window != nil) container=\(self.container.bounds)")
        }

        let conn = SRTConnection()
        let str = SRTStream(connection: conn)
        connection = conn
        stream = str

        let audioOutput = AudioPlaybackOutput()
        self.audioOutput = audioOutput
        Task { @MainActor in
            await str.addOutput(audioOutput)
            await str.addOutput(hkView)
        }

        Task {
            do {
                guard let srtUrl = URL(string: url) else {
                    print("[SrtPlayer] invalid url")
                    return
                }
                try await conn.connect(srtUrl)
                print("[SrtPlayer] connected")
                await str.play()
                print("[SrtPlayer] playing")
            } catch {
                print("[SrtPlayer] Error: \(error)")
            }
        }
    }

    private func sanitizedUrl(_ url: String) -> String {
        var components = URLComponents(string: url)
        if let items = components?.queryItems {
            components?.queryItems = items.map { item in
                item.name == "passphrase"
                    ? URLQueryItem(name: item.name, value: "***")
                    : item
            }
        }
        return components?.string ?? url
    }
}

final class AudioPlaybackOutput: NSObject, StreamOutput {
    private let engine: AVAudioEngine
    private let playerNode: AVAudioPlayerNode
    private let statsLock = NSLock()
    private var videoFrames = 0
    private var audioFrames = 0

    override init() {
        engine = AVAudioEngine()
        playerNode = AVAudioPlayerNode()
        engine.attach(playerNode)
        let format = AVAudioFormat(standardFormatWithSampleRate: 48000, channels: 2)!
        engine.connect(playerNode, to: engine.outputNode, format: format)
        try? engine.start()
        playerNode.play()
        super.init()
    }

    func setMuted(_ muted: Bool) {
        if muted {
            playerNode.pause()
        } else {
            playerNode.play()
        }
    }

    nonisolated func stream(_ stream: some StreamConvertible, didOutput audio: AVAudioBuffer, when: AVAudioTime) {
        guard let pcmBuffer = audio as? AVAudioPCMBuffer else { return }
        statsLock.lock()
        audioFrames += 1
        let count = audioFrames
        statsLock.unlock()
        if count == 1 || count % 200 == 0 {
            print("[SrtPlayer] decoded audio frames=\(count)")
        }
        Task { @MainActor in
            self.playerNode.scheduleBuffer(pcmBuffer)
        }
    }

    nonisolated func stream(_ stream: some StreamConvertible, didOutput video: CMSampleBuffer) {
        statsLock.lock()
        videoFrames += 1
        let count = videoFrames
        statsLock.unlock()
        if count == 1 || count % 30 == 0 {
            let dims = video.formatDescription.map { CMVideoFormatDescriptionGetDimensions($0) } ?? CMVideoDimensions(width: 0, height: 0)
            print("[SrtPlayer] decoded video frames=\(count) dims=\(dims.width)x\(dims.height) imageBuffer=\(video.imageBuffer != nil)")
        }
    }
}

final class SrtPlayerFactory: NSObject, FlutterPlatformViewFactory {
    private weak var binaryMessenger: FlutterBinaryMessenger?

    init(binaryMessenger: FlutterBinaryMessenger) {
        self.binaryMessenger = binaryMessenger
        super.init()
    }

    func create(
        withFrame frame: CGRect, viewIdentifier viewId: Int64, arguments args: Any?
    ) -> FlutterPlatformView {
        let creationArgs = args as? [String: Any?] ?? [:]
        guard let messenger = binaryMessenger else {
            fatalError("Binary messenger not available for SRT player")
        }
        return SrtPlayerPlatformView(frame: frame, viewId: viewId, args: creationArgs, binaryMessenger: messenger)
    }

    func createArgsCodec() -> FlutterMessageCodec & NSObjectProtocol {
        FlutterStandardMessageCodec.sharedInstance()
    }
}
