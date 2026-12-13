import 'dart:convert';
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:simple_activity_tracker/core/files/run_gpx_log.dart';
import 'package:simple_activity_tracker/domain/models/track_point.dart';
import 'package:simple_activity_tracker/domain/tracking/activity_mode.dart';
import 'package:simple_activity_tracker/domain/tracking/heart_rate_zones.dart';
import 'package:simple_activity_tracker/domain/tracking/hr_target.dart';
import 'package:simple_activity_tracker/domain/tracking/run_clock.dart';
import 'package:simple_activity_tracker/domain/tracking/split_plan.dart';
import 'package:simple_activity_tracker/domain/tracking/split_preference.dart';
import 'package:simple_activity_tracker/domain/tracking/split_target.dart';

/// The GPX the app uploads is a contract too (docs/VERSIONING.md §6): the
/// server reads the `sat:` extensions for splits, targets and per-point
/// speed/accuracy, and openapi.json can't describe any of it. These golden
/// files are written by the real [RunGpxLog]; each comes with an
/// `.expected.json` stating what the app *means* by it, which
/// server/tests/test_gpx_contract.py checks the server's parser extracts.
///
/// Rewrite after a deliberate change:
/// `flutter test --dart-define=UPDATE_CONTRACT=true test/core/files/gpx_contract_test.dart`
/// — but an existing extension's value format must never change (older
/// servers would misread it); new meaning needs a new extension name.
const _updateContract = bool.fromEnvironment('UPDATE_CONTRACT');

final _contractDir = Directory('../contract/gpx');

/// Name, plan and the barometer reading on every fix (null: none, as on a
/// phone without one).
typedef _Case = ({SplitPlan plan, double? pressureHpa});

final _cases = <String, _Case>{
  'custom-plan': (
    plan: const SplitPlan(
      base: SplitPreference.defaultPreference,
      customSplits: [
        PlannedSplit(size: 400, targetSpeedMps: 3.5),
        PlannedSplit(size: 200),
        PlannedSplit(size: 400, targetSpeedMps: 3.25),
      ],
    ),
    pressureHpa: null,
  ),
  'rolling-target': (
    plan: const SplitPlan(
      base: SplitPreference.defaultPreference,
      rollingTargetSpeedMps: 3.0,
      targetsAsPace: false,
    ),
    pressureHpa: null,
  ),
  'barometer': (plan: SplitPlan.defaultPlan, pressureHpa: 1013.25),
  // Issue #226: sat:split_target_modes, one mode per sat:split_plan entry.
  // The untargeted split is written "exact" whatever mode it was left on.
  'custom-target-modes': (
    plan: const SplitPlan(
      base: SplitPreference.defaultPreference,
      customSplits: [
        PlannedSplit(
          size: 400,
          targetSpeedMps: 3.5,
          targetMode: SplitTargetMode.noSlower,
        ),
        PlannedSplit(size: 200, targetMode: SplitTargetMode.noFaster),
        PlannedSplit(
          size: 400,
          targetSpeedMps: 2.5,
          targetMode: SplitTargetMode.noFaster,
        ),
      ],
    ),
    pressureHpa: null,
  ),
  // An easy run: one rolling ceiling.
  'rolling-target-mode': (
    plan: const SplitPlan(
      base: SplitPreference.defaultPreference,
      rollingTargetSpeedMps: 2.5,
      rollingTargetMode: SplitTargetMode.noFaster,
    ),
    pressureHpa: null,
  ),
  // Issue #253: standard Garmin gpxtpx:cad (one foot's steps per minute on a
  // run), next to gpxtpx:hr, on every fix but the last (no clear rhythm).
  'cadence': (plan: SplitPlan.defaultPlan, pressureHpa: null),
  // Issue #271: sat:split_targets_on_gap, a rolling target judged on grade
  // adjusted pace, on a phone with a barometer (which live GAP needs).
  'targets-on-gap': (
    plan: const SplitPlan(
      base: SplitPreference.defaultPreference,
      rollingTargetSpeedMps: 3.0,
      targetsOnGap: true,
    ),
    pressureHpa: 1013.25,
  ),
  // Issue #267: sat:wheel_distance (metres credited from a wheel speed
  // sensor so far, cumulative) and sat:wheel_speed (m/s) per fix, written
  // for rides. The writer doesn't depend on the mode, so this case is a run
  // like the others. Older servers ignore both; newer ones credit the
  // wheel's distance (issue #281).
  'wheel-speed': (plan: SplitPlan.defaultPlan, pressureHpa: null),
  // Issue #249: sat:split_hr_targets (the bpm each split was judged on) and
  // sat:split_hr_target_zones (the zone it was entered as), one entry per
  // sat:split_plan entry. Written from the plan as run, its zone filled in
  // at Start (max HR 180: zone 4 tops out at 161).
  'hr-targets': (
    plan: const SplitPlan(
      base: SplitPreference.defaultPreference,
      customSplits: [
        PlannedSplit(
          size: 400,
          targetSpeedMps: 3.5,
          hrTarget: HrTarget.zone(4, bound: HrZoneBound.atMost),
        ),
        PlannedSplit(size: 200),
        PlannedSplit(size: 400, hrTarget: HrTarget.range(minBpm: 130, maxBpm: 148)),
      ],
    ).withHrZonesFilled(heartRateZoneFloorsBpm(HeartRateZoneScheme.defaults, maxHrBpm: 180)),
    pressureHpa: null,
  ),
};

/// Each case's (heart rate, cadence) on every fix; none for the others, so
/// their files keep showing a run without either.
const _garminReadings = <String, (int, int)>{'cadence': (152, 86)};

/// When each case's run clock ran (`sat:clock_spans`, issue #161): Start 8 s
/// before the first fix, Stop 2 s after the last; custom-plan also pauses
/// for 6 s between the 6th and 7th fixes (a new track segment on resume).
DateTime _at(int minute, int second) =>
    DateTime.utc(2026, 9, 24, 7, minute, second);
final _startedAt = DateTime.utc(2026, 9, 24, 6, 59, 52);
final _stoppedAt = _at(1, 52);
final _pauses = <String, List<(DateTime, DateTime)>>{
  'custom-plan': [(_at(0, 52), _at(0, 58))],
  'rolling-target': [],
  'barometer': [],
  'custom-target-modes': [],
  'rolling-target-mode': [],
  'cadence': [],
  'targets-on-gap': [],
  'wheel-speed': [],
  'hr-targets': [],
};

/// 12 fixes, 10 s apart, ~30 m apart heading north — a steady 3 m/s jog.
List<TrackPoint> _points(String name, double? pressureHpa) => [
  for (var i = 0; i < 12; i++)
    TrackPoint(
      latitude: 51.5 + i * 0.00027,
      longitude: -0.1,
      elevationMeters: 20.0 + i,
      timestamp: DateTime.utc(2026, 9, 24, 7, 0, i * 10),
      accuracyMeters: 4,
      speedMps: 3,
      hasSpeed: true,
      pressureHpa: pressureHpa,
      // The tuning diagnostics come with the barometer case only, so the
      // other goldens keep showing a phone that logs none of them.
      pressureSdHpa: pressureHpa == null ? null : 0.0123,
      verticalAccuracyMeters: pressureHpa == null ? null : 3.5,
      motionRmsMps2: pressureHpa == null ? null : 4.567,
      cadenceHz: pressureHpa == null ? null : 2.83,
      heartRateBpm: _garminReadings[name]?.$1,
      cadence: i < 11 ? _garminReadings[name]?.$2 : null,
      // The wheel's count starts at the first fix, with no rate yet.
      wheelDistanceMeters: name == 'wheel-speed' ? i * 30.45 : null,
      wheelSpeedMps: name == 'wheel-speed' && i > 0 ? 3.045 : null,
    ),
];

List<List<String>> _expectedSpans(String name) {
  final bounds = [
    _startedAt,
    for (final (pause, resume) in _pauses[name]!) ...[pause, resume],
    _stoppedAt,
  ];
  return [
    for (var i = 0; i < bounds.length; i += 2)
      [bounds[i].toIso8601String(), bounds[i + 1].toIso8601String()],
  ];
}

Map<String, dynamic> _expected(
  String name,
  SplitPlan plan,
  List<TrackPoint> points,
) => {
  'split_type': plan.base.gpxSplitType,
  'split_value': plan.base.value,
  'rolling_target_mps': plan.isCustom ? null : plan.rollingTargetSpeedMps,
  'custom_splits': [
    for (final split in plan.customSplits) [split.size, split.targetSpeedMps],
  ],
  'targets_as': plan.targetsAsPace ? 'pace' : 'speed',
  // Only for plans with a bounded target, so older cases' files are as before.
  if (plan.hasBoundTargets) ...{
    'rolling_target_mode': plan.isCustom
        ? 'exact'
        : plan.rollingTargetMode.wireName,
    'custom_target_modes': [
      for (var i = 0; i < plan.customSplits.length; i++)
        plan.targetModeOf(i).wireName,
    ],
  },
  // Only when set, so older cases' files are as before.
  if (plan.targetsOnGap) 'targets_on_gap': true,
  // Issue #249: one [min, max] per split (rolling: one), null for no heart
  // rate target or no end; zones only where a target was entered as one.
  if (plan.hasHrTargets) ...{
    'hr_targets': [
      for (var i = 0; i < (plan.isCustom ? plan.customSplits.length : 1); i++)
        switch (plan.hrTargetOf(i)) {
          final HrTarget t => [t.minBpm, t.maxBpm],
          null => null,
        },
    ],
    if (plan.usesHrZones)
      'hr_target_zones': [
        for (var i = 0; i < (plan.isCustom ? plan.customSplits.length : 1); i++)
          switch (plan.hrTargetOf(i)) {
            HrTarget(:final int zone, :final bound) => {'zone': zone, 'bound': bound.wireName},
            _ => null,
          },
      ],
  },
  'point_count': points.length,
  'first_point': {
    'accuracy_m': points.first.accuracyMeters,
    'speed_mps': points.first.speedMps,
    if (points.first.pressureHpa != null)
      'pressure_hpa': points.first.pressureHpa,
    if (points.first.heartRateBpm != null)
      'hr_bpm': points.first.heartRateBpm,
    if (points.first.cadence != null) 'cadence': points.first.cadence,
  },
  // Only where some fix has one, so older cases' files are as before.
  if (points.any((p) => p.cadence != null))
    'cadences': [for (final p in points) p.cadence],
  // Issue #281: the wheel speed sensor's readings, at the precision the
  // GPX carries them (2 dp metres, 3 dp m/s). Only where some fix has one.
  if (points.any((p) => p.wheelDistanceMeters != null)) ...{
    'wheel_distances': [
      for (final p in points) _rounded(p.wheelDistanceMeters, 2),
    ],
    'wheel_speeds': [for (final p in points) _rounded(p.wheelSpeedMps, 3)],
  },
  'clock_spans': _expectedSpans(name),
};

String _normalise(String text) => text.replaceAll('\r\n', '\n');

double? _rounded(double? value, int places) =>
    value == null ? null : double.parse(value.toStringAsFixed(places));

void main() {
  late Directory tempDir;

  setUp(() async => tempDir = await Directory.systemTemp.createTemp('gpx_contract'));
  tearDown(() => tempDir.delete(recursive: true));

  for (final MapEntry(key: name, value: (:plan, :pressureHpa))
      in _cases.entries) {
    test('$name.gpx matches what the app writes', () async {
      final written = File('${tempDir.path}/$name.gpx');
      final clock = RunClock(startedAt: _startedAt);
      final log = RunGpxLog(written, plan, ActivityMode.running, clock: clock);
      final points = _points(name, pressureHpa);
      final pauses = [..._pauses[name]!];
      for (final point in points) {
        if (pauses.isNotEmpty && point.timestamp.isAfter(pauses.first.$2)) {
          final (pause, resume) = pauses.removeAt(0);
          clock.pause(pause);
          clock.resume(resume);
          log.startNewSegment();
        }
        log.addPoint(point);
      }
      clock.pause(_stoppedAt);
      await log.finalizeAndFlush();

      final golden = File('${_contractDir.path}/$name.gpx');
      final expected = File('${_contractDir.path}/$name.expected.json');
      if (_updateContract) {
        _contractDir.createSync(recursive: true);
        golden.writeAsStringSync(_normalise(written.readAsStringSync()));
        expected.writeAsStringSync(
          '${const JsonEncoder.withIndent('  ').convert(_expected(name, plan, points))}\n',
        );
      }

      expect(
        golden.existsSync() && expected.existsSync(),
        isTrue,
        reason: 'Missing ${golden.path} — regenerate with --dart-define=UPDATE_CONTRACT=true',
      );
      expect(
        _normalise(written.readAsStringSync()),
        _normalise(golden.readAsStringSync()),
        reason:
            'The GPX the app writes changed. Existing sat: extension formats must not '
            'change (docs/VERSIONING.md §5); if this is a new extension, regenerate '
            'with --dart-define=UPDATE_CONTRACT=true.',
      );
      expect(
        _expected(name, plan, points),
        jsonDecode(expected.readAsStringSync()),
      );
    });
  }
}
