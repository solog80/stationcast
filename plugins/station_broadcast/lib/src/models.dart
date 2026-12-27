/// Video codec choices supported by both native engines.
enum BroadcastVideoCodec { h264, hevc }

/// Transport protocol for the outgoing stream.
enum BroadcastProtocol { srt, rtmp, webrtc }

/// Encoder configuration applied when the engine is initialized (and
/// re-applied on [StationBroadcast.initialize] calls).
class EncoderConfig {
  const EncoderConfig({
    this.width = 1280,
    this.height = 720,
    this.fps = 30,
    this.videoBitrateBps = 3000000,
    this.audioBitrateBps = 128000,
    this.codec = BroadcastVideoCodec.h264,
  });

  final int width;
  final int height;
  final int fps;
  final int videoBitrateBps;
  final int audioBitrateBps;
  final BroadcastVideoCodec codec;

  Map<String, Object?> toMap() => {
    'width': width,
    'height': height,
    'fps': fps,
    'videoBitrateBps': videoBitrateBps,
    'audioBitrateBps': audioBitrateBps,
    'codec': codec.name,
  };
}

/// Where to send the stream. For SRT the URL is assembled natively from the
/// individual parts; for RTMP provide [rtmpUrl] + [streamKey]; for WebRTC provide [webrtcUrl].
class DestinationConfig {
  const DestinationConfig.srt({
    required this.host,
    required this.port,
    this.streamId,
    this.passphrase,
    this.latencyMs = 200,
    this.bonding = false,
    this.wifiWeight = 100,
    this.cellWeight = 100,
    this.ethernetWeight = 100,
    this.adaptiveWeights = true,
    this.minWeightPercent = 10,
    this.redundancyCopies = 1,
  }) : protocol = BroadcastProtocol.srt,
       rtmpUrl = null,
       streamKey = null,
       webrtcUrl = null;

  const DestinationConfig.rtmp({required this.rtmpUrl, required this.streamKey})
    : protocol = BroadcastProtocol.rtmp,
      host = null,
      port = null,
      streamId = null,
      passphrase = null,
      latencyMs = 0,
      bonding = false,
      wifiWeight = 100,
      cellWeight = 100,
      ethernetWeight = 100,
      adaptiveWeights = true,
      minWeightPercent = 10,
      redundancyCopies = 1,
      webrtcUrl = null;

  const DestinationConfig.webrtc({required this.webrtcUrl})
    : protocol = BroadcastProtocol.webrtc,
      host = null,
      port = null,
      streamId = null,
      passphrase = null,
      latencyMs = 0,
      bonding = false,
      wifiWeight = 100,
      cellWeight = 100,
      ethernetWeight = 100,
      adaptiveWeights = true,
      minWeightPercent = 10,
      redundancyCopies = 1,
      rtmpUrl = null,
      streamKey = null;

  final BroadcastProtocol protocol;
  final String? host;
  final int? port;
  final String? streamId;
  final String? passphrase;
  final int latencyMs;
  final bool bonding;
  final int wifiWeight;
  final int cellWeight;
  final int ethernetWeight;
  final bool adaptiveWeights;
  final int minWeightPercent;
  final int redundancyCopies;
  final String? rtmpUrl;
  final String? streamKey;
  final String? webrtcUrl;

  Map<String, Object?> toMap() => {
    'protocol': protocol.name,
    'host': host,
    'port': port,
    'streamId': streamId,
    'passphrase': passphrase,
    'latencyMs': latencyMs,
    'bonding': bonding,
    'wifiWeight': wifiWeight,
    'cellWeight': cellWeight,
    'ethernetWeight': ethernetWeight,
    'adaptiveWeights': adaptiveWeights,
    'minWeightPercent': minWeightPercent,
    'redundancyCopies': redundancyCopies,
    'rtmpUrl': rtmpUrl,
    'streamKey': streamKey,
    'webrtcUrl': webrtcUrl,
  };
}

/// An available audio capture device (built-in mic, headset, USB, bluetooth).
class BroadcastAudioDevice {
  const BroadcastAudioDevice({
    required this.id,
    required this.name,
    required this.type,
  });

  final String id;
  final String name;

  /// Native type label, e.g. builtin / wired / bluetooth / usb / unknown.
  final String type;

  static BroadcastAudioDevice fromMap(Map<Object?, Object?> map) =>
      BroadcastAudioDevice(
        id: '${map['id']}',
        name: '${map['name']}',
        type: '${map['type']}',
      );
}
