import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../../core/ble/ble_sensor_controller.dart';
import '../../core/cadence/cadence_sensor_controller.dart';
import '../../core/cadence/csc_reading.dart';
import '../../core/heart_rate/heart_rate_controller.dart';
import '../../core/heart_rate/heart_rate_measurement.dart';
import '../../core/speed/speed_sensor_controller.dart';
import '../../core/speed/wheel_speed.dart';
import '../../core/units/units.dart';

/// The kinds of Bluetooth sensor the app pairs. Several of each can be
/// paired; one of each is in use at a time.
enum SensorKind {
  /// Issue #243.
  heartRate,

  /// Issue #266.
  cadence,

  /// A wheel speed sensor, issue #267.
  speed;

  /// "strap" / "sensor", as in "Add a strap", "Forget this strap".
  String get noun => switch (this) {
    heartRate => 'strap',
    cadence || speed => 'sensor',
  };

  /// The section title on the Connected devices screen.
  String get title => switch (this) {
    heartRate => 'Heart rate strap',
    cadence => 'Cadence sensor',
    speed => 'Speed sensor',
  };

  /// Whether this kind is only used on rides.
  bool get ridesOnly => switch (this) {
    heartRate => false,
    cadence || speed => true,
  };

  /// The other kind using the same Bluetooth service (cycling speed and
  /// cadence), if any. One sensor can't be paired as both: a combo sensor
  /// paired as either feeds both features.
  SensorKind? get sharesServiceWith => switch (this) {
    heartRate => null,
    cadence => speed,
    speed => cadence,
  };

  /// The connected / not-connected icons. Cadence is a turning crank
  /// (rotation arrows), not a bike: a bike would read as the wheel speed
  /// sensor (#267, which gets Icons.speed) or as cycling in general, and a
  /// cadence sensor could as well be a foot pod. The rotation and
  /// speedometer icons have no outline form, so for those only the colour
  /// shows the connection.
  IconData get connectedIcon => switch (this) {
    heartRate => Icons.favorite,
    cadence => Icons.autorenew,
    speed => Icons.speed,
  };

  IconData get disconnectedIcon => switch (this) {
    heartRate => Icons.favorite_border,
    cadence => Icons.autorenew,
    speed => Icons.speed,
  };

  /// The connected icon's colour.
  Color get color => switch (this) {
    heartRate => Colors.red,
    cadence => Colors.blue,
    speed => Colors.green,
  };

  /// This kind's controller.
  BleSensorController<Object?> controller(Ref ref) => switch (this) {
    heartRate => ref.read(heartRateControllerProvider.notifier),
    cadence => ref.read(cadenceSensorControllerProvider.notifier),
    speed => ref.read(speedSensorControllerProvider.notifier),
  };

  /// This kind's controller, from a widget.
  BleSensorController<Object?> controllerOf(WidgetRef ref) => switch (this) {
    heartRate => ref.read(heartRateControllerProvider.notifier),
    cadence => ref.read(cadenceSensorControllerProvider.notifier),
    speed => ref.read(speedSensorControllerProvider.notifier),
  };

  /// This kind's state, watched.
  BleSensorState<Object?> watch(WidgetRef ref) => switch (this) {
    heartRate => ref.watch(heartRateControllerProvider),
    cadence => ref.watch(cadenceSensorControllerProvider),
    speed => ref.watch(speedSensorControllerProvider),
  };

  /// [link]'s live value, e.g. "142 bpm" or "88 rpm", or null with none. A
  /// speed is for a wheel of [wheelCircumferenceMm], the default when null.
  String? liveValue(
    SensorLinkState<Object?> link,
    DateTime now, {
    int? wheelCircumferenceMm,
  }) =>
      switch (this) {
        heartRate => switch ((link as SensorLinkState<HeartRateMeasurement>)
            .bpmAt(now)) {
          final bpm? => '$bpm bpm',
          null => null,
        },
        cadence => switch ((link as SensorLinkState<CscReading>).rpmAt(
          now,
        )) {
          final rpm? => '$rpm rpm',
          null when link.connectedReading?.hasCrankData == false =>
            'no crank data (a speed-only sensor?)',
          null => null,
        },
        speed => speedLiveValue(
          link as SensorLinkState<CscReading>,
          now,
          circumferenceMm: wheelCircumferenceMm,
        ),
      };

  /// A speed sensor's live value, e.g. "24.3 km/h", for a wheel of
  /// [circumferenceMm] (the default when null). In km/h whatever the split
  /// unit: this is the sensor's own reading, shown to check it works.
  static String? speedLiveValue(
    SensorLinkState<CscReading> link,
    DateTime now, {
    int? circumferenceMm,
  }) {
    final reading = link.connectedReading;
    if (reading == null) return null;
    if (!reading.hasWheelData) {
      return reading.hasCrankData
          ? 'no wheel data (a cadence-only sensor?)'
          : null;
    }
    final mps = reading.wheel.speedMpsAt(
      now,
      (circumferenceMm ?? defaultWheelCircumferenceMm) / 1000,
    );
    return mps == null ? null : '${formatKmh(mps)} km/h';
  }

  /// How to tell sensors apart in the "which one?" question.
  String get identifyHint => switch (this) {
    heartRate =>
      'Your strap is the one showing your heart rate. Straps nobody is '
          'wearing read "--".',
    cadence =>
      'Turn the crank of the bike you\'re riding: its sensor is the one '
          'whose rpm goes up.',
    speed =>
      "Spin the back wheel of the bike you're riding: its sensor is the "
          'one whose speed goes up.',
  };
}
