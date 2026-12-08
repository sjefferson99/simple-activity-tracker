import 'dart:async';

import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../../core/ble/ble_sensor_controller.dart';
import '../../core/cadence/cadence_sensor_controller.dart';
import '../../core/speed/speed_sensor_controller.dart';
import '../../core/units/units.dart';
import 'sensor_detail_widgets.dart';
import 'sensor_kind.dart';
import 'sensor_status_text.dart';
import 'wheel_size_tile.dart';

/// A paired cadence sensor in detail (issue #266): live rpm, crank
/// revolutions, battery and signal, plus Rename, Use this sensor, Reconnect
/// and Forget. Spin the crank to check it before a ride.
class CadenceSensorScreen extends ConsumerStatefulWidget {
  final String sensorId;

  const CadenceSensorScreen({required this.sensorId, super.key});

  @override
  ConsumerState<CadenceSensorScreen> createState() =>
      _CadenceSensorScreenState();
}

class _CadenceSensorScreenState extends ConsumerState<CadenceSensorScreen> {
  /// Refreshes "last reading" and the crank-stopped 0 even when no new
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
          .read(cadenceSensorControllerProvider.notifier)
          .readRssi(widget.sensorId);
    }
    if (mounted) setState(() => _rssi = rssi);
  }

  @override
  Widget build(BuildContext context) {
    final cadence = ref.watch(cadenceSensorControllerProvider);
    final theme = Theme.of(context);
    final id = widget.sensorId;
    final sensor = cadence.sensorById(id);
    final link = cadence.linkOf(id);
    final now = DateTime.now();

    if (sensor == null) {
      return Scaffold(
        appBar: AppBar(title: const Text('Cadence sensor')),
        body: const Center(child: Text('No sensor paired')),
      );
    }

    final reading = link.connectedReading;
    final rpm = link.rpmAt(now);
    // A combo sensor (issue #267): its wheel data gives rides their speed
    // whenever no speed sensor is in use.
    final combo = reading != null && reading.hasWheelData;
    final wheelMps = combo
        ? reading.wheel.speedMpsAt(now, wheelCircumferenceMetersOf(sensor))
        : null;
    final lastAt = link.latestAt;

    return Scaffold(
      appBar: AppBar(
        title: Text(sensor.name),
        actions: [SensorRenameButton(kind: SensorKind.cadence, id: id)],
      ),
      body: SafeArea(
        child: ListView(
          padding: const EdgeInsets.all(16),
          children: [
            const SizedBox(height: 8),
            SensorLiveValue(
              icon: rpm == null
                  ? SensorKind.cadence.disconnectedIcon
                  : SensorKind.cadence.connectedIcon,
              color: rpm == null
                  ? theme.colorScheme.onSurfaceVariant
                  : Colors.blue,
              value: rpm?.toString() ?? '--',
              unit: 'rpm',
            ),
            const SizedBox(height: 8),
            Text(
              sensorStatusText(SensorKind.cadence, cadence, id, now),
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
            if (combo) ...[
              SensorInfoRow(
                'Speed',
                wheelMps == null ? '--' : '${formatKmh(wheelMps)} km/h',
              ),
              WheelSizeTile(kind: SensorKind.cadence, sensor: sensor),
            ],
            SensorInfoRow(
              'Crank revolutions',
              switch (reading?.crank.crankRevolutions) {
                _ when reading == null => '—',
                final revs? => '$revs (the sensor\'s own count)',
                null => 'None: this looks like a speed-only sensor',
              },
            ),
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
            SensorActions(kind: SensorKind.cadence, id: id),
          ],
        ),
      ),
    );
  }
}
