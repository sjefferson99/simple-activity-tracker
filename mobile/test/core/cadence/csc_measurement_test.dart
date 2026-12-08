import 'package:flutter_test/flutter_test.dart';
import 'package:simple_activity_tracker/core/cadence/csc_measurement.dart';

void main() {
  test('crank data only (a cadence sensor)', () {
    // Flags 0x02; 0x0123 revs; event time 0xBEEF.
    final m = parseCscMeasurement([0x02, 0x23, 0x01, 0xEF, 0xBE])!;
    expect(m.hasCrankData, isTrue);
    expect(m.hasWheelData, isFalse);
    expect(m.crankRevolutions, 0x0123);
    expect(m.crankEventTime, 0xBEEF);
    expect(m.wheelRevolutions, isNull);
  });

  test('wheel data only (a speed sensor)', () {
    // Flags 0x01; uint32 0x01020304 revs; event time 0x0400.
    final m = parseCscMeasurement([
      0x01, 0x04, 0x03, 0x02, 0x01, 0x00, 0x04, //
    ])!;
    expect(m.hasWheelData, isTrue);
    expect(m.hasCrankData, isFalse);
    expect(m.wheelRevolutions, 0x01020304);
    expect(m.wheelEventTime, 0x0400);
  });

  test('both (a combo sensor): wheel first, then crank', () {
    final m = parseCscMeasurement([
      0x03, 0xFF, 0xFF, 0xFF, 0xFF, 0x10, 0x00, 0x05, 0x00, 0x00, 0x08, //
    ])!;
    expect(m.wheelRevolutions, 0xFFFFFFFF);
    expect(m.wheelEventTime, 0x0010);
    expect(m.crankRevolutions, 5);
    expect(m.crankEventTime, 0x0800);
  });

  test('a payload too short for its flags is dropped, not thrown', () {
    expect(parseCscMeasurement([]), isNull);
    expect(parseCscMeasurement([0x02, 0x01, 0x00, 0x00]), isNull);
    expect(parseCscMeasurement([0x01, 0x01, 0x00, 0x00, 0x00, 0x00]), isNull);
    expect(parseCscMeasurement([0x03, 0, 0, 0, 0, 0, 0, 1, 0]), isNull);
  });

  test('no data flags: a reading with nothing in it', () {
    final m = parseCscMeasurement([0x00])!;
    expect(m.hasCrankData, isFalse);
    expect(m.hasWheelData, isFalse);
  });
}
