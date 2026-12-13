import 'dart:async';

import 'package:simple_activity_tracker/core/ble/ble_sensor_service.dart';
import 'package:simple_activity_tracker/core/ble/paired_sensor_store.dart';

/// Scriptable Bluetooth sensors of one kind: tests decide which can be
/// connected to, push notifications and drop connections. One fake per
/// sensor kind (straps, cadence sensors), each overriding that kind's
/// service provider; several devices per fake.
///
/// The helpers' optional `id` picks a device; left out, it's the only one
/// connected.
class FakeBleSensorService implements BleSensorService {
  BleAvailability availability = BleAvailability.ready;

  /// Whether connect() succeeds, for devices not in [unreachable].
  bool connectSucceeds = true;

  /// Devices that can't be connected to (out of range, asleep).
  final Set<String> unreachable = {};
  int? batteryPercent = 80;

  /// Whether the next subscribe() throws.
  bool subscribeFails = false;

  /// Whether the sensor drops the connection while subscribe() is in
  /// progress (before it returns).
  bool dropDuringSubscribe = false;
  int? rssi = -60;

  final List<String> connectCalls = [];
  final List<String> disconnectCalls = [];
  int requestAvailabilityCalls = 0;

  final scanResults = StreamController<BleDeviceInfo>.broadcast();
  bool scanning = false;

  /// The service UUID of the last scan.
  String? scannedFor;

  /// The (service, characteristic) of the last subscribe().
  (String, String)? subscribedTo;

  final Map<String, StreamController<bool>> _connections = {};
  final Map<String, StreamController<List<int>>> _notifications = {};

  /// Devices currently connected (connect() succeeded, not yet dropped or
  /// disconnected).
  final Set<String> connected = {};

  @override
  Future<BleAvailability> checkAvailability() async => availability;

  @override
  Future<BleAvailability> requestAvailability() async {
    requestAvailabilityCalls++;
    return availability;
  }

  @override
  Stream<BleDeviceInfo> scan({required String serviceUuid}) {
    scannedFor = serviceUuid;
    late final StreamController<BleDeviceInfo> controller;
    StreamSubscription<BleDeviceInfo>? sub;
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
    if (!connectSucceeds || unreachable.contains(deviceId)) {
      throw StateError('sensor not found');
    }
    _connections[deviceId] = StreamController<bool>.broadcast();
    _notifications[deviceId] = StreamController<List<int>>.broadcast();
    connected.add(deviceId);
  }

  @override
  Future<void> disconnect(String deviceId) async {
    disconnectCalls.add(deviceId);
    connected.remove(deviceId);
  }

  @override
  Stream<bool> connectionChanges(String deviceId) =>
      _connections[deviceId]!.stream;

  @override
  Future<Stream<List<int>>> subscribe(
    String deviceId, {
    required String serviceUuid,
    required String characteristicUuid,
  }) async {
    subscribedTo = (serviceUuid, characteristicUuid);
    if (subscribeFails) {
      subscribeFails = false;
      throw StateError('no such service');
    }
    if (dropDuringSubscribe) {
      dropDuringSubscribe = false;
      _connections[deviceId]!.add(false);
      // Let the listener see the drop before this returns.
      await Future<void>.delayed(Duration.zero);
    }
    return _notifications[deviceId]!.stream;
  }

  @override
  Future<int?> readBatteryPercent(String deviceId) async => batteryPercent;

  @override
  Future<int?> readRssi(String deviceId) async => rssi;

  String _pick(String? id) => id ?? connected.single;

  /// Called before every notification is sent, e.g. to move a test clock on.
  void Function()? onEmit;

  void emitBytes(List<int> bytes, {String? id}) {
    onEmit?.call();
    _notifications[_pick(id)]!.add(bytes);
  }

  /// A Heart Rate Measurement (0x2A37) with a uint8 bpm, and skin contact
  /// reported (or "not supported" when [skinContact] is null).
  void emitHeartRate(int bpm, {bool? skinContact = true, String? id}) {
    final flags = switch (skinContact) {
      null => 0x00,
      true => 0x06,
      false => 0x04,
    };
    emitBytes([flags, bpm], id: id);
  }

  /// A CSC Measurement (0x2A5B) with crank data only: cumulative [revs] and
  /// the last crank event [eventTime] in 1/1024 s (both uint16).
  void emitCrank(int revs, int eventTime, {String? id}) => emitBytes([
    0x02,
    revs & 0xff,
    (revs >> 8) & 0xff,
    eventTime & 0xff,
    (eventTime >> 8) & 0xff,
  ], id: id);

  /// A CSC Measurement (0x2A5B) with wheel data only: cumulative [revs]
  /// (uint32) and the last wheel event [eventTime] in 1/1024 s (uint16).
  void emitWheel(int revs, int eventTime, {String? id}) =>
      emitBytes([0x01, ..._wheelBytes(revs, eventTime)], id: id);

  /// A combo sensor's CSC Measurement, with wheel and crank data.
  void emitWheelAndCrank(
    int wheelRevs,
    int wheelTime,
    int crankRevs,
    int crankTime, {
    String? id,
  }) => emitBytes([
    0x03,
    ..._wheelBytes(wheelRevs, wheelTime),
    crankRevs & 0xff,
    (crankRevs >> 8) & 0xff,
    crankTime & 0xff,
    (crankTime >> 8) & 0xff,
  ], id: id);

  static List<int> _wheelBytes(int revs, int eventTime) => [
    revs & 0xff,
    (revs >> 8) & 0xff,
    (revs >> 16) & 0xff,
    (revs >> 24) & 0xff,
    eventTime & 0xff,
    (eventTime >> 8) & 0xff,
  ];

  /// The sensor goes out of range, is taken off or falls asleep.
  void dropConnection({String? id}) {
    final device = _pick(id);
    connected.remove(device);
    _connections[device]!.add(false);
  }
}

class FakePairedSensorStore implements PairedSensorStore {
  List<PairedSensor> stored;

  FakePairedSensorStore([List<PairedSensor>? stored])
    : stored = stored ?? const [];

  @override
  Future<List<PairedSensor>> load() async => stored;

  @override
  Future<void> save(List<PairedSensor> sensors) async =>
      stored = List.of(sensors);
}
