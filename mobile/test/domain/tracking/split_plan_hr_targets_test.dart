import 'package:flutter_test/flutter_test.dart';
import 'package:simple_activity_tracker/domain/tracking/heart_rate_zones.dart';
import 'package:simple_activity_tracker/domain/tracking/hr_target.dart';
import 'package:simple_activity_tracker/domain/tracking/run_paces.dart';
import 'package:simple_activity_tracker/domain/tracking/split_plan.dart';
import 'package:simple_activity_tracker/domain/tracking/split_preference.dart';

// Max HR 180: Z2 108–125, Z4 144–161.
final _floors = heartRateZoneFloorsBpm(HeartRateZoneScheme.defaults, maxHrBpm: 180)!;

const _range = HrTarget.range(minBpm: 130, maxBpm: 148);
const _z4Cap = HrTarget.zone(4, bound: HrZoneBound.atMost);

const _custom = SplitPlan(
  base: SplitPreference.defaultPreference,
  customSplits: [
    PlannedSplit(size: 1000, targetSpeedMps: 3, hrTarget: _z4Cap),
    PlannedSplit(size: 500),
    PlannedSplit(size: 1000, hrTarget: _range),
  ],
);

void main() {
  group('SplitPlan heart rate targets (issue #249)', () {
    test('hrTargetOf follows targetOf: custom splits, then none on roll-on', () {
      expect(_custom.hrTargetOf(0), _z4Cap);
      expect(_custom.hrTargetOf(1), isNull);
      expect(_custom.hrTargetOf(2), _range);
      expect(_custom.hrTargetOf(3), isNull);
      const rolling = SplitPlan(
        base: SplitPreference.defaultPreference,
        rollingHrTarget: HrTarget.zone(2),
      );
      expect(rolling.hrTargetOf(0), const HrTarget.zone(2));
      expect(rolling.hrTargetOf(9), const HrTarget.zone(2));
    });

    test('a custom plan ignores the rolling heart rate target', () {
      final plan = _custom.copyWith(rollingHrTarget: const HrTarget.zone(2));
      expect(plan.hrTargetOf(1), isNull);
      expect(plan.gpxHrTargetZonesValue, 'z4-;;');
    });

    test('hasHrTargets and usesHrZones', () {
      expect(SplitPlan.defaultPlan.hasHrTargets, isFalse);
      expect(_custom.hasHrTargets, isTrue);
      expect(_custom.usesHrZones, isTrue);
      final bpmOnly = _custom.copyWith(
        customSplits: [const PlannedSplit(size: 1000, hrTarget: _range)],
      );
      expect(bpmOnly.usesHrZones, isFalse);
    });

    test('a plan with zone targets and no zones is not ready (D3)', () {
      expect(_custom.missingHrZones(null), [
        'Set your max heart rate in Settings to use zone targets',
      ]);
      expect(_custom.missingHrZones(_floors), isEmpty);
      expect(SplitPlan.defaultPlan.missingHrZones(null), isEmpty);
    });

    test('withHrZonesFilled fills zones in both the flat list and the layout', () {
      final plan = SplitPlan.defaultPlan.copyWith(
        customEntries: [
          const RepeatBlock(count: 2, splits: [PlannedSplit(size: 60, hrTarget: HrTarget.zone(2))]),
        ],
      );
      final filled = plan.withHrZonesFilled(_floors);
      final z2 = filled.customSplits.first.hrTarget!;
      expect((z2.minBpm, z2.maxBpm, z2.zone), (108, 125, 2));
      expect(filled.customLayout, hasLength(1));
      expect((filled.customLayout.single as RepeatBlock).splits.single.hrTarget, z2);
      expect(SplitPlan.validLayout(filled.customLayout, filled.customSplits), isNotEmpty);
    });

    test('withHrZonesFilled fills the rolling target', () {
      const plan = SplitPlan(base: SplitPreference.defaultPreference, rollingHrTarget: _z4Cap);
      final filled = plan.withHrZonesFilled(_floors).rollingHrTarget!;
      expect((filled.minBpm, filled.maxBpm), (null, 161));
    });

    test('withPacesFilled keeps heart rate targets', () {
      const plan = SplitPlan(
        base: SplitPreference.defaultPreference,
        customSplits: [PlannedSplit(size: 1000, paceName: 'slow_run', hrTarget: _z4Cap)],
      );
      final filled = plan.withPacesFilled(CorePaces({CorePace.slowRun: 2.5}));
      expect(filled.customSplits.single.hrTarget, _z4Cap);
      expect(filled.customSplits.single.targetSpeedMps, 2.5);
    });

    group('GPX values', () {
      test('absent without heart rate targets', () {
        expect(SplitPlan.defaultPlan.gpxHrTargetsValue, isNull);
        expect(SplitPlan.defaultPlan.gpxHrTargetZonesValue, isNull);
      });

      test('one entry per custom split, the bpm judged on and the zones', () {
        final filled = _custom.withHrZonesFilled(_floors);
        expect(filled.gpxHrTargetsValue, '-161;;130-148');
        expect(filled.gpxHrTargetZonesValue, 'z4-;;');
      });

      test('zones written only when a target was entered as one', () {
        final bpmOnly = _custom.copyWith(
          customSplits: [const PlannedSplit(size: 1000, hrTarget: _range)],
        );
        expect(bpmOnly.gpxHrTargetsValue, '130-148');
        expect(bpmOnly.gpxHrTargetZonesValue, isNull);
      });

      test('a rolling plan writes one entry', () {
        const plan = SplitPlan(
          base: SplitPreference.defaultPreference,
          rollingHrTarget: HrTarget.zone(2),
        );
        expect(plan.withHrZonesFilled(_floors).gpxHrTargetsValue, '108-125');
        expect(plan.gpxHrTargetZonesValue, 'z2');
      });
    });

    test('JSON round-trips heart rate targets, zones as zones', () {
      final plan = _custom.copyWith(
        customEntries: [
          const SingleSplitEntry(PlannedSplit(size: 1000, hrTarget: _z4Cap)),
          const RepeatBlock(count: 2, splits: [PlannedSplit(size: 400, hrTarget: _range)]),
        ],
      );
      expect(SplitPlan.fromJson(plan.toJson()), plan);
      const rolling = SplitPlan(
        base: SplitPreference.defaultPreference,
        rollingHrTarget: HrTarget.zone(2, bound: HrZoneBound.atLeast),
      );
      expect(SplitPlan.fromJson(rolling.toJson()), rolling);
      // A filled-in zone is stored as its zone alone.
      final stored = SplitPlan.fromJson(rolling.withHrZonesFilled(_floors).toJson());
      expect(stored, rolling);
    });

    test('a malformed heart rate target is dropped, keeping the plan', () {
      final json = _custom.toJson();
      final splits = json['customSplits']! as List<Object?>;
      (splits.first! as Map<String, Object?>)['hrTarget'] = {'zone': 9, 'bound': 'in'};
      final read = SplitPlan.fromJson(json)!;
      expect(read.customSplits.first.hrTarget, isNull);
      expect(read.customSplits.first.targetSpeedMps, 3);
    });

    test('copyWith clears the rolling heart rate target', () {
      const plan = SplitPlan(
        base: SplitPreference.defaultPreference,
        rollingHrTarget: HrTarget.zone(2),
        rollingTargetSpeedMps: 3,
      );
      expect(plan.copyWith(clearRollingHrTarget: true).rollingHrTarget, isNull);
      // Clearing the pace target leaves the heart rate one.
      expect(plan.copyWith(clearRollingTarget: true).rollingHrTarget, const HrTarget.zone(2));
    });
  });
}
