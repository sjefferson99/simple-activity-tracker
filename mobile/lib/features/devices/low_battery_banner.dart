import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

import 'connected_devices_screen.dart';
import 'sensor_kind.dart';

/// Low-battery warnings the user has acknowledged this session, as
/// "id@percent": a further drop warns again, and so does the next launch.
final dismissedLowBatteryProvider =
    NotifierProvider<DismissedLowBattery, Set<String>>(DismissedLowBattery.new);

class DismissedLowBattery extends Notifier<Set<String>> {
  @override
  Set<String> build() => const {};

  void dismiss(String key) => state = {...state, key};
}

/// A warning on the home screen, before an activity, for each paired sensor
/// whose last battery reading was low, so a dying strap or cadence sensor
/// gets a new battery before a ride rather than dropping out during one.
/// Shown whether or not the sensor is connected: one too flat to connect
/// is exactly the one to warn about.
class LowSensorBatteryBanner extends ConsumerWidget {
  const LowSensorBatteryBanner({super.key});

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final dismissed = ref.watch(dismissedLowBatteryProvider);
    final warnings = [
      for (final kind in SensorKind.values)
        for (final sensor in kind.watch(ref).lowBattery)
          if (!dismissed.contains('${sensor.id}@${sensor.batteryPercent}'))
            (kind, sensor),
    ];
    if (warnings.isEmpty) return const SizedBox.shrink();
    final scheme = Theme.of(context).colorScheme;

    return Padding(
      padding: const EdgeInsets.fromLTRB(16, 8, 16, 0),
      child: Column(
        children: [
          for (final (kind, sensor) in warnings)
            Card(
              color: scheme.errorContainer,
              margin: const EdgeInsets.only(bottom: 8),
              child: ListTile(
                leading: Icon(Icons.battery_alert, color: scheme.error),
                title: Text(
                  '${kind.title} battery low: ${sensor.batteryPercent}%',
                  style: TextStyle(color: scheme.onErrorContainer),
                ),
                subtitle: Text(
                  '${sensor.name}. Replace the battery before your next '
                  '${kind == SensorKind.cadence ? 'ride' : 'activity'}.',
                  style: TextStyle(color: scheme.onErrorContainer),
                ),
                trailing: TextButton(
                  onPressed: () => ref
                      .read(dismissedLowBatteryProvider.notifier)
                      .dismiss('${sensor.id}@${sensor.batteryPercent}'),
                  child: const Text('OK'),
                ),
                onTap: () => Navigator.of(context).push(
                  MaterialPageRoute(
                    builder: (_) => sensorDetailScreen(kind, sensor.id),
                  ),
                ),
              ),
            ),
        ],
      ),
    );
  }
}
