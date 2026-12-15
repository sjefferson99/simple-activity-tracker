import '../../core/units/units.dart' show DistanceUnit;
import '../../domain/models/live_metrics.dart';
import '../../domain/tracking/activity_mode.dart';
import '../../domain/training_plans/training_plan_selection.dart';
import '../../domain/training_plans/training_plan_tolerance.dart';
import '../../domain/tracking/run_phase.dart';

sealed class LiveRunState {
  const LiveRunState();
}

class LiveRunIdle extends LiveRunState {
  const LiveRunIdle();
}

class LiveRunAcquiring extends LiveRunState {
  /// True once no fix has arrived within LiveRunController's acquiring
  /// timeout. GPS may never get a fix at all (indoors, hardware issue, or
  /// #49's Wi-Fi-off hang) — this turns an indefinite silent spinner into an
  /// actionable message, without taking away the Cancel control this state
  /// already had.
  final bool timedOut;

  const LiveRunAcquiring({this.timedOut = false});
}

/// Covers both [RunPhase.tracking] and [RunPhase.paused] — [phase]
/// distinguishes them so the UI can show the right controls/status.
class LiveRunActive extends LiveRunState {
  final RunPhase phase;
  final double? speedMps;
  final double accuracyMeters;
  final LiveMetrics metrics;

  /// The mode captured at start() for this run — the source of truth for
  /// which metric tiles/units to show, independent of the home screen
  /// toggle's live value (which the UI hides once a run is active, but the
  /// mode itself is also fixed for a run's whole duration — see
  /// LiveRunController.start()).
  final ActivityMode activityMode;

  /// The distance unit implied by this run's split preference at start()
  /// (issue #94) — km for a km split or a time split displayed in km, mi for
  /// a mile split or a time split displayed in miles. Drives the initial
  /// state of the speed/pace toggle on the live run screen; fixed for the
  /// run's whole duration, same rationale as [activityMode].
  final DistanceUnit distanceUnit;

  /// This run's "targets as pace/speed" preference at start() (issue #99),
  /// used only to seed the speed/pace toggle's initial member — fixed for
  /// the run's whole duration, same rationale as [activityMode].
  final bool prefersPace;

  const LiveRunActive({
    required this.phase,
    required this.speedMps,
    required this.accuracyMeters,
    required this.metrics,
    required this.activityMode,
    required this.distanceUnit,
    this.prefersPace = true,
  });
}

class LiveRunFinished extends LiveRunState {
  final LiveMetrics metrics;

  /// The mode the finished run was recorded under — see
  /// [LiveRunActive.activityMode].
  final ActivityMode activityMode;

  /// The distance unit the finished run was recorded under — see
  /// [LiveRunActive.distanceUnit].
  final DistanceUnit distanceUnit;

  /// The "targets as pace/speed" preference the run was recorded under —
  /// see [LiveRunActive.prefersPace].
  final bool prefersPace;

  /// Where the exported copy of this run's GPX file was written, in
  /// human-readable form (e.g. "Downloads/SimpleActivityTracker"), for showing in the
  /// UI. Null while the export is still in flight, on a platform where it
  /// doesn't apply (iOS relies on Files-app visibility instead — see
  /// RunExportService), or if the copy failed — the run itself is never at
  /// risk either way, since export is a copy of the file already saved.
  final String? exportedTo;

  /// Null only if the run had no GPX file to sync (shouldn't happen in
  /// practice — stop() always has one by the time it builds this state).
  /// Lets the summary screen watch SyncService.statusChanges and RunStore
  /// for this specific run's upload/analysis progress.
  final String? clientRunId;

  /// The training plan run this activity was started for (issue #312), and
  /// how it compared with the run plan. Null when it wasn't started from one.
  final TrainingPlanRunResult? trainingPlan;

  const LiveRunFinished({
    required this.metrics,
    required this.activityMode,
    required this.distanceUnit,
    this.prefersPace = true,
    this.exportedTo,
    this.clientRunId,
    this.trainingPlan,
  });

  LiveRunFinished copyWith({String? exportedTo}) => LiveRunFinished(
    metrics: metrics,
    activityMode: activityMode,
    distanceUnit: distanceUnit,
    prefersPace: prefersPace,
    exportedTo: exportedTo ?? this.exportedTo,
    clientRunId: clientRunId,
    trainingPlan: trainingPlan,
  );
}

/// A finished run started from a training plan step (§4.2, T8). Its tick
/// ([tickUid]) is already queued, counted whatever the verdict: the finish
/// screen says so, or asks about an out-of-tolerance run and takes it back
/// on "Don't count".
class TrainingPlanRunResult {
  final TrainingPlanSelection selection;
  final String tickUid;
  final ToleranceResult tolerance;

  /// The run, so "Count it" after "Don't count" ticks it again.
  final String clientRunId;

  const TrainingPlanRunResult({
    required this.selection,
    required this.tickUid,
    required this.tolerance,
    required this.clientRunId,
  });
}

class LiveRunPermissionDenied extends LiveRunState {
  final bool forever;

  const LiveRunPermissionDenied({required this.forever});
}

class LiveRunServiceDisabled extends LiveRunState {
  const LiveRunServiceDisabled();
}

/// Start refused (issue #277, P4): the run plan names a pace that isn't set
/// in Settings, or that it doesn't define. One message per missing pace.
class LiveRunPlanNotReady extends LiveRunState {
  final List<String> messages;

  const LiveRunPlanNotReady(this.messages);
}
