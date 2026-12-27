import AVFoundation
import HaishinKit

final class AudioLevelAnalyzer: NSObject, MediaMixerOutput {
    var videoTrackId: UInt8? { nil }
    var audioTrackId: UInt8? { UInt8.max }

    var onLevels: (([Double]) -> Void)?

    private let sendInterval: CFAbsoluteTime = 0.05
    private var lastSendTime: CFAbsoluteTime = 0

    func mixer(_ mixer: MediaMixer, didOutput sampleBuffer: CMSampleBuffer) {}

    func mixer(_ mixer: MediaMixer, didOutput buffer: AVAudioPCMBuffer, when: AVAudioTime) {
        let now = CFAbsoluteTimeGetCurrent()
        guard now - lastSendTime >= sendInterval else { return }
        lastSendTime = now

        let frameLength = Int(buffer.frameLength)
        guard frameLength > 0 else { return }
        let startNs = DispatchTime.now().uptimeNanoseconds

        let format = buffer.format
        let channelCount = max(1, min(Int(format.channelCount), 2))
        let isInterleaved = format.isInterleaved
        var computed = [Double](repeating: -60, count: channelCount)

        if let channelData = buffer.int16ChannelData {
            for channel in 0..<channelCount {
                let samples = channelData[isInterleaved ? 0 : channel]
                var sum: Double = 0
                for frame in 0..<frameLength {
                    let raw = isInterleaved
                        ? samples[frame * channelCount + channel]
                        : samples[frame]
                    let value = Double(raw) / 32768.0
                    sum += value * value
                }
                let rms = sqrt(sum / Double(frameLength))
                let db = 20 * log10(max(rms, 0.000001))
                computed[channel] = min(0, max(-60, db))
            }
        } else if let channelData = buffer.floatChannelData {
            for channel in 0..<channelCount {
                let samples = channelData[isInterleaved ? 0 : channel]
                var sum: Double = 0
                for frame in 0..<frameLength {
                    let raw = isInterleaved
                        ? samples[frame * channelCount + channel]
                        : samples[frame]
                    let value = Double(raw)
                    sum += value * value
                }
                let rms = sqrt(sum / Double(frameLength))
                let db = 20 * log10(max(rms, 0.000001))
                computed[channel] = min(0, max(-60, db))
            }
        } else {
            return
        }

        PerfMonitor.shared.recordAudioTick(
            durationNanos: DispatchTime.now().uptimeNanoseconds - startNs)

        let levels: [Double]
        if computed.count == 1 {
            levels = [computed[0], computed[0]]
        } else {
            levels = computed
        }

        DispatchQueue.main.async { [weak self] in
            self?.onLevels?(levels)
        }
    }

    func selectTrack(_ id: UInt8?, mediaType: CMFormatDescription.MediaType) async {}
}
