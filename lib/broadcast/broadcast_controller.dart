import 'dart:async';

import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:station_broadcast/station_broadcast.dart';
import 'package:wakelock_plus/wakelock_plus.dart';
import '../models/camera_settings.dart';
import '../models/destination_preset.dart';
import '../models/encoder_settings.dart';
import '../models/recording_settings.dart';
import '../utils/log.dart';
import 'providers.dart';

class BroadcastUiState {
  const BroadcastUiState({
    this.connection = BroadcastConnectionState.idle,
    this.initialized = false,
    this.muted = false,
    this.torchOn = false,
    this.zoom = 1.0,
    this.maxZoom = 1.0,
    this.cameraAspectRatio = 16 / 9,
    this.liveSince,
    this.isRecording = false,
    this.errorMessage,
    this.activePreset,
    this.reconnectAttempt = 0,
    this.showFrameGuides = true,
    this.showHistogram = false,
  });

  final BroadcastConnectionState connection;
  final bool initialized;
  final bool muted;
  final bool torchOn;
  final double zoom;
  final double maxZoom;
  final double cameraAspectRatio;
  final DateTime? liveSince;
  final bool isRecording;
  final String? errorMessage;
  final DestinationPreset? activePreset;
  final int reconnectAttempt;
  final bool showFrameGuides;
  final bool showHistogram;

  bool get isLive => connection == BroadcastConnectionState.live;
  bool get isBusy =>
      connection == BroadcastConnectionState.connecting ||
      connection == BroadcastConnectionState.reconnecting;

  BroadcastUiState copyWith({
    BroadcastConnectionState? connection,
    bool? initialized,
    bool? muted,
    bool? torchOn,
    double? zoom,
    double? maxZoom,
    double? cameraAspectRatio,
    DateTime? liveSince,
    bool clearLiveSince = false,
    bool? isRecording,
    String? errorMessage,
    bool clearError = false,
    DestinationPreset? activePreset,
    int? reconnectAttempt,
    bool? showFrameGuides,
    bool? showHistogram,
  }) => BroadcastUiState(
    connection: connection ?? this.connection,
    initialized: initialized ?? this.initialized,
    muted: muted ?? this.muted,
    torchOn: torchOn ?? this.torchOn,
    zoom: zoom ?? this.zoom,
    maxZoom: maxZoom ?? this.maxZoom,
    cameraAspectRatio: cameraAspectRatio ?? this.cameraAspectRatio,
    liveSince: clearLiveSince ? null : (liveSince ?? this.liveSince),
    isRecording: isRecording ?? this.isRecording,
    errorMessage: clearError ? null : (errorMessage ?? this.errorMessage),
    activePreset: activePreset ?? this.activePreset,
    reconnectAttempt: reconnectAttempt ?? this.reconnectAttempt,
    showFrameGuides: showFrameGuides ?? this.showFrameGuides,
    showHistogram: showHistogram ?? this.showHistogram,
  );
}

/// Orchestrates the native engine: lifecycle, camera controls and
/// reconnect-with-backoff when the link drops mid-broadcast.
class BroadcastController extends Notifier<BroadcastUiState> {
  static const _maxReconnectAttempts = 5;

  StreamSubscription<BroadcastEvent>? _eventSub;
  bool _wantLive = false;
  bool _stopping = false;
  bool _goingLive = false;
  EncoderSettings? _initializedEncoder;

  StationBroadcast get _plugin => ref.read(broadcastPluginProvider);

  @override
  BroadcastUiState build() {
    _eventSub?.cancel();
    _eventSub = _plugin.events.listen(_onEngineEvent);

    ref.onDispose(() {
      _eventSub?.cancel();
      _plugin.dispose();
    });
    return const BroadcastUiState();
  }

  Future<void> initialize(EncoderSettings encoder) async {
    await _plugin.initializeWithRecording(
      encoder.toEncoderConfig(),
      recordingEnabled: encoder.recording.enabled,
      recordingResolution: encoder.recording.resolution.name,
      recordingBitrateBps: encoder.recording.bitrateBps,
      recordingFps: encoder.recording.fps.value,
      recordingCodec: encoder.recording.codec.name,
    );
    await _plugin.setMirrorFrontCamera(encoder.mirrorFrontCamera);
    _initializedEncoder = encoder;
    state = state.copyWith(initialized: true);

    // Initialize Camera2Manager for preview-time camera settings
    try {
      await _plugin.camera2InitializeManager();
      final camera = await ref.read(cameraSettingsProvider.future);
      await applyCameraSettings(camera);
    } catch (_) {
      // Camera2 not available on this device/platform
    }

    final maxZoom = await _plugin.getMaxZoom();
    double aspectRatio = 16 / 9;
    try {
      final resolution = await _plugin.getCameraResolution();
      log('[BroadcastController] getCameraResolution result: $resolution');
      if (resolution != null && resolution['aspectRatio'] is num) {
        aspectRatio = (resolution['aspectRatio'] as num).toDouble();
        log('[BroadcastController] Using aspect ratio: $aspectRatio');
      } else {
        log(
          '[BroadcastController] No valid aspectRatio in resolution, using default',
        );
      }
    } catch (e) {
      log('[BroadcastController] getCameraResolution failed: $e');
    }
    await WakelockPlus.enable();
    state = state.copyWith(maxZoom: maxZoom, cameraAspectRatio: aspectRatio);
  }

  bool _encoderConfigChanged(EncoderSettings a, EncoderSettings b) =>
      a.resolution != b.resolution ||
      a.fps != b.fps ||
      a.videoBitrateBps != b.videoBitrateBps ||
      a.audioBitrateBps != b.audioBitrateBps ||
      a.codec != b.codec ||
      a.mirrorFrontCamera != b.mirrorFrontCamera ||
      a.recording.enabled != b.recording.enabled ||
      a.recording.resolution != b.recording.resolution ||
      a.recording.bitrateBps != b.recording.bitrateBps ||
      a.recording.fps != b.recording.fps ||
      a.recording.codec != b.recording.codec;

  /// Releases camera, encoders, and foreground service when leaving the TV page.
  Future<void> releaseEngine() async {
    _wantLive = false;
    try {
      await _plugin.dispose();
    } catch (_) {}
    try {
      await WakelockPlus.disable();
    } catch (_) {}
    state = state.copyWith(
      initialized: false,
      connection: BroadcastConnectionState.idle,
      clearLiveSince: true,
      reconnectAttempt: 0,
      isRecording: false,
      torchOn: false,
    );
  }

  Future<void> goLive(DestinationPreset preset) async {
    if (_stopping || _goingLive || state.isLive || state.isBusy) return;
    _goingLive = true;
    _wantLive = true;
    // Give immediate UI feedback before waiting on encoder/remote settings.
    state = state.copyWith(
      connection: BroadcastConnectionState.connecting,
      activePreset: preset,
      clearError: true,
      reconnectAttempt: 0,
    );
    final encoder = await ref.read(encoderSettingsProvider.future);
    try {
      final currentEncoder = _initializedEncoder;
      if (currentEncoder == null ||
          _encoderConfigChanged(currentEncoder, encoder)) {
        await initialize(encoder);
      }
      state = state.copyWith(
        activePreset: preset,
        clearError: true,
        reconnectAttempt: 0,
        isRecording: encoder.recording.enabled,
      );
      await _plugin.startStreamWithRecording(
        preset.toDestinationConfig(),
        recordingEnabled: encoder.recording.enabled,
      );
    } catch (e) {
      _wantLive = false;
      // Keep recording active even if streaming fails
      final errorMessage = _getUserFriendlyErrorMessage(e.toString());
      state = state.copyWith(
        connection: BroadcastConnectionState.failed,
        errorMessage: errorMessage,
        // Don't stop recording if stream fails - user can continue recording locally
        isRecording: encoder.recording.enabled,
      );
    } finally {
      _goingLive = false;
    }
  }

  Future<void> remoteGoLive() async {
    if (_stopping || _goingLive || state.isLive || state.isBusy) return;
    List<DestinationPreset>? presets = ref.read(presetsProvider).valueOrNull;
    if (presets == null || presets.isEmpty) {
      try {
        presets = await ref.read(presetsProvider.future);
      } catch (_) {}
    }
    final list = presets ?? const <DestinationPreset>[];
    if (list.isEmpty) {
      state = state.copyWith(
        connection: BroadcastConnectionState.failed,
        errorMessage: 'Remote Go Live: no destination preset configured',
      );
      return;
    }
    final preset = list.firstWhere(
      (p) => p.isDefault,
      orElse: () => list.first,
    );
    await goLive(preset);
  }

  Future<void> stop() async {
    if (_stopping) return;
    _stopping = true;
    _wantLive = false;
    // Make STOP responsive immediately; the native stop can take a few seconds.
    state = state.copyWith(
      connection: BroadcastConnectionState.stopped,
      clearLiveSince: true,
      reconnectAttempt: 0,
      isRecording: false,
    );
    try {
      await _plugin.stopStream().timeout(const Duration(seconds: 8));
    } catch (e) {
      log('[BroadcastController] stopStream failed or timed out: $e');
    } finally {
      _stopping = false;
      state = state.copyWith(
        connection: BroadcastConnectionState.stopped,
        clearLiveSince: true,
        reconnectAttempt: 0,
        isRecording: false,
      );
      // Prewarm a fresh SRTLA group/links for the next GO LIVE instead of
      // reusing the just-stopped registration.
      final preset = state.activePreset;
      if (preset != null &&
          preset.protocol == BroadcastProtocol.srt &&
          preset.bonding) {
        unawaited(
          _plugin.prepareBonding(preset.toDestinationConfig()).catchError((e) {
            log('[BroadcastController] prewarm after stop failed: $e');
          }),
        );
      }
    }
  }

  void toggleFrameGuides() =>
      state = state.copyWith(showFrameGuides: !state.showFrameGuides);
  void toggleHistogram() =>
      state = state.copyWith(showHistogram: !state.showHistogram);

  Future<void> switchCamera() async {
    await _plugin.switchCamera();
    // Torch resets when the camera flips; zoom range differs per camera.
    final maxZoom = await _plugin.getMaxZoom();
    state = state.copyWith(torchOn: false, zoom: 1.0, maxZoom: maxZoom);
    // Apply mirror setting for front camera
    final encoder = await ref.read(encoderSettingsProvider.future);
    await _plugin.setMirrorFrontCamera(encoder.mirrorFrontCamera);
  }

  Future<void> toggleTorch() async {
    final next = !state.torchOn;
    await _plugin.setTorch(next);
    state = state.copyWith(torchOn: next);
  }

  Future<void> setZoom(double ratio) async {
    final clamped = ratio.clamp(0.5, state.maxZoom);
    await _plugin.setZoom(clamped);
    state = state.copyWith(zoom: clamped);
    // Keep saved camera zoom in sync so later settings edits don't snap back to 1x.
    try {
      final camera = ref.read(cameraSettingsProvider).valueOrNull;
      if (camera != null && (camera.zoom - clamped).abs() > 0.001) {
        await ref.read(cameraSettingsProvider.notifier).saveZoomOnly(clamped);
      }
    } catch (_) {}
  }

  Future<void> toggleMute() async {
    final next = !state.muted;
    await _plugin.setMuted(next);
    state = state.copyWith(muted: next);
  }

  Future<void> selectAudioDevice(String id) => _plugin.selectAudioDevice(id);

  Future<List<BroadcastAudioDevice>> getAudioDevices() =>
      _plugin.getAudioDevices();

  // Camera2 control methods
  Future<void> _applyCameraSetting(
    String name,
    Future<void> Function() action,
  ) async {
    try {
      await action();
    } catch (e) {
      log('[BroadcastController] $name failed: $e');
    }
  }

  Future<void> applyCameraSettings(CameraSettings camera) async {
    log(
      '[BroadcastController] applyCameraSettings: zoom=${camera.zoom}, EIS=${camera.videoStabilization}',
    );
    await _applyCameraSetting(
      'zoom',
      () => _plugin.camera2SetZoom(camera.zoom),
    );
    await _applyCameraSetting(
      'focus',
      () => _plugin.camera2SetFocusMode(camera.focusMode.name),
    );
    await _applyCameraSetting(
      'exposure',
      () => _plugin.camera2SetExposureCompensation(camera.exposureCompensation),
    );
    await _applyCameraSetting(
      'whiteBalance',
      () => _plugin.camera2SetWhiteBalance(camera.whiteBalance.name),
    );
    await _applyCameraSetting(
      'iso',
      () => _plugin.camera2SetIsoSensitivity(camera.isoSensitivity),
    );
    await _applyCameraSetting(
      'flash',
      () => _plugin.camera2SetFlashMode(camera.flashMode.name),
    );
    await _applyCameraSetting(
      'stabilization',
      () => _plugin.camera2SetVideoStabilization(camera.videoStabilization),
    );
  }

  Future<void> setCameraZoom(double ratio) => setZoom(ratio);

  Future<void> setVideoStabilizationOnly(bool enabled) async {
    await _plugin.camera2SetVideoStabilization(enabled);
  }

  Future<void> setCameraFocusMode(FocusMode mode) async {
    await _plugin.camera2SetFocusMode(mode.name);
  }

  Future<void> setCameraExposure(int ev) async {
    await _plugin.camera2SetExposureCompensation(ev);
  }

  Future<void> setCameraWhiteBalance(WhiteBalanceMode mode) async {
    await _plugin.camera2SetWhiteBalance(mode.name);
  }

  Future<void> setCameraIso(int iso) async {
    await _plugin.camera2SetIsoSensitivity(iso);
  }

  Future<void> setCameraVideoStabilization(bool enabled) async {
    await _plugin.camera2SetVideoStabilization(enabled);
  }

  Future<void> setCameraFlashMode(FlashMode mode) async {
    await _plugin.camera2SetFlashMode(mode.name);
  }

  Future<Map<String, dynamic>> getCameraCapabilities() =>
      _plugin.camera2GetCapabilities();

  Future<void> setFocusPoint(double x, double y) async {
    try {
      await _plugin.camera2SetFocusPoint(x, y);
    } catch (e) {
      log('[BroadcastController] setFocusPoint failed: $e');
    }
  }

  Future<void> resetFocus() async {
    try {
      await _plugin.camera2ResetFocus();
    } catch (e) {
      log('[BroadcastController] resetFocus failed: $e');
    }
  }

  void _onEngineEvent(BroadcastEvent event) {
    switch (event.state) {
      case BroadcastConnectionState.live:
        state = state.copyWith(
          connection: BroadcastConnectionState.live,
          liveSince: state.liveSince ?? DateTime.now(),
          clearError: true,
          reconnectAttempt: 0,
        );
      case BroadcastConnectionState.connecting:
        state = state.copyWith(connection: BroadcastConnectionState.connecting);
      case BroadcastConnectionState.failed:
        if (_wantLive) {
          _attemptReconnect(event.message);
        } else {
          state = state.copyWith(
            connection: BroadcastConnectionState.failed,
            errorMessage: event.message,
            clearLiveSince: true,
            isRecording: false,
          );
        }
      case BroadcastConnectionState.stopped:
        if (!_wantLive) {
          state = state.copyWith(
            connection: BroadcastConnectionState.stopped,
            clearLiveSince: true,
            isRecording: false,
          );
        }
      case BroadcastConnectionState.reconnecting:
      case BroadcastConnectionState.idle:
        state = state.copyWith(connection: event.state);
    }
  }

  String _getUserFriendlyErrorMessage(String technicalError) {
    // Convert technical errors to user-friendly messages
    final errorLower = technicalError.toLowerCase();

    if (errorLower.contains('connection') ||
        errorLower.contains('timeout') ||
        errorLower.contains('network') ||
        errorLower.contains('srthaishinkit') ||
        errorLower.contains('rtmp')) {
      return 'Offline - Check your connection or server';
    } else if (errorLower.contains('permission') ||
        errorLower.contains('denied')) {
      return 'Permission denied - Check camera/microphone access';
    } else if (errorLower.contains('camera') || errorLower.contains('mic')) {
      return 'Camera or microphone not available';
    } else {
      return 'Connection failed - Try again';
    }
  }

  Future<void> _attemptReconnect(String? reason) async {
    final preset = state.activePreset;
    if (preset == null) return;
    final attempt = state.reconnectAttempt + 1;
    if (attempt > _maxReconnectAttempts) {
      _wantLive = false;
      state = state.copyWith(
        connection: BroadcastConnectionState.failed,
        errorMessage: reason ?? 'Connection lost',
        clearLiveSince: true,
        isRecording: false,
      );
      return;
    }
    state = state.copyWith(
      connection: BroadcastConnectionState.reconnecting,
      reconnectAttempt: attempt,
      errorMessage: _getUserFriendlyErrorMessage(reason ?? ''),
    );
    // go-irl keeps a stale SRT publisher for ~15-20s; allow the retry
    // sequence to span that cleanup window before giving up.
    const delays = [3, 6, 9, 12, 15];
    await Future<void>.delayed(
      Duration(seconds: delays[(attempt - 1).clamp(0, delays.length - 1)]),
    );
    if (!_wantLive) return;
    try {
      await _plugin.startStream(preset.toDestinationConfig());
    } catch (e) {
      // The failed event from the engine re-enters this path for the
      // next attempt; nothing to do here.
    }
  }
}
