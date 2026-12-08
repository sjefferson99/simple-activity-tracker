import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../../core/ble/ble_sensor_controller.dart';
import '../../core/cadence/cadence_sensor_controller.dart';
import '../../core/cadence/crank_cadence.dart';
import '../../core/heart_rate/heart_rate_controller.dart';
import '../../core/heart_rate/heart_rate_measurement.dart';

/// The kinds of Bluetooth sensor the app pairs. Several of each can be
/// paired; one of each is in use at a time.
enum SensorKind {
  /// Issue #243.
  heartRate,

  /// Issue #266.
  cadence;

  /// "strap" / "sensor", as in "Add a strap", "Forget this strap".
  String get noun => switch (this) {
    heartRate => 'strap',
    cadence => 'sensor',
  };

  /// The section title on the Connected devices screen.
  String get title => switch (this) {
    heartRate => 'Heart rate strap',
    cadence => 'Cadence sensor',
  };

  /// The connected / not-connected icons. Cadence is a turning crank
  /// (rotation arrows), not a bike: a bike would read as the wheel speed
  /// sensor (#267, which gets Icons.speed) or as cycling in general, and a
  /// cadence sensor could as well be a foot pod. The rotation icon has no
  /// outline form, so for cadence only the colour shows the connection.
  IconData get connectedIcon => switch (this) {
    heartRate => Icons.favorite,
    cadence => Icons.autorenew,
  };

  IconData get disconnectedIcon => switch (this) {
    heartRate => Icons.favorite_border,
    cadence => Icons.autorenew,
  };

  /// The connected icon's colour.
  Color get color => switch (this) {
    heartRate => Colors.red,
    cadence => Colors.blue,
  };

  /// This kind's controller.
  BleSensorController<Object?> controller(Ref ref) => switch (this) {
    heartRate => ref.read(heartRateControllerProvider.notifier),
    cadence => ref.read(cadenceSensorControllerProvider.notifier),
  };

  /// This kind's controller, from a widget.
  BleSensorController<Object?> controllerOf(WidgetRef ref) => switch (this) {
    heartRate => ref.read(heartRateControllerProvider.notifier),
    cadence => ref.read(cadenceSensorControllerProvider.notifier),
  };

  /// This kind's state, watched.
  BleSensorState<Object?> watch(WidgetRef ref) => switch (this) {
    heartRate => ref.watch(heartRateControllerProvider),
    cadence => ref.watch(cadenceSensorControllerProvider),
  };

  /// [link]'s live value, e.g. "142 bpm" or "88 rpm", or null with none.
  String? liveValue(SensorLinkState<Object?> link, DateTime now) =>
      switch (this) {
        heartRate => switch ((link as SensorLinkState<HeartRateMeasurement>)
            .bpmAt(now)) {
          final bpm? => '$bpm bpm',
          null => null,
        },
        cadence => switch ((link as SensorLinkState<CadenceReading>).rpmAt(
          now,
        )) {
          final rpm? => '$rpm rpm',
          null when link.connectedReading?.hasCrankData == false =>
            'no crank data (a speed-only sensor?)',
          null => null,
        },
      };

  /// How to tell sensors apart in the "which one?" question.
  String get identifyHint => switch (this) {
    heartRate =>
      'Your strap is the one showing your heart rate. Straps nobody is '
          'wearing read "--".',
    cadence =>
      'Turn the crank of the bike you\'re riding: its sensor is the one '
          'whose rpm goes up.',
  };
}
