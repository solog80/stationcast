import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../../broadcast/providers.dart';
import '../../theme/control_room_theme.dart';

class BondingStatsOverlay extends ConsumerWidget {
  const BondingStatsOverlay({super.key});

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final stats = ref.watch(
      statsProvider.select((a) => a.valueOrNull?.network),
    );
    if (stats == null || !stats.bondingActive) return const SizedBox.shrink();
    return Row(
      mainAxisSize: MainAxisSize.min,
      children: [
        _BondChip(
          icon: Icons.wifi,
          label: 'WiFi',
          active: stats.bondingWifi,
          bps: stats.wifiBps,
        ),
        const SizedBox(width: 6),
        _BondChip(
          icon: Icons.signal_cellular_alt,
          label: 'SIM',
          active: stats.bondingCell,
          bps: stats.cellBps,
        ),
      ],
    );
  }
}

class _BondChip extends StatelessWidget {
  const _BondChip({
    required this.icon,
    required this.label,
    required this.active,
    required this.bps,
  });

  final IconData icon;
  final String label;
  final bool active;
  final double bps;

  @override
  Widget build(BuildContext context) {
    final color = active ? ControlRoomColors.meterGreen : Colors.white38;
    final rate = active ? '${_formatMbps(bps)} Mbps' : '--';
    return Tooltip(
      message: active
          ? '$label bonded · ${_formatMbps(bps)} Mbps'
          : '$label not bonded',
      child: Container(
        padding: const EdgeInsets.symmetric(horizontal: 6, vertical: 4),
        decoration: BoxDecoration(
          color: Colors.black54,
          borderRadius: BorderRadius.circular(6),
        ),
        child: Row(
          mainAxisSize: MainAxisSize.min,
          children: [
            Icon(icon, size: 11, color: color),
            const SizedBox(width: 3),
            Text(
              label,
              style: TextStyle(
                fontSize: 9,
                fontWeight: FontWeight.w600,
                color: active ? Colors.white70 : Colors.white38,
              ),
            ),
            const SizedBox(width: 4),
            Text(
              rate,
              style: TextStyle(
                fontFamily: 'monospace',
                fontFeatures: const [FontFeature.tabularFigures()],
                fontSize: 9,
                fontWeight: FontWeight.w600,
                color: active ? ControlRoomColors.textPrimary : Colors.white38,
              ),
            ),
          ],
        ),
      ),
    );
  }

  String _formatMbps(double value) {
    final mbps = value / 1000000.0;
    if (mbps >= 100) return mbps.toStringAsFixed(0);
    if (mbps >= 0.1) return mbps.toStringAsFixed(1);
    return mbps.toStringAsFixed(2);
  }
}
