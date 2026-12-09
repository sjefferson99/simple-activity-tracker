import 'package:simple_activity_tracker/domain/models/run_record.dart';
import 'package:simple_activity_tracker/domain/models/run_summary.dart';
import 'package:simple_activity_tracker/domain/models/sync_status.dart';
import 'package:simple_activity_tracker/domain/tracking/activity_mode.dart';

/// A run summary of [meters] that started [daysAgo] days ago, for tests of
/// the longest run in the last 30 days (issue #227).
RunSummary summaryOf(
  String id, {
  required double meters,
  required double daysAgo,
  ActivityMode mode = ActivityMode.running,
}) {
  final startedAt = DateTime.now().toUtc().subtract(
    Duration(minutes: (daysAgo * 24 * 60).round()),
  );
  return RunSummary(
    clientRunId: id,
    startedAt: startedAt,
    endedAt: startedAt.add(const Duration(hours: 1)),
    activityMode: mode,
    movingSeconds: 3600,
    distanceMeters: meters,
    avgSpeedMps: meters / 3600,
    splits: const [],
    sourcePlatform: 'android',
    sourceAppVersion: 'dev',
  );
}

/// The same, as a stored record.
RunRecord recordOf(
  String id, {
  required double meters,
  required double daysAgo,
  ActivityMode mode = ActivityMode.running,
}) => RunRecord(
  clientRunId: id,
  gpxPath: '/runs/$id.gpx',
  activityMode: mode,
  summary: summaryOf(id, meters: meters, daysAgo: daysAgo, mode: mode),
  syncStatus: const SyncStatusPending(),
);
