import 'dart:async';

import 'package:firebase_auth/firebase_auth.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:station_broadcast/station_broadcast.dart';
import 'package:shared_preferences/shared_preferences.dart';

import '../return_feed/return_feed_controller.dart';
import '../services/broadcast_config_bff.dart';
import '../services/mesh_broadcast_config.dart';
import '../utils/log.dart';
import 'providers.dart';

/// Listens for dashboard-issued remote Go Live / Stop commands in the shared
/// Realtime config row (`tv.remoteCommand`).
final remoteBroadcastControlProvider = Provider<void>((ref) {
  final uid = FirebaseAuth.instance.currentUser?.uid;
  if (uid == null || uid.isEmpty) return;

  final mesh = ref.watch(meshBroadcastConfigProvider);
  var disposed = false;
  StreamSubscription<Map<String, dynamic>>? sub;
  ref.onDispose(() {
    disposed = true;
    sub?.cancel();
  });

  unawaited(() async {
    final prefs = await SharedPreferences.getInstance();
    final prefsKey = 'remote_command_last_id_$uid';
    var lastId = prefs.getString(prefsKey) ?? '';
    var busy = false;
    Map<String, dynamic>? pendingTv;

    Future<void> handleTv(Map<String, dynamic>? tv) async {
      if (disposed || tv == null) return;
      final raw = tv['remoteCommand'];
      if (raw is! Map) return;
      final command = raw.cast<String, dynamic>();
      final id = command['id']?.toString() ?? '';
      final action = command['action']?.toString() ?? '';
      if (id.isEmpty || id == lastId) return;
      if (action != 'go_live' && action != 'stop') return;
      if (busy) {
        pendingTv = tv;
        return;
      }
      busy = true;
      lastId = id;
      try {
        await prefs.setString(prefsKey, id);
        final requestedAt = DateTime.tryParse(
          command['requestedAt']?.toString() ?? '',
        );
        final fresh = requestedAt == null ||
            DateTime.now().toUtc().difference(requestedAt.toUtc()).abs() <=
                const Duration(minutes: 5);
        if (!fresh) {
          log('[RemoteControl] ignored stale command $action id=$id');
          return;
        }
        log('[RemoteControl] executing $action id=$id');
        if (action == 'go_live') {
          await ref.read(broadcastControllerProvider.notifier).remoteGoLive();
          final state = ref.read(broadcastControllerProvider);
          final feedConfig = await ref.read(returnFeedConfigProvider.future);
          if (state.connection == BroadcastConnectionState.live &&
              feedConfig.autoplayOnLive &&
              feedConfig.url.isNotEmpty) {
            await ref.read(returnFeedControllerProvider.notifier).show();
          }
        } else {
          await ref.read(broadcastControllerProvider.notifier).stop();
        }
      } catch (e) {
        log('[RemoteControl] $action failed: $e');
      } finally {
        busy = false;
        final next = pendingTv;
        pendingTv = null;
        if (next != null && !disposed) unawaited(handleTv(next));
      }
    }

    sub = mesh.configChanges().listen((row) {
      final tv = row['tv'];
      if (tv is Map) {
        unawaited(handleTv(tv.cast<String, dynamic>()));
      }
    });

    Map<String, dynamic>? initialTv;
    try {
      initialTv = await BroadcastConfigBff.shared.fetchTv();
    } catch (_) {}
    if (initialTv == null) {
      try {
        final config = await mesh.fetchConfig();
        final tv = config?['tv'];
        if (tv is Map) initialTv = tv.cast<String, dynamic>();
      } catch (_) {}
    }
    await handleTv(initialTv);
  }());
});
