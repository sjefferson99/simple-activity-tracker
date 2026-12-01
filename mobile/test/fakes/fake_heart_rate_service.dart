import 'dart:async';

import 'package:simple_activity_tracker/core/heart_rate/heart_rate_measurement.dart';
import 'package:simple_activity_tracker/core/heart_rate/heart_rate_service.dart';
import 'package:simple_activity_tracker/core/heart_rate/paired_strap_store.dart';

/// A scriptable strap: tests decide whether connecting succeeds, push
/// readings and drop the connection.
class FakeHeartRateService implements HeartRateService {
  HeartRateAvailability availability = HeartRateAvailability.ready;

  /// Whether the next connect() succeeds.
  bool connectSucceeds = true;
  int? batteryPercent = 80;

  /// Whether the next subscribeHeartRate() throws.
  bool subscribeFails = false;

  /// Whether the strap drops the connection while subscribeHeartRate() is
  /// in progress (before it returns).
  bool dropDuringSubscribe = false;
  int? rssi = -60;

  final List<String> connectCalls = [];
  final List<String> disconnectCalls = [];
  int requestAvailabilityCalls = 0;

  final scanResults = StreamController<HeartRateDeviceInfo>.broadcast();
  bool scanning = false;

  StreamController<bool>? _connection;
  StreamController<HeartRateMeasurement>? _readings;

  @override
  Future<HeartRateAvailability> checkAvailability() async => availability;

  @override
  Future<HeartRateAvailability> requestAvailability() async {
    requestAvailabilityCalls++;
    return availability;
  }

  @override
  Stream<HeartRateDeviceInfo> scan() {
    late final StreamController<HeartRateDeviceInfo> controller;
    StreamSubscription<HeartRateDeviceInfo>? sub;
    controller = StreamController(
      onListen: () {
        scanning = true;
        sub = scanResults.stream.listen(controller.add);
      },
      onCancel: () {
        scanning = false;
        return sub?.cancel();
      },
    );
    return controller.stream;
  }

  @override
  Future<void> connect(String deviceId, {required Duration timeout}) async {
    connectCalls.add(deviceId);
    if (!connectSucceeds) throw StateError('strap not found');
    _connection = StreamController<bool>.broadcast();
    _readings = StreamController<HeartRateMeasurement>.broadcast();
  }

  @override
  Future<void> disconnect(String deviceId) async {
    disconnectCalls.add(deviceId);
  }

  @override
  Stream<bool> connectionChanges(String deviceId) => _connection!.stream;

  @override
  Future<Stream<HeartRateMeasurement>> subscribeHeartRate(
    String deviceId,
  ) async {
    if (subscribeFails) {
      subscribeFails = false;
      throw StateError('no heart rate service');
    }
    if (dropDuringSubscribe) {
      dropDuringSubscribe = false;
      _connection!.add(false);
      // Let the listener see the drop before this returns.
      await Future<void>.delayed(Duration.zero);
    }
    return _readings!.stream;
  }

  @override
  Future<int?> readBatteryPercent(String deviceId) async => batteryPercent;

  @override
  Future<int?> readRssi(String deviceId) async => rssi;

  void emitReading(int bpm, {bool? skinContact = true}) =>
      _readings!.add(HeartRateMeasurement(bpm: bpm, skinContact: skinContact));

  /// The strap goes out of range or is taken off.
  void dropConnection() => _connection!.add(false);
}

class FakePairedStrapStore implements PairedStrapStore {
  PairedStrap? stored;

  FakePairedStrapStore([this.stored]);

  @override
  Future<PairedStrap?> load() async => stored;

  @override
  Future<void> save(PairedStrap strap) async => stored = strap;

  @override
  Future<void> clear() async => stored = null;
}
