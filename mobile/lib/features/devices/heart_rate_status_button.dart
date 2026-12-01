import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../../core/heart_rate/heart_rate_controller.dart';
import 'connected_devices_screen.dart';

/// The home screen's way into Connected devices (issue #243), doubling as
/// the strap's status: a red heart plus battery % while connected, a grey
/// outline while paired but not connected, a plain sensor icon when nothing
/// is paired.
class HeartRateStatusButton extends ConsumerWidget {
  const HeartRateStatusButton({super.key});

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final heartRate = ref.watch(heartRateControllerProvider);
    final muted = Theme.of(context).colorScheme.onSurfaceVariant;
    final battery = heartRate.batteryPercent;

    final (icon, color, tooltip) = switch (heartRate.connection) {
      StrapConnection.connected => (
        Icons.favorite,
        Colors.red,
        battery == null
            ? 'Heart rate strap connected'
            : 'Heart rate strap connected, battery $battery%',
      ),
      StrapConnection.connecting || StrapConnection.disconnected => (
        Icons.favorite_border,
        muted,
        'Heart rate strap not connected',
      ),
      StrapConnection.none => (
        Icons.monitor_heart_outlined,
        muted,
        'Connected devices',
      ),
    };

    return Tooltip(
      message: tooltip,
      child: InkWell(
        customBorder: const StadiumBorder(),
        onTap: () => Navigator.of(context).push(
          MaterialPageRoute(builder: (_) => const ConnectedDevicesScreen()),
        ),
        child: ConstrainedBox(
          constraints: const BoxConstraints(minWidth: 48, minHeight: 48),
          child: Padding(
            padding: const EdgeInsets.symmetric(horizontal: 8),
            child: Row(
              mainAxisSize: MainAxisSize.min,
              mainAxisAlignment: MainAxisAlignment.center,
              children: [
                Icon(icon, color: color, size: 22),
                if (heartRate.isConnected && battery != null) ...[
                  const SizedBox(width: 4),
                  Text(
                    '$battery%',
                    style: TextStyle(fontSize: 12, color: muted),
                  ),
                ],
              ],
            ),
          ),
        ),
      ),
    );
  }
}

/// How long into an activity the "strap not connected" hint can show.
/// Long enough to notice and sort it out at the start; after that a
/// missing strap is silent (issue #243: no mid-activity alerts).
const strapHintWindow = Duration(seconds: 30);

/// A small, muted line under the status at the start of an activity when a
/// strap is paired but not connected. Nothing modal, no sound.
class StrapNotConnectedHint extends ConsumerWidget {
  final double fontSize;

  const StrapNotConnectedHint({required this.fontSize, super.key});

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final notConnected = ref.watch(
      heartRateControllerProvider.select((s) => s.isPairedButNotConnected),
    );
    if (!notConnected) return const SizedBox.shrink();
    final muted = Theme.of(context).colorScheme.onSurfaceVariant;
    return Padding(
      padding: const EdgeInsets.only(top: 2),
      child: Row(
        mainAxisSize: MainAxisSize.min,
        children: [
          Icon(Icons.favorite_border, size: fontSize, color: muted),
          const SizedBox(width: 4),
          Text(
            'Heart rate strap not connected',
            style: TextStyle(fontSize: fontSize, color: muted),
          ),
        ],
      ),
    );
  }
}
