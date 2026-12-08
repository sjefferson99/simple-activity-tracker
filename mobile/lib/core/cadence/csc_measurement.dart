/// One notification from a Bluetooth cycling speed and/or cadence sensor,
/// decoded from the standard CSC Measurement characteristic (0x2A5B) of the
/// Cycling Speed and Cadence service (0x1816). Pure Dart: no Flutter or BLE
/// plugin types, so it can be unit tested from raw bytes.
///
/// Both halves are cumulative counters plus the time of the latest event, so
/// a rate needs two notifications (see `CrankCadence`). A cadence sensor sends
/// only the crank half, a speed sensor only the wheel half (issue #267), a
/// combo sensor both.
class CscMeasurement {
  /// Cumulative wheel revolutions (uint32, wraps).
  final int? wheelRevolutions;

  /// Time of the last wheel event, in 1/1024 s (uint16, wraps every 64 s).
  final int? wheelEventTime;

  /// Cumulative crank revolutions (uint16, wraps).
  final int? crankRevolutions;

  /// Time of the last crank event, in 1/1024 s (uint16, wraps every 64 s).
  final int? crankEventTime;

  const CscMeasurement({
    this.wheelRevolutions,
    this.wheelEventTime,
    this.crankRevolutions,
    this.crankEventTime,
  });

  bool get hasCrankData => crankRevolutions != null && crankEventTime != null;

  bool get hasWheelData => wheelRevolutions != null && wheelEventTime != null;
}

/// Decodes a CSC Measurement (0x2A5B) notification. Returns null for a
/// payload too short for what its own flags declare, rather than throwing:
/// one malformed notification must not take down the stream.
///
/// Layout (Bluetooth Cycling Speed and Cadence Service spec): a flags byte,
/// then, all little-endian,
/// - wheel revolution data, present when flags bit 0 is set: uint32
///   cumulative wheel revolutions, uint16 last wheel event time;
/// - crank revolution data, present when bit 1 is set: uint16 cumulative
///   crank revolutions, uint16 last crank event time.
/// Event times are in 1/1024 s.
CscMeasurement? parseCscMeasurement(List<int> bytes) {
  if (bytes.isEmpty) return null;
  final flags = bytes[0];
  final hasWheel = flags & 0x01 != 0;
  final hasCrank = flags & 0x02 != 0;

  var offset = 1;
  int? wheelRevs;
  int? wheelTime;
  if (hasWheel) {
    if (bytes.length < offset + 6) return null;
    wheelRevs = _uint16(bytes, offset) | (_uint16(bytes, offset + 2) << 16);
    wheelTime = _uint16(bytes, offset + 4);
    offset += 6;
  }

  int? crankRevs;
  int? crankTime;
  if (hasCrank) {
    if (bytes.length < offset + 4) return null;
    crankRevs = _uint16(bytes, offset);
    crankTime = _uint16(bytes, offset + 2);
    offset += 4;
  }

  return CscMeasurement(
    wheelRevolutions: wheelRevs,
    wheelEventTime: wheelTime,
    crankRevolutions: crankRevs,
    crankEventTime: crankTime,
  );
}

int _uint16(List<int> bytes, int offset) =>
    (bytes[offset] & 0xff) | ((bytes[offset + 1] & 0xff) << 8);
