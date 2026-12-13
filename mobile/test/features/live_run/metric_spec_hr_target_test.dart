import 'package:flutter_test/flutter_test.dart';
import 'package:simple_activity_tracker/core/units/units.dart';
import 'package:simple_activity_tracker/domain/models/current_split_info.dart';
import 'package:simple_activity_tracker/domain/models/live_metrics.dart';
import 'package:simple_activity_tracker/domain/tracking/activity_mode.dart';
import 'package:simple_activity_tracker/domain/tracking/hr_target.dart';
import 'package:simple_activity_tracker/domain/tracking/live_hr_verdict.dart';
import 'package:simple_activity_tracker/domain/tracking/split_target.dart';
import 'package:simple_activity_tracker/features/live_run/metric_spec.dart';

final _spec = metricSpecsFor(ActivityMode.running).firstWhere((s) => s.id == 'current_split');

CurrentSplitInfo _split({double? targetSpeedMps, HrTarget? hrTarget}) => CurrentSplitInfo(
  index: 3,
  plannedCount: 6,
  sizeKind: SplitSizeKind.distanceMeters,
  size: 1000,
  targetSpeedMps: targetSpeedMps,
  hrTarget: hrTarget,
);

LiveMetrics _metrics(
  CurrentSplitInfo split, {
  SplitVerdict? verdict,
  SplitVerdictReason? reason,
  double? bpm,
}) => LiveMetrics(
  elapsed: const Duration(seconds: 120),
  distanceMeters: 400,
  avgSpeedMps: 1000 / 300,
  completedSplits: const [],
  currentSplitElapsed: const Duration(seconds: 120),
  currentSplitDistanceMeters: 400,
  currentSplit: split,
).withCurrentSplitVerdict(verdict, reason: reason, hrBpm: bpm);

// Zone 4 at most, filled in from a max HR of 180.
final _z4Cap = const HrTarget.zone(
  4,
  bound: HrZoneBound.atMost,
).withZoneFilled([90, 108, 126, 144, 162]);

void main() {
  group('Split tile with a heart rate target (issue #249)', () {
    test('shows the heart rate target after the pace target', () {
      final metrics = _metrics(
        _split(targetSpeedMps: 1000 / 300, hrTarget: _z4Cap),
        verdict: SplitVerdict.onTarget,
        reason: SplitVerdictReason.pace,
      );
      expect(
        _spec.detail!(metrics, SpeedUnit.minKm),
        'Split 3/6 · 1 km @ 5:00 · HR ≤ Z4 (161)\non target',
      );
    });

    test('heart rate deciding shows what it read', () {
      final metrics = _metrics(
        _split(targetSpeedMps: 1000 / 300, hrTarget: _z4Cap),
        verdict: SplitVerdict.tooFast,
        reason: SplitVerdictReason.heartRate,
        bpm: 166.4,
      );
      expect(_spec.detail!(metrics, SpeedUnit.minKm), endsWith('\nHR 166 high'));
      expect(_spec.verdict!(metrics), SplitVerdict.tooFast);
    });

    test('a heart rate target alone', () {
      const target = HrTarget.range(minBpm: 130, maxBpm: 148);
      expect(
        _spec.detail!(_metrics(_split(hrTarget: target)), SpeedUnit.minKm),
        'Split 3/6 · 1 km @ HR 130–148 bpm',
      );
      expect(
        _spec.detail!(
          _metrics(
            _split(hrTarget: target),
            verdict: SplitVerdict.tooSlow,
            reason: SplitVerdictReason.heartRate,
            bpm: 120,
          ),
          SpeedUnit.minKm,
        ),
        'Split 3/6 · 1 km @ HR 130–148 bpm\nHR 120 low',
      );
    });
  });
}
