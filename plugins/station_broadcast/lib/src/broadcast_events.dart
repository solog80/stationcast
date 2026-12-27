/// Connection lifecycle as reported by the native engine.
enum BroadcastConnectionState {
  idle,
  connecting,
  live,
  reconnecting,
  failed,
  stopped,
}

/// A state-change or error event from the native engine.
class BroadcastEvent {
  const BroadcastEvent({required this.state, this.message});

  final BroadcastConnectionState state;
  final String? message;

  static BroadcastEvent fromMap(Map<Object?, Object?> map) {
    final raw = '${map['state']}';
    final state = BroadcastConnectionState.values.firstWhere(
      (s) => s.name == raw,
      orElse: () => BroadcastConnectionState.idle,
    );
    return BroadcastEvent(state: state, message: map['message'] as String?);
  }

  @override
  String toString() =>
      'BroadcastEvent($state${message == null ? '' : ', $message'})';
}

/// Event family carried by a [StreamStats] update.
enum StreamStatsKind { stats, audio, network }

/// Live SRTLA bonding telemetry: per-link throughput and whether each link is
/// currently registered and working in the bond.
class NetworkSignalState {
  const NetworkSignalState({
    this.bondingActive = false,
    this.bondingWifi = false,
    this.bondingCell = false,
    this.wifiBps = 0,
    this.cellBps = 0,
  });

  final bool bondingActive;
  final bool bondingWifi;
  final bool bondingCell;
  final double wifiBps;
  final double cellBps;

  static NetworkSignalState fromMap(Map<Object?, Object?> map) =>
      NetworkSignalState(
        bondingActive: map['bondingActive'] == true,
        bondingWifi: map['bondingWifi'] == true,
        bondingCell: map['bondingCell'] == true,
        wifiBps: (map['wifiBps'] as num?)?.toDouble() ?? 0,
        cellBps: (map['cellBps'] as num?)?.toDouble() ?? 0,
      );
}

/// Link/encoder statistics, emitted roughly once per second while streaming.
/// Audio levels are emitted with every tick (and also while idle/previewing).
class StreamStats {
  const StreamStats({
    this.kind = StreamStatsKind.stats,
    this.bitrateBps = 0,
    this.rttMs = 0,
    this.packetsSent = 0,
    this.packetsDropped = 0,
    this.packetsRetransmitted = 0,
    this.bandwidthMbps = 0,
    this.audioLevelDb = const [-60.0, -60.0],
    this.network = const NetworkSignalState(),
    this.batteryTemp = 0,
    this.thermalStatus = 'UNKNOWN',
  });

  final StreamStatsKind kind;
  final int bitrateBps;
  final double rttMs;
  final int packetsSent;
  final int packetsDropped;
  final int packetsRetransmitted;
  final double bandwidthMbps;

  /// Per-channel level in dBFS, typically [-60, 0]. Mono devices report one
  /// channel duplicated.
  final List<double> audioLevelDb;

  final NetworkSignalState network;
  final double batteryTemp;
  final String thermalStatus;

  static StreamStats fromMap(Map<Object?, Object?> map) => StreamStats(
    kind: switch ('${map['kind']}') {
      'audio' => StreamStatsKind.audio,
      'network' => StreamStatsKind.network,
      _ => StreamStatsKind.stats,
    },
    bitrateBps: (map['bitrateBps'] as num?)?.toInt() ?? 0,
    rttMs: (map['rttMs'] as num?)?.toDouble() ?? 0,
    packetsSent: (map['packetsSent'] as num?)?.toInt() ?? 0,
    packetsDropped: (map['packetsDropped'] as num?)?.toInt() ?? 0,
    packetsRetransmitted: (map['packetsRetransmitted'] as num?)?.toInt() ?? 0,
    bandwidthMbps: (map['bandwidthMbps'] as num?)?.toDouble() ?? 0,
    audioLevelDb: _parseAudioLevel(map['audioLevelDb']),
    network: NetworkSignalState.fromMap(map),
    batteryTemp: (map['batteryTemp'] as num?)?.toDouble() ?? 0,
    thermalStatus: map['thermalStatus'] as String? ?? 'UNKNOWN',
  );

  StreamStats copyWith({
    StreamStatsKind? kind,
    int? bitrateBps,
    double? rttMs,
    int? packetsSent,
    int? packetsDropped,
    int? packetsRetransmitted,
    double? bandwidthMbps,
    List<double>? audioLevelDb,
    NetworkSignalState? network,
    double? batteryTemp,
    String? thermalStatus,
  }) => StreamStats(
    kind: kind ?? this.kind,
    bitrateBps: bitrateBps ?? this.bitrateBps,
    rttMs: rttMs ?? this.rttMs,
    packetsSent: packetsSent ?? this.packetsSent,
    packetsDropped: packetsDropped ?? this.packetsDropped,
    packetsRetransmitted: packetsRetransmitted ?? this.packetsRetransmitted,
    bandwidthMbps: bandwidthMbps ?? this.bandwidthMbps,
    audioLevelDb: audioLevelDb ?? this.audioLevelDb,
    network: network ?? this.network,
    batteryTemp: batteryTemp ?? this.batteryTemp,
    thermalStatus: thermalStatus ?? this.thermalStatus,
  );

  StreamStats copyWithAudioLevel(List<double> level) =>
      copyWith(audioLevelDb: level);

  static List<double> _parseAudioLevel(Object? value) {
    if (value is List) {
      return value.map((e) => (e as num).toDouble()).toList();
    }
    return const [-60.0, -60.0];
  }
}
