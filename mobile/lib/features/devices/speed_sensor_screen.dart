import 'dart:async';

import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../../core/ble/ble_sensor_controller.dart';
import '../../core/speed/speed_sensor_controller.dart';
import '../../core/units/units.dart';
import 'sensor_detail_widgets.dart';
import 'sensor_kind.dart';
import 'sensor_status_text.dart';
import 'wheel_size_tile.dart';

/// A paired wheel speed sensor in detail (issue #267): live speed, wheel
/// turns, wheel size, battery and signal, plus Rename, Use this sensor,
/// Reconnect and Forget. Spin the wheel to check it before a ride.
class SpeedSensorScreen extends ConsumerStatefulWidget {
  final String sensorId;

  const SpeedSensorScreen({required this.sensorId, super.key});

  @override
  ConsumerState<SpeedSensorScreen> createState() => _SpeedSensorScreenState();
}

class _SpeedSensorScreenState extends ConsumerState<SpeedSensorScreen> {
  /// Refreshes "last reading" and the wheel-stopped 0 even when no new
  /// notification arrives, and polls the signal strength.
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
          .read(speedSensorControllerProvider.notifier)
          .readRssi(widget.sensorId);
    }
    if (mounted) setState(() => _rssi = rssi);
  }

  @override
  Widget build(BuildContext context) {
    final sensors = ref.watch(speedSensorControllerProvider);
    final theme = Theme.of(context);
    final id = widget.sensorId;
    final sensor = sensors.sensorById(id);
    final link = sensors.linkOf(id);
    final now = DateTime.now();

    if (sensor == null) {
      return Scaffold(
        appBar: AppBar(title: const Text('Speed sensor')),
        body: const Center(child: Text('No sensor paired')),
      );
    }

    final reading = link.connectedReading;
    final mps = reading?.wheel.speedMpsAt(
      now,
      wheelCircumferenceMetersOf(sensor),
    );
    final rpm = reading != null && reading.hasCrankData
        ? reading.rpmAt(now)
        : null;
    final lastAt = link.latestAt;

    return Scaffold(
      appBar: AppBar(
        title: Text(sensor.name),
        actions: [SensorRenameButton(kind: SensorKind.speed, id: id)],
      ),
      body: SafeArea(
        child: ListView(
          padding: const EdgeInsets.all(16),
          children: [
            const SizedBox(height: 8),
            SensorLiveValue(
              icon: SensorKind.speed.connectedIcon,
              color: mps == null
                  ? theme.colorScheme.onSurfaceVariant
                  : SensorKind.speed.color,
              value: mps == null ? '--' : formatKmh(mps),
              unit: 'km/h',
            ),
            const SizedBox(height: 8),
            Text(
              sensorStatusText(SensorKind.speed, sensors, id, now),
              textAlign: TextAlign.center,
              style: TextStyle(color: theme.colorScheme.onSurfaceVariant),
            ),
            const SizedBox(height: 24),
            WheelSizeTile(kind: SensorKind.speed, sensor: sensor),
            SensorInfoRow('Connection', switch (link.connection) {
              SensorConnection.connected => 'Connected',
              SensorConnection.connecting => 'Connecting…',
              SensorConnection.disconnected => 'Not connected',
              SensorConnection.none => 'Not paired',
            }),
            SensorInfoRow('Wheel turns', switch (reading) {
              null => '—',
              _ when !reading.hasWheelData =>
                'None: this looks like a cadence-only sensor',
              _ => '${reading.wheel.revolutions} since it connected',
            }),
            // A combo sensor: its crank data gives rides their cadence
            // whenever no cadence sensor is in use.
            if (reading != null && reading.hasCrankData)
              SensorInfoRow('Cadence', rpm == null ? '--' : '$rpm rpm'),
            SensorInfoRow(
              'Last reading',
              lastAt == null || reading == null
                  ? '—'
                  : sensorAgo(now.difference(lastAt)),
            ),
            SensorBatteryRow(sensor: sensor, link: link),
            SensorInfoRow(
              'Signal',
              link.isConnected && _rssi != null ? signalLabel(_rssi!) : '—',
            ),
            SensorInfoRow('Device ID', sensor.id),
            const SizedBox(height: 24),
            SensorActions(kind: SensorKind.speed, id: id),
          ],
        ),
      ),
    );
  }
}
