import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:simple_activity_tracker/core/api/dto/live_dto.dart';
import 'package:simple_activity_tracker/core/api/dto/split_config_dto.dart';
import 'package:simple_activity_tracker/core/api/dto/split_plan_dto.dart';
import 'package:simple_activity_tracker/core/api/upload_payload.dart';
import 'package:simple_activity_tracker/core/audio/split_audio_announcer.dart';
import 'package:simple_activity_tracker/core/files/run_gpx_log.dart';
import 'package:simple_activity_tracker/core/units/units.dart';
import 'package:simple_activity_tracker/core/version/api_compat.dart';
import 'package:simple_activity_tracker/domain/models/current_split_info.dart';
import 'package:simple_activity_tracker/domain/models/run_summary.dart';
import 'package:simple_activity_tracker/domain/tracking/activity_mode.dart';
import 'package:simple_activity_tracker/domain/tracking/live_split_verdict.dart';
import 'package:simple_activity_tracker/domain/tracking/split_audio_cue.dart';
import 'package:simple_activity_tracker/domain/tracking/split_plan.dart';
import 'package:simple_activity_tracker/domain/tracking/split_preference.dart';
import 'package:simple_activity_tracker/domain/tracking/split_target.dart';

/// Issue #226: per-split target modes — exact, no faster than (an easy
/// run's ceiling) and no slower than.
void main() {
  const pastGrace = Duration(seconds: 15);
  const target = 3.0;

  group('splitVerdict with a mode', () {
    SplitVerdict? verdict(double ratio, SplitTargetMode mode) => splitVerdict(
      avgSpeedMps: target * ratio,
      targetSpeedMps: target,
      elapsedInSplit: pastGrace,
      mode: mode,
    );

    test('exact is judged both ways, as before', () {
      expect(verdict(1.1, SplitTargetMode.exact), SplitVerdict.tooFast);
      expect(verdict(0.9, SplitTargetMode.exact), SplitVerdict.tooSlow);
    });

    test('no faster than is only ever too fast', () {
      expect(verdict(1.1, SplitTargetMode.noFaster), SplitVerdict.tooFast);
      expect(verdict(0.9, SplitTargetMode.noFaster), SplitVerdict.onTarget);
      expect(verdict(0.5, SplitTargetMode.noFaster), SplitVerdict.onTarget);
    });

    test('no slower than is only ever too slow', () {
      expect(verdict(1.1, SplitTargetMode.noSlower), SplitVerdict.onTarget);
      expect(verdict(0.9, SplitTargetMode.noSlower), SplitVerdict.tooSlow);
    });

    test('the band still applies at the bound', () {
      expect(verdict(1.01, SplitTargetMode.noFaster), SplitVerdict.onTarget);
    });
  });

  test(
    'live hysteresis holds a bounded split on target on its judged side',
    () {
      // On target last tick, now 2% fast early in the split: inside the exit
      // margin, so it stays on target, exactly as an exact target would.
      expect(
        liveSplitVerdict(
          avgSpeedMps: target * 1.02,
          targetSpeedMps: target,
          elapsedInSplit: pastGrace,
          progress: 0.1,
          previous: SplitVerdict.onTarget,
          mode: SplitTargetMode.noFaster,
        ),
        SplitVerdict.onTarget,
      );
      // Far too slow is never off target for a ceiling.
      expect(
        liveSplitVerdict(
          avgSpeedMps: target * 0.5,
          targetSpeedMps: target,
          elapsedInSplit: pastGrace,
          progress: 0.9,
          previous: SplitVerdict.onTarget,
          mode: SplitTargetMode.noFaster,
        ),
        SplitVerdict.onTarget,
      );
    },
  );

  group('wire names', () {
    test('round trip, unknown or missing values are exact', () {
      for (final mode in SplitTargetMode.values) {
        expect(SplitTargetMode.fromWire(mode.wireName), mode);
      }
      expect(SplitTargetMode.fromWire('sideways'), SplitTargetMode.exact);
      expect(SplitTargetMode.fromWire(null), SplitTargetMode.exact);
    });
  });

  group('targetBoundSymbol follows the number shown', () {
    test('no faster than floors a pace but caps a speed', () {
      expect(
        targetBoundSymbol(SplitTargetMode.noFaster, SpeedUnit.minKm),
        '≥ ',
      );
      expect(targetBoundSymbol(SplitTargetMode.noFaster, SpeedUnit.kmh), '≤ ');
    });

    test('no slower than is the reverse', () {
      expect(
        targetBoundSymbol(SplitTargetMode.noSlower, SpeedUnit.minMi),
        '≤ ',
      );
      expect(targetBoundSymbol(SplitTargetMode.noSlower, SpeedUnit.mph), '≥ ');
    });

    test('exact has none', () {
      expect(targetBoundSymbol(SplitTargetMode.exact, SpeedUnit.minKm), '');
    });
  });

  group('deltas', () {
    test('slower than a ceiling is on target', () {
      expect(
        formatTargetDelta(2.0, 2.5, SpeedUnit.minKm, SplitTargetMode.noFaster),
        'on target',
      );
      expect(
        formatTargetDelta(2.0, 2.5, SpeedUnit.minKm, SplitTargetMode.exact),
        isNot('on target'),
      );
    });

    test('faster than a ceiling still shows the correction', () {
      expect(
        formatTargetDelta(3.0, 2.5, SpeedUnit.kmh, SplitTargetMode.noFaster),
        '▼ 1.8 km/h fast',
      );
    });

    test('spoken deltas follow the same rule', () {
      expect(
        speakTargetDelta(3.0, 2.5, SpeedUnit.kmh, SplitTargetMode.noSlower),
        'back on target',
      );
    });
  });

  group('SplitPlan', () {
    const custom = SplitPlan(
      base: SplitPreference.defaultPreference,
      customSplits: [
        PlannedSplit(
          size: 400,
          targetSpeedMps: 3.5,
          targetMode: SplitTargetMode.noSlower,
        ),
        PlannedSplit(size: 200, targetMode: SplitTargetMode.noFaster),
      ],
    );

    test(
      'targetModeOf: own mode, exact without a target or once rolled on',
      () {
        expect(custom.targetModeOf(0), SplitTargetMode.noSlower);
        expect(custom.targetModeOf(1), SplitTargetMode.exact);
        expect(custom.targetModeOf(2), SplitTargetMode.exact);
      },
    );

    test('rolling plan uses the rolling mode', () {
      const rolling = SplitPlan(
        base: SplitPreference.defaultPreference,
        rollingTargetSpeedMps: 2.5,
        rollingTargetMode: SplitTargetMode.noFaster,
      );
      expect(rolling.targetModeOf(7), SplitTargetMode.noFaster);
      expect(rolling.gpxTargetModesValue, 'no_faster');
    });

    test('GPX value: one per split, untargeted as exact', () {
      expect(custom.gpxTargetModesValue, 'no_slower;exact');
    });

    test('no GPX value when every target is exact', () {
      const exact = SplitPlan(
        base: SplitPreference.defaultPreference,
        customSplits: [
          PlannedSplit(size: 400, targetSpeedMps: 3.5),
          // A mode left on an untargeted split doesn't count.
          PlannedSplit(size: 200, targetMode: SplitTargetMode.noFaster),
        ],
      );
      expect(exact.hasBoundTargets, isFalse);
      expect(exact.gpxTargetModesValue, isNull);
    });

    test('persists and restores modes', () {
      const rolling = SplitPlan(
        base: SplitPreference.defaultPreference,
        rollingTargetSpeedMps: 2.5,
        rollingTargetMode: SplitTargetMode.noFaster,
      );
      expect(SplitPlan.fromJson(custom.toJson()), custom);
      expect(SplitPlan.fromJson(rolling.toJson()), rolling);
    });

    test('a plan persisted before #226 loads with exact targets', () {
      final plan = SplitPlan.fromJson({
        'base': {'kind': 'distanceKm', 'value': 1},
        'customSplits': [
          {'size': 400.0, 'targetSpeedMps': 3.5},
        ],
      });
      expect(plan!.customSplits.single.targetMode, SplitTargetMode.exact);
    });
  });

  group('saved config wire format', () {
    const plan = SplitPlan(
      base: SplitPreference.defaultPreference,
      customSplits: [
        PlannedSplit(
          size: 400,
          targetSpeedMps: 3.5,
          targetMode: SplitTargetMode.noFaster,
        ),
        PlannedSplit(size: 200),
      ],
    );

    test('modes go to a level-7 server', () {
      final json = SplitConfigSaveRequestDto(
        name: 'Easy',
        plan: plan,
        serverApiLevel: ApiLevels.splitTargetModes,
      ).toJson();
      final wire = json['plan'] as Map<String, dynamic>;
      expect(wire['custom_target_modes'], ['no_faster', 'exact']);
      expect(wire.containsKey('rolling_target_mode'), isFalse);
    });

    test('an older server gets no modes', () {
      final json = SplitConfigSaveRequestDto(
        name: 'Easy',
        plan: plan,
        serverApiLevel: ApiLevels.splitTargetModes - 1,
      ).toJson();
      final wire = json['plan'] as Map<String, dynamic>;
      expect(wire.containsKey('custom_target_modes'), isFalse);
    });

    test('a rolling mode goes as rolling_target_mode', () {
      const rolling = SplitPlan(
        base: SplitPreference.defaultPreference,
        rollingTargetSpeedMps: 2.5,
        rollingTargetMode: SplitTargetMode.noSlower,
      );
      final wire = splitPlanWireJson(rolling, includeTargetModes: true);
      expect(wire['rolling_target_mode'], 'no_slower');
      expect(wire.containsKey('custom_target_modes'), isFalse);
    });

    test('live sessions carry modes only to a level-7 server', () {
      Map<String, dynamic> wire(int level) =>
          LiveSessionRequestDto(
                activityMode: ActivityMode.running,
                startedAt: DateTime.utc(2026),
                splitPlan: plan,
                serverApiLevel: level,
              ).toJson()['split_plan']
              as Map<String, dynamic>;
      expect(
        wire(ApiLevels.splitTargetModes)['custom_target_modes'],
        isNotNull,
      );
      expect(
        wire(ApiLevels.liveTracking).containsKey('custom_target_modes'),
        isFalse,
      );
    });

    Map<String, dynamic> configJson(Map<String, dynamic> plan) => {
      'id': 'c1',
      'name': 'Intervals',
      'plan': plan,
      'created_at': '2026-01-01T00:00:00Z',
      'updated_at': '2026-01-01T00:00:00Z',
    };

    test('reads modes back, including into a repeat layout', () {
      final dto = SplitConfigDto.fromJson(
        configJson({
          'split_type': 'time_min',
          'split_value': 1,
          'custom_splits': [
            [180, 4.0],
            [120, 2.5],
            [180, 4.0],
            [120, 2.5],
          ],
          'custom_target_modes': ['exact', 'no_faster', 'exact', 'no_faster'],
          'layout': [
            {
              'repeat': 2,
              'splits': [
                [180, 4.0],
                [120, 2.5],
              ],
            },
          ],
          'targets_as': 'pace',
        }),
      );
      expect(dto.plan.customSplits[1].targetMode, SplitTargetMode.noFaster);
      expect(dto.plan.hasRepeatBlocks, isTrue);
      final block = dto.plan.customLayout.single as RepeatBlock;
      expect(block.splits[1].targetMode, SplitTargetMode.noFaster);
    });

    test('a config from an older server has exact targets', () {
      final dto = SplitConfigDto.fromJson(
        configJson({
          'split_type': 'distance_km',
          'split_value': 1,
          'rolling_target_mps': 2.5,
          'custom_splits': <dynamic>[],
          'targets_as': 'pace',
        }),
      );
      expect(dto.plan.rollingTargetMode, SplitTargetMode.exact);
    });

    test("a mode list that doesn't line up is ignored", () {
      final dto = SplitConfigDto.fromJson(
        configJson({
          'split_type': 'distance_km',
          'split_value': 1,
          'custom_splits': [
            [400, 3.5],
            [200, null],
          ],
          'custom_target_modes': ['no_faster'],
          'targets_as': 'pace',
        }),
      );
      expect(
        dto.plan.customSplits.map((s) => s.targetMode),
        everyElement(SplitTargetMode.exact),
      );
    });

    test("an activity's split plan reads modes tolerantly", () {
      final dto = SplitPlanDto.fromJson({
        'rolling_target_mps': 2.5,
        'custom_splits': <dynamic>[],
        'targets_as': 'pace',
        'rolling_target_mode': 'no_faster',
      });
      expect(dto.rollingTargetMode, SplitTargetMode.noFaster);
      final legacy = SplitPlanDto.fromJson({
        'rolling_target_mps': 2.5,
        'custom_splits': <dynamic>[],
        'targets_as': 'pace',
      });
      expect(legacy.rollingTargetMode, SplitTargetMode.exact);
      expect(legacy.customTargetModes, isEmpty);
    });
  });

  group('upload payload', () {
    final summary = RunSummary(
      clientRunId: 'c',
      startedAt: DateTime.utc(2026),
      endedAt: DateTime.utc(2026),
      activityMode: ActivityMode.running,
      movingSeconds: 300,
      distanceMeters: 1000,
      avgSpeedMps: 3.3,
      splits: const [
        RunSummarySplit(
          index: 1,
          durationSeconds: 300,
          avgSpeedMps: 3.3,
          distanceMeters: 1000,
          targetSpeedMps: 3.0,
          targetMode: SplitTargetMode.noFaster,
        ),
      ],
      sourcePlatform: 'android',
      sourceAppVersion: 'dev',
    );

    Map<String, dynamic> split(int level) =>
        (buildUploadSummaryJson(summary, serverApiLevel: level)['splits']
                    as List<dynamic>)
                .single
            as Map<String, dynamic>;

    test('target_mode only goes to a level-7 server', () {
      expect(split(ApiLevels.splitTargetModes)['target_mode'], 'no_faster');
      expect(split(ApiLevels.userSettings).containsKey('target_mode'), isFalse);
      expect(split(ApiLevels.userSettings)['target_speed_mps'], 3.0);
      expect(split(0).containsKey('target_speed_mps'), isFalse);
    });

    test('the sidecar keeps the mode and reads old sidecars as exact', () {
      final restored = RunSummary.fromJson(summary.toJson());
      expect(restored.splits.single.targetMode, SplitTargetMode.noFaster);
      final legacy = RunSummarySplit.fromJson({
        'index': 1,
        'duration_seconds': 300,
        'avg_speed_mps': 3.3,
        'target_speed_mps': 3.0,
      });
      expect(legacy.targetMode, isNull);
    });
  });

  group('audio', () {
    CurrentSplitInfo split(SplitTargetMode mode) => CurrentSplitInfo(
      index: 1,
      plannedCount: null,
      sizeKind: SplitSizeKind.distanceMeters,
      size: 1000,
      targetSpeedMps: 1000 / 360, // 6:00/km
      targetMode: mode,
    );

    test('announces the bound', () {
      expect(
        targetAnnouncement(split(SplitTargetMode.noFaster), SpeedUnit.minKm),
        'Target no faster than 6 minutes per kilometre.',
      );
      expect(
        targetAnnouncement(split(SplitTargetMode.exact), SpeedUnit.minKm),
        'Target 6 minutes per kilometre.',
      );
    });

    test('a too-fast correction restates the bound', () {
      final cue = SplitAudioCue.verdict(
        verdict: SplitVerdict.tooFast,
        split: split(SplitTargetMode.noFaster),
        avgSpeedMps: 1000 / 330, // 5:30/km
      );
      expect(
        splitVerdictAnnouncement(cue, SpeedUnit.minKm),
        'Pace is 30 seconds per kilometre too fast, target pace is '
        'no faster than 6 minutes per kilometre.',
      );
    });
  });

  test(
    'the GPX carries sat:split_target_modes only for bounded plans',
    () async {
      final dir = await Directory.systemTemp.createTemp('target_modes');
      addTearDown(() => dir.delete(recursive: true));
      Future<String> write(SplitPlan plan) async {
        final file = File('${dir.path}/run.gpx');
        await RunGpxLog(file, plan, ActivityMode.running).finalizeAndFlush();
        return file.readAsString();
      }

      final bounded = await write(
        const SplitPlan(
          base: SplitPreference.defaultPreference,
          rollingTargetSpeedMps: 2.5,
          rollingTargetMode: SplitTargetMode.noFaster,
        ),
      );
      expect(
        bounded,
        contains('<sat:split_target_modes>no_faster</sat:split_target_modes>'),
      );
      final exact = await write(
        const SplitPlan(
          base: SplitPreference.defaultPreference,
          rollingTargetSpeedMps: 2.5,
        ),
      );
      expect(exact, isNot(contains('split_target_modes')));
    },
  );
}
