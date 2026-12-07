import '../../core/location/location_sample.dart';

/// A single accepted point in a run's track. Distinct from [LocationSample]
/// so the domain layer never depends on how a fix was obtained.
class TrackPoint {
  final double latitude;
  final double longitude;
  final double? elevationMeters;
  final DateTime timestamp;
  final double accuracyMeters;

  /// See [LocationSample.hasAccuracy]. Defaults to true so call sites that
  /// construct a [TrackPoint] directly (tests, anything not sourced from a
  /// real GPS fix) don't spuriously fail the accuracy-measured check.
  final bool hasAccuracy;

  /// Raw platform-reported speed in meters/second; a `0.0` is only a
  /// trustworthy "stationary" when [hasSpeed] is true — see
  /// [LocationSample.speedMps].
  final double? speedMps;

  /// See [LocationSample.hasSpeed]. Defaults to false so a [TrackPoint] built
  /// without an explicit speed (tests, GPX round-trips) doesn't imply a
  /// measured-but-null speed.
  final bool hasSpeed;

  /// Heart rate from a connected strap when this fix arrived (issue #243),
  /// null with no strap or no recent reading. Written to the GPX as the
  /// standard Garmin `gpxtpx:hr`.
  final int? heartRateBpm;

  /// Cadence from the accelerometer around this fix (issue #253), in the
  /// unit of the standard Garmin `gpxtpx:cad` it's written as: rpm cycling,
  /// one foot's steps per minute on foot (see `gpxCadence`). Null with no
  /// clear rhythm.
  final int? cadence;

  const TrackPoint({
    required this.latitude,
    required this.longitude,
    required this.timestamp,
    required this.accuracyMeters,
    this.hasAccuracy = true,
    this.elevationMeters,
    this.speedMps,
    this.hasSpeed = false,
    this.heartRateBpm,
    this.cadence,
  });

  TrackPoint withHeartRate(int? bpm) => TrackPoint(
        latitude: latitude,
        longitude: longitude,
        elevationMeters: elevationMeters,
        timestamp: timestamp,
        accuracyMeters: accuracyMeters,
        hasAccuracy: hasAccuracy,
        speedMps: speedMps,
        hasSpeed: hasSpeed,
        heartRateBpm: bpm,
        cadence: cadence,
      );

  factory TrackPoint.fromSample(
    LocationSample sample, {
    int? heartRateBpm,
    int? cadence,
  }) =>
      TrackPoint(
        latitude: sample.latitude,
        longitude: sample.longitude,
        elevationMeters: sample.elevationMeters,
        timestamp: sample.timestamp,
        accuracyMeters: sample.accuracyMeters,
        hasAccuracy: sample.hasAccuracy,
        speedMps: sample.speedMps,
        hasSpeed: sample.hasSpeed,
        heartRateBpm: heartRateBpm,
        cadence: cadence,
      );
}
