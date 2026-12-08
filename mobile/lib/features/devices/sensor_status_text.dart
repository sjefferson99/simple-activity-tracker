import '../../core/ble/ble_sensor_controller.dart';
import 'sensor_kind.dart';

/// One-line status for paired sensor [id], shared by the Connected devices
/// list and the sensor's own screen.
String sensorStatusText(
  SensorKind kind,
  BleSensorState<Object?> state,
  String id,
  DateTime now,
) {
  if (state.setAside.contains(id)) {
    return 'Not in use: you chose another ${kind.noun}.';
  }
  final link = state.linkOf(id);
  final battery = link.batteryPercent;
  final batteryText = switch (battery) {
    null => '',
    _ when isLowBattery(battery) => ' · battery LOW ($battery%)',
    _ => ' · battery $battery%',
  };
  final lastBattery = state.sensorById(id)?.batteryPercent;
  final lowWhenLastSeen = isLowBattery(lastBattery)
      ? ' Its battery was low ($lastBattery%) when last connected.'
      : '';
  final reading =
      kind.liveValue(
        link,
        now,
        wheelCircumferenceMm: state.sensorById(id)?.wheelCircumferenceMm,
      ) ??
      'waiting for a reading';
  return switch (link.connection) {
    SensorConnection.connected when state.inUseId == id =>
      'In use · $reading$batteryText',
    SensorConnection.connected => 'Connected · $reading$batteryText',
    SensorConnection.connecting => 'Connecting…',
    SensorConnection.disconnected || SensorConnection.none =>
      switch (kind) {
            SensorKind.heartRate =>
              'Not connected. Reconnects automatically once the strap is on.',
            SensorKind.cadence =>
              'Not connected. Reconnects automatically once you turn the '
                  'crank.',
            SensorKind.speed =>
              'Not connected. Reconnects automatically once the wheel '
                  'turns.',
          } +
          lowWhenLastSeen,
  };
}

/// A rough, readable label for a signal strength in dBm.
String signalLabel(int rssi) {
  final quality = rssi >= -65
      ? 'strong'
      : rssi >= -80
      ? 'good'
      : 'weak';
  return '$quality ($rssi dBm)';
}
