import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../ble/ble_sensor_controller.dart';
import '../ble/ble_sensor_service.dart';
import '../ble/paired_sensor_store.dart';
import '../ble/universal_ble_sensor_service.dart';
import 'crank_cadence.dart';
import 'csc_measurement.dart';

typedef CadenceSensorState = BleSensorState<CadenceReading>;

extension CadenceLinkReading on SensorLinkState<CadenceReading> {
  /// This sensor's pedalling cadence in rpm: null when not connected (or it
  /// sends no crank data), 0 once the crank has stopped.
  int? rpmAt(DateTime now) => connectedReading?.rpmAt(now);
}

extension CadenceSensorReading on CadenceSensorState {
  /// The sensor in use's cadence (see [CadenceLinkReading.rpmAt]).
  int? rpmAt(DateTime now) => inUseLink?.rpmAt(now);
}

final cadenceSensorServiceProvider = Provider<BleSensorService>(
  (ref) => UniversalBleSensorService(),
);

final pairedCadenceSensorStoreProvider = Provider<PairedSensorStore>(
  (ref) => const SecureStoragePairedSensorStore(
    key: 'cadence_sensors',
    // The one sensor the first test build of #266 remembered.
    legacyIdKey: 'cadence_sensor_id',
    legacyNameKey: 'cadence_sensor_name',
  ),
);

final cadenceSensorControllerProvider =
    NotifierProvider<CadenceSensorController, CadenceSensorState>(
      CadenceSensorController.new,
    );

/// The paired cycling cadence sensors (issue #266): any sensor using the
/// standard Cycling Speed and Cadence service (0x1816), e.g. Wahoo RPM
/// Cadence, read from CSC Measurement (0x2A5B). Pairs, remembers and
/// reconnects exactly like the heart rate strap.
class CadenceSensorController extends BleSensorController<CadenceReading> {
  @override
  BleSensorService get service => ref.read(cadenceSensorServiceProvider);

  @override
  PairedSensorStore get store => ref.read(pairedCadenceSensorStoreProvider);

  @override
  String get serviceUuid => '1816';

  @override
  String get measurementUuid => '2a5b';

  @override
  Stream<CadenceReading> decode(Stream<List<int>> notifications) {
    // Fresh per connection: the counters' baseline doesn't survive a drop.
    final cadence = CrankCadence();
    return notifications
        .map(parseCscMeasurement)
        .where((m) => m != null)
        .map((m) => cadence.add(m!, now()));
  }
}
