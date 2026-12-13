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

void main() {
  group('detectSplitAudioCue with heart rate targets (issue #249 D7)', () {
    test('a heart rate verdict cue carries the reason and the bpm', () {
      final cue = detectSplitAudioCue(
        previous: _metrics(90, SplitVerdict.onTarget, SplitVerdictReason.pace),
        current: _metrics(91, SplitVerdict.tooFast, SplitVerdictReason.heartRate, bpm: 166),
      );
      expect(cue?.verdict, SplitVerdict.tooFast);
      expect(cue?.reason, SplitVerdictReason.heartRate);
      expect(cue?.hrBpm, 166);
    });

    test('a change of reason in the same direction is not a new cue', () {
      final cue = detectSplitAudioCue(
        previous: _metrics(90, SplitVerdict.tooFast, SplitVerdictReason.pace),
        current: _metrics(91, SplitVerdict.tooFast, SplitVerdictReason.heartRate, bpm: 166),
        lastVerdictCueElapsed: const Duration(seconds: 80),
      );
      expect(cue, isNull);
    });

    test('the once-a-minute repeat gives the current reason', () {
      final cue = detectSplitAudioCue(
        previous: _metrics(139, SplitVerdict.tooFast, SplitVerdictReason.heartRate, bpm: 166),
        current: _metrics(140, SplitVerdict.tooFast, SplitVerdictReason.heartRate, bpm: 165),
        lastVerdictCueElapsed: const Duration(seconds: 80),
      );
      expect(cue?.reason, SplitVerdictReason.heartRate);
      expect(cue?.hrBpm, 165);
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
      final cue = detectSplitAudioCue(
        previous: _metrics(90, SplitVerdict.onTarget, SplitVerdictReason.pace),
        current: current,
      );
      expect(cue?.reason, SplitVerdictReason.pace);
    });
  });
}
