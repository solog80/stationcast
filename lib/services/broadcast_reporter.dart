import 'package:firebase_auth/firebase_auth.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../utils/log.dart';
import 'broadcast_config_bff.dart';

final broadcastReporterProvider = Provider<BroadcastReporter>((ref) {
  final reporter = BroadcastReporter(ref.watch(broadcastConfigBffProvider));
  ref.onDispose(() => reporter.dispose());
  return reporter;
});

/// Live status is written once through the BFF. The legacy Firestore
/// `broadcasts` mirror is intentionally gone: the dashboard reads
/// `broadcast_status` from the mesh.
class BroadcastReporter {
  BroadcastReporter(this._bff);

  final BroadcastConfigBff _bff;

  Future<void> ensureInit() async {}

  String _documentId(String broadcasterId) => broadcasterId.isNotEmpty
      ? broadcasterId
      : (FirebaseAuth.instance.currentUser?.uid ?? '');

  Future<void> register(String broadcasterId, String broadcasterName) async {
    final id = _documentId(broadcasterId);
    if (id.isEmpty) return;
    await _bff.reportStatus({
      'broadcasterId': id,
      'broadcasterName': broadcasterName.isNotEmpty ? broadcasterName : id,
      'isLive': false,
    });
    log('[BroadcastReporter] registered: $id');
  }

  Future<void> reportStatus({
    required String broadcasterId,
    String broadcasterName = '',
    bool isLive = false,
    int uptime = 0,
    int bitrate = 0,
    double rttMs = 0.0,
    int packetsDropped = 0,
    String returnFeedUrl = '',
    bool talkbackActive = false,
    String streamUrl = '',
  }) async {
    final id = _documentId(broadcasterId);
    if (id.isEmpty) return;
    await _bff.reportStatus({
      'broadcasterId': id,
      'broadcasterName': broadcasterName.isNotEmpty ? broadcasterName : id,
      'isLive': isLive,
      'uptime': uptime,
      'bitrate': bitrate,
      'rttMs': rttMs,
      'packetsDropped': packetsDropped,
      'returnFeedUrl': returnFeedUrl,
      'talkbackActive': talkbackActive,
      'streamUrl': streamUrl,
    });
  }

  void dispose() {}
}
