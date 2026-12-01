import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../../core/heart_rate/heart_rate_controller.dart';
import '../../core/heart_rate/heart_rate_service.dart';
import 'heart_rate_strap_screen.dart';
import 'strap_scan_controller.dart';
import 'strap_status_text.dart';

/// Bluetooth sensors (issue #243): scan for a heart rate strap, pick one,
/// and see the paired strap's status. Reached from the heart icon on the
/// home screen and from Settings.
class ConnectedDevicesScreen extends ConsumerWidget {
  const ConnectedDevicesScreen({super.key});

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final heartRate = ref.watch(heartRateControllerProvider);
    final scan = ref.watch(strapScanControllerProvider);
    final theme = Theme.of(context);
    final strap = heartRate.strap;

    return Scaffold(
      appBar: AppBar(title: const Text('Connected devices')),
      body: SafeArea(
        child: ListView(
          padding: const EdgeInsets.all(16),
          children: [
            Text('Heart rate strap', style: theme.textTheme.titleMedium),
            const SizedBox(height: 8),
            if (strap != null)
              Card(
                margin: EdgeInsets.zero,
                child: ListTile(
                  leading: Icon(
                    heartRate.isConnected
                        ? Icons.favorite
                        : Icons.favorite_border,
                    color: heartRate.isConnected
                        ? Colors.red
                        : theme.colorScheme.onSurfaceVariant,
                  ),
                  title: Text(strap.name),
                  subtitle: Text(strapStatusText(heartRate, DateTime.now())),
                  trailing: const Icon(Icons.chevron_right),
                  onTap: () => Navigator.of(context).push(
                    MaterialPageRoute(
                      builder: (_) => const HeartRateStrapScreen(),
                    ),
                  ),
                ),
              )
            else
              const Text('No strap paired yet.'),
            const SizedBox(height: 16),
            Text(
              'Any Bluetooth heart rate strap that uses the standard heart '
              'rate profile works, e.g. Wahoo TICKR, Polar H9/H10 or Garmin '
              'HRM-Dual. It does not need pairing in Android\'s Bluetooth '
              'settings. Put the strap on with damp electrodes so it wakes '
              'up, then scan.',
              style: TextStyle(color: theme.colorScheme.onSurfaceVariant),
            ),
            const SizedBox(height: 16),
            if (scan.scanning) ...[
              OutlinedButton.icon(
                onPressed: ref.read(strapScanControllerProvider.notifier).stop,
                icon: const Icon(Icons.stop),
                label: const Text('Stop scanning'),
              ),
              const SizedBox(height: 8),
              const LinearProgressIndicator(),
            ] else
              FilledButton.icon(
                onPressed: ref.read(strapScanControllerProvider.notifier).start,
                icon: const Icon(Icons.bluetooth_searching),
                label: Text(
                  strap == null
                      ? 'Scan for straps'
                      : 'Scan for a different strap',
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
                leading: const Icon(Icons.monitor_heart_outlined),
                title: Text(device.name),
                subtitle: device.rssi == null
                    ? null
                    : Text('Signal: ${signalLabel(device.rssi!)}'),
                trailing: device.id == strap?.id
                    ? const Text('Paired')
                    : const Text('Use'),
                onTap: device.id == strap?.id
                    ? null
                    : () => _pair(context, ref, device),
              ),
            if (scan.finishedEmpty)
              Text(
                'No straps found. Make sure the strap is on and its light is '
                'flashing, and that no other app or watch is connected to it.',
                style: TextStyle(color: theme.colorScheme.onSurfaceVariant),
              ),
          ],
        ),
      ),
    );
  }

  Future<void> _pair(
    BuildContext context,
    WidgetRef ref,
    HeartRateDeviceInfo device,
  ) async {
    ref.read(strapScanControllerProvider.notifier).stop();
    await ref.read(heartRateControllerProvider.notifier).pair(device);
    if (!context.mounted) return;
    ScaffoldMessenger.of(context)
        .showSnackBar(SnackBar(content: Text('Connecting to ${device.name}…')));
  }

  static String _problemText(StrapScanState scan) {
    if (scan.failed) {
      return 'Scanning stopped unexpectedly. Check Bluetooth is on and try '
          'again.';
    }
    return switch (scan.problem) {
      HeartRateAvailability.bluetoothOff =>
        'Bluetooth is off. Turn it on to find your strap.',
      HeartRateAvailability.permissionDenied =>
        'This app needs the Nearby devices (Bluetooth) permission to find '
            'your strap. If you denied it, allow it in the app\'s settings.',
      HeartRateAvailability.unsupported =>
        'This device doesn\'t support Bluetooth Low Energy.',
      HeartRateAvailability.ready || null => '',
    };
  }
}
