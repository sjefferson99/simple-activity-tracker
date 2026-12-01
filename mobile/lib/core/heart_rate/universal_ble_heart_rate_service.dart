import 'dart:async';

import 'package:universal_ble/universal_ble.dart';

import 'heart_rate_measurement.dart';
import 'heart_rate_service.dart';

const _heartRateService = '180d';
const _heartRateMeasurement = '2a37';
const _batteryService = '180f';
const _batteryLevel = '2a19';

/// [HeartRateService] on top of the `universal_ble` plugin. The only file
/// that imports it: plugin types never leave `core/heart_rate/`.
class UniversalBleHeartRateService implements HeartRateService {
  @override
  Future<HeartRateAvailability> checkAvailability() async {
    try {
      if (!await UniversalBle.hasPermissions()) {
        return HeartRateAvailability.permissionDenied;
      }
      return _fromState(await UniversalBle.getBluetoothAvailabilityState());
    } catch (_) {
      return HeartRateAvailability.unsupported;
    }
  }

  @override
  Future<HeartRateAvailability> requestAvailability() async {
    try {
      // Throws when the user denies. Fine location isn't requested: the
      // manifest declares BLUETOOTH_SCAN as neverForLocation.
      await UniversalBle.requestPermissions();
    } catch (_) {
      return HeartRateAvailability.permissionDenied;
    }
    try {
      return _fromState(await UniversalBle.getBluetoothAvailabilityState());
    } catch (_) {
      return HeartRateAvailability.unsupported;
    }
  }

  HeartRateAvailability _fromState(AvailabilityState state) => switch (state) {
    AvailabilityState.poweredOn => HeartRateAvailability.ready,
    AvailabilityState.poweredOff ||
    AvailabilityState.resetting => HeartRateAvailability.bluetoothOff,
    AvailabilityState.unauthorized => HeartRateAvailability.permissionDenied,
    AvailabilityState.unsupported ||
    AvailabilityState.unknown => HeartRateAvailability.unsupported,
  };

  @override
  Stream<HeartRateDeviceInfo> scan() {
    late final StreamController<HeartRateDeviceInfo> controller;
    StreamSubscription<BleDevice>? results;
    var cancelled = false;
    controller = StreamController<HeartRateDeviceInfo>(
      onListen: () async {
        results = UniversalBle.scanStream.listen((device) {
          final name = device.name;
          controller.add(
            HeartRateDeviceInfo(
              id: device.deviceId,
              name: name == null || name.isEmpty ? device.deviceId : name,
              rssi: device.rssi,
            ),
          );
        });
        try {
          await UniversalBle.startScan(
            scanFilter: ScanFilter(withServices: [_heartRateService]),
          );
          // Cancelled while the scan was still starting: onCancel's
          // stopScan ran too early to stop it, so stop it now.
          if (cancelled) await UniversalBle.stopScan();
        } catch (error) {
          if (!cancelled) controller.addError(error);
        }
      },
      onCancel: () async {
        cancelled = true;
        await results?.cancel();
        try {
          await UniversalBle.stopScan();
        } catch (_) {
          // Bluetooth turned off mid-scan: nothing left to stop.
        }
      },
    );
    return controller.stream;
  }

  @override
  Future<void> connect(String deviceId, {required Duration timeout}) async {
    try {
      await UniversalBle.connect(deviceId, timeout: timeout);
    } catch (_) {
      // Drop the platform's pending connection attempt, or it can linger
      // and block the next one.
      await disconnect(deviceId);
      rethrow;
    }
  }

  @override
  Future<void> disconnect(String deviceId) async {
    try {
      await UniversalBle.disconnect(deviceId);
    } catch (_) {
      // Already gone.
    }
  }

  @override
  Stream<bool> connectionChanges(String deviceId) =>
      UniversalBle.connectionStream(deviceId);

  @override
  Future<Stream<HeartRateMeasurement>> subscribeHeartRate(
    String deviceId,
  ) async {
    await UniversalBle.discoverServices(deviceId);
    // A broadcast stream: anything notified before the caller listens is
    // dropped, which at about one reading a second costs nothing.
    final values =
        UniversalBle.characteristicValueStream(deviceId, _heartRateMeasurement)
            .map(parseHeartRateMeasurement)
            .where((m) => m != null)
            .cast<HeartRateMeasurement>();
    await UniversalBle.subscribeNotifications(
      deviceId,
      _heartRateService,
      _heartRateMeasurement,
    );
    return values;
  }

  @override
  Future<int?> readBatteryPercent(String deviceId) async {
    try {
      final bytes = await UniversalBle.read(
        deviceId,
        _batteryService,
        _batteryLevel,
      );
      return parseBatteryLevel(bytes);
    } catch (_) {
      return null;
    }
  }

  @override
  Future<int?> readRssi(String deviceId) async {
    try {
      return await UniversalBle.readRssi(deviceId);
    } catch (_) {
      return null;
    }
  }
}
