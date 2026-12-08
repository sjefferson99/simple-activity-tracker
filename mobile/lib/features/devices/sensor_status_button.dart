import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../../core/ble/ble_sensor_controller.dart';
import '../../core/cadence/cadence_sensor_controller.dart';
import '../../core/heart_rate/heart_rate_controller.dart';
import '../../domain/tracking/activity_mode.dart';
import 'connected_devices_screen.dart';
import 'sensor_kind.dart';

/// The home screen's way into Connected devices, doubling as the paired
/// sensors' status (issues #243, #266): an icon per kind with any paired,
/// coloured while one is in use and a grey outline while not, or a plain
/// sensor icon when nothing is paired. With one kind paired the battery % of the sensor in
/// use shows too; two kinds leave no room for it beside the centred mode
/// toggle.
class SensorStatusButton extends ConsumerWidget {
  const SensorStatusButton({super.key});

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final muted = Theme.of(context).colorScheme.onSurfaceVariant;
    final error = Theme.of(context).colorScheme.error;
    final paired = [
      for (final kind in SensorKind.values)
        if (kind.watch(ref) case final state when state.hasPaired)
          (kind, state),
    ];

    final Widget content;
    final String tooltip;
    if (paired.isEmpty) {
      content = Icon(Icons.monitor_heart_outlined, color: muted, size: 22);
      tooltip = 'Connected devices';
    } else {
      final showBattery = paired.length == 1;
      final anyLow = paired.any((p) => p.$2.lowBattery.isNotEmpty);
      content = Row(
        mainAxisSize: MainAxisSize.min,
        children: [
          for (final (i, (kind, state)) in paired.indexed) ...[
            if (i > 0) const SizedBox(width: 6),
            Icon(
              state.isConnected ? kind.connectedIcon : kind.disconnectedIcon,
              color: state.isConnected ? kind.color : muted,
              size: 22,
            ),
            if (showBattery && state.isConnected)
              if (state.batteryPercent case final battery?) ...[
                const SizedBox(width: 4),
                Text(
                  '$battery%',
                  style: TextStyle(
                    fontSize: 12,
                    color: isLowBattery(battery) ? error : muted,
                  ),
                ),
              ],
          ],
          // Any paired sensor's battery low, connected or not: hard to miss
          // without taking more room.
          if (anyLow) ...[
            const SizedBox(width: 2),
            Icon(Icons.battery_alert, color: error, size: 18),
          ],
        ],
      );
      tooltip = [
        for (final (kind, state) in paired) _statusPhrase(kind, state),
        if (anyLow) 'A sensor battery is low',
      ].join('\n');
    }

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
            child: Center(widthFactor: 1, child: content),
          ),
        ),
      ),
    );
  }

  static String _statusPhrase(SensorKind kind, BleSensorState<Object?> state) {
    if (!state.isConnected) return '${kind.title} not connected';
    final battery = state.batteryPercent;
    return battery == null
        ? '${kind.title} connected'
        : '${kind.title} connected, battery $battery%';
  }
}

/// How long into an activity the "not connected" hint can show. Long enough
/// to notice and sort it out at the start; after that a missing sensor is
/// silent (issue #243: no mid-activity alerts).
const strapHintWindow = Duration(seconds: 30);

/// A small, muted line under the status at the start of an activity when a
/// paired sensor that matters for [activityMode] isn't connected: the strap
/// always, the cadence sensor on rides. Nothing modal, no sound.
class SensorsNotConnectedHint extends ConsumerWidget {
  final double fontSize;
  final ActivityMode activityMode;

  const SensorsNotConnectedHint({
    required this.fontSize,
    required this.activityMode,
    super.key,
  });

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final strap = ref.watch(
      heartRateControllerProvider.select((s) => s.isPairedButNotConnected),
    );
    final cadence =
        activityMode == ActivityMode.cycling &&
        ref.watch(
          cadenceSensorControllerProvider.select(
            (s) => s.isPairedButNotConnected,
          ),
        );
    final (icon, text) = switch ((strap, cadence)) {
      (false, false) => (null, null),
      (true, false) => (
        SensorKind.heartRate.disconnectedIcon,
        'Heart rate strap not connected',
      ),
      (false, true) => (
        SensorKind.cadence.disconnectedIcon,
        'Cadence sensor not connected',
      ),
      (true, true) => (
        Icons.sensors_off,
        'Heart rate strap and cadence sensor not connected',
      ),
    };
    if (text == null) return const SizedBox.shrink();
    final muted = Theme.of(context).colorScheme.onSurfaceVariant;
    return Padding(
      padding: const EdgeInsets.only(top: 2),
      child: Row(
        mainAxisSize: MainAxisSize.min,
        children: [
          Icon(icon, size: fontSize, color: muted),
          const SizedBox(width: 4),
          Flexible(
            child: Text(
              text,
              style: TextStyle(fontSize: fontSize, color: muted),
            ),
          ),
        ],
      ),
    );
  }
}
