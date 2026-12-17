/// Live judging of heart rate split targets (issue #249,
/// docs/HR-SPLIT-TARGETS-PLAN.md D2, D5, D6, D8).
library;

import '../models/current_split_info.dart';
import 'hr_target.dart';
import 'split_target.dart';

/// Whether the current heart rate is in, above or below a split's heart rate
/// target.
enum HrVerdict { onTarget, tooHigh, tooLow }

/// What decided a split's combined verdict (D2), so a spoken cue can give
/// the reason.
enum SplitVerdictReason { pace, heartRate }

/// D5: the live verdict is judged on the median of the strap's readings over
/// this window, the same filter the server uses for `peak_bpm`
/// (`_PEAK_WINDOW_S` in app/analysis/v1.py). *(tune)*
const Duration liveHrMedianWindow = Duration(seconds: 10);

/// The fewest readings in [liveHrMedianWindow] that give a median, as the
/// server's `_PEAK_MIN_READINGS`: a median of three ignores a single spike.
const int liveHrMinReadings = 3;

/// D8: a reading older than this is no current heart rate (the same 5 s as
/// `heartRateStaleAfter` in core/heart_rate, which domain/ can't import).
const Duration liveHrStaleAfter = Duration(seconds: 5);

/// D5 hysteresis (like #154 for pace): once on target, a split stays on
/// target until the heart rate leaves the range by more than this. *(tune)*
const double liveHrExitMarginBpm = 2;

/// D6: heart rate takes 30–60 s to respond to a change of effort, so a bound
/// of the heart rate target that tightened (and both at Start) isn't judged
/// for up to this long after the target changes. *(tune)*
const Duration hrTargetGrace = Duration(seconds: 60);

/// D6 (issue #320): a time split's grace is at most this share of its
/// length, so a short interval is still judged for part of it.
const double hrTargetGraceMaxSplitShare = 0.5;

/// The grace for a target that starts in [split] (D6): [hrTargetGrace], or
/// half a shorter time split. A distance split's length in time isn't known
/// until it ends, so it gets the full grace.
Duration hrTargetGraceFor(CurrentSplitInfo split) {
  if (split.sizeKind != SplitSizeKind.durationSeconds) return hrTargetGrace;
  final share = Duration(
    microseconds: (split.size * hrTargetGraceMaxSplitShare * Duration.microsecondsPerSecond)
        .round(),
  );
  return share < hrTargetGrace ? share : hrTargetGrace;
}

/// The strap's recent readings, for a rolling median (D5).
class HeartRateMedianWindow {
  final List<(DateTime, int)> _readings = [];

  /// Adds the strap's reading [bpm], received at [at]. The controller passes
  /// the latest reading on every tick, so a reading already added (same
  /// [at]) is ignored rather than counted again.
  void add(int bpm, DateTime at) {
    if (_readings.isNotEmpty && !at.isAfter(_readings.last.$1)) return;
    _readings.add((at, bpm));
    final cutoff = at.subtract(liveHrMedianWindow);
    _readings.removeWhere((r) => r.$1.isBefore(cutoff));
  }

  /// The median of the readings in the [liveHrMedianWindow] up to [now], or
  /// null with fewer than [liveHrMinReadings], or when the latest reading is
  /// older than [liveHrStaleAfter] (the strap has dropped).
  double? medianAt(DateTime now) {
    if (_readings.isEmpty || now.difference(_readings.last.$1) > liveHrStaleAfter) return null;
    final window = [
      for (final (at, bpm) in _readings)
        if (now.difference(at) <= liveHrMedianWindow) bpm,
    ]..sort();
    if (window.length < liveHrMinReadings) return null;
    final mid = window.length ~/ 2;
    return window.length.isOdd ? window[mid].toDouble() : (window[mid - 1] + window[mid]) / 2;
  }

  void reset() => _readings.clear();
}

/// [bpm] against [target], with no hysteresis: null without a reading, or a
/// target with no bpm (a zone not filled in).
HrVerdict? hrVerdict(double? bpm, HrTarget? target) {
  if (bpm == null || target == null || !target.hasBpm) return null;
  final hi = target.maxBpm;
  final lo = target.minBpm;
  if (hi != null && bpm > hi) return HrVerdict.tooHigh;
  if (lo != null && bpm < lo) return HrVerdict.tooLow;
  return HrVerdict.onTarget;
}

/// [hrVerdict] with hysteresis against [previous], this target's verdict on
/// the last tick (D5): on target until more than [liveHrExitMarginBpm] out.
HrVerdict? liveHrVerdict(double? bpm, HrTarget? target, {required HrVerdict? previous}) {
  final plain = hrVerdict(bpm, target);
  if (plain == null || plain == HrVerdict.onTarget || previous != HrVerdict.onTarget) {
    return plain;
  }
  final hi = target!.maxBpm;
  final lo = target.minBpm;
  final stillIn =
      (hi == null || bpm! <= hi + liveHrExitMarginBpm) &&
      (lo == null || bpm! >= lo - liveHrExitMarginBpm);
  return stillIn ? HrVerdict.onTarget : plain;
}

/// Remembers the heart rate target in force and its last verdict, so each
/// tick can apply [liveHrVerdict]'s hysteresis and the [hrTargetGrace] (D6).
/// One per run, owned by LiveRunController (and the replay tool).
///
/// A new split with the same target as the one before (a rolling "Z2 run")
/// carries on being judged: no grace, and the hysteresis carries over.
///
/// When the target changes, at a split boundary or not, the grace applies
/// per bound, and only where heart rate lag could give a wrong verdict
/// (issue #320):
/// - a lower maximum holds back "too high", a higher minimum "too low". A
///   bound that loosened or didn't move is judged at once: heart rate over
///   a cap that just went up is a real overshoot, not lag. At Start, or
///   after a split with no target, every bound has the grace;
/// - a bound's grace ends early once heart rate is inside it;
/// - the grace lasts [hrTargetGraceFor] the split the target starts in.
class LiveHrVerdictTracker {
  HrTarget? _target;
  Duration? _targetSince;
  Duration _grace = hrTargetGrace;
  bool _maxInGrace = false;
  bool _minInGrace = false;
  HrVerdict? _verdict;

  /// The verdict for [split] at [elapsed] (the run clock splits are timed
  /// on), from [medianBpm] ([HeartRateMedianWindow.medianAt]).
  HrVerdict? update({
    required CurrentSplitInfo split,
    required Duration elapsed,
    required double? medianBpm,
  }) {
    if (_targetSince == null || split.hrTarget != _target) {
      _startGrace(_targetSince == null ? null : _target, split, elapsed);
    }
    final target = _target;
    if (elapsed - _targetSince! >= _grace) {
      _maxInGrace = false;
      _minInGrace = false;
    } else if (medianBpm != null && target != null) {
      // Heart rate has caught up with a tightened bound: judge it from now.
      final hi = target.maxBpm;
      final lo = target.minBpm;
      if (_maxInGrace && hi != null && medianBpm <= hi) _maxInGrace = false;
      if (_minInGrace && lo != null && medianBpm >= lo) _minInGrace = false;
    }
    final verdict = liveHrVerdict(medianBpm, target, previous: _verdict);
    _verdict = switch (verdict) {
      HrVerdict.tooHigh when _maxInGrace => null,
      HrVerdict.tooLow when _minInGrace => null,
      _ => verdict,
    };
    return _verdict;
  }

  void _startGrace(HrTarget? previous, CurrentSplitInfo split, Duration elapsed) {
    final target = split.hrTarget;
    _target = target;
    _targetSince = elapsed;
    _grace = hrTargetGraceFor(split);
    _verdict = null;
    final hi = target?.maxBpm;
    final lo = target?.minBpm;
    final prevHi = previous?.maxBpm;
    final prevLo = previous?.minBpm;
    _maxInGrace = hi != null && (prevHi == null || hi < prevHi);
    _minInGrace = lo != null && (prevLo == null || lo > prevLo);
  }

  void reset() {
    _target = null;
    _targetSince = null;
    _grace = hrTargetGrace;
    _maxInGrace = false;
    _minInGrace = false;
    _verdict = null;
  }
}

/// D2: one verdict from a split's pace and heart rate verdicts. Heart rate
/// wins a conflict by a fixed rule: too high means slow down, too low means
/// speed up; otherwise the pace verdict decides, and heart rate on target
/// only decides when pace has no verdict. Null when neither has one.
(SplitVerdict, SplitVerdictReason)? combinedSplitVerdict(SplitVerdict? pace, HrVerdict? hr) =>
    switch ((pace, hr)) {
      (_, HrVerdict.tooHigh) => (SplitVerdict.tooFast, SplitVerdictReason.heartRate),
      (_, HrVerdict.tooLow) => (SplitVerdict.tooSlow, SplitVerdictReason.heartRate),
      (final SplitVerdict p, _) => (p, SplitVerdictReason.pace),
      (null, HrVerdict.onTarget) => (SplitVerdict.onTarget, SplitVerdictReason.heartRate),
      (null, null) => null,
    };
