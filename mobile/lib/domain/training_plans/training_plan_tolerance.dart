/// Did a run match a training plan step's run plan? (issue #312,
/// docs/TRAINING-PLANS-PLAN.md §2.3, decision T7.)
///
/// Pure Dart. The server has the same rule in Python
/// (`server/app/training_plans/tolerance.py`); both check the shared vectors
/// in `contract/training-plan-tolerance/`, so the two can't drift apart.
///
/// - Planned total: the run plan's custom split sizes added up (seconds for a
///   time plan, metres for a distance plan). `customSplits` is already the
///   expanded list, repeat blocks included.
/// - Actual: the run's timer duration (the clock splits run on) for a time
///   plan, or its distance.
/// - In tolerance when actual >= planned * (1 - [kTrainingPlanTolerance]).
///   Longer is always fine (extra walking back is cool down).
/// - A rolling plan (no custom splits), or no plan, has no planned total:
///   "no check", treated as in tolerance.
/// - Pace and heart rate targets aren't part of it.
library;

import '../tracking/split_plan.dart';
import '../tracking/split_preference.dart';

const kTrainingPlanTolerance = 0.05;

enum ToleranceVerdict {
  inTolerance('in_tolerance'),
  tooShort('too_short'),
  noCheck('no_check');

  final String wireName;

  const ToleranceVerdict(this.wireName);

  /// Null for null or a value this app doesn't know, which the UI shows as
  /// no verdict rather than failing.
  static ToleranceVerdict? fromWire(Object? value) {
    for (final verdict in values) {
      if (verdict.wireName == value) return verdict;
    }
    return null;
  }
}

enum ToleranceUnit {
  seconds('seconds'),
  meters('meters');

  final String wireName;

  const ToleranceUnit(this.wireName);

  static ToleranceUnit? fromWire(Object? value) {
    for (final unit in values) {
      if (unit.wireName == value) return unit;
    }
    return null;
  }
}

class ToleranceResult {
  final ToleranceVerdict verdict;

  /// Null for "no check", except [actual]/[unit] when there's a plan unit to
  /// measure in.
  final double? planned;
  final double? actual;
  final ToleranceUnit? unit;

  /// actual / planned (1.12 = 12% longer, 0.88 = 12% short).
  final double? ratio;

  const ToleranceResult({required this.verdict, this.planned, this.actual, this.unit, this.ratio});

  /// Counted without asking (T8): anything but too short.
  bool get countsAutomatically => verdict != ToleranceVerdict.tooShort;

  /// What the UI says, as the web does.
  String get message => describeTolerance(verdict, ratio);
}

/// (total, unit) of [plan]'s custom splits, or null for a rolling plan or
/// no plan.
(double, ToleranceUnit)? plannedTotal(SplitPlan? plan) {
  if (plan == null) return null;
  final sizes = [
    for (final split in plan.customSplits)
      if (split.size > 0) split.size,
  ];
  if (sizes.isEmpty) return null;
  final unit = plan.base.kind == SplitKind.timeMin ? ToleranceUnit.seconds : ToleranceUnit.meters;
  // Left to right, as the server adds them.
  var total = 0.0;
  for (final size in sizes) {
    total += size;
  }
  return (total, unit);
}

/// The verdict for a run with these totals against [plan].
ToleranceResult checkTolerance(
  SplitPlan? plan, {
  required double? timerSeconds,
  required double? distanceMeters,
}) {
  final planned = plannedTotal(plan);
  if (planned == null) {
    return const ToleranceResult(verdict: ToleranceVerdict.noCheck);
  }
  final (total, unit) = planned;
  final actual = unit == ToleranceUnit.seconds ? timerSeconds : distanceMeters;
  if (actual == null) {
    return ToleranceResult(verdict: ToleranceVerdict.noCheck, planned: total, unit: unit);
  }
  final verdict = actual >= total * (1 - kTrainingPlanTolerance)
      ? ToleranceVerdict.inTolerance
      : ToleranceVerdict.tooShort;
  return ToleranceResult(
    verdict: verdict,
    planned: total,
    actual: actual,
    unit: unit,
    ratio: actual / total,
  );
}

/// "matched the plan", "didn't match the plan (12% short)", "matched the
/// plan (+15%)". Empty for a tick with no verdict (marked done).
String describeTolerance(ToleranceVerdict? verdict, double? ratio) {
  switch (verdict) {
    case null:
      return '';
    case ToleranceVerdict.tooShort:
      return ratio == null
          ? "didn't match the plan"
          : "didn't match the plan (${_roundHalfEven((1 - ratio) * 100)}% short)";
    case ToleranceVerdict.inTolerance:
      if (ratio != null) {
        final extra = _roundHalfEven((ratio - 1) * 100);
        if (extra >= 1) return 'matched the plan (+$extra%)';
      }
      return 'matched the plan';
    case ToleranceVerdict.noCheck:
      return 'no size to check';
  }
}

/// Python's round(), so a percentage reads the same here as on the web.
int _roundHalfEven(double value) {
  final floor = value.floorToDouble();
  final diff = value - floor;
  if (diff > 0.5) return floor.toInt() + 1;
  if (diff < 0.5) return floor.toInt();
  return floor.toInt().isEven ? floor.toInt() : floor.toInt() + 1;
}
