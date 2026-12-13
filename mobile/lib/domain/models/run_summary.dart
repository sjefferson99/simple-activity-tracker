import '../tracking/activity_mode.dart';
import '../tracking/split_target.dart';
import 'live_metrics.dart';

/// The phone's own numbers for a finished run — mirrors the server's
/// ActivitySummary schema exactly (docs/WEB-PLAN.md §5.3), including field
/// names and units (seconds/meters/m-per-second, not Duration/formatted
/// strings), so [toJson] can be sent to the server without any renaming at
/// the call site.
///
/// The Dart field is still named `clientRunId` (an internal domain concept,
/// not renamed per the activities-terminology scope) but it's serialized as
/// the wire's `client_activity_id` — see [toJson]/[fromJson]. Likewise
/// `activityMode` is serialized as `activity_type`.
class RunSummary {
  final String clientRunId;
  final DateTime startedAt;
  final DateTime endedAt;
  final ActivityMode activityMode;
  final double movingSeconds;
  final double distanceMeters;
  final double? avgSpeedMps;

  /// Highest accepted instantaneous/segment speed seen this run (issue
  /// #106) — mirrors [LiveMetrics.maxSpeedMps]. Null if the run never had
  /// one (no accepted segment), or for a sidecar/upload written before this
  /// field existed.
  final double? maxSpeedMps;

  /// Cumulative positive elevation change (issue #106) — mirrors
  /// [LiveMetrics.elevationGainMeters]. Defaults to 0, same as that field,
  /// rather than being nullable — a missing/old value is indistinguishable
  /// from a genuinely flat run either way.
  final double elevationGainMeters;

  final List<RunSummarySplit> splits;
  final String sourcePlatform;
  final String sourceAppVersion;

  const RunSummary({
    required this.clientRunId,
    required this.startedAt,
    required this.endedAt,
    required this.activityMode,
    required this.movingSeconds,
    required this.distanceMeters,
    required this.avgSpeedMps,
    required this.splits,
    required this.sourcePlatform,
    required this.sourceAppVersion,
    this.maxSpeedMps,
    this.elevationGainMeters = 0,
  });

  /// [metrics.elapsed] is already moving time, not wall-clock elapsed — see
  /// MetricsEngine — so it maps straight onto the server's `moving_seconds`.
  factory RunSummary.fromMetrics({
    required String clientRunId,
    required DateTime startedAt,
    required DateTime endedAt,
    required ActivityMode activityMode,
    required LiveMetrics metrics,
    required String sourcePlatform,
    required String sourceAppVersion,
  }) {
    return RunSummary(
      clientRunId: clientRunId,
      startedAt: startedAt,
      endedAt: endedAt,
      activityMode: activityMode,
      movingSeconds: metrics.elapsed.inMilliseconds / 1000,
      distanceMeters: metrics.distanceMeters,
      avgSpeedMps: metrics.avgSpeedMps,
      maxSpeedMps: metrics.maxSpeedMps,
      elevationGainMeters: metrics.elevationGainMeters,
      splits: [
        for (final split in metrics.completedSplits)
          RunSummarySplit(
            index: split.index,
            durationSeconds: split.duration.inMilliseconds / 1000,
            avgSpeedMps: split.avgSpeedMps,
            distanceMeters: split.distanceMeters,
            targetSpeedMps: split.targetSpeedMps,
            // Only a bounded mode is recorded: null already means exact.
            targetMode: split.targetSpeedMps != null && split.targetMode.isBound
                ? split.targetMode
                : null,
            hrTargetMinBpm: split.hrTarget?.minBpm,
            hrTargetMaxBpm: split.hrTarget?.maxBpm,
          ),
      ],
      sourcePlatform: sourcePlatform,
      sourceAppVersion: sourceAppVersion,
    );
  }

  factory RunSummary.fromJson(Map<String, dynamic> json) {
    final source = json['source'] as Map<String, dynamic>;
    return RunSummary(
      clientRunId: json['client_activity_id'] as String,
      startedAt: DateTime.parse(json['started_at'] as String),
      endedAt: DateTime.parse(json['ended_at'] as String),
      activityMode: ActivityMode.values.byName(json['activity_type'] as String),
      movingSeconds: (json['moving_seconds'] as num).toDouble(),
      distanceMeters: (json['distance_meters'] as num).toDouble(),
      avgSpeedMps: (json['avg_speed_mps'] as num?)?.toDouble(),
      // Optional: sidecars/uploads written before #106 never sent these.
      maxSpeedMps: (json['max_speed_mps'] as num?)?.toDouble(),
      elevationGainMeters:
          (json['elevation_gain_meters'] as num?)?.toDouble() ?? 0,
      splits: [
        for (final split in json['splits'] as List<dynamic>)
          RunSummarySplit.fromJson(split as Map<String, dynamic>),
      ],
      sourcePlatform: source['platform'] as String,
      sourceAppVersion: source['app_version'] as String,
    );
  }

  Map<String, dynamic> toJson() => {
    'client_activity_id': clientRunId,
    'started_at': startedAt.toUtc().toIso8601String(),
    'ended_at': endedAt.toUtc().toIso8601String(),
    'activity_type': activityMode.name,
    'moving_seconds': movingSeconds,
    'distance_meters': distanceMeters,
    'avg_speed_mps': avgSpeedMps,
    'max_speed_mps': maxSpeedMps,
    'elevation_gain_meters': elevationGainMeters,
    'splits': [for (final split in splits) split.toJson()],
    'source': {'platform': sourcePlatform, 'app_version': sourceAppVersion},
  };
}

class RunSummarySplit {
  final int index;
  final double durationSeconds;
  final double avgSpeedMps;
  final double distanceMeters;

  /// The target average speed this split was measured against (issue
  /// #99/#106), or null if the run had no target for it — mirrors
  /// [Split.targetSpeedMps]. Null for a sidecar/upload written before this
  /// field existed, indistinguishable from "genuinely no target".
  final double? targetSpeedMps;

  /// How [targetSpeedMps] was judged (issue #226) when it wasn't exact;
  /// null for an exact target or none. Sent to the server as `target_mode` only from API level 7 (see
  /// buildUploadSummaryJson); missing from older sidecars, meaning exact.
  final SplitTargetMode? targetMode;

  /// The heart rate target this split was judged on (issue #249), in whole
  /// bpm, either end open; both null without one. Sent to the server only
  /// from API level 13 (see buildUploadSummaryJson); missing from older
  /// sidecars.
  final int? hrTargetMinBpm;
  final int? hrTargetMaxBpm;

  const RunSummarySplit({
    required this.index,
    required this.durationSeconds,
    required this.avgSpeedMps,
    required this.distanceMeters,
    this.targetSpeedMps,
    this.targetMode,
    this.hrTargetMinBpm,
    this.hrTargetMaxBpm,
  });

  factory RunSummarySplit.fromJson(Map<String, dynamic> json) =>
      RunSummarySplit(
        index: json['index'] as int,
        durationSeconds: (json['duration_seconds'] as num).toDouble(),
        avgSpeedMps: (json['avg_speed_mps'] as num).toDouble(),
        // Older stored sidecars (before #43) never wrote this — default to
        // 0 rather than making it nullable throughout the app, since the
        // pre-#43 wire format always meant an implicit 1km split anyway.
        distanceMeters: (json['distance_m'] as num?)?.toDouble() ?? 1000.0,
        // Optional: sidecars/uploads written before #106 never sent this.
        targetSpeedMps: (json['target_speed_mps'] as num?)?.toDouble(),
        // Optional: sidecars written before #226 never wrote this.
        targetMode: json['target_mode'] == null
            ? null
            : SplitTargetMode.fromWire(json['target_mode']),
        // Optional: sidecars written before #249 never wrote these.
        hrTargetMinBpm: (json['hr_target_min_bpm'] as num?)?.toInt(),
        hrTargetMaxBpm: (json['hr_target_max_bpm'] as num?)?.toInt(),
      );

  Map<String, dynamic> toJson() => {
    'index': index,
    'duration_seconds': durationSeconds,
    'avg_speed_mps': avgSpeedMps,
    'distance_m': distanceMeters,
    'target_speed_mps': targetSpeedMps,
    // Only when set (issue #226), so a split without one is written as
    // before #226.
    if (targetMode != null) 'target_mode': targetMode!.wireName,
    // Only when set (issue #249), likewise.
    'hr_target_min_bpm': ?hrTargetMinBpm,
    'hr_target_max_bpm': ?hrTargetMaxBpm,
  };
}
