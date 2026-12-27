import 'dart:async';

import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:station_broadcast/station_broadcast.dart';

import '../broadcast/broadcast_controller.dart';
import '../broadcast/providers.dart';
import '../return_feed/return_feed_controller.dart';
import 'broadcast_reporter.dart';

/// Reports live status to the BFF every second while broadcasting, independent
/// of which screen is mounted. Includes SRTLA per-link throughput.
final broadcastStatusSyncProvider = Provider<void>((ref) {
  Timer? timer;
  var lastLive = false;
  var reporting = false;
  bool? queuedState;

  bool isLiveState(BroadcastConnectionState connection) =>
      connection == BroadcastConnectionState.live ||
      connection == BroadcastConnectionState.connecting ||
      connection == BroadcastConnectionState.reconnecting;

  String streamUrlFor(BroadcastUiState state) {
    final preset = state.activePreset;
    if (preset == null) return '';
    switch (preset.protocol) {
      case BroadcastProtocol.srt:
        return 'srt://${preset.host}:${preset.port}'
            '${preset.streamId.isNotEmpty ? '?streamid=${preset.streamId}' : ''}';
      case BroadcastProtocol.webrtc:
        return preset.webrtcUrl;
      case BroadcastProtocol.rtmp:
        return preset.rtmpUrl.isNotEmpty
            ? '${preset.rtmpUrl}/${preset.streamKey}'
            : '';
    }
  }

  Future<void> report() async {
    if (reporting) {
      queuedState = false;
      return;
    }
    reporting = true;
    bool? next;
    try {
      final config = ref.read(returnFeedConfigProvider).valueOrNull;
      if (config == null) return;
      final state = ref.read(broadcastControllerProvider);
      final isLive = state.connection == BroadcastConnectionState.live;
      final stats = ref.read(statsProvider).valueOrNull;
      final feedState = ref.read(returnFeedControllerProvider);
      final network = stats?.network ?? const NetworkSignalState();
      final levels = stats?.audioLevelDb;
      final leftDb = levels != null && levels.isNotEmpty
          ? levels[0].clamp(-60.0, 0.0).toDouble()
          : -60.0;
      final rightDb = levels != null && levels.length > 1
          ? levels[1].clamp(-60.0, 0.0).toDouble()
          : leftDb;
      await ref
          .read(broadcastReporterProvider)
          .reportStatus(
            broadcasterId: config.broadcasterId,
            broadcasterName: config.broadcasterName,
            isLive: isLive,
            uptime: state.liveSince != null
                ? DateTime.now().difference(state.liveSince!).inSeconds
                : 0,
            bitrate: stats?.bitrateBps ?? 0,
            rttMs: stats?.rttMs ?? 0.0,
            packetsDropped: stats?.packetsDropped ?? 0,
            bondingActive: network.bondingActive,
            bondingWifi: network.bondingWifi,
            bondingCell: network.bondingCell,
            wifiBps: network.wifiBps,
            cellBps: network.cellBps,
            audioLeftDb: leftDb,
            audioRightDb: rightDb,
            batteryTemp: stats?.batteryTemp ?? 0.0,
            thermalStatus: stats?.thermalStatus ?? 'UNKNOWN',
            returnFeedUrl: config.url,
            talkbackActive: feedState.visible,
            streamUrl: streamUrlFor(state),
          );
    } finally {
      reporting = false;
      next = queuedState;
      queuedState = null;
    }
    if (next != null) unawaited(report());
  }

  void startTimer() {
    if (timer != null) return;
    report();
    timer = Timer.periodic(const Duration(seconds: 1), (_) => report());
  }

  void stopTimer() {
    timer?.cancel();
    timer = null;
  }

  ref.listen<BroadcastUiState>(broadcastControllerProvider, (_, next) {
    final nowLive = isLiveState(next.connection);
    if (nowLive && !lastLive) {
      lastLive = true;
      startTimer();
    } else if (!nowLive && lastLive) {
      lastLive = false;
      stopTimer();
      report();
    }
  });

  ref.listen<AsyncValue<StreamStats>>(statsProvider, (_, _) {});

  final initial = ref.read(broadcastControllerProvider);
  if (isLiveState(initial.connection)) {
    lastLive = true;
    startTimer();
  }

  ref.onDispose(stopTimer);
});
