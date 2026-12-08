import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../../core/ble/ble_sensor_service.dart';
import 'cadence_sensor_screen.dart';
import 'heart_rate_strap_screen.dart';
import 'sensor_kind.dart';
import 'sensor_scan_controller.dart';
import 'sensor_status_text.dart';

/// Bluetooth sensors: heart rate straps (issue #243) and cycling cadence
/// sensors (issue #266). Several of each can be paired (e.g. one per bike);
/// the app uses whichever connects, and asks when two do. Reached from the
/// sensor icon on the home screen and from Settings.
class ConnectedDevicesScreen extends StatelessWidget {
  const ConnectedDevicesScreen({super.key});

  @override
  Widget build(BuildContext context) {
    return Scaffold(
      appBar: AppBar(title: const Text('Connected devices')),
      body: SafeArea(
        child: ListView(
          padding: const EdgeInsets.all(16),
          children: const [
            _SensorSection(SensorKind.heartRate),
            Divider(height: 48),
            _SensorSection(SensorKind.cadence),
          ],
        ),
      ),
    );
  }
}

/// The detail screen for paired sensor [id] of [kind].
Widget sensorDetailScreen(SensorKind kind, String id) => switch (kind) {
  SensorKind.heartRate => HeartRateStrapScreen(sensorId: id),
  SensorKind.cadence => CadenceSensorScreen(sensorId: id),
};

class _SensorSection extends ConsumerWidget {
  final SensorKind kind;

  const _SensorSection(this.kind);

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final sensors = kind.watch(ref);
    final scan = ref.watch(sensorScanControllerProvider(kind));
    final scanner = ref.read(sensorScanControllerProvider(kind).notifier);
    final theme = Theme.of(context);
    final muted = TextStyle(color: theme.colorScheme.onSurfaceVariant);
    final now = DateTime.now();

    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        Text(kind.title, style: theme.textTheme.titleMedium),
        const SizedBox(height: 8),
        if (!sensors.hasPaired) Text('No ${kind.noun} paired yet.'),
        for (final sensor in sensors.paired)
          Card(
            margin: const EdgeInsets.only(bottom: 8),
            child: ListTile(
              leading: Icon(
                sensors.inUseId == sensor.id
                    ? kind.connectedIcon
                    : kind.disconnectedIcon,
                color: sensors.inUseId == sensor.id
                    ? kind.color
                    : theme.colorScheme.onSurfaceVariant,
              ),
              title: Text(sensor.name),
              subtitle: Text(sensorStatusText(kind, sensors, sensor.id, now)),
              trailing: const Icon(Icons.chevron_right),
              onTap: () => Navigator.of(context).push(
                MaterialPageRoute(
                  builder: (_) => sensorDetailScreen(kind, sensor.id),
                ),
              ),
            ),
          ),
        const SizedBox(height: 8),
        Text(switch (kind) {
          SensorKind.heartRate =>
            'Any Bluetooth heart rate strap that uses the standard heart '
                'rate profile works, e.g. Wahoo TICKR, Polar H9/H10 or Garmin '
                'HRM-Dual. It does not need pairing in Android\'s Bluetooth '
                'settings. Put the strap on with damp electrodes so it wakes '
                'up, then scan.',
          SensorKind.cadence =>
            'For rides: any Bluetooth cadence sensor that uses the standard '
                'cycling speed and cadence profile works, e.g. Wahoo RPM '
                'Cadence or Garmin Cadence Sensor 2. It does not need pairing '
                'in Android\'s Bluetooth settings. Turn the crank a few times '
                'so it wakes up, then scan. A sensor can usually only connect '
                'to one Bluetooth device at a time, so pair it with a bike '
                'computer over ANT+ instead if you use one.',
        }, style: muted),
        if (sensors.hasPaired) ...[
          const SizedBox(height: 8),
          Text(
            'Pair as many as you like, e.g. one per bike. The app uses '
            'whichever connects, and asks you to choose if two do.',
            style: muted,
          ),
        ],
        const SizedBox(height: 16),
        if (scan.scanning) ...[
          OutlinedButton.icon(
            onPressed: scanner.stop,
            icon: const Icon(Icons.stop),
            label: const Text('Stop scanning'),
          ),
          const SizedBox(height: 8),
          const LinearProgressIndicator(),
        ] else
          FilledButton.icon(
            onPressed: scanner.start,
            icon: const Icon(Icons.bluetooth_searching),
            label: Text(
              sensors.hasPaired
                  ? 'Add another ${kind.noun}'
                  : 'Scan for ${kind.noun}s',
            ),
          ),
        if (scan.problem != null || scan.failed) ...[
          const SizedBox(height: 12),
          Text(
            _problemText(scan),
            style: TextStyle(color: theme.colorScheme.error),
          ),
        ],
        const SizedBox(height: 8),
        for (final device in scan.found)
          ListTile(
            contentPadding: EdgeInsets.zero,
            leading: Icon(switch (kind) {
              SensorKind.heartRate => Icons.monitor_heart_outlined,
              SensorKind.cadence => kind.disconnectedIcon,
            }),
            title: Text(device.name),
            subtitle: device.rssi == null
                ? null
                : Text('Signal: ${signalLabel(device.rssi!)}'),
            trailing: sensors.sensorById(device.id) != null
                ? const Text('Paired')
                : const Text('Add'),
            onTap: sensors.sensorById(device.id) != null
                ? null
                : () => _add(context, ref, device),
          ),
        if (scan.finishedEmpty)
          Text(switch (kind) {
            SensorKind.heartRate =>
              'No straps found. Make sure the strap is on and its light is '
                  'flashing, and that no other app or watch is connected to '
                  'it.',
            SensorKind.cadence =>
              'No sensors found. Turn the crank so the sensor wakes up, and '
                  'make sure no other app or bike computer is connected to '
                  'it over Bluetooth.',
          }, style: muted),
      ],
    );
  }

  Future<void> _add(
    BuildContext context,
    WidgetRef ref,
    BleDeviceInfo device,
  ) async {
    ref.read(sensorScanControllerProvider(kind).notifier).stop();
    await kind.controllerOf(ref).add(device);
    if (!context.mounted) return;
    ScaffoldMessenger.of(context)
        .showSnackBar(SnackBar(content: Text('Connecting to ${device.name}…')));
  }

  String _problemText(SensorScanState scan) {
    if (scan.failed) {
      return 'Scanning stopped unexpectedly. Check Bluetooth is on and try '
          'again.';
    }
    return switch (scan.problem) {
      BleAvailability.bluetoothOff =>
        'Bluetooth is off. Turn it on to find your ${kind.noun}.',
      BleAvailability.permissionDenied =>
        'This app needs the Nearby devices (Bluetooth) permission to find '
            'your ${kind.noun}. If you denied it, allow it in the app\'s '
            'settings.',
      BleAvailability.unsupported =>
        'This device doesn\'t support Bluetooth Low Energy.',
      BleAvailability.ready || null => '',
    };
  }
}
