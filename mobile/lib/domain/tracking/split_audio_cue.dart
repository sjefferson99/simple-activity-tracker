import '../models/current_split_info.dart';
import '../models/live_metrics.dart';
import 'live_hr_verdict.dart';
import 'live_split_verdict.dart';
import 'split_target.dart';

/// The two kinds of audio cue issue #125 defines — "a new split has
/// started" (including the very first split of the run), or a beep pattern
/// reflecting a [SplitVerdict] transition (2 beeps too fast, 3 beeps too
/// slow, 1 long beep back on target — see [SplitAudioService.playVerdict]).
/// [SplitAudioCue.verdict] is only set for [verdict].
enum SplitAudioCueKind { splitChanged, verdict }

/// One audio cue to play, as decided by [SplitAudioCueProcessor] from a
/// single tick's metrics. Carries enough of the current split's state
/// for the optional text-to-speech announcements (issue #125 §4) to build a
/// spoken phrase from, without re-deriving it from [LiveMetrics] a second
/// time in the caller.
class SplitAudioCue {
  final SplitAudioCueKind kind;

  /// Set iff [kind] is [SplitAudioCueKind.verdict].
  final SplitVerdict? verdict;

  /// The split this cue is about — always the split now in progress (issue
  /// #125 follow-up, 2026-09-21: a [SplitAudioCueKind.splitChanged] cue used
  /// to also carry the just-*finished* split's average for a spoken
  /// end-of-split summary; that summary was removed in favour of announcing
  /// the *new* split's target instead, so this is simply
  /// [LiveMetrics.currentSplit] at the tick the cue fired, for both kinds).
  final CurrentSplitInfo split;

  /// This split's average speed so far (over its elapsed time), for the
  /// verdict TTS's "by how much" figure: its grade adjusted speed when
  /// [onGap]. Null at the split's very start, or for a
  /// [SplitAudioCueKind.splitChanged] cue, which doesn't use it.
  final double? avgSpeedMps;

  /// Whether [avgSpeedMps] and [verdict] are on grade adjusted pace (issue
  /// #271), so the announcement can say so. Always false for a
  /// [SplitAudioCueKind.splitChanged] cue.
  final bool onGap;

  /// What decided [verdict] (issue #249 D2): the spoken cue then gives the
  /// heart rate ("Heart rate 168, ease off") rather than the pace. Always
  /// [SplitVerdictReason.pace] for a [SplitAudioCueKind.splitChanged] cue.
  final SplitVerdictReason reason;

  /// The smoothed heart rate [verdict] was judged on, when [reason] is
  /// [SplitVerdictReason.heartRate].
  final double? hrBpm;

  /// True iff this [SplitAudioCueKind.splitChanged] cue is the exact tick a
  /// custom plan's splits are exhausted and tracking rolls on at the plan's
  /// base rolling size (issue #99's roll-on behaviour) — i.e.
  /// `split.plannedCount != null && split.index == split.plannedCount! + 1`.
  /// Always false for a [SplitAudioCueKind.verdict] cue.
  final bool rolledOntoRollingSplits;

  const SplitAudioCue._({
    required this.kind,
    required this.verdict,
    required this.split,
    required this.avgSpeedMps,
    required this.rolledOntoRollingSplits,
    this.onGap = false,
    this.reason = SplitVerdictReason.pace,
    this.hrBpm,
  });

  const SplitAudioCue.splitChanged({
    required CurrentSplitInfo split,
    required bool rolledOntoRollingSplits,
  }) : this._(
         kind: SplitAudioCueKind.splitChanged,
         verdict: null,
         split: split,
         avgSpeedMps: null,
         rolledOntoRollingSplits: rolledOntoRollingSplits,
       );

  const SplitAudioCue.verdict({
    required SplitVerdict verdict,
    required CurrentSplitInfo split,
    required double? avgSpeedMps,
    bool onGap = false,
    SplitVerdictReason reason = SplitVerdictReason.pace,
    double? hrBpm,
  }) : this._(
         kind: SplitAudioCueKind.verdict,
         verdict: verdict,
         split: split,
         avgSpeedMps: avgSpeedMps,
         rolledOntoRollingSplits: false,
         onGap: onGap,
         reason: reason,
         hrBpm: hrBpm,
       );

  @override
  String toString() =>
      'SplitAudioCue($kind, verdict: $verdict, reason: $reason, splitIndex: ${split.index}, '
      'rolledOntoRollingSplits: $rolledOntoRollingSplits)';
}

/// No verdict *cue* (beep or spoken correction) until a split has run this
/// long — the tile's colour still shows from [splitVerdictGrace]
/// (issue #154 follow-up). With the ±1.3% band, a split's average flips
/// most in its first 20-30 s; replaying 112 real completed targeted splits,
/// 30 s cut verdict cues from 279 (2.5/split) to 184 (1.6/split), while
/// waiting 60 s only saved ~30 more and silenced a third of short splits.
const Duration splitVerdictAudioGrace = Duration(seconds: 30);

/// While a split stays too fast or too slow, its verdict cue repeats this
/// often (issue #201), measured in split time from the last verdict cue, so
/// a runner who missed the first correction still hears it. Back on target
/// is never repeated: there's nothing to correct.
const Duration splitVerdictRepeatInterval = Duration(minutes: 1);

/// The least split time between two verdict cues (issue #316), so a runner
/// has time to act on one before the next. A change inside it is announced
/// once it's over, if it still holds; one that flips back first makes no
/// sound. *(tune)*
///
/// An average sitting at a band edge (a 60 s interval run right on target)
/// otherwise flips too slow, back on target, too fast within seconds:
/// replaying a real 6 × 1 min interval run, 17 of its 37 verdict cues came
/// within 30 s of the one before; with this, none did and the run had 21.
const Duration splitVerdictMinCueGap = Duration(seconds: 30);

/// Heart rate this close to a split's heart rate cap (or floor) holds back
/// a pace cue to speed up (or slow down) (issue #316): with the pace target
/// out of reach under the cap, "pick it up" would push the heart rate over
/// it, then "ease off", then "pick it up" again, for the whole split. The
/// Split tile still shows the pace verdict. *(tune)*
const double hrHoldMarginBpm = 3;

/// Once held, a pace cue stays held until the heart rate is this much
/// further from the limit (more than [hrHoldMarginBpm] + this inside it),
/// so a heart rate hovering at the hold's edge can't flip it. *(tune)*
const double hrHoldExitMarginBpm = 3;

/// True iff [split] is the exact roll-on tick — see
/// [SplitAudioCue.rolledOntoRollingSplits].
bool _isRollOnTick(CurrentSplitInfo split) =>
    split.plannedCount != null && split.index == split.plannedCount! + 1;

/// Whether the heart rate holds back [metrics]'s pace verdict (issue #316):
/// a pace "too slow" with the heart rate within [hrHoldMarginBpm] of the
/// split's heart rate cap, or a pace "too fast" that close to its floor.
/// [holding] is whether it was held on the last tick, which widens the
/// margin by [hrHoldExitMarginBpm]. A verdict heart rate decided is never
/// held: it's already the heart rate speaking.
bool heartRateHoldsPaceCue(LiveMetrics metrics, {required bool holding}) {
  if (metrics.currentSplitVerdictReason == SplitVerdictReason.heartRate) return false;
  final bpm = metrics.currentSplitHrBpm;
  final target = metrics.currentSplit.hrTarget;
  if (bpm == null || target == null) return false;
  final margin = hrHoldMarginBpm + (holding ? hrHoldExitMarginBpm : 0);
  return switch (metrics.currentSplitVerdict) {
    SplitVerdict.tooSlow => target.maxBpm != null && bpm >= target.maxBpm! - margin,
    SplitVerdict.tooFast => target.minBpm != null && bpm <= target.minBpm! + margin,
    _ => false,
  };
}

/// Decides the split audio cues (issues #125, #316): fed every tick's
/// metrics in turn, it returns the one cue to play for that tick, or null.
/// One per run, owned by LiveRunController (and the replay tool); its state
/// is what was last announced, so a cue says something new rather than
/// echoing every flip of the tick-to-tick verdict.
///
/// - A new split always gives a split-changed cue (issue #125 plan §1 D2:
///   it wins over a same-tick verdict change, which would overlap it). The
///   very first tick of a run never does: split 1's start is announced on
///   Start by LiveRunController's own cue.
/// - The verdict is the combined one the Split tile shows (pace and heart
///   rate, issue #249 D2), hysteresis included (#154).
/// - No verdict cue until [splitVerdictAudioGrace] into a split, nor within
///   [splitVerdictMinCueGap] of the last one.
/// - Otherwise a verdict cue plays when the verdict differs from the last
///   one announced in this split (so a change of reason in the same
///   direction is not a new cue), or is still off target
///   [splitVerdictRepeatInterval] after it (#201).
/// - A pace cue the heart rate holds back ([heartRateHoldsPaceCue]) makes
///   no sound, and doesn't count as announced.
class SplitAudioCueProcessor {
  LiveMetrics? _previous;
  SplitVerdict? _announced;
  Duration? _lastVerdictCueElapsed;
  bool _holding = false;

  /// The cue for [current], the run's metrics this tick, or null.
  SplitAudioCue? next(LiveMetrics current) {
    final previous = _previous;
    _previous = current;
    if (previous == null) return null;

    if (current.currentSplit.index > previous.currentSplit.index) {
      _announced = null;
      _lastVerdictCueElapsed = null;
      _holding = false;
      return SplitAudioCue.splitChanged(
        split: current.currentSplit,
        rolledOntoRollingSplits: _isRollOnTick(current.currentSplit),
      );
    }

    _holding = heartRateHoldsPaceCue(current, holding: _holding);
    final verdict = current.currentSplitVerdict;
    if (verdict == null || _holding) return null;
    final elapsed = current.currentSplitElapsed;
    if (elapsed < splitVerdictAudioGrace) return null;
    final last = _lastVerdictCueElapsed;
    if (last != null && elapsed - last < splitVerdictMinCueGap) return null;
    final repeatDue = verdict != SplitVerdict.onTarget &&
        last != null &&
        elapsed - last >= splitVerdictRepeatInterval;
    if (verdict == _announced && !repeatDue) return null;

    _announced = verdict;
    _lastVerdictCueElapsed = elapsed;
    return SplitAudioCue.verdict(
      verdict: verdict,
      split: current.currentSplit,
      avgSpeedMps: judgedCurrentSplitSpeedMps(current),
      onGap: judgesOnGap(current),
      reason: current.currentSplitVerdictReason ?? SplitVerdictReason.pace,
      hrBpm: current.currentSplitHrBpm,
    );
  }

  /// Records [current] without deciding a cue (a paused tick), so the next
  /// [next] compares against it.
  void observe(LiveMetrics current) => _previous = current;

  void reset() {
    _previous = null;
    _announced = null;
    _lastVerdictCueElapsed = null;
    _holding = false;
  }
}
