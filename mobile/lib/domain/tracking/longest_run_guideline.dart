import '../models/run_summary.dart';
import 'activity_mode.dart';
import 'split_plan.dart';
import 'split_plan_estimate.dart';

/// Issue #227: a 2025 BJSM cohort study of 5,205 runners found overuse
/// injuries rose when a single run was more than 10% longer than the
/// longest run in the previous 30 days (week-to-week changes in distance
/// showed no such link). The app warns, never blocks, when a planned run
/// goes past that.
const kLongestRunWindowDays = 30;

/// Warn when a planned run is more than this many times the longest.
const kLongestRunWarnRatio = 1.10;

/// The distance a plan sets out to cover, or null when it has none: a
/// rolling plan runs until Stop, and a time plan needs a target on every
/// split to give a distance (the same rule as the plan totals, issue #134).
double? plannedRunDistanceMeters(SplitPlan plan) {
  if (!plan.isCustom) return null;
  return estimateCustomPlanTotals(plan).distanceMeters;
}

/// A planned distance against the longest run in the window.
class LongestRunCheck {
  final double plannedMeters;
  final double longestMeters;

  const LongestRunCheck({
    required this.plannedMeters,
    required this.longestMeters,
  });

  /// How much longer the plan is, in percent (negative when shorter).
  double get percentLonger => (plannedMeters / longestMeters - 1) * 100;

  /// More than 10% longer: worth a warning.
  bool get overGuideline =>
      plannedMeters > longestMeters * kLongestRunWarnRatio;

  /// [percentLonger] as a whole number for display, rounded up when over
  /// the guideline so 10.4% never reads "10%" beside "more than 10%".
  int get displayPercent =>
      overGuideline ? percentLonger.ceil() : percentLonger.floor();
}

/// Null when either distance is unknown or not positive: nothing to compare.
LongestRunCheck? checkAgainstLongestRun({
  required double? plannedMeters,
  required double? longestMeters,
}) {
  if (plannedMeters == null || longestMeters == null) return null;
  if (plannedMeters <= 0 || longestMeters <= 0) return null;
  return LongestRunCheck(
    plannedMeters: plannedMeters,
    longestMeters: longestMeters,
  );
}

/// The longest run among [summaries] that started at or after [since], or
/// null when there's none with any distance (issue #227's local fallback:
/// the runs recorded on this phone, used without a server and alongside
/// one, so a run that hasn't uploaded yet still counts).
RunSummary? longestRunSince(Iterable<RunSummary> summaries, DateTime since) {
  RunSummary? longest;
  for (final summary in summaries) {
    if (summary.activityMode != ActivityMode.running) continue;
    if (summary.startedAt.isBefore(since)) continue;
    if (summary.distanceMeters <= 0) continue;
    if (longest == null || summary.distanceMeters > longest.distanceMeters) {
      longest = summary;
    }
  }
  return longest;
}
