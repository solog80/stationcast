import 'dart:async';

import 'package:flutter/foundation.dart'
    show TargetPlatform, defaultTargetPlatform;
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:permission_handler/permission_handler.dart';
import 'package:station_broadcast/station_broadcast.dart';

import '../broadcast/broadcast_controller.dart';
import '../broadcast/providers.dart';
import '../broadcast/remote_control.dart';
import '../models/destination_preset.dart';
import '../return_feed/return_feed_controller.dart';
import '../talkback/talkback_controller.dart';
import '../theme/control_room_theme.dart';
import '../utils/log.dart';
import 'settings_screen.dart';
import 'widgets/audio_meter.dart';
import 'widgets/camera_controls_strip.dart';
import 'widgets/control_bar.dart';
import 'widgets/frame_guides_overlay.dart';
import 'widgets/histogram_overlay.dart';
import 'widgets/floating_return_feed.dart';
import 'widgets/bonding_stats_overlay.dart';
import 'widgets/on_air_indicator.dart';
import 'widgets/talkback_indicator.dart';

// Static camera instance created once and never recreated

/// Last system-UI mode we applied, so we only hit the platform channel on change.
SystemUiMode? _lastSystemUiMode;

class BroadcastScreen extends ConsumerStatefulWidget {
  const BroadcastScreen({super.key, this.onSwitchToRadio});

  /// Optional handler to switch to the Radio/SIP page (shown as a chrome toggle).
  final VoidCallback? onSwitchToRadio;

  @override
  ConsumerState<BroadcastScreen> createState() => _BroadcastScreenState();
}

class _BroadcastScreenState extends ConsumerState<BroadcastScreen>
    with WidgetsBindingObserver {
  bool _permissionsDenied = false;
  bool _chromeVisible = true;
  bool _cameraSettingsOpen = false;
  bool _oledDimmed = false;
  Timer? _chromeTimer;
  Timer? _inactivityTimer;

  @override
  void initState() {
    super.initState();
    WidgetsBinding.instance.addPostFrameCallback((_) => _setUp());
    WidgetsBinding.instance.addObserver(this);
  }

  @override
  void dispose() {
    WidgetsBinding.instance.removeObserver(this);
    _chromeTimer?.cancel();
    _inactivityTimer?.cancel();
    SystemChrome.setEnabledSystemUIMode(SystemUiMode.edgeToEdge);
    super.dispose();
  }

  Future<void> _handleSwitchToRadio() async {
    _chromeTimer?.cancel();
    _inactivityTimer?.cancel();
    try {
      await ref.read(returnFeedControllerProvider.notifier).hide();
    } catch (_) {}
    try {
      await ref.read(talkbackControllerProvider.notifier).stop();
    } catch (_) {}
    await ref.read(broadcastControllerProvider.notifier).releaseEngine();
    widget.onSwitchToRadio?.call();
  }

  @override
  void didChangeAppLifecycleState(AppLifecycleState state) {
    // Camera stays active for streaming; dim overlay saves OLED power
  }

  void _prewarmBonding(List<DestinationPreset> presets) {
    if (presets.isEmpty) return;
    DestinationPreset? def;
    for (final p in presets) {
      if (p.isDefault) {
        def = p;
        break;
      }
    }
    def ??= presets.length == 1 ? presets.first : null;
    if (def == null || def.protocol != BroadcastProtocol.srt || !def.bonding) {
      return;
    }
    unawaited(
      ref
          .read(broadcastPluginProvider)
          .prepareBonding(def.toDestinationConfig())
          .catchError((Object e) {
            log('[BroadcastScreen] SRTLA prewarm failed: $e');
          }),
    );
  }

  Future<void> _setUp() async {
    final statuses = await [Permission.camera, Permission.microphone].request();
    final granted = statuses.values.every((s) => s.isGranted);
    if (!granted) {
      setState(() => _permissionsDenied = true);
      return;
    }
    // Warm destination presets while the camera initializes so the first
    // GO LIVE tap doesn't wait on the BFF/network fetch.
    unawaited(
      ref.read(presetsProvider.future).then((presets) {
        if (!mounted) return;
        _prewarmBonding(presets);
      }),
    );
    final encoder = await ref.read(encoderSettingsProvider.future);
    await ref.read(broadcastControllerProvider.notifier).initialize(encoder);
    _restartChromeTimer();
    _resetInactivityTimer();
  }

  void _restartChromeTimer() {
    _chromeTimer?.cancel();
  }

  void _resetInactivityTimer() {
    _inactivityTimer?.cancel();
    if (_oledDimmed && mounted) {
      setState(() => _oledDimmed = false);
    }
    final isLive = ref.read(broadcastControllerProvider).isLive;
    final encoder = ref.read(encoderSettingsProvider).valueOrNull;
    if (!isLive && (encoder?.oledPowerSaverEnabled ?? true)) {
      final timeout = encoder?.oledPowerSaverTimeoutSeconds ?? 15;
      _inactivityTimer = Timer(Duration(seconds: timeout), () {
        if (mounted && !ref.read(broadcastControllerProvider).isLive) {
          setState(() => _oledDimmed = true);
        }
      });
    }
  }

  void _onScreenTap() {
    setState(() => _chromeVisible = true);
    _restartChromeTimer();
    _resetInactivityTimer();
  }

  Future<void> _goLive() async {
    final cached = ref.read(presetsProvider).valueOrNull;
    final presets = (cached != null && cached.isNotEmpty)
        ? cached
        : await ref.read(presetsProvider.future);
    if (!mounted) return;
    if (presets.isEmpty) {
      ScaffoldMessenger.of(context).showSnackBar(
        const SnackBar(
          content: Text('Add a destination preset in settings first'),
        ),
      );
      _openSettings();
      return;
    }
    DestinationPreset? defaultPreset;
    for (final p in presets) {
      if (p.isDefault) {
        defaultPreset = p;
        break;
      }
    }
    final preset =
        defaultPreset ??
        (presets.length == 1 ? presets.first : await _pickPreset(presets));
    if (preset == null) return;
    await ref.read(broadcastControllerProvider.notifier).goLive(preset);
    final feedConfig = await ref.read(returnFeedConfigProvider.future);
    if (feedConfig.autoplayOnLive && feedConfig.url.isNotEmpty) {
      await ref.read(returnFeedControllerProvider.notifier).show();
    }
  }

  Future<DestinationPreset?> _pickPreset(List<DestinationPreset> presets) {
    return showModalBottomSheet<DestinationPreset>(
      context: context,
      backgroundColor: ControlRoomColors.surface,
      builder: (context) => SafeArea(
        child: ListView(
          shrinkWrap: true,
          children: [
            const Padding(
              padding: EdgeInsets.all(16),
              child: Text(
                'Send to',
                style: TextStyle(fontWeight: FontWeight.w700),
              ),
            ),
            for (final preset in presets)
              ListTile(
                title: Row(
                  children: [
                    Text(preset.name),
                    if (preset.isDefault) ...[
                      const SizedBox(width: 8),
                      Container(
                        padding: const EdgeInsets.symmetric(
                          horizontal: 6,
                          vertical: 2,
                        ),
                        decoration: BoxDecoration(
                          color: Colors.amber.withOpacity(0.2),
                          borderRadius: BorderRadius.circular(4),
                        ),
                        child: const Text(
                          'DEFAULT',
                          style: TextStyle(
                            color: Colors.amber,
                            fontSize: 10,
                            fontWeight: FontWeight.bold,
                          ),
                        ),
                      ),
                    ],
                  ],
                ),
                subtitle: Text(
                  '${preset.protocol.name.toUpperCase()} · ${preset.displayTarget}',
                  style: const TextStyle(
                    color: ControlRoomColors.textSecondary,
                  ),
                ),
                leading: Icon(
                  preset.protocol == BroadcastProtocol.webrtc
                      ? Icons.wifi_tethering
                      : preset.protocol == BroadcastProtocol.rtmp
                      ? Icons.live_tv
                      : Icons.cell_tower,
                  color: preset.isDefault ? Colors.amber : null,
                ),
                trailing: IconButton(
                  icon: Icon(
                    preset.isDefault ? Icons.star : Icons.star_border,
                    color: preset.isDefault ? Colors.amber : Colors.white38,
                  ),
                  onPressed: () {
                    ref.read(presetsProvider.notifier).setDefault(preset.id);
                  },
                ),
                onTap: () => Navigator.of(context).pop(preset),
              ),
          ],
        ),
      ),
    );
  }

  void _openSettings() {
    Navigator.of(
      context,
    ).push(MaterialPageRoute<void>(builder: (_) => const SettingsScreen()));
  }

  @override
  Widget build(BuildContext context) {
    ref.listen(presetsProvider, (_, next) {
      final list = next.valueOrNull;
      if (list != null) _prewarmBonding(list);
    });

    final state = ref.watch(broadcastControllerProvider);
    final feedState = ref.watch(returnFeedControllerProvider);
    ref.watch(remoteBroadcastControlProvider);

    // Auto-start/stop talkback when going live
    ref.watch(talkbackAutoProvider);

    if (_permissionsDenied) {
      return Scaffold(
        body: Center(
          child: Column(
            mainAxisSize: MainAxisSize.min,
            children: [
              const Icon(
                Icons.videocam_off,
                size: 48,
                color: ControlRoomColors.amber,
              ),
              const SizedBox(height: 12),
              const Text(
                'Camera and microphone access is required to broadcast.',
              ),
              const SizedBox(height: 12),
              FilledButton(
                onPressed: openAppSettings,
                child: const Text('Open system settings'),
              ),
            ],
          ),
        ),
      );
    }

    return Scaffold(
      backgroundColor: Colors.black,
      body: GestureDetector(
        behavior: HitTestBehavior.translucent,
        onTap: _onScreenTap,
        child: _BroadcastLayout(
          state: state,
          feedState: feedState,
          chromeVisible: _chromeVisible,
          oledDimmed: _oledDimmed,
          cameraSettingsOpen: _cameraSettingsOpen,
          onCameraSettingsToggle: () =>
              setState(() => _cameraSettingsOpen = !_cameraSettingsOpen),
          onGoLive: _goLive,
          onOpenSettings: _openSettings,
          onSwitchToRadio: widget.onSwitchToRadio != null
              ? _handleSwitchToRadio
              : null,
        ),
      ),
    );
  }
}

class _BroadcastLayout extends ConsumerWidget {
  final BroadcastUiState state;
  final ReturnFeedUiState feedState;
  final bool chromeVisible;
  final bool oledDimmed;
  final bool cameraSettingsOpen;
  final VoidCallback onCameraSettingsToggle;
  final VoidCallback onGoLive;
  final VoidCallback onOpenSettings;
  final VoidCallback? onSwitchToRadio;

  const _BroadcastLayout({
    required this.state,
    required this.feedState,
    required this.chromeVisible,
    required this.oledDimmed,
    required this.cameraSettingsOpen,
    required this.onCameraSettingsToggle,
    required this.onGoLive,
    required this.onOpenSettings,
    required this.onSwitchToRadio,
  });

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final orientation = MediaQuery.of(context).orientation;

    // Auto-hide system UI in landscape for immersive camera view.
    // Only touch the platform channel when the mode actually changes (previously
    // ran on every rebuild, i.e. ~20x/s from audio-level stats).
    final uiMode = orientation == Orientation.landscape
        ? SystemUiMode.immersiveSticky
        : SystemUiMode.edgeToEdge;
    if (_lastSystemUiMode != uiMode) {
      _lastSystemUiMode = uiMode;
      SystemChrome.setEnabledSystemUIMode(uiMode);
    }

    return Stack(
      fit: StackFit.expand,
      children: [
        // Camera preview layer - stays fixed, never rotates
        if (state.initialized)
          const _CameraLayer()
        else
          const Center(child: CircularProgressIndicator()),

        // UI overlays - rotate with device orientation (like Larix)
        OrientationBuilder(
          builder: (context, orientation) {
            return Stack(
              fit: StackFit.expand,
              children: [
                // Overlays layer - rebuilds independently
                _OverlaysLayer(
                  chromeVisible: chromeVisible,
                  oledDimmed: oledDimmed,
                  cameraSettingsOpen: cameraSettingsOpen,
                  onCameraSettingsToggle: onCameraSettingsToggle,
                  state: state,
                  feedState: feedState,
                  onGoLive: onGoLive,
                  onOpenSettings: onOpenSettings,
                  onSwitchToRadio: onSwitchToRadio,
                ),

                // Floating return feed - separate from main layout
                _FloatingFeedLayer(),

                // Rotation transition overlay to mask native re-renders
                const _RotationTransitionMask(),
              ],
            );
          },
        ),
      ],
    );
  }
}

class _ChromeOverlay extends ConsumerWidget {
  final bool visible;
  final bool cameraSettingsOpen;
  final VoidCallback onCameraSettingsToggle;
  final BroadcastUiState state;
  final ReturnFeedUiState feedState;
  final VoidCallback onGoLive;
  final VoidCallback onOpenSettings;
  final VoidCallback? onSwitchToRadio;

  const _ChromeOverlay({
    required this.visible,
    required this.cameraSettingsOpen,
    required this.onCameraSettingsToggle,
    required this.state,
    required this.feedState,
    required this.onGoLive,
    required this.onOpenSettings,
    required this.onSwitchToRadio,
  });

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    if (!visible) return const SizedBox.shrink();

    return RepaintBoundary(
      child: SafeArea(
        child: Padding(
          padding: const EdgeInsets.all(12),
          child: Column(
            children: [
              // Top bar — always visible
              Row(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  OnAirIndicator(
                    connection: state.connection,
                    liveSince: state.liveSince,
                    reconnectAttempt: state.reconnectAttempt,
                    isRecording: state.isRecording,
                  ),
                  const SizedBox(width: 10),
                  const TalkbackIndicator(),
                  const Spacer(),
                  if (onSwitchToRadio != null) ...[
                    _SleekIconButton(
                      icon: Icons.radio,
                      active: false,
                      tooltip: 'Radio',
                      onPressed: onSwitchToRadio,
                    ),
                    const SizedBox(width: 6),
                  ],
                  _SleekIconButton(
                    icon: Icons.picture_in_picture_alt,
                    active: feedState.visible,
                    tooltip: 'Return feed',
                    onPressed: () {
                      final ctrl = ref.read(
                        returnFeedControllerProvider.notifier,
                      );
                      feedState.visible ? ctrl.hide() : ctrl.show();
                    },
                  ),
                  const SizedBox(width: 6),
                  _SleekIconButton(
                    icon: Icons.settings,
                    active: !state.isLive,
                    tooltip: 'Settings',
                    onPressed: state.isLive ? null : onOpenSettings,
                  ),
                ],
              ),
              const SizedBox(height: 6),
              const Align(
                alignment: Alignment.centerRight,
                child: BondingStatsOverlay(),
              ),
              const Spacer(),
              // Zoom pills
              const ZoomPills(),
              const SizedBox(height: 6),
              // Controls
              FittedBox(
                fit: BoxFit.scaleDown,
                child: ControlBar(
                  onGoLive: onGoLive,
                  onCameraSettingsPressed: onCameraSettingsToggle,
                  cameraSettingsActive: cameraSettingsOpen,
                ),
              ),
              // Metadata row — only when live, below controls
              if (state.isLive) ...[
                const SizedBox(height: 8),
                const _StatsReadout(),
              ],
            ],
          ),
        ),
      ),
    );
  }
}

class _MetaChip extends StatelessWidget {
  final IconData icon;
  final String label;
  const _MetaChip({required this.icon, required this.label});

  @override
  Widget build(BuildContext context) {
    return Container(
      padding: const EdgeInsets.symmetric(horizontal: 8, vertical: 4),
      decoration: BoxDecoration(
        color: Colors.black54,
        borderRadius: BorderRadius.circular(6),
      ),
      child: Row(
        mainAxisSize: MainAxisSize.min,
        children: [
          Icon(icon, size: 12, color: ControlRoomColors.amber),
          const SizedBox(width: 4),
          Text(label, style: const TextStyle(fontSize: 11)),
        ],
      ),
    );
  }
}

/// Live numeric readout (bitrate / RTT / drops). Watches only those fields via
/// select() so the fast audio-level stats don't rebuild it.
class _StatsReadout extends ConsumerWidget {
  const _StatsReadout();

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final stat = ref.watch(
      statsProvider.select((a) {
        final s = a.valueOrNull;
        if (s == null) return null;
        return (s.bitrateBps, s.rttMs, s.packetsDropped);
      }),
    );
    if (stat == null) return const SizedBox.shrink();
    return Row(
      mainAxisAlignment: MainAxisAlignment.center,
      children: [
        _MetaChip(
          icon: Icons.arrow_upward,
          label: '${(stat.$1 / 1000000).toStringAsFixed(1)} Mbps',
        ),
        const SizedBox(width: 8),
        _MetaChip(icon: Icons.speed, label: '${stat.$2.toStringAsFixed(0)} ms'),
        const SizedBox(width: 8),
        _MetaChip(icon: Icons.warning_amber, label: '${stat.$3} drop'),
      ],
    );
  }
}

/// VU meter. Listens to audio-level updates without rebuilding: levels are
/// pushed into a ValueNotifier so the meter repaints a single CustomPaint
/// (30 Hz) instead of scheduling widget rebuilds/vsync frames on every update.
class _AudioMeterFeed extends ConsumerStatefulWidget {
  const _AudioMeterFeed();

  @override
  ConsumerState<_AudioMeterFeed> createState() => _AudioMeterFeedState();
}

class _AudioMeterFeedState extends ConsumerState<_AudioMeterFeed> {
  final _levels = ValueNotifier<List<double>>(const [-60.0, -60.0]);

  @override
  void dispose() {
    _levels.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    ref.listen<List<double>?>(
      statsProvider.select((a) => a.valueOrNull?.audioLevelDb),
      (_, next) {
        if (next != null) _levels.value = next;
      },
    );
    return AudioMeter(levels: _levels);
  }
}

/// Android-only bridge: computes audio-meter ballistics in Dart (single shared
/// implementation with the iOS Flutter meter) and pushes bar fractions to the
/// thin native [AudioMeterView]. It never rebuilds or repaints Flutter widgets,
/// so the Flutter view stays idle during live streaming.
class _NativeAudioMeterBridge extends ConsumerStatefulWidget {
  const _NativeAudioMeterBridge();

  @override
  ConsumerState<_NativeAudioMeterBridge> createState() =>
      _NativeAudioMeterBridgeState();
}

class _NativeAudioMeterBridgeState
    extends ConsumerState<_NativeAudioMeterBridge> {
  static const _interval = Duration(milliseconds: 33);

  late final StationBroadcast _plugin;
  Timer? _ticker;
  DateTime _lastStep = DateTime.now();
  AudioMeterChannelState _left = const AudioMeterChannelState();
  AudioMeterChannelState _right = const AudioMeterChannelState();
  double _inL = AudioMeterBallistics.floorDb;
  double _inR = AudioMeterBallistics.floorDb;

  bool _lastVisible = false;
  double? _lastLF;
  double? _lastLP;
  double? _lastLPDb;
  double? _lastRF;
  double? _lastRP;
  double? _lastRPDb;
  int _ticks = 0;

  @override
  void initState() {
    super.initState();
    _plugin = ref.read(broadcastPluginProvider);
    _lastStep = DateTime.now();
    _ticker = Timer.periodic(_interval, (_) => _step());
  }

  @override
  void dispose() {
    _ticker?.cancel();
    _send(visible: false, force: true);
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    ref.listen<List<double>?>(
      statsProvider.select((a) => a.valueOrNull?.audioLevelDb),
      (_, next) {
        if (next == null || next.isEmpty) return;
        _inL = next[0];
        _inR = next.length > 1 ? next[1] : _inL;
      },
    );
    return const SizedBox.shrink();
  }

  void _step() {
    final now = DateTime.now();
    final dt = now.difference(_lastStep).inMicroseconds / 1000000.0;
    _lastStep = now;
    if (dt <= 0) return;
    _left = _left.step(_inL, dt);
    _right = _right.step(_inR, dt);
    // Re-sync once a second so a recreated platform view still becomes visible.
    _ticks++;
    final resync = _ticks >= 30;
    if (resync) _ticks = 0;
    _send(visible: true, force: resync);
  }

  static double _fraction(double db) =>
      ((db - AudioMeterBallistics.floorDb) /
              (-AudioMeterBallistics.floorDb))
          .clamp(0.0, 1.0);

  void _send({required bool visible, bool force = false}) {
    final lf = _fraction(_left.levelDb);
    final lp = _fraction(_left.peakDb);
    final lpd = _left.peakDb;
    final rf = _fraction(_right.levelDb);
    final rp = _fraction(_right.peakDb);
    final rpd = _right.peakDb;
    if (!force &&
        visible == _lastVisible &&
        lf == _lastLF &&
        lp == _lastLP &&
        lpd == _lastLPDb &&
        rf == _lastRF &&
        rp == _lastRP &&
        rpd == _lastRPDb) {
      return;
    }
    _lastVisible = visible;
    _lastLF = lf;
    _lastLP = lp;
    _lastLPDb = lpd;
    _lastRF = rf;
    _lastRP = rp;
    _lastRPDb = rpd;
    unawaited(
      _plugin
          .updateAudioMeter(
            visible: visible,
            leftLevelFraction: lf,
            leftPeakFraction: lp,
            leftPeakDb: lpd,
            rightLevelFraction: rf,
            rightPeakFraction: rp,
            rightPeakDb: rpd,
          )
          .catchError((Object _) {}),
    );
  }
}

class _SleekIconButton extends StatelessWidget {
  final IconData icon;
  final bool active;
  final String tooltip;
  final VoidCallback? onPressed;
  const _SleekIconButton({
    required this.icon,
    required this.active,
    required this.tooltip,
    required this.onPressed,
  });

  @override
  Widget build(BuildContext context) {
    final scale = (MediaQuery.sizeOf(context).shortestSide / 400).clamp(
      0.8,
      1.6,
    );
    final iconSize = (14 * scale).roundToDouble();
    final child = Container(
      decoration: BoxDecoration(
        color: Colors.black54,
        borderRadius: BorderRadius.circular(6),
      ),
      child: InkWell(
        borderRadius: BorderRadius.circular(6),
        onTap: onPressed,
        child: Padding(
          padding: EdgeInsets.symmetric(
            horizontal: 8 * scale,
            vertical: 4 * scale,
          ),
          child: Icon(
            icon,
            size: iconSize,
            color: active ? ControlRoomColors.amber : Colors.white54,
          ),
        ),
      ),
    );
    return tooltip.isEmpty ? child : Tooltip(message: tooltip, child: child);
  }
}

class _RotationTransitionMask extends StatefulWidget {
  const _RotationTransitionMask();

  @override
  State<_RotationTransitionMask> createState() =>
      _RotationTransitionMaskState();
}

class _RotationTransitionMaskState extends State<_RotationTransitionMask>
    with SingleTickerProviderStateMixin {
  late AnimationController _animController;
  late Animation<double> _fadeAnim;
  Orientation? _lastOrientation;

  @override
  void initState() {
    super.initState();
    _animController = AnimationController(
      duration: const Duration(milliseconds: 200),
      vsync: this,
    );
    _fadeAnim = Tween<double>(begin: 0, end: 1).animate(
      CurvedAnimation(parent: _animController, curve: Curves.easeInOut),
    );
  }

  @override
  void didChangeDependencies() {
    super.didChangeDependencies();
    final currentOrientation = MediaQuery.of(context).orientation;

    if (_lastOrientation != null && _lastOrientation != currentOrientation) {
      log('[RotationTransitionMask] orientation changed, masking blackout');
      _animController.forward(from: 0);
    }
    _lastOrientation = currentOrientation;
  }

  @override
  void dispose() {
    _animController.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    return AnimatedBuilder(
      animation: _fadeAnim,
      builder: (context, child) {
        final opacity = _fadeAnim.value;
        if (opacity == 0) return const SizedBox.shrink();
        return IgnorePointer(
          child: RepaintBoundary(
            child: Container(
              width: double.infinity,
              height: double.infinity,
              color: Colors.black.withValues(alpha: 0.25 * opacity),
            ),
          ),
        );
      },
    );
  }
}

class _FloatingFeedLayer extends StatelessWidget {
  const _FloatingFeedLayer();

  @override
  Widget build(BuildContext context) {
    return const FloatingReturnFeed();
  }
}

class _CameraLayer extends ConsumerStatefulWidget {
  const _CameraLayer();

  @override
  ConsumerState<_CameraLayer> createState() => _CameraLayerState();
}

class _CameraLayerState extends ConsumerState<_CameraLayer>
    with SingleTickerProviderStateMixin {
  AnimationController? _focusAnim;
  Offset? _focusPoint;
  Timer? _focusResetTimer;

  void _onTap(TapUpDetails details) {
    final box = context.findRenderObject() as RenderBox?;
    if (box == null) return;
    final localPos = box.globalToLocal(details.globalPosition);
    final containerSize = box.size;

    final orientation = MediaQuery.of(context).orientation;
    final cameraAspectRatio = ref
        .read(broadcastControllerProvider)
        .cameraAspectRatio;
    final displayAspectRatio = orientation == Orientation.portrait
        ? 1.0 / cameraAspectRatio
        : cameraAspectRatio;

    // Calculate active video rect fitted inside containerSize with displayAspectRatio
    final containerAspect = containerSize.width / containerSize.height;
    double videoW, videoH;
    if (containerAspect > displayAspectRatio) {
      videoH = containerSize.height;
      videoW = videoH * displayAspectRatio;
    } else {
      videoW = containerSize.width;
      videoH = videoW / displayAspectRatio;
    }
    final offsetX = (containerSize.width - videoW) / 2.0;
    final offsetY = (containerSize.height - videoH) / 2.0;

    // Ignore taps in letterbox / pillarbox padding outside active video
    if (localPos.dx < offsetX ||
        localPos.dx > offsetX + videoW ||
        localPos.dy < offsetY ||
        localPos.dy > offsetY + videoH) {
      return;
    }

    final x = ((localPos.dx - offsetX) / videoW).clamp(0.0, 1.0);
    final y = ((localPos.dy - offsetY) / videoH).clamp(0.0, 1.0);

    setState(() {
      _focusPoint = localPos;
      _focusAnim?.dispose();
      _focusAnim = AnimationController(
        vsync: this,
        duration: const Duration(milliseconds: 300),
      );
      _focusAnim!.addListener(() {
        if (mounted) setState(() {});
      });
      _focusAnim!.addStatusListener((s) {
        if (s == AnimationStatus.completed) setState(() => _focusPoint = null);
      });
      _focusAnim!.forward();
    });

    ref.read(broadcastControllerProvider.notifier).setFocusPoint(x, y);

    // Auto-reset focus back to continuous auto-focus after 6 seconds
    _focusResetTimer?.cancel();
    _focusResetTimer = Timer(const Duration(seconds: 6), () {
      if (mounted) {
        ref.read(broadcastControllerProvider.notifier).resetFocus();
      }
    });
  }

  @override
  void dispose() {
    _focusResetTimer?.cancel();
    _focusAnim?.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    final orientation = MediaQuery.of(context).orientation;
    final cameraAspectRatio = ref
        .watch(broadcastControllerProvider)
        .cameraAspectRatio;
    final displayAspectRatio = orientation == Orientation.portrait
        ? 1.0 / cameraAspectRatio
        : cameraAspectRatio;

    return RepaintBoundary(
      child: Stack(
        children: [
          Center(
            child: Container(
              color: Colors.black,
              child: AspectRatio(
                aspectRatio: displayAspectRatio,
                child: const NativeCameraPreview(key: ValueKey('camera')),
              ),
            ),
          ),
          // Frame guides
          if (ref.watch(broadcastControllerProvider).showFrameGuides)
            const Positioned.fill(
              child: IgnorePointer(child: FrameGuidesOverlay()),
            ),

          if (_focusPoint != null)
            Positioned(
              left: _focusPoint!.dx - 30,
              top: _focusPoint!.dy - 30,
              child: IgnorePointer(
                child: Container(
                  width: 60,
                  height: 60,
                  decoration: BoxDecoration(
                    border: Border.all(
                      color: ControlRoomColors.amber.withValues(
                        alpha: _focusAnim?.value ?? 1.0,
                      ),
                      width: 2,
                    ),
                    borderRadius: BorderRadius.circular(4),
                  ),
                ),
              ),
            ),

          // UIKit platform views consume touches on iOS, so keep the tap
          // detector above the preview instead of wrapping it.
          Positioned.fill(
            child: GestureDetector(
              behavior: HitTestBehavior.translucent,
              onTapUp: _onTap,
            ),
          ),
        ],
      ),
    );
  }
}

class _OverlaysLayer extends ConsumerWidget {
  final bool chromeVisible;
  final bool oledDimmed;
  final bool cameraSettingsOpen;
  final VoidCallback onCameraSettingsToggle;
  final BroadcastUiState state;
  final ReturnFeedUiState feedState;
  final VoidCallback onGoLive;
  final VoidCallback onOpenSettings;
  final VoidCallback? onSwitchToRadio;

  const _OverlaysLayer({
    required this.chromeVisible,
    required this.oledDimmed,
    required this.cameraSettingsOpen,
    required this.onCameraSettingsToggle,
    required this.state,
    required this.feedState,
    required this.onGoLive,
    required this.onOpenSettings,
    required this.onSwitchToRadio,
  });

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final size = MediaQuery.sizeOf(context);
    return Stack(
      fit: StackFit.expand,
      children: [
        // Chrome UI overlay
        _ChromeOverlay(
          visible: chromeVisible && !oledDimmed,
          state: state,
          feedState: feedState,
          cameraSettingsOpen: cameraSettingsOpen,
          onCameraSettingsToggle: onCameraSettingsToggle,
          onGoLive: onGoLive,
          onOpenSettings: onOpenSettings,
          onSwitchToRadio: onSwitchToRadio,
        ),

        // Camera controls strip — right edge in landscape
        if (chromeVisible &&
            !oledDimmed &&
            MediaQuery.of(context).orientation == Orientation.landscape)
          Positioned(
            right: 8,
            top: 80,
            child: SingleChildScrollView(child: CameraControlsStrip()),
          ),

        // Audio meter — on Android it is painted natively inside the camera
        // preview view (avoids continuous Flutter frames under HCPP); on iOS it
        // stays the shared Flutter widget.
        if (chromeVisible && !oledDimmed && state.isLive)
          Positioned(
            left: 12 + MediaQuery.paddingOf(context).left,
            top: 0,
            bottom: 0,
            child: RepaintBoundary(
              child: Center(
                child: defaultTargetPlatform == TargetPlatform.android
                    ? const _NativeAudioMeterBridge()
                    : const _AudioMeterFeed(),
              ),
            ),
          ),

        // Histogram — inside safe area guide bottom-right
        if (chromeVisible && !oledDimmed && state.showHistogram)
          Positioned(
            right: size.width * 0.12,
            bottom: size.height * 0.12,
            child: const RepaintBoundary(child: HistogramOverlay()),
          ),

        // Error message
        if (state.errorMessage != null &&
            state.connection == BroadcastConnectionState.failed)
          Positioned(
            left: 0,
            right: 0,
            bottom: 96,
            child: RepaintBoundary(
              child: Center(
                child: Container(
                  padding: const EdgeInsets.symmetric(
                    horizontal: 14,
                    vertical: 8,
                  ),
                  decoration: BoxDecoration(
                    color: ControlRoomColors.tallyRed.withValues(alpha: 0.9),
                    borderRadius: BorderRadius.circular(8),
                  ),
                  child: Text(
                    state.errorMessage!,
                    style: const TextStyle(fontSize: 12),
                  ),
                ),
              ),
            ),
          ),

        // Camera settings popup overlay
        if (cameraSettingsOpen && !oledDimmed)
          Positioned(
            right: 12,
            top: 80,
            width: 280,
            child: RepaintBoundary(
              child: Container(
                padding: const EdgeInsets.all(12),
                decoration: BoxDecoration(
                  color: Colors.black.withValues(alpha: 0.75),
                  borderRadius: BorderRadius.circular(12),
                  border: Border.all(
                    color: ControlRoomColors.amber.withValues(alpha: 0.3),
                    width: 1,
                  ),
                ),
                child: SingleChildScrollView(
                  child: Column(
                    mainAxisSize: MainAxisSize.min,
                    children: [
                      Row(
                        mainAxisAlignment: MainAxisAlignment.spaceBetween,
                        children: [
                          const Text(
                            'Camera Settings',
                            style: TextStyle(
                              fontWeight: FontWeight.w600,
                              fontSize: 14,
                            ),
                          ),
                          IconButton(
                            onPressed: onCameraSettingsToggle,
                            icon: const Icon(Icons.close, size: 18),
                            padding: EdgeInsets.zero,
                            constraints: const BoxConstraints(),
                          ),
                        ],
                      ),
                      const SizedBox(height: 8),
                      _CameraSettingsPanel(),
                    ],
                  ),
                ),
              ),
            ),
          ),

        // OLED Power Saver dim overlay when inactive while live
        if (oledDimmed)
          Positioned.fill(
            child: RepaintBoundary(
              child: Container(
                color: Colors.black.withValues(alpha: 0.88),
                child: Center(
                  child: Column(
                    mainAxisSize: MainAxisSize.min,
                    children: [
                      Icon(
                        Icons.battery_saver,
                        color: ControlRoomColors.amber.withValues(alpha: 0.8),
                        size: 44,
                      ),
                      const SizedBox(height: 12),
                      Text(
                        'OLED Power Saver Active',
                        style: TextStyle(
                          color: Colors.white.withValues(alpha: 0.85),
                          fontSize: 16,
                          fontWeight: FontWeight.w600,
                          letterSpacing: 1.1,
                        ),
                      ),
                      const SizedBox(height: 6),
                      Text(
                        'Tap screen to wake camera preview',
                        style: TextStyle(
                          color: Colors.white.withValues(alpha: 0.45),
                          fontSize: 13,
                        ),
                      ),
                    ],
                  ),
                ),
              ),
            ),
          )
        else if (!chromeVisible)
          Positioned.fill(
            child: RepaintBoundary(
              child: Container(color: Colors.black.withValues(alpha: 0.4)),
            ),
          ),
      ],
    );
  }
}

class _CameraSettingsPanel extends ConsumerWidget {
  const _CameraSettingsPanel();

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final cameraAsync = ref.watch(cameraSettingsProvider);
    final broadcastState = ref.watch(broadcastControllerProvider);
    final capabilitiesFuture = ref.watch(cameraCapabilitiesFutureProvider);

    return cameraAsync.when(
      data: (camera) {
        return capabilitiesFuture.when(
          data: (capabilities) {
            final maxZoom =
                (capabilities['maxZoom'] as num?)?.toDouble() ??
                broadcastState.maxZoom;
            final actualMaxZoom = maxZoom;
            final zoomValue = camera.zoom.clamp(1.0, actualMaxZoom);
            final minExp = -16;
            final maxExp = 16;
            final expValue = camera.exposureCompensation.clamp(minExp, maxExp);

            return Column(
              mainAxisSize: MainAxisSize.min,
              children: [
                Text(
                  'Exposure: $expValue ($minExp to $maxExp)',
                  style: const TextStyle(fontSize: 12),
                ),
                Slider(
                  value: expValue.toDouble(),
                  min: minExp.toDouble(),
                  max: maxExp.toDouble(),
                  divisions: 32,
                  label: expValue.toString(),
                  onChanged: (value) {
                    ref
                        .read(cameraSettingsProvider.notifier)
                        .save(
                          camera.copyWith(exposureCompensation: value.toInt()),
                        );
                  },
                ),
                const SizedBox(height: 12),
                Material(
                  type: MaterialType.transparency,
                  child: SwitchListTile(
                    contentPadding: EdgeInsets.zero,
                    title: const Text(
                      'Frame Guides',
                      style: TextStyle(fontSize: 12),
                    ),
                    value: ref
                        .watch(broadcastControllerProvider)
                        .showFrameGuides,
                    onChanged: (_) => ref
                        .read(broadcastControllerProvider.notifier)
                        .toggleFrameGuides(),
                  ),
                ),
                Material(
                  type: MaterialType.transparency,
                  child: SwitchListTile(
                    contentPadding: EdgeInsets.zero,
                    title: const Text(
                      'Histogram',
                      style: TextStyle(fontSize: 12),
                    ),
                    value: ref.watch(broadcastControllerProvider).showHistogram,
                    onChanged: (_) => ref
                        .read(broadcastControllerProvider.notifier)
                        .toggleHistogram(),
                  ),
                ),
                const SizedBox(height: 12),
                Text(
                  'Zoom: ${zoomValue.toStringAsFixed(1)}x',
                  style: const TextStyle(fontSize: 12),
                ),
                Slider(
                  value: zoomValue,
                  min: 1.0,
                  max: actualMaxZoom,
                  onChanged: (value) {
                    log('[Broadcast] Zoom slider changed to $value');
                    ref
                        .read(cameraSettingsProvider.notifier)
                        .save(camera.copyWith(zoom: value));
                  },
                ),
              ],
            );
          },
          loading: () => const Center(child: CircularProgressIndicator()),
          error: (err, stack) => Column(
            mainAxisSize: MainAxisSize.min,
            children: [
              Text(
                'Exposure: ${camera.exposureCompensation}',
                style: const TextStyle(fontSize: 12),
              ),
              Slider(
                value: camera.exposureCompensation.toDouble(),
                min: -16,
                max: 16,
                divisions: 32,
                label: camera.exposureCompensation.toString(),
                onChanged: (value) {
                  ref
                      .read(cameraSettingsProvider.notifier)
                      .save(
                        camera.copyWith(exposureCompensation: value.toInt()),
                      );
                },
              ),
              const SizedBox(height: 12),
              Text(
                'Zoom: ${camera.zoom.toStringAsFixed(1)}x',
                style: const TextStyle(fontSize: 12),
              ),
              Slider(
                value: camera.zoom,
                min: 1.0,
                max: 20.0,
                onChanged: (value) {
                  log('[CameraSettings] Zoom slider changed to $value');
                  ref
                      .read(cameraSettingsProvider.notifier)
                      .save(camera.copyWith(zoom: value));
                },
              ),
            ],
          ),
        );
      },
      loading: () => const SizedBox(
        height: 100,
        child: Center(child: CircularProgressIndicator()),
      ),
      error: (err, stack) =>
          Text('Error: $err', style: const TextStyle(fontSize: 12)),
    );
  }
}
