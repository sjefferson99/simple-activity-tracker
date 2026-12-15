import '../../domain/models/current_split_info.dart';
import '../../domain/tracking/hr_target.dart';
import '../../domain/tracking/live_hr_verdict.dart';
import '../../domain/tracking/split_audio_cue.dart';
import '../../domain/tracking/split_target.dart';
import '../units/units.dart';

/// Builds the spoken phrase announcing a split's target, e.g. "Target 5
/// kilometres per hour" or "No target" — used both for
/// [splitStartAnnouncement] (a split boundary mid-run) and directly by
/// `LiveRunController`'s immediate start-of-activity cue (issue #125
/// follow-up, 2026-09-21), which announces split 1's target the same way
/// before any GPS tick has even arrived. Kept separate from [SplitAudioCue]
/// (pure `domain/`, no [SpeedUnit]/formatting) and from `SplitAudioService`
/// (just plays whatever text it's given).
///
/// A heart rate target (issue #249 D7) follows the pace: "Target 6 minutes
/// per kilometre, heart rate zone 2", or "Target heart rate zone 2" alone.
String targetAnnouncement(CurrentSplitInfo split, SpeedUnit unit) {
  final target = split.targetSpeedMps;
  final speech = target == null ? null : speakSpeedOrPace(target, unit);
  final hr = split.hrTarget;
  final hrSpeech = hr == null ? null : speakHrTarget(hr);
  final parts = [
    if (speech != null) '${_speakBound(split.targetMode)}$speech',
    ?hrSpeech,
  ];
  return parts.isEmpty ? 'No target.' : 'Target ${parts.join(', ')}.';
}

/// Speaks a heart rate target: "heart rate zone 2", "heart rate no more than
/// zone 4", "heart rate 130 to 148", "heart rate at least 120". A zone target
/// is spoken as its zone, whatever bpm it was filled in with. Null for a
/// target with nothing to say (a range with no bpm).
String? speakHrTarget(HrTarget target) {
  final zone = target.zone;
  if (zone != null) {
    return switch (target.bound) {
      HrZoneBound.inZone => 'heart rate zone $zone',
      HrZoneBound.atMost => 'heart rate no more than zone $zone',
      HrZoneBound.atLeast => 'heart rate at least zone $zone',
    };
  }
  return switch ((target.minBpm, target.maxBpm)) {
    (final int lo, final int hi) => 'heart rate $lo to $hi',
    (null, final int hi) => 'heart rate no more than $hi',
    (final int lo, null) => 'heart rate at least $lo',
    (null, null) => null,
  };
}

/// "no faster than " / "no slower than " before a bounded target's speech
/// (issue #226), or nothing for an exact one.
String _speakBound(SplitTargetMode mode) =>
    mode.isBound ? '${mode.label.toLowerCase()} ' : '';

/// Speaks a split's size for the "now on rolling splits" announcement, e.g.
/// "1 kilometre" or "1 minute 30 seconds".
String _speakSplitSize(CurrentSplitInfo split, SpeedUnit unit) =>
    switch (split.sizeKind) {
      SplitSizeKind.distanceMeters =>
        speakSplitSize(split.size, unit.distanceUnit),
      SplitSizeKind.durationSeconds => speakSplitSizeSeconds(split.size),
    };

/// Builds the spoken phrase for a [SplitAudioCueKind.splitChanged] cue
/// (issue #125 follow-up, 2026-09-21 — replaces the old "Splt N complete,
/// average X" end-of-split summary): the new split's target, prefixed with
/// a short "now on rolling splits of Y" when [SplitAudioCue.rolledOntoRollingSplits]
/// is true (a custom plan's splits have just been exhausted). Returns null
/// when [cue] isn't a splitChanged cue.
String? splitStartAnnouncement(SplitAudioCue cue, SpeedUnit unit) {
  if (cue.kind != SplitAudioCueKind.splitChanged) return null;
  final target = targetAnnouncement(cue.split, unit);
  if (!cue.rolledOntoRollingSplits) return target;
  final sizeSpeech = _speakSplitSize(cue.split, unit);
  return 'Now on rolling splits of $sizeSpeech. $target';
}

/// Builds the spoken correction phrase for a [SplitAudioCueKind.verdict]
/// cue, per issue #125's follow-up spec — "Pace is 2 minutes per kilometre
/// too slow, target pace is 5 minutes per kilometre" / "Back on target."
/// (no target restated on returning to target — "fine" is the whole point).
/// Returns null when [cue] isn't a verdict cue, or there's no target/speed
/// to compare (shouldn't happen in practice, since [SplitAudioCueProcessor]
/// only emits a verdict cue when `splitVerdict` itself returned non-null,
/// which already requires both).
///
/// When heart rate decided the verdict (issue #249 D7), the phrase gives the
/// heart rate instead: "Heart rate 168, ease off." / "Heart rate 118, pick it
/// up."
String? splitVerdictAnnouncement(SplitAudioCue cue, SpeedUnit unit) {
  if (cue.kind != SplitAudioCueKind.verdict) return null;
  if (cue.reason == SplitVerdictReason.heartRate) return _hrVerdictAnnouncement(cue);
  final target = cue.split.targetSpeedMps;
  final avg = cue.avgSpeedMps;
  if (target == null || avg == null) return null;

  // Checked against cue.verdict directly, not by string-matching
  // speakSpeedDelta's "back on target" return value — that string is meant
  // for concatenating into the too-fast/too-slow phrase below, not as an
  // API contract callers pattern-match on; cue.verdict is the actual typed
  // source of truth for which case this is.
  if (cue.verdict == SplitVerdict.onTarget) return 'Back on target.';

  final mode = cue.split.targetMode;
  final delta = speakTargetDelta(avg, target, unit, mode);
  // Judged on grade adjusted pace (issue #271): say so, since the figure
  // isn't the pace the runner's watch shows.
  final noun = switch ((cue.onGap, unit.isPace)) {
    (true, true) => 'Grade adjusted pace',
    (true, false) => 'Grade adjusted speed',
    (false, true) => 'Pace',
    (false, false) => 'Speed',
  };
  final targetSpeech = speakSpeedOrPace(target, unit);
  return '$noun is $delta, target ${unit.isPace ? 'pace' : 'speed'} is '
      '${_speakBound(mode)}$targetSpeech.';
}

String _hrVerdictAnnouncement(SplitAudioCue cue) {
  final bpm = cue.hrBpm;
  final heartRate = bpm == null ? 'Heart rate' : 'Heart rate ${bpm.round()}';
  return switch (cue.verdict) {
    SplitVerdict.onTarget || null => 'Back on target.',
    SplitVerdict.tooFast => '$heartRate, ease off.',
    SplitVerdict.tooSlow => '$heartRate, pick it up.',
  };
}
