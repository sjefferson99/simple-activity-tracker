import 'dart:async';

import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../../core/ble/ble_sensor_controller.dart';
import '../../core/heart_rate/heart_rate_controller.dart';
import 'sensor_detail_widgets.dart';
import 'sensor_kind.dart';
import 'sensor_status_text.dart';

/// A paired strap in detail (issue #243): live heart rate, skin contact,
/// R-R intervals, battery and signal, plus Rename, Use this strap,
/// Reconnect and Forget.
class HeartRateStrapScreen extends ConsumerStatefulWidget {
  final String sensorId;

  const HeartRateStrapScreen({required this.sensorId, super.key});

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
      rssi = await ref
          .read(heartRateControllerProvider.notifier)
          .readRssi(widget.sensorId);
    }
    if (mounted) setState(() => _rssi = rssi);
  }

  @override
  Widget build(BuildContext context) {
    final heartRate = ref.watch(heartRateControllerProvider);
    final theme = Theme.of(context);
    final id = widget.sensorId;
    final strap = heartRate.sensorById(id);
    final link = heartRate.linkOf(id);
    final now = DateTime.now();

    if (strap == null) {
      return Scaffold(
        appBar: AppBar(title: const Text('Heart rate strap')),
        body: const Center(child: Text('No strap paired')),
      );
    }

    final reading = link.connectedReading;
    final bpm = link.bpmAt(now);
    final lastAt = link.latestAt;

    return Scaffold(
      appBar: AppBar(
        title: Text(strap.name),
        actions: [SensorRenameButton(kind: SensorKind.heartRate, id: id)],
      ),
      body: SafeArea(
        child: ListView(
          padding: const EdgeInsets.all(16),
          children: [
            const SizedBox(height: 8),
            SensorLiveValue(
              icon: bpm == null ? Icons.favorite_border : Icons.favorite,
              color: bpm == null
                  ? theme.colorScheme.onSurfaceVariant
                  : Colors.red,
              value: bpm?.toString() ?? '--',
              unit: 'bpm',
            ),
            const SizedBox(height: 8),
            Text(
              sensorStatusText(SensorKind.heartRate, heartRate, id, now),
              textAlign: TextAlign.center,
              style: TextStyle(color: theme.colorScheme.onSurfaceVariant),
            ),
            const SizedBox(height: 24),
            SensorInfoRow('Connection', switch (link.connection) {
              SensorConnection.connected => 'Connected',
              SensorConnection.connecting => 'Connecting…',
              SensorConnection.disconnected => 'Not connected',
              SensorConnection.none => 'Not paired',
            }),
            SensorInfoRow('Skin contact', switch (reading?.skinContact) {
              _ when reading == null => '—',
              true => 'Yes',
              false => 'No: damp the electrodes and tighten the strap',
              null => 'Not reported by this strap',
            }),
            SensorInfoRow(
              'R-R intervals',
              reading == null
                  ? '—'
                  : reading.rrIntervalsMs.isEmpty
                  ? 'Not in the last reading'
                  : '${reading.rrIntervalsMs.join(', ')} ms',
            ),
            if (reading?.energyExpendedKj != null)
              SensorInfoRow(
                'Energy expended',
                '${reading!.energyExpendedKj} kJ',
              ),
            SensorInfoRow(
              'Last reading',
              lastAt == null || reading == null
                  ? '—'
                  : sensorAgo(now.difference(lastAt)),
            ),
            SensorBatteryRow(sensor: strap, link: link),
            SensorInfoRow(
              'Signal',
              link.isConnected && _rssi != null ? signalLabel(_rssi!) : '—',
            ),
            SensorInfoRow('Device ID', strap.id),
            const SizedBox(height: 24),
            SensorActions(kind: SensorKind.heartRate, id: id),
          ],
        ),
      ),
    );
  }
}
