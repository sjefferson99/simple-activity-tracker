import '../../core/units/units.dart'
    show SpeedUnit, formatSpeedDelta, speakSpeedDelta;

/// How a split's target is judged (issue #226). [exact] is off target either
/// way (the original band); [noFaster] only when too fast, for an easy run
/// whose point is to hold back; [noSlower] only when too slow.
///
/// [wireName] is what the GPX (`sat:split_target_modes`), the API and the
/// server's analysis use — never change one.
enum SplitTargetMode {
  exact('exact'),
  noFaster('no_faster'),
  noSlower('no_slower');

  const SplitTargetMode(this.wireName);

  final String wireName;

  /// The mode named [value], or [exact] for anything unknown or missing, so
  /// a mode a newer app or server adds degrades to the original judging.
  static SplitTargetMode fromWire(Object? value) {
    for (final mode in values) {
      if (mode.wireName == value) return mode;
    }
    return exact;
  }

  bool get isBound => this != exact;

  /// Short label for pickers: "Exactly", "No faster than", "No slower than".
  String get label => switch (this) {
    exact => 'Exactly',
    noFaster => 'No faster than',
    noSlower => 'No slower than',
  };
}

/// [formatSpeedDelta] for a split judged by [mode] (issue #226).
String formatTargetDelta(
  double avgMps,
  double targetMps,
  SpeedUnit unit,
  SplitTargetMode mode,
) => formatSpeedDelta(
  avgMps,
  targetMps,
  unit,
  judgeFast: mode != SplitTargetMode.noSlower,
  judgeSlow: mode != SplitTargetMode.noFaster,
);

/// [speakSpeedDelta] for a split judged by [mode] (issue #226).
String speakTargetDelta(
  double avgMps,
  double targetMps,
  SpeedUnit unit,
  SplitTargetMode mode,
) => speakSpeedDelta(
  avgMps,
  targetMps,
  unit,
  judgeFast: mode != SplitTargetMode.noSlower,
  judgeSlow: mode != SplitTargetMode.noFaster,
);

/// "≤ " or "≥ " before a bounded target, as the number shown reads: no
/// faster than caps a speed (≤ 10.0 km/h) but floors a pace (≥ 6:00 /km),
/// and no slower than the reverse. Empty for an exact target. Mirrors the
/// server's `target_bound_symbol` (app/web/formatting.py).
String targetBoundSymbol(SplitTargetMode mode, SpeedUnit unit) {
  if (!mode.isBound) return '';
  final capsNumber = (mode == SplitTargetMode.noFaster) != unit.isPace;
  return capsNumber ? '≤ ' : '≥ ';
}

/// Whether a split's average speed so far is on, above, or below its
/// target (issue #99). Judged on **average speed over moving time** — the
/// same figure the Split pace/speed tile already shows — never on
/// instantaneous/chip speed, which is too noisy to color a tile with.
enum SplitVerdict { onTarget, tooFast, tooSlow }

/// A split is "on target" within this fraction of its target speed either
/// way — e.g. a 5:00/km target (3.333 m/s) is on target from 3.290 to
/// 3.377 m/s (±1.3%, about ±4 s/km; ±6 s/mi at 8:00/mi).
///
/// One *relative* band for pace and speed targets alike (issue #152): pace
/// is 1/speed, so a percentage is the same physical band in either unit,
/// and GPS error in a split's average is itself roughly relative (metres of
/// error ÷ distance covered). A fixed s/km band would be a different
/// percentage at every pace. Mirrored by the server's
/// `_SPLIT_TARGET_TOLERANCE` (app/analysis/v1.py) — change both together,
/// and bump its ANALYSIS_VERSION so stored history is re-judged.
const double splitTargetTolerance = 0.013;

/// No verdict is given until a split has at least this much moving time —
/// otherwise every split opens red for its first few seconds, since a
/// runner's pace hasn't stabilized yet.
const Duration splitVerdictGrace = Duration(seconds: 10);

/// Compares [avgSpeedMps] (the split's average speed so far, by moving
/// time) against [targetSpeedMps]. Returns null when there is no target, no
/// speed yet (the split has had no moving time), or [elapsedInSplit] is
/// still within [splitVerdictGrace]. A bounded [mode] (issue #226) is only
/// ever off target on its own side: [SplitTargetMode.noFaster] is never
/// [SplitVerdict.tooSlow], [SplitTargetMode.noSlower] never tooFast.
SplitVerdict? splitVerdict({
  required double? avgSpeedMps,
  required double? targetSpeedMps,
  required Duration elapsedInSplit,
  SplitTargetMode mode = SplitTargetMode.exact,
}) {
  if (targetSpeedMps == null || targetSpeedMps <= 0) return null;
  if (avgSpeedMps == null) return null;
  if (elapsedInSplit < splitVerdictGrace) return null;

  final ratio = avgSpeedMps / targetSpeedMps;
  if (ratio > 1 + splitTargetTolerance && mode != SplitTargetMode.noSlower) {
    return SplitVerdict.tooFast;
  }
  if (ratio < 1 - splitTargetTolerance && mode != SplitTargetMode.noFaster) {
    return SplitVerdict.tooSlow;
  }
  return SplitVerdict.onTarget;
}
