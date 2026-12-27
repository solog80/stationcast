import 'dart:async';
import 'dart:io';

import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../broadcast/providers.dart';
import '../models/return_feed_config.dart';
import '../services/broadcast_config_bff.dart';
import '../utils/log.dart';
import 'return_feed_player.dart';
import 'srt_platform_return_feed_player.dart';
import 'whep_return_feed_player.dart';

class ReturnFeedUiState {
  const ReturnFeedUiState({
    this.visible = false,
    this.muted = true,
    this.playback = ReturnFeedState.idle,
    this.activeBackend,
  });

  final bool visible;
  final bool muted;
  final ReturnFeedState playback;
  final ReturnFeedBackend? activeBackend;

  ReturnFeedUiState copyWith({
    bool? visible,
    bool? muted,
    ReturnFeedState? playback,
    ReturnFeedBackend? activeBackend,
  }) => ReturnFeedUiState(
    visible: visible ?? this.visible,
    muted: muted ?? this.muted,
    playback: playback ?? this.playback,
    activeBackend: activeBackend ?? this.activeBackend,
  );
}

/// Owns the return feed player instance and the floating window state.
///
/// With backend `auto`, playback starts on media_kit and falls back to VLC
/// automatically if the stream errors within the probe window (libmpv builds
/// without SRT fail fast on the protocol).
class ReturnFeedController extends Notifier<ReturnFeedUiState> {
  ReturnFeedPlayer? _player;
  StreamSubscription<ReturnFeedState>? _stateSub;
  Timer? _autoFallbackTimer;
  bool _triedFallback = false;
  Future<void>? _showInFlight;
  Timer? _availabilityTimer;
  Future<void>? _availabilityCheck;
  bool _startingWhep = false;
  bool _needsSignalReset = false;
  bool? _lastSignalReady;
  ReturnFeedConfig? _activeConfig;
  ReturnFeedBackend? _activeBackend;

  ReturnFeedPlayer? get player => _player;

  @override
  ReturnFeedUiState build() {
    ref.onDispose(() {
      _stateSub?.cancel();
      _autoFallbackTimer?.cancel();
      _availabilityTimer?.cancel();
      _player?.dispose();
    });
    return const ReturnFeedUiState();
  }

  Future<void> show() {
    if (state.visible && (_player != null || _availabilityTimer != null)) {
      return Future.value();
    }
    final inflight = _showInFlight;
    if (inflight != null) return inflight;
    late final Future<void> future;
    future = _show().whenComplete(() {
      if (identical(_showInFlight, future)) _showInFlight = null;
    });
    _showInFlight = future;
    return future;
  }

  Future<void> _show() async {
    log('[ReturnFeedController] show() called');
    final config = await ref.read(returnFeedConfigProvider.future);
    if (config.url.isEmpty) {
      log('[ReturnFeedController] config.url is empty, showing idle state');
      state = state.copyWith(visible: true, playback: ReturnFeedState.idle);
      return;
    }
    _triedFallback = false;
    _availabilityTimer?.cancel();
    _availabilityTimer = null;
    _activeConfig = null;
    _activeBackend = null;
    state = state.copyWith(visible: true, muted: config.startMuted);
    final backend = _resolveBackendForPlatform(config.backend, config.url);
    if (_usesWhepSignal(config, backend)) {
      _startSignalMonitor(config, backend);
      return;
    }
    try {
      await _startWith(backend, config);
    } catch (e) {
      log('[ReturnFeedController] player start failed: $e');
      state = state.copyWith(
        visible: true,
        playback: ReturnFeedState.error,
        activeBackend: backend,
      );
    }
  }

  /// Used by talkback so the return-feed audio and video share one SRT
  /// connection instead of opening a second player to the same URL.
  Future<void> setMuted(bool muted) async {
    await _player?.setMuted(muted);
    state = state.copyWith(muted: muted);
  }

  Future<void> hide() async {
    _availabilityTimer?.cancel();
    _availabilityTimer = null;
    _activeConfig = null;
    _activeBackend = null;
    _needsSignalReset = false;
    _lastSignalReady = null;
    state = state.copyWith(visible: false, playback: ReturnFeedState.idle);
    await _teardownPlayer();
  }

  Future<void> toggleMute() async {
    final next = !state.muted;
    await _player?.setMuted(next);
    state = state.copyWith(muted: next);
  }

  Future<void> _startWith(
    ReturnFeedBackend backend,
    ReturnFeedConfig config,
  ) async {
    log('[ReturnFeedController] _startWith() called with backend: $backend');
    await _teardownPlayer();
    final player = switch (backend) {
      ReturnFeedBackend.whep => WhepReturnFeedPlayer(),
      _ => SrtPlatformReturnFeedPlayer(),
    };
    _player = player;
    _startingWhep = backend == ReturnFeedBackend.whep;
    state = state.copyWith(
      activeBackend: backend,
      playback: ReturnFeedState.buffering,
    );

    final useVlcFallback =
        config.backend == ReturnFeedBackend.auto &&
        backend == ReturnFeedBackend.mediaKit &&
        !Platform.isAndroid;

    _stateSub = player.stateStream.listen((playback) async {
      log('[ReturnFeedController] player state changed to: $playback');
      state = state.copyWith(playback: playback);
      if (playback == ReturnFeedState.error &&
          useVlcFallback &&
          !_triedFallback) {
        log('[ReturnFeedController] media_kit error, falling back to VLC');
        _triedFallback = true;
        await _startWith(ReturnFeedBackend.vlc, config);
      }
      if (playback == ReturnFeedState.playing) {
        log(
          '[ReturnFeedController] playback started, canceling fallback timer',
        );
        _autoFallbackTimer?.cancel();
          }
      if (playback == ReturnFeedState.error &&
          backend == ReturnFeedBackend.whep &&
          state.visible) {
        _onWhepPlayerError(config);
      }
    });

    if (useVlcFallback) {
      _autoFallbackTimer?.cancel();
      log(
        '[ReturnFeedController] Starting 8-second fallback timer for media_kit',
      );
      _autoFallbackTimer = Timer(const Duration(seconds: 8), () async {
        if (state.playback != ReturnFeedState.playing && !_triedFallback) {
          log(
            '[ReturnFeedController] 8-second timer expired without playback, falling back to VLC',
          );
          _triedFallback = true;
          await _startWith(ReturnFeedBackend.vlc, config);
        }
      });
    }

    // Safety timeout: if VLC fallback doesn't reach playing within 30s, error.
    if (backend == ReturnFeedBackend.vlc) {
      _autoFallbackTimer?.cancel();
      _autoFallbackTimer = Timer(const Duration(seconds: 30), () {
        if (state.playback != ReturnFeedState.playing) {
          log('[ReturnFeedController] VLC fallback timed out after 30s');
          state = state.copyWith(
            playback: ReturnFeedState.error,
            visible: true,
            activeBackend: ReturnFeedBackend.vlc,
          );
        }
      });
    }

    try {
      await player.open(
        config.url,
        latencyMs: config.latencyMs,
        muted: state.muted,
        srtPassphrase: config.srtPassphrase,
        srtSenderMode: config.srtSenderMode,
        maxHeight: config.maxHeight,
      );
    } finally {
      _startingWhep = false;
    }
  }

  bool _usesWhepSignal(ReturnFeedConfig config, ReturnFeedBackend backend) =>
      backend == ReturnFeedBackend.whep && config.url.startsWith('http');

  void _startSignalMonitor(
    ReturnFeedConfig config,
    ReturnFeedBackend backend,
  ) {
    _activeConfig = config;
    _activeBackend = backend;
    _needsSignalReset = false;
    _lastSignalReady = null;
    state = state.copyWith(
      visible: true,
      activeBackend: backend,
      playback: ReturnFeedState.offline,
    );
    _checkAvailability();
    _availabilityTimer = Timer.periodic(
      const Duration(milliseconds: 750),
      (_) => _checkAvailability(),
    );
  }

  Future<void> _checkAvailability() async {
    if (_availabilityCheck != null) return;
    final config = _activeConfig;
    final backend = _activeBackend;
    if (config == null || backend == null || !state.visible) return;
    late final Future<void> future;
    future = _doCheckAvailability(config, backend).whenComplete(() {
      if (identical(_availabilityCheck, future)) _availabilityCheck = null;
    });
    _availabilityCheck = future;
    await future;
  }

  Future<void> _doCheckAvailability(
    ReturnFeedConfig config,
    ReturnFeedBackend backend,
  ) async {
    final ready = await BroadcastConfigBff.shared.fetchReturnFeedReady(
      config.url,
    );
    if (!state.visible ||
        _activeConfig?.url != config.url ||
        _activeBackend != backend) {
      return;
    }
    if (ready == null) {
      // Never start or reconnect WHEP without a signal.
      return;
    }
    if (ready != _lastSignalReady) {
      log(
        '[ReturnFeedController] signal ready=$ready '
        'needsReset=$_needsSignalReset',
      );
      _lastSignalReady = ready;
    }
    if (ready) {
      if (_needsSignalReset) {
        // We saw a playback failure; wait until the server reports offline
        // and then online again before starting a new WHEP session.
        return;
      }
      if (_player == null && !_startingWhep) {
        try {
          await _startWith(backend, config);
        } catch (e) {
          log('[ReturnFeedController] WHEP open failed: $e');
          _needsSignalReset = true;
          if (state.visible) {
            state = state.copyWith(playback: ReturnFeedState.offline);
            await _teardownPlayer();
          }
        }
      }
      return;
    }
    _needsSignalReset = false;
    if (_player != null || state.playback != ReturnFeedState.offline) {
      // Flip the UI state before awaiting disposal so a slow WebRTC/DELETE
      // teardown cannot leave the last frame on screen.
      state = state.copyWith(playback: ReturnFeedState.offline);
      log('[ReturnFeedController] signal offline; stopping player');
      await _teardownPlayer();
    }
  }

  void _onWhepPlayerError(ReturnFeedConfig config) {
    unawaited(Future<void>.microtask(() async {
      if (!state.visible || _activeConfig?.url != config.url) return;
      if (_availabilityTimer == null) return;
      log('[ReturnFeedController] WHEP error; waiting for availability signal');
      _needsSignalReset = true;
      state = state.copyWith(playback: ReturnFeedState.offline);
      await _teardownPlayer();
      await _checkAvailability();
    }));
  }

  ReturnFeedBackend _resolveBackend(ReturnFeedBackend configured) =>
      configured == ReturnFeedBackend.auto
      ? ReturnFeedBackend.srtPlatform
      : configured;

  /// Resolves backend considering platform constraints.
  /// On mobile, uses the native platform player (ExoPlayer on Android, AVPlayer on iOS).
  ReturnFeedBackend _resolveBackendForPlatform(
    ReturnFeedBackend configured,
    String url,
  ) {
    if (configured == ReturnFeedBackend.whep ||
        (configured == ReturnFeedBackend.auto && url.startsWith('http'))) {
      return ReturnFeedBackend.whep;
    }
    if (Platform.isAndroid || Platform.isIOS) {
      log('[ReturnFeedController] Mobile platform: using SRT platform player');
      return ReturnFeedBackend.srtPlatform;
    }
    return _resolveBackend(configured);
  }

  Future<void> _teardownPlayer() async {
    _autoFallbackTimer?.cancel();
    final sub = _stateSub;
    _stateSub = null;
    final old = _player;
    _player = null;
    if (sub != null) {
      try {
        await sub.cancel();
      } catch (_) {}
    }
    if (old != null) {
      try {
        await old.dispose().timeout(const Duration(seconds: 2));
      } catch (e) {
        log('[ReturnFeedController] player dispose failed: $e');
      }
    }
  }
}

final returnFeedControllerProvider =
    NotifierProvider<ReturnFeedController, ReturnFeedUiState>(
      ReturnFeedController.new,
    );
