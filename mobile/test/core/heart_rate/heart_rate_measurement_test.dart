import 'package:flutter_test/flutter_test.dart';
import 'package:simple_activity_tracker/core/heart_rate/heart_rate_measurement.dart';
import 'package:simple_activity_tracker/core/ble/ble_sensor_service.dart';

void main() {
  group('parseHeartRateMeasurement', () {
    test('uint8 bpm, no contact support, nothing else', () {
      final m = parseHeartRateMeasurement([0x00, 72])!;
      expect(m.bpm, 72);
      expect(m.skinContact, isNull);
      expect(m.energyExpendedKj, isNull);
      expect(m.rrIntervalsMs, isEmpty);
    });

    test('uint16 bpm is little-endian', () {
      final m = parseHeartRateMeasurement([0x01, 0x2C, 0x01])!;
      expect(m.bpm, 300);
    });

    test('contact supported and detected', () {
      expect(parseHeartRateMeasurement([0x06, 140])!.skinContact, isTrue);
    });

    test('contact supported but not detected', () {
      expect(parseHeartRateMeasurement([0x04, 140])!.skinContact, isFalse);
    });

    test('contact-detected bit without the supported bit is ignored', () {
      expect(parseHeartRateMeasurement([0x02, 140])!.skinContact, isNull);
    });

    test('energy expended follows the bpm', () {
      final m = parseHeartRateMeasurement([0x08, 120, 0x34, 0x12])!;
      expect(m.energyExpendedKj, 0x1234);
    });

    test('R-R intervals convert from 1/1024 s to ms', () {
      // 1024 -> 1000 ms; 820 -> 800.8 -> 801 ms.
      final m = parseHeartRateMeasurement([
        0x10, 75, 0x00, 0x04, 0x34, 0x03, //
      ])!;
      expect(m.rrIntervalsMs, [1000, 801]);
    });

    test('everything at once (a TICKR-style payload)', () {
      final m = parseHeartRateMeasurement([
        0x1F, 0x90, 0x00, 0x10, 0x00, 0x00, 0x03, //
      ])!;
      expect(m.bpm, 144);
      expect(m.skinContact, isTrue);
      expect(m.energyExpendedKj, 16);
      expect(m.rrIntervalsMs, [750]);
    });

    test('a trailing odd R-R byte is ignored', () {
      final m = parseHeartRateMeasurement([0x10, 75, 0x00, 0x04, 0x99])!;
      expect(m.rrIntervalsMs, [1000]);
    });

    test('payloads too short for their own flags return null', () {
      expect(parseHeartRateMeasurement([]), isNull);
      expect(parseHeartRateMeasurement([0x00]), isNull);
      expect(parseHeartRateMeasurement([0x01, 0x50]), isNull);
      expect(parseHeartRateMeasurement([0x08, 120, 0x01]), isNull);
    });
  });

  group('parseBatteryLevel', () {
    test('reads the first byte as a percentage', () {
      expect(parseBatteryLevel([85]), 85);
      expect(parseBatteryLevel([0]), 0);
      expect(parseBatteryLevel([100]), 100);
    });

    test('empty or out-of-range is null', () {
      expect(parseBatteryLevel([]), isNull);
      expect(parseBatteryLevel([101]), isNull);
    });
  });
}
