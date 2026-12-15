import 'package:flutter_test/flutter_test.dart';
import 'package:simple_activity_tracker/domain/models/current_split_info.dart';
import 'package:simple_activity_tracker/domain/models/live_metrics.dart';
import 'package:simple_activity_tracker/domain/tracking/hr_target.dart';
import 'package:simple_activity_tracker/domain/tracking/live_hr_verdict.dart';
import 'package:simple_activity_tracker/domain/tracking/split_audio_cue.dart';
import 'package:simple_activity_tracker/domain/tracking/split_target.dart';

const _split = CurrentSplitInfo(
  index: 1,
  plannedCount: null,
  sizeKind: SplitSizeKind.distanceMeters,
  size: 1000,
  targetSpeedMps: 3,
  hrTarget: HrTarget.range(maxBpm: 160),
);

LiveMetrics _metrics(
  int seconds,
  SplitVerdict? verdict,
  SplitVerdictReason reason, {
  double? bpm,
}) => LiveMetrics(
  elapsed: Duration(seconds: seconds),
  distanceMeters: seconds * 3.0,
  avgSpeedMps: 3,
  completedSplits: const [],
  currentSplitElapsed: Duration(seconds: seconds),
  currentSplitDistanceMeters: seconds * 3.0,
  currentSplit: _split,
).withCurrentSplitVerdict(verdict, reason: reason, hrBpm: bpm);

/// Feeds [ticks] in turn to a new processor, returning each tick's cue.
List<SplitAudioCue?> _cues(List<LiveMetrics> ticks) {
  final processor = SplitAudioCueProcessor();
  return [for (final tick in ticks) processor.next(tick)];
}

void main() {
  group('SplitAudioCueProcessor with heart rate targets (issue #249 D7)', () {
    test('a heart rate verdict cue carries the reason and the bpm', () {
      final cue = _cues([
        _metrics(90, SplitVerdict.onTarget, SplitVerdictReason.pace),
        _metrics(91, SplitVerdict.tooFast, SplitVerdictReason.heartRate, bpm: 166),
      ]).last;
      expect(cue?.verdict, SplitVerdict.tooFast);
      expect(cue?.reason, SplitVerdictReason.heartRate);
      expect(cue?.hrBpm, 166);
    });

    test('a change of reason in the same direction is not a new cue', () {
      final cues = _cues([
        _metrics(79, SplitVerdict.tooFast, SplitVerdictReason.pace),
        _metrics(80, SplitVerdict.tooFast, SplitVerdictReason.pace),
        _metrics(120, SplitVerdict.tooFast, SplitVerdictReason.heartRate, bpm: 166),
      ]);
      expect(cues[1]?.verdict, SplitVerdict.tooFast);
      expect(cues[2], isNull);
    });

    test('the once-a-minute repeat gives the current reason', () {
      final cues = _cues([
        _metrics(79, SplitVerdict.tooFast, SplitVerdictReason.pace),
        _metrics(80, SplitVerdict.tooFast, SplitVerdictReason.pace),
        _metrics(140, SplitVerdict.tooFast, SplitVerdictReason.heartRate, bpm: 165),
      ]);
      expect(cues[2]?.reason, SplitVerdictReason.heartRate);
      expect(cues[2]?.hrBpm, 165);
    });

    test('a verdict with no reason stamped is about pace', () {
      final current = LiveMetrics(
        elapsed: const Duration(seconds: 91),
        distanceMeters: 273,
        avgSpeedMps: 3,
        completedSplits: const [],
        currentSplitElapsed: const Duration(seconds: 91),
        currentSplitDistanceMeters: 273,
        currentSplit: _split,
        currentSplitVerdict: SplitVerdict.tooFast,
      );
      final cue = _cues([
        _metrics(90, SplitVerdict.onTarget, SplitVerdictReason.pace),
        current,
      ]).last;
      expect(cue?.reason, SplitVerdictReason.pace);
    });
  });

  group('heart rate holds back a pace cue near its limit (issue #316)', () {
    // _split's heart rate target is "no more than 160".
    test('no "pick it up" with the heart rate within the margin of its cap', () {
      final cues = _cues([
        _metrics(39, SplitVerdict.tooSlow, SplitVerdictReason.pace, bpm: 158),
        _metrics(40, SplitVerdict.tooSlow, SplitVerdictReason.pace, bpm: 158),
      ]);
      expect(cues.last, isNull);
    });

    test('"pick it up" with the heart rate clear of its cap', () {
      final cues = _cues([
        _metrics(39, SplitVerdict.tooSlow, SplitVerdictReason.pace, bpm: 150),
        _metrics(40, SplitVerdict.tooSlow, SplitVerdictReason.pace, bpm: 150),
      ]);
      expect(cues.last?.verdict, SplitVerdict.tooSlow);
    });

    test('without a heart rate reading, pace decides as before', () {
      final cues = _cues([
        _metrics(39, SplitVerdict.tooSlow, SplitVerdictReason.pace),
        _metrics(40, SplitVerdict.tooSlow, SplitVerdictReason.pace),
      ]);
      expect(cues.last?.verdict, SplitVerdict.tooSlow);
    });

    test('a pace "too fast" is not held by a cap', () {
      final cues = _cues([
        _metrics(39, SplitVerdict.tooFast, SplitVerdictReason.pace, bpm: 159),
        _metrics(40, SplitVerdict.tooFast, SplitVerdictReason.pace, bpm: 159),
      ]);
      expect(cues.last?.verdict, SplitVerdict.tooFast);
    });

    test('the hold has hysteresis: it ends only clear of the wider margin', () {
      final cap = _split.hrTarget!.maxBpm!;
      final inside = cap - hrHoldMarginBpm - 1; // past the margin, inside the exit margin
      final clear = cap - hrHoldMarginBpm - hrHoldExitMarginBpm - 1;
      final cues = _cues([
        _metrics(39, SplitVerdict.tooSlow, SplitVerdictReason.pace, bpm: cap - 1),
        _metrics(40, SplitVerdict.tooSlow, SplitVerdictReason.pace, bpm: cap - 1),
        _metrics(41, SplitVerdict.tooSlow, SplitVerdictReason.pace, bpm: inside),
        _metrics(42, SplitVerdict.tooSlow, SplitVerdictReason.pace, bpm: clear),
      ]);
      expect(cues.sublist(1), [null, null, isNotNull]);
      expect(cues.last?.verdict, SplitVerdict.tooSlow);
    });

    test('"ease off", then the heart rate settles under its cap: no "pick it up"', () {
      // The fight #316 reported: heart rate over the cap says slow down; once
      // it drops back under, the pace (still too slow) said speed up.
      final cues = _cues([
        _metrics(39, SplitVerdict.tooFast, SplitVerdictReason.heartRate, bpm: 163),
        _metrics(40, SplitVerdict.tooFast, SplitVerdictReason.heartRate, bpm: 163),
        for (var s = 45; s <= 120; s += 5)
          _metrics(s, SplitVerdict.tooSlow, SplitVerdictReason.pace, bpm: s.isEven ? 159 : 160),
      ]);
      expect(cues[1]?.verdict, SplitVerdict.tooFast);
      expect(cues.sublist(2), everyElement(isNull));
    });

    test('heart rate near a floor holds back "ease off"', () {
      const floored = CurrentSplitInfo(
        index: 1,
        plannedCount: null,
        sizeKind: SplitSizeKind.distanceMeters,
        size: 1000,
        targetSpeedMps: 3,
        hrTarget: HrTarget.range(minBpm: 120),
      );
      LiveMetrics tick(int s, double bpm) => LiveMetrics(
        elapsed: Duration(seconds: s),
        distanceMeters: s * 3.0,
        avgSpeedMps: 3,
        completedSplits: const [],
        currentSplitElapsed: Duration(seconds: s),
        currentSplitDistanceMeters: s * 3.0,
        currentSplit: floored,
      ).withCurrentSplitVerdict(SplitVerdict.tooFast, reason: SplitVerdictReason.pace, hrBpm: bpm);
      expect(_cues([tick(39, 121), tick(40, 121)]).last, isNull);
      expect(_cues([tick(39, 130), tick(40, 130)]).last?.verdict, SplitVerdict.tooFast);
    });
  });
}
