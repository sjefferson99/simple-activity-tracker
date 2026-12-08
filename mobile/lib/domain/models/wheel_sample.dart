/// One reading from a ride's wheel speed sensor (issue #267), as fed to
/// `MetricsEngine.addWheel`. Pure Dart, like `TrackPoint`: the domain never
/// sees BLE types.
class WheelSample {
  /// When the reading arrived, on the phone's clock.
  final DateTime at;

  /// Which sensor connection [revolutions] counts on. Counts from two
  /// connections can't be subtracted.
  final int link;

  /// Wheel turns counted on [link] so far. Never goes backwards on one link.
  final int revolutions;

  final double circumferenceMeters;

  /// The wheel's speed in m/s at [at], or null with no rate yet.
  final double? speedMps;

  const WheelSample({
    required this.at,
    required this.link,
    required this.revolutions,
    required this.circumferenceMeters,
    this.speedMps,
  });
}
