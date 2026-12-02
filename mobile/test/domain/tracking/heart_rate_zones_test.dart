import 'package:flutter_test/flutter_test.dart';
import 'package:simple_activity_tracker/domain/tracking/heart_rate_zones.dart';

/// Issue #245. Same cases as the server's tests/test_hr_zones.py, so the
/// phone and the web put a reading in the same zone.
void main() {
  test('zone floors are 50/60/70/80/90 % of max', () {
    const List<(num, int)> cases = [
      (99, 0), (99.9, 0), (100, 1), (119, 1), (120, 2), (139.9, 2), (140, 3), //
      (160, 4), (179, 4), (180, 5), (200, 5), (215, 5),
    ];
    for (final (bpm, zone) in cases) {
      expect(heartRateZoneFor(bpm, 200), zone, reason: '$bpm');
    }
  });

  test('zones in whole bpm do not overlap', () {
    final zones = heartRateZones(190);
    expect(
      zones.map((z) => (z.minBpm, z.maxBpm)),
      [(95, 113), (114, 132), (133, 151), (152, 170), (171, null)],
    );
    for (final zone in zones) {
      final top = zone.maxBpm ?? 200;
      for (var bpm = zone.minBpm; bpm <= top; bpm++) {
        expect(heartRateZoneFor(bpm, 190), zone.number, reason: '$bpm');
      }
    }
  });

  test('a fractional floor rounds up', () {
    // 187 * 0.7 = 130.9: 130 is still zone 2.
    expect(heartRateZones(187)[2].minBpm, 131);
    expect(heartRateZoneFor(130, 187), 2);
    expect(heartRateZoneFor(131, 187), 3);
  });

  test('range text', () {
    final zones = heartRateZones(190);
    expect(zones.first.rangeText, '95–113 bpm');
    expect(zones.last.rangeText, '171+ bpm');
  });

  test('valid max heart rate range matches the server', () {
    expect(isValidMaxHeartRate(99), isFalse);
    expect(isValidMaxHeartRate(100), isTrue);
    expect(isValidMaxHeartRate(240), isTrue);
    expect(isValidMaxHeartRate(241), isFalse);
  });
}
