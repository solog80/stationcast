import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../broadcast/providers.dart';
import '../return_feed/return_feed_controller.dart';
import '../utils/log.dart';

class TalkbackState {
  const TalkbackState({
    this.enabled = false,
    this.connected = false,
    this.active = false,
  });

  final bool enabled;
  final bool connected;
  final bool active;

  TalkbackState copyWith({bool? enabled, bool? connected, bool? active}) =>
      TalkbackState(
        enabled: enabled ?? this.enabled,
        connected: connected ?? this.connected,
        active: active ?? this.active,
      );
}

class TalkbackController extends Notifier<TalkbackState> {
  @override
  TalkbackState build() {
    ref.onDispose(() {
      _stop();
    });
    return const TalkbackState();
  }

  Future<void> start() async {
    final config = ref.read(returnFeedConfigProvider).valueOrNull;
    if (config == null || config.url.isEmpty) return;
    try {
      // The return-feed player already carries the studio audio. Unmute that
      // player instead of opening a second SRT connection to the same stream.
      final feed = ref.read(returnFeedControllerProvider.notifier);
      await feed.show();
      await feed.setMuted(false);
      state = state.copyWith(enabled: true, connected: true, active: true);
      log('[Talkback] using return-feed audio');
    } catch (e) {
      log('[Talkback] start failed: $e');
    }
  }

  Future<void> stop() async {
    try {
      await ref.read(returnFeedControllerProvider.notifier).setMuted(true);
    } catch (_) {}
    state = state.copyWith(enabled: false, connected: false, active: false);
  }

  Future<void> _stop() async {
    try {
      await ref.read(returnFeedControllerProvider.notifier).setMuted(true);
    } catch (_) {}
  }
}

final talkbackControllerProvider =
    NotifierProvider<TalkbackController, TalkbackState>(TalkbackController.new);

final talkbackAutoProvider = Provider<void>((ref) {
  final isLive = ref.watch(broadcastControllerProvider.select((s) => s.isLive));
  final config = ref.watch(returnFeedConfigProvider).valueOrNull;

  if (isLive &&
      config != null &&
      config.talkbackEnabled &&
      config.url.isNotEmpty) {
    ref.read(talkbackControllerProvider.notifier).start();
  } else if (!isLive) {
    ref.read(talkbackControllerProvider.notifier).stop();
  }

  return;
});
