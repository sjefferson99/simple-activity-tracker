import 'dart:async';

import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../../core/heart_rate/heart_rate_controller.dart';
import 'strap_status_text.dart';

/// The paired strap in detail (issue #243): live heart rate, skin contact,
/// R-R intervals, battery and signal, plus Reconnect and Forget.
class HeartRateStrapScreen extends ConsumerStatefulWidget {
  const HeartRateStrapScreen({super.key});

  @override
  ConsumerState<HeartRateStrapScreen> createState() =>
      _HeartRateStrapScreenState();
}

class _HeartRateStrapScreenState extends ConsumerState<HeartRateStrapScreen> {
  /// Refreshes "last reading" and staleness even when no new reading arrives,
  /// and polls the signal strength while the screen is open.
  Timer? _timer;
  int? _rssi;
  int _ticks = 0;

  @override
  void initState() {
    super.initState();
    _timer = Timer.periodic(const Duration(seconds: 1), (_) => _tick());
    _tick();
  }

  @override
  void dispose() {
    _timer?.cancel();
    super.dispose();
  }

  Future<void> _tick() async {
    _ticks++;
    int? rssi = _rssi;
    if (_ticks % 2 == 1) {
      rssi = await ref.read(heartRateControllerProvider.notifier).readRssi();
    }
    if (mounted) setState(() => _rssi = rssi);
  }

  @override
  Widget build(BuildContext context) {
    final heartRate = ref.watch(heartRateControllerProvider);
    final theme = Theme.of(context);
    final strap = heartRate.strap;
    final now = DateTime.now();

    if (strap == null) {
      return Scaffold(
        appBar: AppBar(title: const Text('Heart rate strap')),
        body: const Center(child: Text('No strap paired')),
      );
    }

    final reading = heartRate.isConnected ? heartRate.latest : null;
    final bpm = heartRate.bpmAt(now);
    final lastAt = heartRate.latestAt;

    return Scaffold(
      appBar: AppBar(title: Text(strap.name)),
      body: SafeArea(
        child: ListView(
          padding: const EdgeInsets.all(16),
          children: [
            const SizedBox(height: 8),
            Row(
              mainAxisAlignment: MainAxisAlignment.center,
              crossAxisAlignment: CrossAxisAlignment.baseline,
              textBaseline: TextBaseline.alphabetic,
              children: [
                Icon(
                  bpm == null ? Icons.favorite_border : Icons.favorite,
                  color: bpm == null
                      ? theme.colorScheme.onSurfaceVariant
                      : Colors.red,
                  size: 40,
                ),
                const SizedBox(width: 12),
                Text(
                  bpm?.toString() ?? '--',
                  style: const TextStyle(
                    fontSize: 72,
                    fontWeight: FontWeight.w300,
                  ),
                ),
                const SizedBox(width: 8),
                Text(
                  'bpm',
                  style: TextStyle(
                    fontSize: 20,
                    color: theme.colorScheme.onSurfaceVariant,
                  ),
                ),
              ],
            ),
            const SizedBox(height: 8),
            Text(
              strapStatusText(heartRate, now),
              textAlign: TextAlign.center,
              style: TextStyle(color: theme.colorScheme.onSurfaceVariant),
            ),
            const SizedBox(height: 24),
            _InfoRow('Connection', switch (heartRate.connection) {
              StrapConnection.connected => 'Connected',
              StrapConnection.connecting => 'Connecting…',
              StrapConnection.disconnected => 'Not connected',
              StrapConnection.none => 'Not paired',
            }),
            _InfoRow('Skin contact', switch (reading?.skinContact) {
              _ when reading == null => '—',
              true => 'Yes',
              false => 'No: damp the electrodes and tighten the strap',
              null => 'Not reported by this strap',
            }),
            _InfoRow(
              'R-R intervals',
              reading == null
                  ? '—'
                  : reading.rrIntervalsMs.isEmpty
                  ? 'Not in the last reading'
                  : '${reading.rrIntervalsMs.join(', ')} ms',
            ),
            if (reading?.energyExpendedKj != null)
              _InfoRow('Energy expended', '${reading!.energyExpendedKj} kJ'),
            _InfoRow(
              'Last reading',
              lastAt == null || reading == null
                  ? '—'
                  : _ago(now.difference(lastAt)),
            ),
            _InfoRow(
              'Battery',
              heartRate.batteryPercent == null
                  ? 'Unknown'
                  : '${heartRate.batteryPercent}%',
            ),
            _InfoRow(
              'Signal',
              heartRate.isConnected && _rssi != null
                  ? signalLabel(_rssi!)
                  : '—',
            ),
            _InfoRow('Device ID', strap.id),
            const SizedBox(height: 24),
            if (!heartRate.isConnected)
              OutlinedButton.icon(
                onPressed: heartRate.connection == StrapConnection.connecting
                    ? null
                    : ref
                          .read(heartRateControllerProvider.notifier)
                          .reconnectNow,
                icon: const Icon(Icons.bluetooth_connected),
                label: const Text('Reconnect now'),
              ),
            TextButton(
              onPressed: () => _confirmForget(context),
              style: TextButton.styleFrom(
                foregroundColor: theme.colorScheme.error,
              ),
              child: const Text('Forget this strap'),
            ),
          ],
        ),
      ),
    );
  }

  static String _ago(Duration elapsed) {
    final seconds = elapsed.inSeconds;
    if (seconds < 1) return 'just now';
    if (seconds < 60) return '$seconds s ago';
    return '${elapsed.inMinutes} min ago';
  }

  Future<void> _confirmForget(BuildContext context) async {
    final confirmed = await showDialog<bool>(
      context: context,
      builder: (dialogContext) => AlertDialog(
        title: const Text('Forget this strap?'),
        content: const Text(
          'The app will disconnect and stop reconnecting to it. You can scan '
          'for it again any time.',
        ),
        actions: [
          TextButton(
            onPressed: () => Navigator.of(dialogContext).pop(false),
            child: const Text('Cancel'),
          ),
          TextButton(
            onPressed: () => Navigator.of(dialogContext).pop(true),
            child: const Text('Forget'),
          ),
        ],
      ),
    );
    if (confirmed != true) return;
    await ref.read(heartRateControllerProvider.notifier).forget();
    if (context.mounted) Navigator.of(context).pop();
  }
}

class _InfoRow extends StatelessWidget {
  final String label;
  final String value;

  const _InfoRow(this.label, this.value);

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    return Padding(
      padding: const EdgeInsets.symmetric(vertical: 6),
      child: Row(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          SizedBox(
            width: 130,
            child: Text(
              label,
              style: TextStyle(color: theme.colorScheme.onSurfaceVariant),
            ),
          ),
          Expanded(child: Text(value)),
        ],
      ),
    );
  }
}
