import 'package:flutter_test/flutter_test.dart';
import 'package:simple_activity_tracker/core/audio/split_audio_announcer.dart';
import 'package:simple_activity_tracker/core/units/units.dart';
import 'package:simple_activity_tracker/domain/models/current_split_info.dart';
import 'package:simple_activity_tracker/domain/tracking/hr_target.dart';
import 'package:simple_activity_tracker/domain/tracking/live_hr_verdict.dart';
import 'package:simple_activity_tracker/domain/tracking/split_audio_cue.dart';
import 'package:simple_activity_tracker/domain/tracking/split_target.dart';

CurrentSplitInfo _split({double? targetSpeedMps, HrTarget? hrTarget}) => CurrentSplitInfo(
  index: 2,
  plannedCount: null,
  sizeKind: SplitSizeKind.distanceMeters,
  size: 1000,
  targetSpeedMps: targetSpeedMps,
  hrTarget: hrTarget,
);

SplitAudioCue _hrCue(SplitVerdict verdict, {double? bpm}) => SplitAudioCue.verdict(
  verdict: verdict,
  split: _split(targetSpeedMps: 1000 / 300, hrTarget: const HrTarget.range(maxBpm: 160)),
  avgSpeedMps: 1000 / 300,
  reason: SplitVerdictReason.heartRate,
  hrBpm: bpm,
);

void main() {
  group('heart rate targets in announcements (issue #249)', () {
    test('speakHrTarget', () {
      expect(speakHrTarget(const HrTarget.zone(2)), 'heart rate zone 2');
      expect(
        speakHrTarget(const HrTarget.zone(4, bound: HrZoneBound.atMost)),
        'heart rate no more than zone 4',
      );
      expect(
        speakHrTarget(const HrTarget.zone(2, bound: HrZoneBound.atLeast)),
        'heart rate at least zone 2',
      );
      expect(
        speakHrTarget(const HrTarget.range(minBpm: 130, maxBpm: 148)),
        'heart rate 130 to 148',
      );
      expect(speakHrTarget(const HrTarget.range(maxBpm: 162)), 'heart rate no more than 162');
      expect(speakHrTarget(const HrTarget.range(minBpm: 120)), 'heart rate at least 120');
    });

    test('a zone target is spoken as its zone once filled in', () {
      const filled = HrTarget.zone(2);
      expect(
        targetAnnouncement(_split(hrTarget: filled), SpeedUnit.minKm),
        'Target heart rate zone 2.',
      );
    });

    test('the split start names both targets', () {
      expect(
        targetAnnouncement(
          _split(targetSpeedMps: 1000 / 300, hrTarget: const HrTarget.zone(2)),
          SpeedUnit.minKm,
        ),
        'Target 5 minutes per kilometre, heart rate zone 2.',
      );
    });

    test('heart rate decided: gives the heart rate and the correction', () {
      expect(
        splitVerdictAnnouncement(_hrCue(SplitVerdict.tooFast, bpm: 167.5), SpeedUnit.minKm),
        'Heart rate 168, ease off.',
      );
      expect(
        splitVerdictAnnouncement(_hrCue(SplitVerdict.tooSlow, bpm: 118), SpeedUnit.minKm),
        'Heart rate 118, pick it up.',
      );
      expect(
        splitVerdictAnnouncement(_hrCue(SplitVerdict.onTarget, bpm: 140), SpeedUnit.minKm),
        'Back on target.',
      );
    });

    test('back on target on a split with only a heart rate target', () {
      final cue = SplitAudioCue.verdict(
        verdict: SplitVerdict.onTarget,
        split: _split(hrTarget: const HrTarget.range(maxBpm: 160)),
        avgSpeedMps: 3,
        reason: SplitVerdictReason.heartRate,
        hrBpm: 150,
      );
      expect(splitVerdictAnnouncement(cue, SpeedUnit.minKm), 'Back on target.');
    });

    test('pace decided: the pace phrasing is unchanged', () {
      final cue = SplitAudioCue.verdict(
        verdict: SplitVerdict.tooFast,
        split: _split(targetSpeedMps: 1000 / 300, hrTarget: const HrTarget.range(maxBpm: 160)),
        avgSpeedMps: 1000 / 280,
        hrBpm: 140,
      );
      expect(splitVerdictAnnouncement(cue, SpeedUnit.minKm), startsWith('Pace is '));
    });
  });
}
