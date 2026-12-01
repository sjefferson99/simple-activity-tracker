import 'heart_rate_measurement.dart';

/// Whether the phone can scan for and connect to a strap right now.
enum HeartRateAvailability {
  ready,
  bluetoothOff,
  permissionDenied,

  /// No Bluetooth Low Energy on this device (or the emulator).
  unsupported,
}

/// A heart rate strap seen while scanning.
class HeartRateDeviceInfo {
  final String id;

  /// The advertised name, e.g. "TICKR 1A2B". Falls back to [id] when the
  /// strap doesn't advertise one.
  final String name;

  /// Signal strength in dBm (closer to 0 is stronger), if known.
  final int? rssi;

  const HeartRateDeviceInfo({required this.id, required this.name, this.rssi});
}

/// Abstraction over the Bluetooth stack for standard heart rate straps
/// (Heart Rate service 0x180D). Real BLE and test fakes are interchangeable
/// behind this interface: nothing else in the app should talk to the BLE
/// plugin directly, the same rule as `LocationService` for GPS.
abstract class HeartRateService {
  /// Current availability, without prompting the user.
  Future<HeartRateAvailability> checkAvailability();

  /// Availability after asking for Bluetooth permission if it's needed.
  Future<HeartRateAvailability> requestAvailability();

  /// Straps advertising the Heart Rate service. Scanning starts on listen and
  /// stops when the subscription is cancelled. A strap can be reported more
  /// than once (e.g. with an updated signal strength).
  Stream<HeartRateDeviceInfo> scan();

  /// Connects to the strap. Throws if it can't connect within [timeout].
  Future<void> connect(String deviceId, {required Duration timeout});

  Future<void> disconnect(String deviceId);

  /// True/false as the strap connects and disconnects.
  Stream<bool> connectionChanges(String deviceId);

  /// Subscribes to the strap's Heart Rate Measurement notifications. Call
  /// once per connection, after [connect] succeeds.
  Future<Stream<HeartRateMeasurement>> subscribeHeartRate(String deviceId);

  /// Battery %, or null if the strap has no Battery service.
  Future<int?> readBatteryPercent(String deviceId);

  /// Signal strength in dBm, or null if it can't be read.
  Future<int?> readRssi(String deviceId);
}
