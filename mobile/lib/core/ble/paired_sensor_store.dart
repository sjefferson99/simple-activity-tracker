import 'dart:convert';

import 'package:flutter_secure_storage/flutter_secure_storage.dart';

/// A sensor the user has paired, remembered so the app reconnects to it.
class PairedSensor {
  final String id;

  /// What the app calls it: the advertised name until the user renames it
  /// (e.g. "Road bike crank").
  final String name;

  /// The battery % last read from it, kept while it's disconnected so a
  /// sensor too flat to connect is still flagged as low. Null if never read.
  final int? batteryPercent;

  /// The circumference of the wheel a speed sensor is on, in mm (issue
  /// #267), or null for the default. Set per sensor, as each is on its own
  /// bike. Kept for any sensor kind, though only one sending wheel data uses
  /// it (a combo sensor paired as a cadence sensor too).
  final int? wheelCircumferenceMm;

  const PairedSensor({
    required this.id,
    required this.name,
    this.batteryPercent,
    this.wheelCircumferenceMm,
  });

  PairedSensor renamed(String name) => PairedSensor(
    id: id,
    name: name,
    batteryPercent: batteryPercent,
    wheelCircumferenceMm: wheelCircumferenceMm,
  );

  PairedSensor withBattery(int percent) => PairedSensor(
    id: id,
    name: name,
    batteryPercent: percent,
    wheelCircumferenceMm: wheelCircumferenceMm,
  );

  PairedSensor withWheelCircumference(int mm) => PairedSensor(
    id: id,
    name: name,
    batteryPercent: batteryPercent,
    wheelCircumferenceMm: mm,
  );

  Map<String, Object?> toJson() => {
    'id': id,
    'name': name,
    if (batteryPercent != null) 'battery': batteryPercent,
    if (wheelCircumferenceMm != null) 'wheel_mm': wheelCircumferenceMm,
  };

  static PairedSensor? fromJson(Object? json) {
    if (json is! Map) return null;
    final id = json['id'];
    final name = json['name'];
    final battery = json['battery'];
    final wheel = json['wheel_mm'];
    if (id is! String || id.isEmpty) return null;
    return PairedSensor(
      id: id,
      name: name is String ? name : id,
      batteryPercent: battery is int && battery >= 0 && battery <= 100
          ? battery
          : null,
      wheelCircumferenceMm: wheel is int && wheel > 0 ? wheel : null,
    );
  }
}

/// Every paired sensor of one kind, in the order they were added.
abstract class PairedSensorStore {
  Future<List<PairedSensor>> load();
  Future<void> save(List<PairedSensor> sensors);
}

/// Not sensitive, but flutter_secure_storage is already where the app keeps
/// its other small settings (see ActivityModeController). One store per kind
/// of sensor, each under its own key, as a JSON list.
class SecureStoragePairedSensorStore implements PairedSensorStore {
  final String key;

  /// Keys of the single sensor an older version remembered (before several
  /// could be paired), moved into the list on first load.
  final String? legacyIdKey;
  final String? legacyNameKey;

  const SecureStoragePairedSensorStore({
    required this.key,
    this.legacyIdKey,
    this.legacyNameKey,
  });

  FlutterSecureStorage get _storage => const FlutterSecureStorage();

  @override
  Future<List<PairedSensor>> load() async {
    final raw = await _storage.read(key: key);
    if (raw != null) return _decode(raw);
    final legacy = await _loadLegacy();
    if (legacy == null) return const [];
    await save([legacy]);
    await _storage.delete(key: legacyIdKey!);
    if (legacyNameKey != null) await _storage.delete(key: legacyNameKey!);
    return [legacy];
  }

  @override
  Future<void> save(List<PairedSensor> sensors) => _storage.write(
    key: key,
    value: jsonEncode([for (final s in sensors) s.toJson()]),
  );

  Future<PairedSensor?> _loadLegacy() async {
    final idKey = legacyIdKey;
    if (idKey == null) return null;
    final id = await _storage.read(key: idKey);
    if (id == null || id.isEmpty) return null;
    final nameKey = legacyNameKey;
    final name = nameKey == null ? null : await _storage.read(key: nameKey);
    return PairedSensor(id: id, name: name ?? id);
  }
}

/// Decodes a stored list, skipping anything malformed rather than losing the
/// rest.
List<PairedSensor> _decode(String raw) {
  final Object? json;
  try {
    json = jsonDecode(raw);
  } on FormatException {
    return const [];
  }
  if (json is! List) return const [];
  return [for (final item in json) ?PairedSensor.fromJson(item)];
}
