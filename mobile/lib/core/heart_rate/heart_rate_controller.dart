import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../ble/ble_sensor_controller.dart';
import '../ble/ble_sensor_service.dart';
import '../ble/paired_sensor_store.dart';
import '../ble/universal_ble_sensor_service.dart';
import 'heart_rate_measurement.dart';

/// A reading older than this no longer counts as the current heart rate: the
/// strap sends about one a second, so a gap this long means it has lost skin
/// contact or is about to drop the connection.
const heartRateStaleAfter = Duration(seconds: 5);

typedef HeartRateState = BleSensorState<HeartRateMeasurement>;

extension HeartRateLinkReading on SensorLinkState<HeartRateMeasurement> {
  /// This strap's current bpm, or null when not connected or the last
  /// reading is older than [heartRateStaleAfter].
  int? bpmAt(DateTime now) {
    final reading = connectedReading;
    final at = latestAt;
    if (reading == null || at == null) return null;
    return now.difference(at) <= heartRateStaleAfter ? reading.bpm : null;
  }
}

extension HeartRateReading on HeartRateState {
  /// The strap in use's current bpm (see [HeartRateLinkReading.bpmAt]).
  int? bpmAt(DateTime now) => inUseLink?.bpmAt(now);
}

final heartRateServiceProvider = Provider<BleSensorService>(
  (ref) => UniversalBleSensorService(),
);

final pairedStrapStoreProvider = Provider<PairedSensorStore>(
  (ref) => const SecureStoragePairedSensorStore(
    key: 'hr_straps',
    // The one strap remembered before several could be paired.
    legacyIdKey: 'hr_strap_id',
    legacyNameKey: 'hr_strap_name',
  ),
);

final heartRateControllerProvider =
    NotifierProvider<HeartRateController, HeartRateState>(
      HeartRateController.new,
    );

/// The paired heart rate straps (issue #243): any strap using the standard
/// Heart Rate service (0x180D), read from Heart Rate Measurement (0x2A37).
class HeartRateController extends BleSensorController<HeartRateMeasurement> {
  @override
  BleSensorService get service => ref.read(heartRateServiceProvider);

  @override
  PairedSensorStore get store => ref.read(pairedStrapStoreProvider);

  @override
  String get serviceUuid => '180d';

  @override
  String get measurementUuid => '2a37';

  @override
  Stream<HeartRateMeasurement> decode(Stream<List<int>> notifications) =>
      notifications
          .map(parseHeartRateMeasurement)
          .where((m) => m != null)
          .cast<HeartRateMeasurement>();
}
