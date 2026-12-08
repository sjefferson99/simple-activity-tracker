import 'dart:async';

import 'package:universal_ble/universal_ble.dart';

import 'ble_sensor_service.dart';

const _batteryService = '180f';
const _batteryLevel = '2a19';

/// [BleSensorService] on top of the `universal_ble` plugin. The only file
/// that imports it: plugin types never leave `core/ble/`.
class UniversalBleSensorService implements BleSensorService {
  @override
  Future<BleAvailability> checkAvailability() async {
    try {
      if (!await UniversalBle.hasPermissions()) {
        return BleAvailability.permissionDenied;
      }
      return _fromState(await UniversalBle.getBluetoothAvailabilityState());
    } catch (_) {
      return BleAvailability.unsupported;
    }
  }

  @override
  Future<BleAvailability> requestAvailability() async {
    try {
      // Throws when the user denies. Fine location isn't requested: the
      // manifest declares BLUETOOTH_SCAN as neverForLocation.
      await UniversalBle.requestPermissions();
    } catch (_) {
      return BleAvailability.permissionDenied;
    }
    try {
      return _fromState(await UniversalBle.getBluetoothAvailabilityState());
    } catch (_) {
      return BleAvailability.unsupported;
    }
  }

  BleAvailability _fromState(AvailabilityState state) => switch (state) {
    AvailabilityState.poweredOn => BleAvailability.ready,
    AvailabilityState.poweredOff ||
    AvailabilityState.resetting => BleAvailability.bluetoothOff,
    AvailabilityState.unauthorized => BleAvailability.permissionDenied,
    AvailabilityState.unsupported ||
    AvailabilityState.unknown => BleAvailability.unsupported,
  };

  @override
  Stream<BleDeviceInfo> scan({required String serviceUuid}) {
    late final StreamController<BleDeviceInfo> controller;
    StreamSubscription<BleDevice>? results;
    var cancelled = false;
    controller = StreamController<BleDeviceInfo>(
      onListen: () async {
        results = UniversalBle.scanStream.listen((device) {
          final name = device.name;
          controller.add(
            BleDeviceInfo(
              id: device.deviceId,
              name: name == null || name.isEmpty ? device.deviceId : name,
              rssi: device.rssi,
            ),
          );
        });
        try {
          await UniversalBle.startScan(
            scanFilter: ScanFilter(withServices: [serviceUuid]),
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
  Future<Stream<List<int>>> subscribe(
    String deviceId, {
    required String serviceUuid,
    required String characteristicUuid,
  }) async {
    await UniversalBle.discoverServices(deviceId);
    // A broadcast stream: anything notified before the caller listens is
    // dropped, which at about one notification a second costs nothing.
    final values = UniversalBle.characteristicValueStream(
      deviceId,
      characteristicUuid,
    ).map<List<int>>((bytes) => bytes);
    await UniversalBle.subscribeNotifications(
      deviceId,
      serviceUuid,
      characteristicUuid,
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
