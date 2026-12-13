import 'package:flutter_test/flutter_test.dart';
import 'package:simple_activity_tracker/domain/tracking/heart_rate_zones.dart';
import 'package:simple_activity_tracker/domain/tracking/hr_target.dart';

// Max HR 180, default % of max zones: Z1 90–107, Z2 108–125, Z3 126–143,
// Z4 144–161, Z5 162+.
final _floors = heartRateZoneFloorsBpm(HeartRateZoneScheme.defaults, maxHrBpm: 180)!;

void main() {
  group('HrTarget', () {
    test('a single bpm is entered as ± the default tolerance', () {
      expect(HrTarget.around(150), const HrTarget.range(minBpm: 145, maxBpm: 155));
      expect(HrTarget.around(150, tolerance: 3), const HrTarget.range(minBpm: 147, maxBpm: 153));
    });

    test('contains judges both ends inclusively, either optional', () {
      const range = HrTarget.range(minBpm: 130, maxBpm: 148);
      expect(range.contains(129), isFalse);
      expect(range.contains(130), isTrue);
      expect(range.contains(148), isTrue);
      expect(range.contains(148.5), isFalse);
      expect(const HrTarget.range(maxBpm: 162).contains(40), isTrue);
      expect(const HrTarget.range(minBpm: 120).contains(200), isTrue);
    });

    test('a zone not filled in has no bpm and contains nothing', () {
      const zone = HrTarget.zone(2);
      expect(zone.hasBpm, isFalse);
      expect(zone.contains(110), isFalse);
    });

    group('withZoneFilled', () {
      test('in a zone takes both its ends; zone 5 is open-ended', () {
        expect(
          const HrTarget.zone(2).withZoneFilled(_floors),
          isA<HrTarget>()
              .having((t) => t.minBpm, 'min', 108)
              .having((t) => t.maxBpm, 'max', 125)
              .having((t) => t.zone, 'zone', 2),
        );
        final z5 = const HrTarget.zone(5).withZoneFilled(_floors);
        expect((z5.minBpm, z5.maxBpm), (162, null));
      });

      test('at most a zone is a ceiling at its top, at least a floor at its bottom', () {
        final atMost = const HrTarget.zone(4, bound: HrZoneBound.atMost).withZoneFilled(_floors);
        expect((atMost.minBpm, atMost.maxBpm), (null, 161));
        final atLeast = const HrTarget.zone(2, bound: HrZoneBound.atLeast).withZoneFilled(_floors);
        expect((atLeast.minBpm, atLeast.maxBpm), (108, null));
      });

      test('without zones the bpm are cleared, the zone kept', () {
        final filled = const HrTarget.zone(2).withZoneFilled(_floors);
        expect(filled.withZoneFilled(null), const HrTarget.zone(2));
      });

      test('a bpm range is unchanged', () {
        const range = HrTarget.range(minBpm: 130, maxBpm: 148);
        expect(range.withZoneFilled(_floors), range);
        expect(range.withZoneFilled(null), range);
      });
    });

    test('GPX values', () {
      expect(const HrTarget.range(minBpm: 130, maxBpm: 148).gpxBpmValue, '130-148');
      expect(const HrTarget.range(maxBpm: 162).gpxBpmValue, '-162');
      expect(const HrTarget.range(minBpm: 120).gpxBpmValue, '120-');
      expect(const HrTarget.zone(2).gpxBpmValue, '');
      expect(const HrTarget.range(minBpm: 120).gpxZoneValue, '');
      expect(const HrTarget.zone(2).gpxZoneValue, 'z2');
      expect(const HrTarget.zone(4, bound: HrZoneBound.atMost).gpxZoneValue, 'z4-');
      expect(const HrTarget.zone(2, bound: HrZoneBound.atLeast).gpxZoneValue, 'z2+');
    });

    group('JSON', () {
      test('round-trips a range and a zone; a zone stores no bpm', () {
        const range = HrTarget.range(minBpm: 130, maxBpm: 148);
        expect(range.toJson(), {'min_bpm': 130, 'max_bpm': 148});
        expect(HrTarget.fromJson(range.toJson()), range);
        expect(const HrTarget.range(maxBpm: 162).toJson(), {'max_bpm': 162});

        final filled = const HrTarget.zone(4, bound: HrZoneBound.atMost).withZoneFilled(_floors);
        expect(filled.toJson(), {'zone': 4, 'bound': 'at_most'});
        expect(
          HrTarget.fromJson(filled.toJson()),
          const HrTarget.zone(4, bound: HrZoneBound.atMost),
        );
      });

      test('anything malformed or out of range reads as no target', () {
        for (final json in <Object?>[
          null,
          'z2',
          <String, Object?>{},
          {'min_bpm': 150, 'max_bpm': 140},
          {'min_bpm': 140, 'max_bpm': 140},
          {'min_bpm': 20},
          {'max_bpm': 250},
          {'min_bpm': 130.5},
          {'zone': 0, 'bound': 'in'},
          {'zone': 6, 'bound': 'in'},
          {'zone': 2, 'bound': 'around'},
          {'zone': 2},
          {'zone': '2', 'bound': 'in'},
        ]) {
          expect(HrTarget.fromJson(json), isNull, reason: '$json');
        }
      });
    });

    test('hrTargetLabel', () {
      expect(hrTargetLabel(const HrTarget.zone(2)), 'Z2');
      expect(hrTargetLabel(const HrTarget.zone(2).withZoneFilled(_floors)), 'Z2 (108–125)');
      expect(
        hrTargetLabel(const HrTarget.zone(4, bound: HrZoneBound.atMost).withZoneFilled(_floors)),
        '≤ Z4 (161)',
      );
      expect(
        hrTargetLabel(const HrTarget.zone(2, bound: HrZoneBound.atLeast).withZoneFilled(_floors)),
        '≥ Z2 (108)',
      );
      expect(hrTargetLabel(const HrTarget.zone(5).withZoneFilled(_floors)), 'Z5 (162+)');
      expect(hrTargetLabel(const HrTarget.range(minBpm: 130, maxBpm: 148)), '130–148 bpm');
      expect(hrTargetLabel(const HrTarget.range(maxBpm: 162)), '≤ 162 bpm');
      expect(hrTargetLabel(const HrTarget.range(minBpm: 120)), '≥ 120 bpm');
    });

    test('hrTargetRangeError', () {
      expect(hrTargetRangeError(null, null), isNotNull);
      expect(hrTargetRangeError(29, null), isNotNull);
      expect(hrTargetRangeError(null, 241), isNotNull);
      expect(hrTargetRangeError(150, 150), isNotNull);
      expect(hrTargetRangeError(30, 240), isNull);
      expect(hrTargetRangeError(null, 162), isNull);
    });

    test('the editor offers no bound that excludes nothing', () {
      expect(HrZoneBound.atMost.offeredFor(5), isFalse);
      expect(HrZoneBound.atMost.offeredFor(4), isTrue);
      expect(HrZoneBound.atLeast.offeredFor(1), isFalse);
      expect(HrZoneBound.atLeast.offeredFor(2), isTrue);
      expect(HrZoneBound.inZone.offeredFor(1), isTrue);
      expect(HrZoneBound.inZone.offeredFor(5), isTrue);
    });
  });
}
