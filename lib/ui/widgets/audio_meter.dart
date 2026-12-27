import 'dart:async';
import 'dart:math' as math;
import 'package:flutter/foundation.dart';
import 'package:flutter/material.dart';

import '../../theme/control_room_theme.dart';

/// Professional broadcast audio ballistics (matching OpenPocketCine standard).
class AudioMeterBallistics {
  static const double floorDb = -60.0;
  static const double levelDecayPerSecond = 26.0;
  static const double peakHoldSeconds = 1.8;
  static const double peakDecayPerSecond = 12.0;

  static double decibelsFromLinear(double linear) {
    if (linear <= 0.0) return floorDb;
    return (20.0 * (math.log(linear) / math.ln10)).clamp(floorDb, 0.0);
  }
}

class AudioMeterChannelState {
  final double levelDb;
  final double peakDb;
  final double peakAge;

  const AudioMeterChannelState({
    this.levelDb = AudioMeterBallistics.floorDb,
    this.peakDb = AudioMeterBallistics.floorDb,
    this.peakAge = 0.0,
  });

  AudioMeterChannelState step(double incomingDb, double dt) {
    final stepDt = math.max(0.0, dt);
    final input = incomingDb.clamp(AudioMeterBallistics.floorDb, 0.0);

    // Instant attack, smooth exponential/linear decay
    final decayedLevel = math.max(
      AudioMeterBallistics.floorDb,
      levelDb - AudioMeterBallistics.levelDecayPerSecond * stepDt,
    );
    final nextLevel = math.max(input, decayedLevel);

    // Peak hold & peak decay
    double nextPeak;
    double nextAge;
    if (input >= peakDb) {
      nextPeak = input;
      nextAge = 0.0;
    } else {
      nextAge = peakAge + stepDt;
      if (nextAge > AudioMeterBallistics.peakHoldSeconds) {
        nextPeak = math.max(
          AudioMeterBallistics.floorDb,
          peakDb - AudioMeterBallistics.peakDecayPerSecond * stepDt,
        );
      } else {
        nextPeak = peakDb;
      }
    }

    return AudioMeterChannelState(
      levelDb: nextLevel,
      peakDb: math.max(nextPeak, nextLevel),
      peakAge: nextAge,
    );
  }
}

class AudioMeter extends StatefulWidget {
  const AudioMeter({super.key, required this.levels, this.showLabels = true});

  /// Latest [L, R] levels in dBFS. Pushed directly from the stats stream so
  /// level updates never rebuild the widget tree or schedule vsync frames.
  final ValueListenable<List<double>> levels;
  final bool showLabels;

  @override
  State<AudioMeter> createState() => _AudioMeterState();
}

class _AudioMeterState extends State<AudioMeter> {
  static const _frameInterval = Duration(milliseconds: 33); // 30 Hz meter
  static const _epsilon = 0.01;

  final _left = ValueNotifier<AudioMeterChannelState>(
    const AudioMeterChannelState(),
  );
  final _right = ValueNotifier<AudioMeterChannelState>(
    const AudioMeterChannelState(),
  );
  Timer? _ticker;
  DateTime _lastStep = DateTime.now();
  double _inL = AudioMeterBallistics.floorDb;
  double _inR = AudioMeterBallistics.floorDb;

  @override
  void initState() {
    super.initState();
    _apply(widget.levels.value);
    widget.levels.addListener(_onLevels);
    _ensureTicker();
  }

  @override
  void didUpdateWidget(AudioMeter oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (oldWidget.levels != widget.levels) {
      oldWidget.levels.removeListener(_onLevels);
      _apply(widget.levels.value);
      widget.levels.addListener(_onLevels);
      _ensureTicker();
    }
  }

  void _apply(List<double> levels) {
    _inL = levels.isNotEmpty ? levels[0] : AudioMeterBallistics.floorDb;
    _inR = levels.length > 1 ? levels[1] : _inL;
  }

  void _onLevels() {
    final prevL = _inL;
    final prevR = _inR;
    _apply(widget.levels.value);
    if (_inL == prevL && _inR == prevR) return;
    _ensureTicker();
  }

  void _ensureTicker() {
    if (_ticker != null) return;
    _lastStep = DateTime.now();
    _ticker = Timer.periodic(_frameInterval, (_) => _step());
  }

  void _step() {
    final now = DateTime.now();
    final dt = now.difference(_lastStep).inMicroseconds / 1000000.0;
    _lastStep = now;
    if (dt <= 0) return;

    final prevL = _left.value;
    final prevR = _right.value;
    final nextL = prevL.step(_inL, dt);
    final nextR = prevR.step(_inR, dt);

    var changed = false;
    if (nextL.levelDb != prevL.levelDb || nextL.peakDb != prevL.peakDb) {
      _left.value = nextL;
      changed = true;
    }
    if (nextR.levelDb != prevR.levelDb || nextR.peakDb != prevR.peakDb) {
      _right.value = nextR;
      changed = true;
    }

    final silent =
        _inL <= AudioMeterBallistics.floorDb + _epsilon &&
        _inR <= AudioMeterBallistics.floorDb + _epsilon &&
        nextL.levelDb <= AudioMeterBallistics.floorDb + _epsilon &&
        nextL.peakDb <= AudioMeterBallistics.floorDb + _epsilon &&
        nextR.levelDb <= AudioMeterBallistics.floorDb + _epsilon &&
        nextR.peakDb <= AudioMeterBallistics.floorDb + _epsilon;

    // Nothing left to decay/animate: idle until new input arrives.
    if (!changed || silent) {
      _ticker?.cancel();
      _ticker = null;
    }
  }

  @override
  void dispose() {
    widget.levels.removeListener(_onLevels);
    _ticker?.cancel();
    _left.dispose();
    _right.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    return RepaintBoundary(
      child: Container(
        padding: const EdgeInsets.symmetric(horizontal: 6, vertical: 6),
        decoration: BoxDecoration(
          color: ControlRoomColors.surface.withValues(alpha: 0.85),
          borderRadius: BorderRadius.circular(6),
          border: Border.all(color: Colors.white10),
        ),
        child: Column(
          mainAxisSize: MainAxisSize.min,
          children: [
            Row(
              mainAxisSize: MainAxisSize.min,
              children: [
                _MeterBar(channel: _left, label: widget.showLabels ? 'L' : null),
                const SizedBox(width: 4),
                _MeterBar(
                  channel: _right,
                  label: widget.showLabels ? 'R' : null,
                ),
              ],
            ),
          ],
        ),
      ),
    );
  }
}

class _MeterBar extends StatelessWidget {
  const _MeterBar({required this.channel, this.label});

  final ValueListenable<AudioMeterChannelState> channel;
  final String? label;

  @override
  Widget build(BuildContext context) {
    return Column(
      mainAxisSize: MainAxisSize.min,
      children: [
        SizedBox(
          width: 9,
          height: 72,
          child: CustomPaint(painter: BroadcastMeterPainter.live(channel)),
        ),
        if (label != null) ...[
          const SizedBox(height: 3),
          Text(
            label!,
            style: const TextStyle(
              color: Colors.white54,
              fontSize: 9,
              fontWeight: FontWeight.bold,
            ),
          ),
        ],
      ],
    );
  }
}

class BroadcastMeterPainter extends CustomPainter {
  final double levelFraction;
  final double peakFraction;
  final double peakDb;
  final double borderRadius;
  final ValueListenable<AudioMeterChannelState>? _channel;

  BroadcastMeterPainter({
    required this.levelFraction,
    required this.peakFraction,
    required this.peakDb,
    this.borderRadius = 2.0,
    ValueListenable<AudioMeterChannelState>? channel,
  }) : _channel = channel,
       super(repaint: channel);

  /// Painter that repaints directly from a live channel state without
  /// rebuilding any widgets on each level update.
  BroadcastMeterPainter.live(
    ValueListenable<AudioMeterChannelState> channel, {
    this.borderRadius = 2.0,
  }) : _channel = channel,
       levelFraction = 0,
       peakFraction = 0,
       peakDb = AudioMeterBallistics.floorDb,
       super(repaint: channel);

  static double _fraction(double db) =>
      ((db - AudioMeterBallistics.floorDb) /
              (-AudioMeterBallistics.floorDb))
          .clamp(0.0, 1.0);

  // Cached paints/shader: the meter repaints up to 30x/s, so avoid recreating
  // GPU-backed shaders and Paint objects on every frame.
  Paint? _trackPaint;
  Paint? _markPaint;
  Paint? _fillPaint;
  Size? _fillPaintSize;
  Paint? _peakPaint;
  Color? _peakPaintColor;

  @override
  void paint(Canvas canvas, Size size) {
    final channel = _channel;
    final levelDb = channel?.value.levelDb;
    final peakDbValue = channel?.value.peakDb ?? peakDb;
    final levelFrac = levelDb != null ? _fraction(levelDb) : levelFraction;
    final peakFrac = channel != null
        ? _fraction(peakDbValue)
        : peakFraction;

    final trackPaint =
        _trackPaint ??= (Paint()..color = ControlRoomColors.surfaceRaised);
    canvas.drawRRect(
      RRect.fromRectAndRadius(
        Offset.zero & size,
        Radius.circular(borderRadius),
      ),
      trackPaint,
    );

    // Draw reference mark lines at -6 dB, -18 dB, -36 dB
    final markPaint = _markPaint ??= (Paint()
      ..color = Colors.white12
      ..strokeWidth = 1.0);
    for (final markDb in [-6.0, -18.0, -36.0]) {
      final markFrac =
          (markDb - AudioMeterBallistics.floorDb) /
          (-AudioMeterBallistics.floorDb);
      final y = size.height * (1.0 - markFrac);
      canvas.drawLine(Offset(0, y), Offset(size.width, y), markPaint);
    }

    // Fill level bar
    final fillH = size.height * levelFrac;
    if (fillH > 0) {
      final rect = Rect.fromLTWH(0, size.height - fillH, size.width, fillH);
      if (_fillPaint == null || _fillPaintSize != size) {
        _fillPaintSize = size;
        _fillPaint = Paint()
          ..shader = const LinearGradient(
            begin: Alignment.bottomCenter,
            end: Alignment.topCenter,
            colors: [
              Color(0xFF56EB84), // Green < -18 dB
              Color(0xFF56EB84),
              Color(0xFFF5D052), // Yellow -18 to -6 dB
              Color(0xFFFF5C52), // Red >= -6 dB
            ],
            stops: [0.0, 0.70, 0.90, 1.0],
          ).createShader(Offset.zero & size);
      }

      canvas.drawRRect(
        RRect.fromRectAndRadius(rect, Radius.circular(borderRadius)),
        _fillPaint!,
      );
    }

    // Draw peak-hold indicator tick line (1.5dp thick)
    if (peakFrac > 0.01) {
      final peakY = size.height * (1.0 - peakFrac);
      final Color peakColor = peakDbValue >= -6.0
          ? const Color(0xFFFF5C52)
          : (peakDbValue >= -18.0
                ? const Color(0xFFF5D052)
                : const Color(0xFF56EB84));

      if (_peakPaint == null || _peakPaintColor != peakColor) {
        _peakPaintColor = peakColor;
        _peakPaint = Paint()
          ..color = peakColor
          ..strokeWidth = 1.5;
      }

      canvas.drawLine(
        Offset(0, peakY.clamp(0.0, size.height - 1.0)),
        Offset(size.width, peakY.clamp(0.0, size.height - 1.0)),
        _peakPaint!,
      );
    }
  }

  @override
  bool shouldRepaint(BroadcastMeterPainter oldDelegate) {
    if (_channel != null || oldDelegate._channel != null) {
      return _channel != oldDelegate._channel;
    }
    return oldDelegate.levelFraction != levelFraction ||
        oldDelegate.peakFraction != peakFraction ||
        oldDelegate.peakDb != peakDb ||
        oldDelegate.borderRadius != borderRadius;
  }
}
