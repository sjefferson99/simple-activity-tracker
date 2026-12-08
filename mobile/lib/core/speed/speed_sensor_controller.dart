import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../ble/ble_sensor_controller.dart';
import '../ble/ble_sensor_service.dart';
import '../ble/paired_sensor_store.dart';
import '../ble/universal_ble_sensor_service.dart';
import '../cadence/cadence_sensor_controller.dart';
import '../cadence/csc_reading.dart';
import 'wheel_speed.dart';

typedef SpeedSensorState = BleSensorState<CscReading>;

final speedSensorServiceProvider = Provider<BleSensorService>(
  (ref) => UniversalBleSensorService(),
);

final pairedSpeedSensorStoreProvider = Provider<PairedSensorStore>(
  (ref) => const SecureStoragePairedSensorStore(key: 'speed_sensors'),
);

final speedSensorControllerProvider =
    NotifierProvider<SpeedSensorController, SpeedSensorState>(
      SpeedSensorController.new,
    );

/// The paired wheel speed sensors (issue #267): any sensor using the
/// standard Cycling Speed and Cadence service (0x1816), e.g. Wahoo RPM
/// Speed, read from CSC Measurement (0x2A5B), the same as the cadence sensor.
/// Pairs, remembers and reconnects exactly like it. A combo sensor's crank
/// data is kept too, and gives the ride its cadence when no cadence sensor
/// is in use.
class SpeedSensorController extends BleSensorController<CscReading> {
  @override
  BleSensorService get service => ref.read(speedSensorServiceProvider);

  @override
  PairedSensorStore get store => ref.read(pairedSpeedSensorStoreProvider);

  @override
  String get serviceUuid => '1816';

  @override
  String get measurementUuid => '2a5b';

  @override
  Stream<CscReading> decode(Stream<List<int>> notifications) =>
      CscDecoder.decode(notifications, now);
}

/// The wheel circumference of [sensor] in metres: its own setting, else
/// [defaultWheelCircumferenceMm].
double wheelCircumferenceMetersOf(PairedSensor? sensor) =>
    (sensor?.wheelCircumferenceMm ?? defaultWheelCircumferenceMm) / 1000;

/// The sensor giving a ride its wheel speed right now (issue #267).
class WheelSource {
  final String sensorId;
  final WheelReading reading;

  /// When [reading] arrived, on the phone's clock.
  final DateTime at;
  final double circumferenceMeters;

  const WheelSource({
    required this.sensorId,
    required this.reading,
    required this.at,
    required this.circumferenceMeters,
  });

  /// The speed in m/s at [now] (see [WheelReading.speedMpsAt]).
  double? speedMpsAt(DateTime now) =>
      reading.speedMpsAt(now, circumferenceMeters);
}

/// Where a ride's wheel speed comes from: the speed sensor in use, else a
/// combo sensor paired as the cadence sensor. Null when neither is
/// connected and sending wheel data.
///
/// A sensor's wheel counts only once the wheel has turned on this
/// connection: a combo sensor fitted without its wheel magnet (or with a
/// stuck counter) sends wheel data that never moves, and taken at its word
/// it would hold the ride's distance at 0 instead of leaving it to GPS.
WheelSource? wheelSourceOf(SpeedSensorState speed, CadenceSensorState cadence) {
  for (final state in [speed, cadence]) {
    final link = state.inUseLink;
    final reading = link?.connectedReading;
    final at = link?.latestAt;
    if (reading == null || at == null || reading.wheel.revolutions <= 0) {
      continue;
    }
    return WheelSource(
      sensorId: state.inUseId!,
      reading: reading.wheel,
      at: at,
      circumferenceMeters: wheelCircumferenceMetersOf(state.inUse),
    );
  }
  return null;
}

/// Where a ride's pedalling cadence comes from: the cadence sensor in use,
/// else a combo sensor paired as the speed sensor (issue #267).
///
/// Null means no cadence tile: neither is connected with crank data (a
/// cadence sensor that's connected but hasn't sent any yet still gets the
/// tile, reading "--").
({int? rpm})? crankCadenceOf(
  CadenceSensorState cadence,
  SpeedSensorState speed,
  DateTime now,
) {
  final crank = cadence.connectedReading;
  if (cadence.isConnected && (crank == null || crank.hasCrankData)) {
    return (rpm: cadence.rpmAt(now));
  }
  final combo = speed.connectedReading;
  if (combo != null && combo.hasCrankData) return (rpm: combo.rpmAt(now));
  // A speed-only sensor paired as the cadence sensor: still the cadence
  // sensor, reading "--".
  if (cadence.isConnected) return (rpm: null);
  return null;
}
