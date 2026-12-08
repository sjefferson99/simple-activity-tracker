import '../../../domain/tracking/split_target.dart';

/// Mirrors the server's SplitPlanOut schema (issue #100) — the split plan an
/// activity was uploaded with. Null on [RunDto.splitPlan] for an activity
/// with no plan at all (an old upload, or a plain rolling preference with no
/// target).
class SplitPlanDto {
  final double? rollingTargetMps;

  /// (size, target) pairs, splits 1..N of a custom plan; empty for a rolling
  /// plan. Size is metres/seconds per the activity's own split type; target
  /// is null for an untargeted custom split.
  final List<(double, double?)> customSplits;
  final String targetsAs;

  /// How the targets were judged (issue #226): absent from servers before
  /// API level 7, which means exact. [customTargetModes] is empty when every
  /// custom target was exact.
  final SplitTargetMode rollingTargetMode;
  final List<SplitTargetMode> customTargetModes;

  /// Whether the targets were judged on grade adjusted pace (issue #271):
  /// absent from servers before API level 8, which means false.
  final bool targetsOnGap;

  const SplitPlanDto({
    required this.rollingTargetMps,
    required this.customSplits,
    required this.targetsAs,
    this.rollingTargetMode = SplitTargetMode.exact,
    this.customTargetModes = const [],
    this.targetsOnGap = false,
  });

  factory SplitPlanDto.fromJson(Map<String, dynamic> json) => SplitPlanDto(
    rollingTargetMps: (json['rolling_target_mps'] as num?)?.toDouble(),
    customSplits: (json['custom_splits'] as List<dynamic>)
        .map(
          (pair) => (
            (pair[0] as num).toDouble(),
            (pair[1] as num?)?.toDouble(),
          ),
        )
        .toList(),
    targetsAs: json['targets_as'] as String,
    rollingTargetMode: SplitTargetMode.fromWire(json['rolling_target_mode']),
    customTargetModes: switch (json['custom_target_modes']) {
      final List<dynamic> modes => [
        for (final m in modes) SplitTargetMode.fromWire(m),
      ],
      _ => const [],
    },
    targetsOnGap: json['targets_on_gap'] == true,
  );
}
