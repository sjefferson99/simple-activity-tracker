import 'package:flutter_test/flutter_test.dart';
import 'package:simple_activity_tracker/core/api/dto/live_dto.dart';
import 'package:simple_activity_tracker/core/api/dto/split_config_dto.dart';
import 'package:simple_activity_tracker/core/api/dto/split_plan_dto.dart';
import 'package:simple_activity_tracker/core/audio/split_audio_announcer.dart';
import 'package:simple_activity_tracker/core/units/units.dart';
import 'package:simple_activity_tracker/core/version/api_compat.dart';
import 'package:simple_activity_tracker/domain/models/current_split_info.dart';
import 'package:simple_activity_tracker/domain/models/live_metrics.dart';
import 'package:simple_activity_tracker/domain/models/split.dart';
import 'package:simple_activity_tracker/domain/tracking/activity_mode.dart';
import 'package:simple_activity_tracker/domain/tracking/grade_adjusted_pace.dart';
import 'package:simple_activity_tracker/domain/tracking/live_split_verdict.dart';
import 'package:simple_activity_tracker/domain/tracking/split_audio_cue.dart';
import 'package:simple_activity_tracker/domain/tracking/split_plan.dart';
import 'package:simple_activity_tracker/domain/tracking/split_preference.dart';
import 'package:simple_activity_tracker/domain/tracking/split_target.dart';
import 'package:simple_activity_tracker/features/live_run/metric_spec.dart';

/// "Judge targets on grade adjusted pace" (issue #271), end to end through
/// the app: the plan, what's sent to the server, and the live verdict,
/// audio and tiles.

const _target = 1000 / 300; // 5:00/km
const _onGapPlan = SplitPlan(
  base: SplitPreference.defaultPreference,
  rollingTargetSpeedMps: _target,
  targetsOnGap: true,
);

/// 40 s into a 1 km split, running 10% slower than the target, which a
/// climb makes exactly on target in grade adjusted terms when [gap] says so.
LiveMetrics _climbing({required bool onGap, LiveGap? gap}) {
  const elapsed = Duration(seconds: 40);
  return LiveMetrics(
    elapsed: elapsed,
    elapsedWallClock: elapsed,
    distanceMeters: _target * 0.9 * 40,
    avgSpeedMps: _target * 0.9,
    completedSplits: const [],
    currentSplitElapsed: elapsed,
    currentSplitDistanceMeters: _target * 0.9 * 40,
    currentSplit: CurrentSplitInfo(
      index: 1,
      plannedCount: null,
      sizeKind: SplitSizeKind.distanceMeters,
      size: 1000,
      targetSpeedMps: _target,
      targetsOnGap: onGap,
    ),
    gap: gap,
  );
}

const _gapOnTarget = LiveGap(gradient: 0.02, currentSplitSpeedMps: _target);

void main() {
  group('SplitPlan', () {
    test('round-trips targetsOnGap, and leaves it out when false', () {
      expect(SplitPlan.fromJson(_onGapPlan.toJson()), _onGapPlan);
      expect(SplitPlan.defaultPlan.toJson().containsKey('targetsOnGap'), isFalse);
      expect(_onGapPlan == _onGapPlan.copyWith(targetsOnGap: false), isFalse);
    });

    test('a plan saved by an older install judges actual pace', () {
      final json = SplitPlan.defaultPlan.toJson();
      expect(SplitPlan.fromJson(json)!.targetsOnGap, isFalse);
    });

    test('the GPX value is the literal true, or no element', () {
      expect(_onGapPlan.gpxTargetsOnGapValue, 'true');
      expect(SplitPlan.defaultPlan.gpxTargetsOnGapValue, isNull);
    });
  });

  group('to the server', () {
    test('a saved config sends targets_on_gap only to a level-8 server', () {
      Map<String, dynamic> plan(int level) =>
          SplitConfigSaveRequestDto(
                name: 'Hills',
                plan: _onGapPlan,
                serverApiLevel: level,
              ).toJson()['plan']
              as Map<String, dynamic>;
      expect(plan(ApiLevels.splitTargetsOnGap)['targets_on_gap'], isTrue);
      expect(plan(ApiLevels.splitTargetsOnGap - 1).containsKey('targets_on_gap'), isFalse);
      expect(plan(kLegacyServerApiLevel).containsKey('targets_on_gap'), isFalse);
    });

    test('a plan judged on actual pace never sends it', () {
      final json = splitPlanWireJson(
        SplitPlan.defaultPlan,
        includeTargetsOnGap: true,
      );
      expect(json.containsKey('targets_on_gap'), isFalse);
    });

    test('live session metadata follows the same gate', () {
      Map<String, dynamic> plan(int level) =>
          LiveSessionRequestDto(
                activityMode: ActivityMode.running,
                startedAt: DateTime.utc(2026, 12, 8),
                splitPlan: _onGapPlan,
                serverApiLevel: level,
              ).toJson()['split_plan']
              as Map<String, dynamic>;
      expect(plan(ApiLevels.splitTargetsOnGap)['targets_on_gap'], isTrue);
      expect(plan(ApiLevels.splitTargetsOnGap - 1).containsKey('targets_on_gap'), isFalse);
    });

    test('reads it back tolerantly', () {
      final config = SplitConfigDto.fromJson({
        'id': 'c1',
        'name': 'Hills',
        'plan': {
          'split_type': 'distance_km',
          'split_value': 1,
          'rolling_target_mps': _target,
          'custom_splits': <Object>[],
          'targets_as': 'pace',
          'targets_on_gap': true,
        },
        'created_at': '2026-12-08T00:00:00Z',
        'updated_at': '2026-12-08T00:00:00Z',
      });
      expect(config.plan.targetsOnGap, isTrue);
      final older = SplitPlanDto.fromJson({
        'rolling_target_mps': _target,
        'custom_splits': <Object>[],
        'targets_as': 'pace',
      });
      expect(older.targetsOnGap, isFalse);
      // Anything but true (a newer server's richer value) is actual pace.
      final odd = SplitPlanDto.fromJson({
        'rolling_target_mps': _target,
        'custom_splits': <Object>[],
        'targets_as': 'pace',
        'targets_on_gap': 'yes',
      });
      expect(odd.targetsOnGap, isFalse);
    });
  });

  group('live verdict', () {
    test('judged on GAP, a slow climb is on target', () {
      final metrics = _climbing(onGap: true, gap: _gapOnTarget);
      expect(judgesOnGap(metrics), isTrue);
      expect(LiveSplitVerdictTracker().update(metrics), SplitVerdict.onTarget);
    });

    test('judged on actual pace, the same climb is too slow', () {
      final metrics = _climbing(onGap: false, gap: _gapOnTarget);
      expect(judgesOnGap(metrics), isFalse);
      expect(LiveSplitVerdictTracker().update(metrics), SplitVerdict.tooSlow);
    });

    test('without a barometer, a GAP plan falls back to actual pace', () {
      final metrics = _climbing(onGap: true);
      expect(judgesOnGap(metrics), isFalse);
      expect(LiveSplitVerdictTracker().update(metrics), SplitVerdict.tooSlow);
    });
  });

  group('audio', () {
    test('the correction says grade adjusted pace, with its figure', () {
      const slowGap = LiveGap(gradient: 0.02, currentSplitSpeedMps: _target * 0.9);
      final previous = _climbing(onGap: true, gap: _gapOnTarget);
      final tracker = LiveSplitVerdictTracker();
      final before = previous.withCurrentSplitVerdict(tracker.update(previous));
      final slow = _climbing(onGap: true, gap: slowGap);
      final current = LiveMetrics(
        elapsed: const Duration(seconds: 70),
        elapsedWallClock: const Duration(seconds: 70),
        distanceMeters: slow.distanceMeters,
        avgSpeedMps: slow.avgSpeedMps,
        completedSplits: const [],
        currentSplitElapsed: const Duration(seconds: 70),
        currentSplitDistanceMeters: slow.currentSplitDistanceMeters,
        currentSplit: slow.currentSplit,
        gap: slowGap,
      );
      final after = current.withCurrentSplitVerdict(tracker.update(current));
      final cue = detectSplitAudioCue(previous: before, current: after)!;
      expect(cue.verdict, SplitVerdict.tooSlow);
      expect(cue.onGap, isTrue);
      expect(cue.avgSpeedMps, closeTo(_target * 0.9, 1e-9));
      expect(
        splitVerdictAnnouncement(cue, SpeedUnit.minKm),
        startsWith('Grade adjusted pace is'),
      );
    });
  });

  group('tiles', () {
    MetricSpec spec(String id) =>
        metricSpecsFor(ActivityMode.running).firstWhere((s) => s.id == id);

    test('the GAP tile shows only with a barometer, and never for cycling', () {
      expect(spec('grade_adjusted_pace').isVisible(_climbing(onGap: false)), isFalse);
      expect(
        spec('grade_adjusted_pace').isVisible(_climbing(onGap: false, gap: _gapOnTarget)),
        isTrue,
      );
      expect(
        metricSpecsFor(ActivityMode.cycling).any((s) => s.id == 'grade_adjusted_pace'),
        isFalse,
      );
    });

    test('the GAP tile grades the current speed and shows the slope', () {
      final metrics = _climbing(onGap: false).withGap(
        const LiveGap(gradient: 0.05, avgSpeedMps: _target).withCurrentSpeed(_target),
      );
      final tile = spec('grade_adjusted_pace');
      expect(
        tile.valueOf(metrics, null, SpeedUnit.minKm),
        formatSpeedOrPace(_target * gapCostFactor(0.05), SpeedUnit.minKm),
      );
      expect(tile.detail!(metrics, SpeedUnit.minKm), 'Grade +5.0% · avg 5:00 /km');
      final down = metrics.withGap(const LiveGap(gradient: -0.031));
      expect(tile.detail!(down, SpeedUnit.minKm), 'Grade −3.1%');
      expect(
        tile.detail!(metrics.withGap(const LiveGap()), SpeedUnit.minKm),
        'Grade --',
      );
    });

    test('judged on GAP, the split tile shows GAP and is on target', () {
      final metrics = _climbing(onGap: true, gap: _gapOnTarget);
      final judged = metrics.withCurrentSplitVerdict(
        LiveSplitVerdictTracker().update(metrics),
      );
      final tile = spec('current_split');
      expect(
        tile.valueOf(judged, null, SpeedUnit.minKm),
        formatSpeedOrPace(_target, SpeedUnit.minKm),
      );
      expect(tile.detail!(judged, SpeedUnit.minKm), contains('· GAP'));
      expect(tile.verdict!(judged), SplitVerdict.onTarget);
    });

    test('judged on GAP, the last split is judged on its GAP', () {
      final base = _climbing(onGap: true, gap: _gapOnTarget);
      final metrics = LiveMetrics(
        elapsed: base.elapsed,
        distanceMeters: base.distanceMeters,
        avgSpeedMps: base.avgSpeedMps,
        completedSplits: const [
          Split(
            index: 1,
            duration: Duration(seconds: 333),
            avgSpeedMps: _target * 0.9,
            distanceMeters: 1000,
            targetSpeedMps: _target,
          ),
        ],
        currentSplitElapsed: base.currentSplitElapsed,
        currentSplitDistanceMeters: base.currentSplitDistanceMeters,
        currentSplit: base.currentSplit,
        gap: const LiveGap(lastSplitSpeedMps: _target),
      );
      final tile = spec('last_split');
      expect(tile.verdict!(metrics), SplitVerdict.onTarget);
      expect(tile.valueOf(metrics, null, SpeedUnit.minKm), endsWith('GAP'));
      // Without GAP judging, the same split missed.
      final actual = LiveMetrics(
        elapsed: metrics.elapsed,
        distanceMeters: metrics.distanceMeters,
        avgSpeedMps: metrics.avgSpeedMps,
        completedSplits: metrics.completedSplits,
        currentSplitElapsed: metrics.currentSplitElapsed,
        currentSplitDistanceMeters: metrics.currentSplitDistanceMeters,
        currentSplit: _climbing(onGap: false).currentSplit,
        gap: metrics.gap,
      );
      expect(tile.verdict!(actual), SplitVerdict.tooSlow);
    });
  });
}
