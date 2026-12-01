/// One reading from a Bluetooth heart rate strap, decoded from the standard
/// Heart Rate Measurement characteristic (0x2A37). Pure Dart: no Flutter or
/// BLE plugin types, so it can be unit tested from raw bytes.
class HeartRateMeasurement {
  final int bpm;

  /// Whether the strap's electrodes are touching skin. Null when the strap
  /// doesn't report contact at all (the flags say "not supported").
  final bool? skinContact;

  /// Cumulative energy expended since the strap's counter was last reset, in
  /// kilojoules. Few straps send it.
  final int? energyExpendedKj;

  /// Time between consecutive beats, in milliseconds, for the beats since
  /// the previous notification (zero, one or several per notification).
  final List<int> rrIntervalsMs;

  const HeartRateMeasurement({
    required this.bpm,
    this.skinContact,
    this.energyExpendedKj,
    this.rrIntervalsMs = const [],
  });
}

/// Decodes a Heart Rate Measurement (0x2A37) notification. Returns null for a
/// payload too short for what its own flags declare, rather than throwing:
/// one malformed notification must not take down the stream.
///
/// Layout (Bluetooth Heart Rate Service spec): a flags byte, then
/// - bpm: uint8, or uint16 little-endian when flags bit 0 is set;
/// - energy expended: uint16 kJ, present when bit 3 is set;
/// - R-R intervals: any number of uint16 values in 1/1024 s units, present
///   when bit 4 is set, filling the rest of the payload.
/// Bits 1-2 are sensor contact: bit 2 = contact detection supported,
/// bit 1 = contact detected.
HeartRateMeasurement? parseHeartRateMeasurement(List<int> bytes) {
  if (bytes.isEmpty) return null;
  final flags = bytes[0];
  final bpmIs16Bit = flags & 0x01 != 0;
  final contactSupported = flags & 0x04 != 0;
  final contactDetected = flags & 0x02 != 0;
  final hasEnergy = flags & 0x08 != 0;
  final hasRr = flags & 0x10 != 0;

  var offset = 1;
  int bpm;
  if (bpmIs16Bit) {
    if (bytes.length < offset + 2) return null;
    bpm = _uint16(bytes, offset);
    offset += 2;
  } else {
    if (bytes.length < offset + 1) return null;
    bpm = bytes[offset];
    offset += 1;
  }

  int? energy;
  if (hasEnergy) {
    if (bytes.length < offset + 2) return null;
    energy = _uint16(bytes, offset);
    offset += 2;
  }

  final rr = <int>[];
  if (hasRr) {
    // A trailing odd byte is ignored rather than failing the whole reading.
    while (bytes.length >= offset + 2) {
      rr.add((_uint16(bytes, offset) * 1000 / 1024).round());
      offset += 2;
    }
  }

  return HeartRateMeasurement(
    bpm: bpm,
    skinContact: contactSupported ? contactDetected : null,
    energyExpendedKj: energy,
    rrIntervalsMs: List.unmodifiable(rr),
  );
}

/// Decodes a Battery Level (0x2A19) value: one byte, 0-100 %. Null for an
/// empty or out-of-range value.
int? parseBatteryLevel(List<int> bytes) {
  if (bytes.isEmpty) return null;
  final level = bytes[0];
  return level <= 100 ? level : null;
}

int _uint16(List<int> bytes, int offset) =>
    bytes[offset] | (bytes[offset + 1] << 8);
