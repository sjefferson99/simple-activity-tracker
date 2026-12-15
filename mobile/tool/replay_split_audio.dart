// Replays a real captured GPX file through the actual MetricsEngine +
// SplitAudioCueProcessor logic (issues #125, #316), printing every cue that would
// fire and its verdict/beep-count — used to diagnose a real on-device bug
// (two GPX captures from a walk where the too-fast/too-slow beep pattern
// only ever played once, not 2/3 times) against the exact production code
// path, not a synthetic reproduction. Reads the plan/target straight out of
// the GPX's own sat:split_plan/sat:split_target extensions, same as the
// server's parser does.
//
// Stamps each tick's verdict with LiveSplitVerdictTracker, exactly as
// LiveRunController does, judging each split's target mode (#226) and, for a
// plan on grade adjusted pace with barometer readings, its GAP (#271). For
// tuning it also counts the verdict's changes after the audio grace: each
// one was a cue before #316's minimum gap between cues.
//
// Heart rate targets (issue #249): replays each fix's recorded gpxtpx:hr
// through the same 10 s median, grace period and hysteresis as the live run
// (HeartRateMedianWindow, LiveHrVerdictTracker), combined with the pace
// verdict exactly as LiveRunController does. The targets come from the GPX's
// own sat:split_hr_targets, or from --hr-target, which imposes one on every
// split of a run recorded without one (e.g. --hr-target=-162 for "no more
// than 162", --hr-target=130-148). For each split with a heart rate target
// it also prints the share of its judged time in range, the measure the
// server's verdict uses (docs/HR-SPLIT-TARGETS-PLAN.md D4). To tune the
// *(tune)* numbers, change the constants in live_hr_verdict.dart and rerun.
//
// Usage (from mobile/):
//   dart run tool/replay_split_audio.dart [--quiet] [--hr-target=LO-HI] <path.gpx>...
//
// ignore_for_file: avoid_print — a CLI diagnostic tool's whole job is to
// print its findings; a logging framework would be pure ceremony here.
import 'dart:io';

import 'package:simple_activity_tracker/domain/models/live_metrics.dart';
import 'package:simple_activity_tracker/domain/models/track_point.dart';
import 'package:simple_activity_tracker/domain/tracking/activity_mode.dart';
import 'package:simple_activity_tracker/domain/tracking/grade_adjusted_pace.dart';
import 'package:simple_activity_tracker/domain/tracking/hr_target.dart';
import 'package:simple_activity_tracker/domain/tracking/live_hr_verdict.dart';
import 'package:simple_activity_tracker/domain/tracking/live_split_verdict.dart';
import 'package:simple_activity_tracker/domain/tracking/metrics_engine.dart';
import 'package:simple_activity_tracker/domain/tracking/split_audio_cue.dart';
import 'package:simple_activity_tracker/domain/tracking/split_plan.dart';
import 'package:simple_activity_tracker/domain/tracking/split_preference.dart';
import 'package:simple_activity_tracker/domain/tracking/split_target.dart';

void main(List<String> args) {
  final quiet = args.contains('--quiet');
  final hrArg = args.where((a) => a.startsWith('--hr-target=')).firstOrNull;
  final imposedHr = hrArg == null ? null : _parseHrEntry(hrArg.substring('--hr-target='.length));
  if (hrArg != null && imposedHr == null) {
    stderr.writeln('--hr-target must be LO-HI, -HI or LO- in whole bpm');
    exit(1);
  }
  final paths = args.where((a) => !a.startsWith('--')).toList();
  if (paths.isEmpty) {
    stderr.writeln(
      'Usage: dart run tool/replay_split_audio.dart [--quiet] [--hr-target=LO-HI] <path.gpx>...',
    );
    exit(1);
  }
  var totalLive = 0;
  var totalChanges = 0;
  var totalSplits = 0;
  for (final path in paths) {
    final (live, changes, splits) = _replay(path, quiet: quiet, imposedHr: imposedHr);
    totalLive += live;
    totalChanges += changes;
    totalSplits += splits;
  }
  if (paths.length > 1) {
    print(
      '\nAll ${paths.length} files, $totalSplits targeted splits: verdict cues '
      '$totalLive; the verdict changed $totalChanges times after the audio grace',
    );
  }
}

/// Returns (verdict cues, verdict changes after the audio grace, targeted
/// splits seen).
(int, int, int) _replay(String path, {required bool quiet, HrTarget? imposedHr}) {
  void say(String line) {
    if (!quiet) print(line);
  }

  final xml = File(path).readAsStringSync();

  final splitType = _extractTag(xml, 'sat:split_type');
  final splitValue = _extractTag(xml, 'sat:split_value');
  final splitPlanRaw = _extractTag(xml, 'sat:split_plan');
  final rollingTarget = double.tryParse(_extractTag(xml, 'sat:split_target') ?? '');
  say('split_type=$splitType split_value=$splitValue split_plan=$splitPlanRaw split_target=$rollingTarget');

  final kind = switch (splitType) {
    'distance_km' => SplitKind.distanceKm,
    'distance_mi' => SplitKind.distanceMi,
    'time_min' => SplitKind.timeMin,
    _ => SplitKind.distanceKm,
  };
  final base = SplitPreference(kind: kind, value: int.parse(splitValue ?? '1'));
  // sat:split_hr_targets (issue #249): one entry per split, or one for a
  // rolling plan; --hr-target overrides it for every split.
  final hrEntries = [
    for (final entry in (_extractTag(xml, 'sat:split_hr_targets') ?? '').split(';'))
      _parseHrEntry(entry),
  ];
  HrTarget? hrTargetAt(int i) => imposedHr ?? (i < hrEntries.length ? hrEntries[i] : null);
  // sat:split_target_modes (issue #226) and sat:split_targets_on_gap (issue
  // #271): without them a "no faster than" split would be judged exactly,
  // and a GAP plan on actual pace, unlike the live run.
  final modes = [
    for (final m in (_extractTag(xml, 'sat:split_target_modes') ?? '').split(';'))
      SplitTargetMode.fromWire(m),
  ];
  SplitTargetMode modeAt(int i) => i < modes.length ? modes[i] : SplitTargetMode.exact;
  final onGap = _extractTag(xml, 'sat:split_targets_on_gap') == 'true';
  final customSplits = <PlannedSplit>[];
  if (splitPlanRaw != null && splitPlanRaw.isNotEmpty) {
    for (final (i, entry) in splitPlanRaw.split(';').indexed) {
      final parts = entry.split('@');
      final size = double.parse(parts[0]);
      final target = parts.length > 1 ? double.parse(parts[1]) : null;
      customSplits.add(
        PlannedSplit(size: size, targetSpeedMps: target, targetMode: modeAt(i), hrTarget: hrTargetAt(i)),
      );
    }
  }
  final plan = SplitPlan(
    base: base,
    customSplits: customSplits,
    rollingTargetSpeedMps: customSplits.isEmpty ? rollingTarget : null,
    rollingTargetMode: modeAt(0),
    targetsOnGap: onGap,
    rollingHrTarget: customSplits.isEmpty ? hrTargetAt(0) : null,
  );
  say(
    'Parsed plan: ${plan.customSplits.length} custom splits, '
    'base ${plan.base.kind.name}=${plan.base.value}',
  );
  for (var i = 0; i < plan.customSplits.length; i++) {
    say(
      '  split ${i + 1}: size=${plan.sizeOf(i)} target=${plan.targetOf(i)} '
      'hr=${plan.hrTargetOf(i)?.gpxBpmValue}',
    );
  }

  final points = _parseTrackPoints(xml);
  say('Parsed ${points.length} track points\n');

  final engine = MetricsEngine(mode: ActivityMode.running, splitPlan: plan);
  // Grade adjusted pace from the barometer, fed as LiveRunController does.
  final gapTracker = LiveGapTracker();
  final tracker = LiveSplitVerdictTracker();
  final hrWindow = HeartRateMedianWindow();
  final hrTracker = LiveHrVerdictTracker();
  // Per split with a heart rate target: (seconds judged, seconds in range),
  // judged time being after the grace with a heart rate (D4, D6, D8).
  final hrShare = <int, (double, double)>{};
  var hrVerdictCues = 0;
  final start = points.isEmpty ? null : points.first.timestamp;
  DateTime? lastAt;
  final cues = SplitAudioCueProcessor();
  LiveMetrics? previous;
  var cueCount = 0;
  var liveVerdictCues = 0;
  var verdictChanges = 0;
  final targetedSplits = <int>{};

  for (final point in points) {
    engine.addPoint(point);
    final hpa = point.pressureHpa;
    gapTracker.add(engine.metrics.distanceMeters, hpa == null ? null : pressureAltitudeMeters(hpa));
    final raw = _withGap(engine.metrics, gapTracker);
    final bpm = point.heartRateBpm;
    if (bpm != null) hrWindow.add(bpm, point.timestamp);
    final median = hrWindow.medianAt(point.timestamp);
    final elapsed = point.timestamp.difference(start!);
    final hr = hrTracker.update(split: raw.currentSplit, elapsed: elapsed, medianBpm: median);
    final combined = combinedSplitVerdict(tracker.update(raw), hr);
    final current = raw.withCurrentSplitVerdict(combined?.$1, reason: combined?.$2, hrBpm: median);
    if (raw.currentSplit.targetSpeedMps != null || raw.currentSplit.hrTarget != null) {
      targetedSplits.add(raw.currentSplit.index);
    }
    final hrTarget = raw.currentSplit.hrTarget;
    final previousAt = lastAt;
    lastAt = point.timestamp;
    if (hrTarget != null && hr != null && previousAt != null) {
      final dt = point.timestamp.difference(previousAt).inMilliseconds / 1000;
      final (judged, inRange) = hrShare[raw.currentSplit.index] ?? (0.0, 0.0);
      hrShare[raw.currentSplit.index] = (
        judged + dt,
        inRange + (hrTarget.contains(median!) ? dt : 0),
      );
    }

    if (previous != null &&
        previous.currentSplit.index == current.currentSplit.index &&
        current.currentSplitElapsed >= splitVerdictAudioGrace &&
        current.currentSplitVerdict != null &&
        current.currentSplitVerdict != previous.currentSplitVerdict) {
      verdictChanges++;
    }

    final cue = cues.next(current);
    if (cue != null) {
      cueCount++;
      if (cue.kind == SplitAudioCueKind.verdict) liveVerdictCues++;
      if (cue.reason == SplitVerdictReason.heartRate) hrVerdictCues++;
      final beepDesc = switch (cue.kind) {
        SplitAudioCueKind.splitChanged => '1 beep (splitChanged)',
        SplitAudioCueKind.verdict => switch (cue.verdict!) {
            SplitVerdict.tooFast => '2 beeps (tooFast)',
            SplitVerdict.tooSlow => '3 beeps (tooSlow)',
            SplitVerdict.onTarget => '1 long beep (onTarget)',
          },
      };
      say(
        '[cue #$cueCount] t=${point.timestamp.toIso8601String()} '
        'splitIndex=${current.currentSplit.index} '
        'progress=${currentSplitProgress(current).toStringAsFixed(2)} '
        'avgSpeedMps=${judgedCurrentSplitSpeedMps(current)?.toStringAsFixed(3)}${judgesOnGap(current) ? ' (GAP)' : ''} '
        'target=${current.currentSplit.targetSpeedMps} '
        'hr=${median?.toStringAsFixed(1)} '
        '-> $beepDesc${cue.reason == SplitVerdictReason.heartRate ? ' [heart rate]' : ''}',
      );
    }
    previous = current;
  }

  for (final MapEntry(key: index, value: (judged, inRange)) in hrShare.entries) {
    final share = judged > 0 ? inRange / judged * 100 : 0;
    say(
      '  split $index heart rate: ${inRange.round()} of ${judged.round()} s judged '
      'in range (${share.toStringAsFixed(0)}%)',
    );
  }
  print(
    '$path: ${targetedSplits.length} targeted splits, verdict cues '
    '$liveVerdictCues ($hrVerdictCues for heart rate); the verdict changed $verdictChanges times '
    'after the audio grace',
  );
  return (liveVerdictCues, verdictChanges, targetedSplits.length);
}

/// As LiveRunController._withGap.
LiveMetrics _withGap(LiveMetrics metrics, LiveGapTracker tracker) {
  final last = metrics.lastCompletedSplit;
  return metrics.withGap(
    tracker.snapshot(
      distanceMeters: metrics.distanceMeters,
      splitStartDistanceMeters: metrics.distanceMeters - metrics.currentSplitDistanceMeters,
      currentSplitElapsed: metrics.currentSplitElapsed,
      movingElapsed: metrics.elapsed,
      lastSplitDistanceMeters: last?.distanceMeters,
      lastSplitDuration: last?.duration,
    ),
  );
}

/// A `sat:split_hr_targets` entry (`130-148`, `-162`, `120-`), or null for
/// an empty or malformed one.
HrTarget? _parseHrEntry(String entry) {
  final match = RegExp(r'^(\d*)-(\d*)$').firstMatch(entry.trim());
  if (match == null) return null;
  final lo = int.tryParse(match.group(1)!);
  final hi = int.tryParse(match.group(2)!);
  return hrTargetRangeError(lo, hi) == null ? HrTarget.range(minBpm: lo, maxBpm: hi) : null;
}

String? _extractTag(String xml, String tag) {
  final match = RegExp('<$tag>(.*?)</$tag>').firstMatch(xml);
  return match?.group(1);
}

List<TrackPoint> _parseTrackPoints(String xml) {
  final points = <TrackPoint>[];
  final trkptPattern = RegExp(
    r'<trkpt lat="([^"]+)" lon="([^"]+)">(.*?)</trkpt>',
    dotAll: true,
  );
  for (final m in trkptPattern.allMatches(xml)) {
    final lat = double.parse(m.group(1)!);
    final lon = double.parse(m.group(2)!);
    final body = m.group(3)!;
    final timeStr = _extractTag(body, 'time')!;
    final accuracyStr = _extractTag(body, 'sat:accuracy');
    final hasAccuracyStr = _extractTag(body, 'sat:has_accuracy');
    final speedStr = _extractTag(body, 'sat:speed');
    final hasSpeedStr = _extractTag(body, 'sat:has_speed');
    final hrStr = _extractTag(body, 'gpxtpx:hr');
    points.add(
      TrackPoint(
        latitude: lat,
        longitude: lon,
        timestamp: DateTime.parse(timeStr),
        accuracyMeters: double.tryParse(accuracyStr ?? '') ?? 9999,
        hasAccuracy: hasAccuracyStr == 'true',
        speedMps: double.tryParse(speedStr ?? ''),
        hasSpeed: hasSpeedStr == 'true',
        heartRateBpm: int.tryParse(hrStr ?? ''),
        pressureHpa: double.tryParse(_extractTag(body, 'sat:pressure_hpa') ?? ''),
      ),
    );
  }
  return points;
}
