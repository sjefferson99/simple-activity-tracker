/// Training plans (issue #312, docs/TRAINING-PLANS-PLAN.md): an ordered list
/// of run plans, each repeated a number of times, worked through until done.
///
/// Pure Dart. The models mirror what the server's `/training-plans` gives
/// (parsed in `core/api/dto/training_plan_dto.dart`); the progress rules
/// (§2.1) mirror `server/app/training_plans/service.py`, so ticks queued on
/// the phone (offline, §4.3) show as they will once the server has them.
library;

import '../tracking/split_plan.dart';
import 'training_plan_tolerance.dart';

/// Whether a step's run plan can be used (T3).
enum RunPlanStatus {
  ok,

  /// A template whose folder or repo is turned off: still runnable, shown
  /// so it can be swapped.
  hidden,

  /// Deleted. Also any value this app doesn't know.
  missing;

  static RunPlanStatus fromWire(Object? value) => switch (value) {
    'ok' => ok,
    'hidden' => hidden,
    _ => missing,
  };
}

class TrainingPlanStep {
  final String id;
  final String uid;
  final int position;
  final String? label;

  /// How many runs of the step, at least 1.
  final int repeats;

  /// The run plan (the `/split-configs` id), or null when it was deleted.
  final String? splitConfigId;
  final RunPlanStatus runPlanStatus;

  /// The run plan's name and content, for showing and starting it (also
  /// offline, from the cache). Null when missing.
  final String? runPlanName;
  final SplitPlan? runPlan;

  /// The run plan is a template from a split repo.
  final bool runPlanIsTemplate;

  /// The run plan can be saved over from the Splits screen (an own run
  /// plan, or a template the server lets the user change), with its folder
  /// and whether it's a modified template: what loading it remembers.
  final bool runPlanSaveable;
  final String? runPlanFolder;
  final bool runPlanModified;

  const TrainingPlanStep({
    required this.id,
    required this.uid,
    required this.position,
    required this.repeats,
    this.label,
    this.splitConfigId,
    this.runPlanStatus = RunPlanStatus.ok,
    this.runPlanName,
    this.runPlan,
    this.runPlanIsTemplate = false,
    this.runPlanSaveable = false,
    this.runPlanFolder,
    this.runPlanModified = false,
  });

  /// There's a run plan to start: ok or hidden.
  bool get canStart => runPlan != null && runPlanStatus != RunPlanStatus.missing;
}

class TrainingPlanCompletion {
  /// The server's id; null for a tick still queued on the phone.
  final String? id;

  /// Client-generated for ticks from the phone: the idempotency key.
  final String uid;
  final String stepId;

  /// Which run of the step, 1 to its repeats.
  final int repeat;

  /// Null: marked done with no activity, or its activity was deleted.
  final String? activityId;

  /// The local run this tick waits for, while its upload is queued.
  final String? clientRunId;
  final DateTime completedAt;

  /// Null when marked done.
  final ToleranceVerdict? tolerance;
  final double? toleranceRatio;

  /// False for an extra run (a run that already had a tick), a run past a
  /// lowered repeat count, or a removed step.
  final bool counted;

  /// Queued on the phone, not on the server yet.
  final bool pending;

  const TrainingPlanCompletion({
    required this.uid,
    required this.stepId,
    required this.repeat,
    required this.completedAt,
    this.id,
    this.activityId,
    this.clientRunId,
    this.tolerance,
    this.toleranceRatio,
    this.counted = true,
    this.pending = false,
  });

  bool get markedDone => activityId == null && clientRunId == null;

  /// "didn't match the plan" on a counted tick (T8).
  bool get hasWarning => counted && tolerance == ToleranceVerdict.tooShort;

  TrainingPlanCompletion withCounted(bool value) => TrainingPlanCompletion(
    id: id,
    uid: uid,
    stepId: stepId,
    repeat: repeat,
    completedAt: completedAt,
    activityId: activityId,
    clientRunId: clientRunId,
    tolerance: tolerance,
    toleranceRatio: toleranceRatio,
    counted: value,
    pending: pending,
  );
}

enum AttemptStatus {
  active,
  completed,
  abandoned;

  /// An unknown value reads as abandoned: nothing more is done with it.
  static AttemptStatus fromWire(Object? value) => switch (value) {
    'active' => active,
    'completed' => completed,
    _ => abandoned,
  };
}

class TrainingPlanAttempt {
  final String id;
  final String uid;
  final String trainingPlanId;
  final AttemptStatus status;
  final DateTime startedAt;
  final DateTime? endedAt;

  /// The first step with a run not done yet, and that run; null when every
  /// step is done.
  final String? nextStepId;
  final int? nextRepeat;

  /// Counted runs, and the sum of the steps' repeats ("7 of 27").
  final int done;
  final int total;

  /// Earliest first.
  final List<TrainingPlanCompletion> completions;

  const TrainingPlanAttempt({
    required this.id,
    required this.uid,
    required this.trainingPlanId,
    required this.status,
    required this.startedAt,
    this.endedAt,
    this.nextStepId,
    this.nextRepeat,
    this.done = 0,
    this.total = 0,
    this.completions = const [],
  });

  int get warnings => completions.where((c) => c.hasWarning).length;

  bool get hasPending => completions.any((c) => c.pending);

  /// The ticks on one run of a step, earliest (the counted one) first.
  List<TrainingPlanCompletion> ticksFor(String stepId, int repeat) => [
    for (final c in completions)
      if (c.stepId == stepId && c.repeat == repeat) c,
  ];

  TrainingPlanAttempt copyWith({
    AttemptStatus? status,
    DateTime? endedAt,
    bool clearEndedAt = false,
    String? nextStepId,
    int? nextRepeat,
    bool clearNext = false,
    int? done,
    int? total,
    List<TrainingPlanCompletion>? completions,
  }) => TrainingPlanAttempt(
    id: id,
    uid: uid,
    trainingPlanId: trainingPlanId,
    status: status ?? this.status,
    startedAt: startedAt,
    endedAt: clearEndedAt ? null : (endedAt ?? this.endedAt),
    nextStepId: clearNext ? null : (nextStepId ?? this.nextStepId),
    nextRepeat: clearNext ? null : (nextRepeat ?? this.nextRepeat),
    done: done ?? this.done,
    total: total ?? this.total,
    completions: completions ?? this.completions,
  );
}

class TrainingPlan {
  final String id;
  final String uid;
  final String name;
  final String? description;

  /// In order; removed steps aren't included.
  final List<TrainingPlanStep> steps;
  final TrainingPlanAttempt? activeAttempt;

  /// The active attempt's next step, or the first step when none is active.
  final String? nextStepId;

  /// A template from a library repo (issue #313, API level 16): started like
  /// any plan, but not edited or deleted; copy it to make your own. With the
  /// repo's name and the folder's, for showing where it came from.
  final bool readOnly;
  final String? sourceName;
  final String? folderName;

  const TrainingPlan({
    required this.id,
    required this.uid,
    required this.name,
    required this.steps,
    this.description,
    this.activeAttempt,
    this.nextStepId,
    this.readOnly = false,
    this.sourceName,
    this.folderName,
  });

  TrainingPlanStep? stepById(String? id) =>
      id == null ? null : steps.where((s) => s.id == id).firstOrNull;

  int get totalRuns => steps.fold(0, (sum, s) => sum + s.repeats);

  TrainingPlan withActiveAttempt(TrainingPlanAttempt? attempt) => TrainingPlan(
    id: id,
    uid: uid,
    name: name,
    description: description,
    steps: steps,
    activeAttempt: attempt,
    nextStepId: attempt != null ? attempt.nextStepId : nextStepId,
    readOnly: readOnly,
    sourceName: sourceName,
    folderName: folderName,
  );
}

// --- progress (§2.1) ---------------------------------------------------------

/// A plan's progress worked out from its steps and ticks, as the server does.
class AttemptProgress {
  final String? nextStepId;
  final int? nextRepeat;
  final int done;
  final int total;

  /// The ticks, earliest first, each with `counted` set.
  final List<TrainingPlanCompletion> completions;

  const AttemptProgress({
    required this.nextStepId,
    required this.nextRepeat,
    required this.done,
    required this.total,
    required this.completions,
  });

  /// Every run of every step done; a plan with no steps never finishes.
  bool finished(List<TrainingPlanStep> steps) => steps.isNotEmpty && nextStepId == null;
}

/// Earliest first: by when completed, ties in the order given.
List<TrainingPlanCompletion> _inOrder(List<TrainingPlanCompletion> completions) {
  final indexed = [for (var i = 0; i < completions.length; i++) (i, completions[i])];
  indexed.sort((a, b) {
    final byTime = a.$2.completedAt.compareTo(b.$2.completedAt);
    return byTime != 0 ? byTime : a.$1.compareTo(b.$1);
  });
  return [for (final (_, c) in indexed) c];
}

/// A run is done when it has a tick; its first tick counts and any more are
/// extra runs. Ticks on a removed step, or a run past the step's repeats,
/// don't count. The next step is the first with a run not done, and its
/// next run that step's first run not done.
AttemptProgress progressOf(List<TrainingPlanStep> steps, List<TrainingPlanCompletion> completions) {
  final ordered = _inOrder(completions);
  final repeatsOf = {for (final s in steps) s.id: s.repeats};
  final countedRuns = <(String, int)>{};
  final result = <TrainingPlanCompletion>[];
  for (final c in ordered) {
    final repeats = repeatsOf[c.stepId];
    final key = (c.stepId, c.repeat);
    final counts = repeats != null && c.repeat >= 1 && c.repeat <= repeats && countedRuns.add(key);
    result.add(c.withCounted(counts));
  }
  String? nextStepId;
  int? nextRepeat;
  for (final step in steps) {
    for (var run = 1; run <= step.repeats; run++) {
      if (!countedRuns.contains((step.id, run))) {
        nextStepId = step.id;
        nextRepeat = run;
        break;
      }
    }
    if (nextStepId != null) break;
  }
  return AttemptProgress(
    nextStepId: nextStepId,
    nextRepeat: nextRepeat,
    done: countedRuns.length,
    total: steps.fold(0, (sum, s) => sum + s.repeats),
    completions: result,
  );
}

/// The run a tick goes on when none is picked: the step's first run not
/// done, or its last run (an extra run) when they all are.
int defaultRepeat(TrainingPlanStep step, List<TrainingPlanCompletion> completions) {
  for (var run = 1; run <= step.repeats; run++) {
    if (!completions.any((c) => c.stepId == step.id && c.repeat == run)) return run;
  }
  return step.repeats;
}

/// "Week 2", or with no label "Step 3" by its place in the plan.
String stepTitle(TrainingPlanStep step, List<TrainingPlanStep> steps) {
  final label = step.label?.trim();
  if (label != null && label.isNotEmpty) return label;
  final index = steps.indexWhere((s) => s.id == step.id);
  return 'Step ${index < 0 ? step.position + 1 : index + 1}';
}

/// "Week 2, run 2 of 3"; just the step's title when it has one run.
String runTitle(TrainingPlanStep step, List<TrainingPlanStep> steps, int repeat) {
  final title = stepTitle(step, steps);
  return step.repeats == 1 ? title : '$title, run $repeat of ${step.repeats}';
}

// --- ticks queued on the phone (§4.3) ------------------------------------------

/// A tick or an uncheck waiting to be sent. Replayed in order; both are
/// idempotent by [uid] on the server.
sealed class PendingTick {
  final String uid;
  final String attemptId;
  final String trainingPlanId;

  const PendingTick({required this.uid, required this.attemptId, required this.trainingPlanId});

  Map<String, Object?> toJson();

  static PendingTick? fromJson(Object? json) {
    if (json is! Map) return null;
    final uid = json['uid'];
    final attemptId = json['attemptId'];
    final planId = json['trainingPlanId'];
    if (uid is! String || attemptId is! String || planId is! String) return null;
    switch (json['op']) {
      case 'put':
        final stepId = json['stepId'];
        final repeat = json['repeat'];
        final completedAt = DateTime.tryParse('${json['completedAt']}');
        if (stepId is! String || repeat is! int || completedAt == null) return null;
        final ratio = json['toleranceRatio'];
        return PendingTickPut(
          uid: uid,
          attemptId: attemptId,
          trainingPlanId: planId,
          stepId: stepId,
          repeat: repeat,
          completedAt: completedAt,
          activityId: json['activityId'] as String?,
          clientRunId: json['clientRunId'] as String?,
          tolerance: ToleranceVerdict.fromWire(json['tolerance']),
          toleranceRatio: ratio is num ? ratio.toDouble() : null,
        );
      case 'delete':
        return PendingTickDelete(uid: uid, attemptId: attemptId, trainingPlanId: planId);
    }
    return null;
  }
}

/// Tick a run: from an activity on the server ([activityId]), from a run on
/// this phone that may not have uploaded yet ([clientRunId]), or marked done
/// (neither).
class PendingTickPut extends PendingTick {
  final String stepId;
  final int repeat;
  final DateTime completedAt;
  final String? activityId;
  final String? clientRunId;

  /// The phone's own verdict, shown until the server's arrives.
  final ToleranceVerdict? tolerance;
  final double? toleranceRatio;

  const PendingTickPut({
    required super.uid,
    required super.attemptId,
    required super.trainingPlanId,
    required this.stepId,
    required this.repeat,
    required this.completedAt,
    this.activityId,
    this.clientRunId,
    this.tolerance,
    this.toleranceRatio,
  });

  TrainingPlanCompletion toCompletion() => TrainingPlanCompletion(
    uid: uid,
    stepId: stepId,
    repeat: repeat,
    completedAt: completedAt,
    activityId: activityId,
    clientRunId: clientRunId,
    tolerance: tolerance,
    toleranceRatio: toleranceRatio,
    pending: true,
  );

  @override
  Map<String, Object?> toJson() => {
    'op': 'put',
    'uid': uid,
    'attemptId': attemptId,
    'trainingPlanId': trainingPlanId,
    'stepId': stepId,
    'repeat': repeat,
    'completedAt': completedAt.toUtc().toIso8601String(),
    'activityId': activityId,
    'clientRunId': clientRunId,
    'tolerance': tolerance?.wireName,
    'toleranceRatio': toleranceRatio,
  };
}

/// Uncheck a tick.
class PendingTickDelete extends PendingTick {
  const PendingTickDelete({
    required super.uid,
    required super.attemptId,
    required super.trainingPlanId,
  });

  @override
  Map<String, Object?> toJson() => {
    'op': 'delete',
    'uid': uid,
    'attemptId': attemptId,
    'trainingPlanId': trainingPlanId,
  };
}

/// [attempt] as it will be once [pending] (in queue order) reaches the
/// server: queued ticks added, queued unchecks removed, progress and status
/// worked out again (§2.1). Ticks for other attempts are ignored.
TrainingPlanAttempt withPendingTicks(
  TrainingPlanAttempt attempt,
  List<TrainingPlanStep> steps,
  List<PendingTick> pending,
) {
  final mine = pending.where((p) => p.attemptId == attempt.id).toList();
  if (mine.isEmpty) return attempt;
  final completions = [...attempt.completions];
  for (final op in mine) {
    switch (op) {
      case PendingTickPut():
        if (!completions.any((c) => c.uid == op.uid)) completions.add(op.toCompletion());
      case PendingTickDelete():
        completions.removeWhere((c) => c.uid == op.uid);
    }
  }
  final progress = progressOf(steps, completions);
  var status = attempt.status;
  DateTime? endedAt = attempt.endedAt;
  if (status == AttemptStatus.active && progress.finished(steps)) {
    status = AttemptStatus.completed;
    endedAt = DateTime.now().toUtc();
  } else if (status == AttemptStatus.completed && !progress.finished(steps)) {
    status = AttemptStatus.active;
    endedAt = null;
  }
  return TrainingPlanAttempt(
    id: attempt.id,
    uid: attempt.uid,
    trainingPlanId: attempt.trainingPlanId,
    status: status,
    startedAt: attempt.startedAt,
    endedAt: endedAt,
    nextStepId: progress.nextStepId,
    nextRepeat: progress.nextRepeat,
    done: progress.done,
    total: progress.total,
    completions: progress.completions,
  );
}
