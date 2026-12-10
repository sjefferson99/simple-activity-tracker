import 'package:flutter_test/flutter_test.dart';
import 'package:simple_activity_tracker/domain/tracking/run_paces.dart';
import 'package:simple_activity_tracker/domain/tracking/split_plan.dart';
import 'package:simple_activity_tracker/domain/tracking/split_preference.dart';
import 'package:simple_activity_tracker/domain/tracking/split_target.dart';

const _time = SplitPreference(kind: SplitKind.timeMin, value: 1);
const _walk = 1.6667;
const _stride = RunPace(name: 'C25K stride', targetMps: 2.5);

SplitPlan _c25k() {
  const walk = PlannedSplit(size: 90, paceName: 'walk');
  const run = PlannedSplit(size: 60, paceName: 'C25K stride', targetMode: SplitTargetMode.noFaster);
  const block = RepeatBlock(count: 2, splits: [run, walk]);
  return const SplitPlan(base: _time, paces: [_stride]).copyWith(
    customEntries: [
      const SingleSplitEntry(PlannedSplit(size: 300, paceName: 'walk')),
      block,
    ],
  );
}

void main() {
  group('CorePaces', () {
    test('reads tolerantly and drops anything not a positive speed', () {
      final paces = CorePaces.fromJson({
        'walk': 1.5,
        'slow_run': -1,
        'fast_run': 'fast',
        'sprint': null,
        'other': 3,
      });
      expect(paces.of(CorePace.walk), 1.5);
      expect(paces.of(CorePace.slowRun), isNull);
      expect(paces.of(CorePace.fastRun), isNull);
      expect(CorePaces.fromJson('nonsense'), CorePaces.none);
    });

    test('withValue sets and clears one, toJson sends all four', () {
      final paces = CorePaces.none.withValue(CorePace.walk, _walk);
      expect(paces.toJson(), {'walk': _walk, 'slow_run': null, 'fast_run': null, 'sprint': null});
      expect(paces.withValue(CorePace.walk, null).isEmpty, isTrue);
    });
  });

  group('paceNameError', () {
    test('rejects blank, too long, core names and duplicates', () {
      expect(paceNameError('  ', []), isNotNull);
      expect(paceNameError('x' * 41, []), isNotNull);
      expect(paceNameError('Slow RUN', []), contains('core pace'));
      expect(paceNameError('slow_run', []), contains('core pace'));
      expect(paceNameError('c25k STRIDE', ['C25K stride']), contains('already'));
      expect(paceNameError('Stride', ['C25K stride']), isNull);
    });
  });

  group('SplitPlan named paces', () {
    test('missingPaces names each unset or undefined pace once', () {
      final plan = _c25k();
      expect(plan.missingPaces(CorePaces.none), ['Set your Walk pace in Settings']);
      expect(plan.missingPaces(CorePaces({CorePace.walk: _walk})), isEmpty);

      final broken = plan.copyWith(paces: const []);
      expect(broken.missingPaces(CorePaces({CorePace.walk: _walk})), [
        'This run plan uses a pace called "C25K stride" that it doesn\'t define',
      ]);
    });

    test('withPacesFilled fills splits and layout and keeps the names', () {
      final filled = _c25k().withPacesFilled(CorePaces({CorePace.walk: _walk}));
      expect(filled.customSplits.map((s) => s.targetSpeedMps), [_walk, 2.5, _walk, 2.5, _walk]);
      expect(filled.customSplits[1].paceName, 'C25K stride');
      expect(filled.customSplits[1].targetMode, SplitTargetMode.noFaster);
      // The layout still expands to the flat list, so the grouping is kept.
      expect(filled.hasRepeatBlocks, isTrue);
      expect(expandPlanEntries(filled.customLayout), filled.customSplits);
    });

    test('an unset pace leaves no target, even over an old number', () {
      const plan = SplitPlan(base: _time, rollingTargetSpeedMps: 3, rollingTargetPace: 'sprint');
      expect(plan.withPacesFilled(CorePaces.none).rollingTargetSpeedMps, isNull);
      expect(plan.withPacesFilled(CorePaces({CorePace.sprint: 5})).rollingTargetSpeedMps, 5);
      expect(plan.usedPaceNames, ['sprint']);
    });

    test('withPaceRenamed follows through to every split', () {
      final renamed = _c25k().withPaceRenamed('C25K stride', 'Stride');
      expect(renamed.paces.single.name, 'Stride');
      expect(renamed.customSplits.map((s) => s.paceName).toSet(), {'walk', 'Stride'});
      expect(renamed.namesPace('C25K stride'), isFalse);
      expect(expandPlanEntries(renamed.customLayout), renamed.customSplits);
    });

    test('round-trips through local storage', () {
      final plan = _c25k();
      expect(SplitPlan.fromJson(plan.toJson()), plan);
      const rolling = SplitPlan(base: _time, rollingTargetPace: 'walk', paces: [_stride]);
      expect(SplitPlan.fromJson(rolling.toJson()), rolling);
    });

    test('a plan without paces is stored as before', () {
      const plan = SplitPlan(
        base: _time,
        customSplits: [PlannedSplit(size: 60, targetSpeedMps: 3)],
      );
      final json = plan.toJson();
      expect(json.containsKey('paces'), isFalse);
      expect(json.containsKey('rollingTargetPace'), isFalse);
      expect((json['customSplits']! as List).single, {'size': 60.0, 'targetSpeedMps': 3.0});
      expect(plan.usesPaces, isFalse);
    });

    test('typing a number or clearing drops the pace', () {
      const split = PlannedSplit(size: 60, targetSpeedMps: 2, paceName: 'walk');
      expect(split.copyWith(clearTarget: true).paceName, isNull);
      expect(split.copyWith(clearPace: true), const PlannedSplit(size: 60, targetSpeedMps: 2));
      const plan = SplitPlan(base: _time, rollingTargetPace: 'walk');
      expect(plan.copyWith(clearRollingTarget: true).rollingTargetPace, isNull);
    });
  });
}
