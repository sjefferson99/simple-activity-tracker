/// Whether the phone can scan for and connect to a sensor right now.
enum BleAvailability {
  ready,
  bluetoothOff,
  permissionDenied,

  /// No Bluetooth Low Energy on this device (or the emulator).
  unsupported,
}

/// A sensor seen while scanning.
class BleDeviceInfo {
  final String id;

  /// The advertised name, e.g. "TICKR 1A2B". Falls back to [id] when the
  /// sensor doesn't advertise one.
  final String name;

  /// Signal strength in dBm (closer to 0 is stronger), if known.
  final int? rssi;

  const BleDeviceInfo({required this.id, required this.name, this.rssi});
}

/// Abstraction over the Bluetooth stack for standard Bluetooth Low Energy
/// sensors: heart rate straps (issue #243) and cycling cadence sensors
/// (issue #266). Real BLE and test fakes are interchangeable behind this
/// interface: nothing else in the app talks to the BLE plugin directly, the
/// same rule as `LocationService` for GPS.
///
/// UUIDs are the 16-bit assigned numbers as lowercase hex, e.g. '180d'.
abstract class BleSensorService {
  /// Current availability, without prompting the user.
  Future<BleAvailability> checkAvailability();

  /// Availability after asking for Bluetooth permission if it's needed.
  Future<BleAvailability> requestAvailability();

  /// Devices advertising [serviceUuid]. Scanning starts on listen and stops
  /// when the subscription is cancelled. A device can be reported more than
  /// once (e.g. with an updated signal strength).
  Stream<BleDeviceInfo> scan({required String serviceUuid});

  /// Connects to the device. Throws if it can't connect within [timeout].
  Future<void> connect(String deviceId, {required Duration timeout});

  Future<void> disconnect(String deviceId);

  /// True/false as the device connects and disconnects.
  Stream<bool> connectionChanges(String deviceId);

  /// Subscribes to notifications of [characteristicUuid] in [serviceUuid] and
  /// returns their raw payloads. Call once per connection, after [connect]
  /// succeeds.
  Future<Stream<List<int>>> subscribe(
    String deviceId, {
    required String serviceUuid,
    required String characteristicUuid,
  });

  /// Battery %, or null if the device has no Battery service.
  Future<int?> readBatteryPercent(String deviceId);

  /// Signal strength in dBm, or null if it can't be read.
  Future<int?> readRssi(String deviceId);
}

/// Decodes a Battery Level (0x2A19) value: one byte, 0-100 %. Null for an
/// empty or out-of-range value.
int? parseBatteryLevel(List<int> bytes) {
  if (bytes.isEmpty) return null;
  final level = bytes[0];
  return level <= 100 ? level : null;
}
