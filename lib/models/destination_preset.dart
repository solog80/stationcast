import 'package:station_broadcast/station_broadcast.dart';

/// A saved stream destination (the station's ingest point).
class DestinationPreset {
  const DestinationPreset({
    required this.id,
    required this.name,
    this.protocol = BroadcastProtocol.srt,
    this.host = '',
    this.port = 8890,
    this.streamId = '',
    this.passphrase = '',
    this.latencyMs = 200,
    this.bonding = false,
    this.wifiWeight = 100,
    this.cellWeight = 100,
    this.ethernetWeight = 100,
    this.adaptiveWeights = true,
    this.minWeightPercent = 10,
    this.redundancyCopies = 1,
    this.rtmpUrl = '',
    this.streamKey = '',
    this.webrtcUrl = '',
    this.isDefault = false,
  });

  final String id;
  final String name;
  final BroadcastProtocol protocol;
  final String host;
  final int port;
  final String streamId;
  final String passphrase;
  final int latencyMs;
  final bool bonding;
  final int wifiWeight;
  final int cellWeight;
  final int ethernetWeight;
  final bool adaptiveWeights;
  final int minWeightPercent;
  final int redundancyCopies;
  final String rtmpUrl;
  final String streamKey;
  final String webrtcUrl;
  final bool isDefault;

  DestinationConfig toDestinationConfig() {
    switch (protocol) {
      case BroadcastProtocol.srt:
        return DestinationConfig.srt(
          host: host,
          port: port,
          streamId: streamId.isEmpty ? null : streamId,
          passphrase: passphrase.isEmpty ? null : passphrase,
          latencyMs: latencyMs,
          bonding: bonding,
          wifiWeight: wifiWeight,
          cellWeight: cellWeight,
          ethernetWeight: ethernetWeight,
          adaptiveWeights: adaptiveWeights,
          minWeightPercent: minWeightPercent,
          redundancyCopies: redundancyCopies,
        );
      case BroadcastProtocol.rtmp:
        return DestinationConfig.rtmp(rtmpUrl: rtmpUrl, streamKey: streamKey);
      case BroadcastProtocol.webrtc:
        return DestinationConfig.webrtc(webrtcUrl: webrtcUrl);
    }
  }

  DestinationPreset copyWith({
    String? name,
    BroadcastProtocol? protocol,
    String? host,
    int? port,
    String? streamId,
    String? passphrase,
    int? latencyMs,
    bool? bonding,
    int? wifiWeight,
    int? cellWeight,
    int? ethernetWeight,
    bool? adaptiveWeights,
    int? minWeightPercent,
    int? redundancyCopies,
    String? rtmpUrl,
    String? streamKey,
    String? webrtcUrl,
    bool? isDefault,
  }) => DestinationPreset(
    id: id,
    name: name ?? this.name,
    protocol: protocol ?? this.protocol,
    host: host ?? this.host,
    port: port ?? this.port,
    streamId: streamId ?? this.streamId,
    passphrase: passphrase ?? this.passphrase,
    latencyMs: latencyMs ?? this.latencyMs,
    bonding: bonding ?? this.bonding,
    wifiWeight: wifiWeight ?? this.wifiWeight,
    cellWeight: cellWeight ?? this.cellWeight,
    ethernetWeight: ethernetWeight ?? this.ethernetWeight,
    adaptiveWeights: adaptiveWeights ?? this.adaptiveWeights,
    minWeightPercent: minWeightPercent ?? this.minWeightPercent,
    redundancyCopies: redundancyCopies ?? this.redundancyCopies,
    rtmpUrl: rtmpUrl ?? this.rtmpUrl,
    streamKey: streamKey ?? this.streamKey,
    webrtcUrl: webrtcUrl ?? this.webrtcUrl,
    isDefault: isDefault ?? this.isDefault,
  );

  Map<String, Object?> toJson() => {
    'id': id,
    'name': name,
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
    'isDefault': isDefault,
  };

  static DestinationPreset fromJson(
    Map<String, Object?> json,
  ) => DestinationPreset(
    id: '${json['id']}',
    name: '${json['name']}',
    protocol: BroadcastProtocol.values.firstWhere(
      (p) => p.name == json['protocol'],
      orElse: () => BroadcastProtocol.srt,
    ),
    host: json['host'] as String? ?? '',
    port: (json['port'] as num?)?.toInt() ?? 8890,
    streamId: json['streamId'] as String? ?? '',
    passphrase: json['passphrase'] as String? ?? '',
    latencyMs: (json['latencyMs'] as num?)?.toInt() ?? 200,
    bonding: json['bonding'] as bool? ?? false,
    wifiWeight: ((json['wifiWeight'] as num?)?.toInt() ?? 100).clamp(0, 1000),
    cellWeight: ((json['cellWeight'] as num?)?.toInt() ?? 100).clamp(0, 1000),
    ethernetWeight: ((json['ethernetWeight'] as num?)?.toInt() ?? 100).clamp(
      0,
      1000,
    ),
    adaptiveWeights: json['adaptiveWeights'] as bool? ?? true,
    minWeightPercent: ((json['minWeightPercent'] as num?)?.toInt() ?? 10).clamp(
      0,
      100,
    ),
    redundancyCopies: ((json['redundancyCopies'] as num?)?.toInt() ?? 1).clamp(
      1,
      3,
    ),
    rtmpUrl: json['rtmpUrl'] as String? ?? '',
    streamKey: json['streamKey'] as String? ?? '',
    webrtcUrl: json['webrtcUrl'] as String? ?? '',
    isDefault: json['isDefault'] as bool? ?? false,
  );

  /// Short human-readable target, e.g. `srt://10.0.0.5:8890` or `ws://...`.
  String get displayTarget {
    switch (protocol) {
      case BroadcastProtocol.srt:
        return '${bonding ? 'srtla' : 'srt'}://$host:$port';
      case BroadcastProtocol.rtmp:
        return rtmpUrl;
      case BroadcastProtocol.webrtc:
        return webrtcUrl;
    }
  }
}
