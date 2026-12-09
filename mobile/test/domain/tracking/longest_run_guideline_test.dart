import 'package:flutter_test/flutter_test.dart';
import 'package:simple_activity_tracker/domain/tracking/activity_mode.dart';
import 'package:simple_activity_tracker/domain/tracking/longest_run_guideline.dart';
import 'package:simple_activity_tracker/domain/tracking/split_plan.dart';
import 'package:simple_activity_tracker/domain/tracking/split_preference.dart';

import '../../fakes/run_records.dart';

const _km = SplitPreference(kind: SplitKind.distanceKm, value: 1);
const _min = SplitPreference(kind: SplitKind.timeMin, value: 1);

void main() {
  group('plannedRunDistanceMeters', () {
    test('a rolling plan has no planned distance', () {
      expect(plannedRunDistanceMeters(const SplitPlan(base: _km)), isNull);
    });

    test('a distance plan is the sum of its splits', () {
      const plan = SplitPlan(
        base: _km,
        customSplits: [PlannedSplit(size: 5000), PlannedSplit(size: 6000)],
      );
      expect(plannedRunDistanceMeters(plan), 11000);
    });

    test('a time plan is its splits at their target paces', () {
      const plan = SplitPlan(
        base: _min,
        customSplits: [
          PlannedSplit(size: 600, targetSpeedMps: 3),
          PlannedSplit(size: 300, targetSpeedMps: 2),
        ],
      );
      expect(plannedRunDistanceMeters(plan), 2400);
    });

    test('a time plan with an untargeted split has no planned distance', () {
      const plan = SplitPlan(
        base: _min,
        customSplits: [
          PlannedSplit(size: 600, targetSpeedMps: 3),
          PlannedSplit(size: 300),
        ],
      );
      expect(plannedRunDistanceMeters(plan), isNull);
    });
  });

  group('checkAgainstLongestRun', () {
    test('nothing to compare without both distances', () {
      expect(
        checkAgainstLongestRun(plannedMeters: null, longestMeters: 10000),
        isNull,
      );
      expect(
        checkAgainstLongestRun(plannedMeters: 10000, longestMeters: null),
        isNull,
      );
      expect(
        checkAgainstLongestRun(plannedMeters: 10000, longestMeters: 0),
        isNull,
      );
    });

    test('exactly 10% longer is within the guideline; more is over', () {
      expect(
        checkAgainstLongestRun(
          plannedMeters: 11000,
          longestMeters: 10000,
        )!.overGuideline,
        isFalse,
      );
      expect(
        checkAgainstLongestRun(
          plannedMeters: 11001,
          longestMeters: 10000,
        )!.overGuideline,
        isTrue,
      );
      expect(
        checkAgainstLongestRun(
          plannedMeters: 8000,
          longestMeters: 10000,
        )!.overGuideline,
        isFalse,
      );
    });

    test('the percent rounds up over the guideline, down within it', () {
      final over = checkAgainstLongestRun(
        plannedMeters: 11040,
        longestMeters: 10000,
      )!;
      expect(over.percentLonger, closeTo(10.4, 1e-9));
      expect(over.displayPercent, 11);
      final within = checkAgainstLongestRun(
        plannedMeters: 10590,
        longestMeters: 10000,
      )!;
      expect(within.displayPercent, 5);
    });
  });

  group('longestRunSince', () {
    final since = DateTime.now().toUtc().subtract(const Duration(days: 30));

    test('the longest run in the window', () {
      final runs = [
        summaryOf('a', meters: 5000, daysAgo: 2),
        summaryOf('b', meters: 9000, daysAgo: 10),
        summaryOf('c', meters: 20000, daysAgo: 31),
        summaryOf('d', meters: 30000, daysAgo: 1, mode: ActivityMode.cycling),
        summaryOf('e', meters: 25000, daysAgo: 1, mode: ActivityMode.walking),
      ];
      expect(longestRunSince(runs, since)?.clientRunId, 'b');
    });

    test('none in the window', () {
      expect(
        longestRunSince([summaryOf('a', meters: 9000, daysAgo: 40)], since),
        isNull,
      );
      expect(
        longestRunSince([summaryOf('a', meters: 0, daysAgo: 1)], since),
        isNull,
      );
      expect(longestRunSince([], since), isNull);
    });
  });
}
