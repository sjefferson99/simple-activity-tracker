import '../tracking/hr_target.dart';
import '../tracking/split_target.dart';

/// Whether a split's [CurrentSplitInfo.size] is a distance (metres) or a
/// duration (seconds) — mirrors [SplitPreference.kind] being either a
/// distance kind or [SplitKind.timeMin], but named independently here since
/// this file is consumed by display code that shouldn't need to reach into
/// `SplitPreference` just to know which one `size` means.
enum SplitSizeKind { distanceMeters, durationSeconds }

/// Describes the split currently in progress (issue #99): its 1-based
/// index, how many splits the plan has defined (null for a rolling plan,
/// which has no fixed count), its size, and its target speed if any.
///
/// Stamped into [LiveMetrics.currentSplit] by [MetricsEngine] on every
/// [MetricsEngine.addPoint] call — see [MetricsEngine._buildMetrics].
class CurrentSplitInfo {
  /// 1-based — equal to `completedSplits.length + 1`.
  final int index;

  /// Number of splits explicitly planned by a custom [SplitPlan], or null
  /// for a rolling plan (see [SplitPlan.plannedCount]).
  final int? plannedCount;

  final SplitSizeKind sizeKind;

  /// Metres if [sizeKind] is [SplitSizeKind.distanceMeters], seconds if
  /// [SplitSizeKind.durationSeconds].
  final double size;

  /// Target average speed for this split in m/s, or null for no target.
  final double? targetSpeedMps;

  /// How [targetSpeedMps] is judged (issue #226); exact without a target.
  final SplitTargetMode targetMode;

  /// Whether the plan judges targets on grade adjusted pace (issue #271).
  /// Plan-wide; it only takes effect on a run with GAP (a barometer), see
  /// [judgesOnGap] in live_split_verdict.dart.
  final bool targetsOnGap;

  /// This split's heart rate target (issue #249), its bpm filled in (a run
  /// plan's zones are resolved at Start), or null for none.
  final HrTarget? hrTarget;

  const CurrentSplitInfo({
    required this.index,
    required this.plannedCount,
    required this.sizeKind,
    required this.size,
    required this.targetSpeedMps,
    this.targetMode = SplitTargetMode.exact,
    this.targetsOnGap = false,
    this.hrTarget,
  });

  @override
  bool operator ==(Object other) =>
      other is CurrentSplitInfo &&
      other.index == index &&
      other.plannedCount == plannedCount &&
      other.sizeKind == sizeKind &&
      other.size == size &&
      other.targetSpeedMps == targetSpeedMps &&
      other.targetMode == targetMode &&
      other.targetsOnGap == targetsOnGap &&
      other.hrTarget == hrTarget;

  @override
  int get hashCode => Object.hash(
    index,
    plannedCount,
    sizeKind,
    size,
    targetSpeedMps,
    targetMode,
    targetsOnGap,
    hrTarget,
  );
}
