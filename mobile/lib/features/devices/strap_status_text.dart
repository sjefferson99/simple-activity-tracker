import '../../core/heart_rate/heart_rate_controller.dart';

/// One-line status for a paired strap, shared by the Connected devices list
/// and the strap's own screen.
String strapStatusText(HeartRateState state, DateTime now) {
  final battery = state.batteryPercent;
  final batteryText = battery == null ? '' : ' · battery $battery%';
  return switch (state.connection) {
    StrapConnection.connected => switch (state.bpmAt(now)) {
      final bpm? => 'Connected · $bpm bpm$batteryText',
      null => 'Connected · waiting for a reading$batteryText',
    },
    StrapConnection.connecting => 'Connecting…',
    StrapConnection.disconnected =>
      'Not connected. Reconnects automatically once the strap is on.',
    StrapConnection.none => 'No strap paired',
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
