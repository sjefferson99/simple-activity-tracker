import '../../../domain/training_plans/training_plan.dart';
import '../../../domain/training_plans/training_plan_tolerance.dart';
import '../tolerant_json.dart';
import 'split_config_dto.dart';

/// Training plans on the wire (issue #312, API level 15; server schemas
/// `TrainingPlanOut` and friends). Read tolerantly, as every response newer
/// than level 0 must be: an entry missing what it can't do without is
/// skipped rather than failing the whole list, and unknown values fall back
/// (docs/VERSIONING.md §3.3).
abstract final class TrainingPlanJson {
  /// `GET /training-plans`. Malformed plans are left out.
  static List<TrainingPlan> listFromJson(Map<String, dynamic> json) => [
    for (final item in readMapList(json, 'training_plans')) ?planFromJson(item),
  ];

  static TrainingPlan? planFromJson(Map<String, dynamic> json) {
    final id = readString(json, 'id');
    final name = readString(json, 'name');
    if (id == null || name == null) return null;
    final steps = [for (final s in readMapList(json, 'steps')) ?stepFromJson(s)];
    final attemptJson = readMap(json, 'active_attempt');
    final attempt = attemptJson == null ? null : attemptFromJson(attemptJson);
    return TrainingPlan(
      id: id,
      uid: readString(json, 'uid') ?? id,
      name: name,
      description: readString(json, 'description'),
      steps: steps,
      activeAttempt: attempt?.status == AttemptStatus.active ? attempt : null,
      nextStepId: readString(json, 'next_step_id'),
      // Level 16 (#313); absent from older servers, where nothing is a
      // template.
      readOnly: json['read_only'] == true,
      sourceName: readString(readMap(json, 'source'), 'name'),
      folderName: _nonBlank(readString(json, 'folder_name')),
    );
  }

  static TrainingPlanStep? stepFromJson(Map<String, dynamic> json) {
    final id = readString(json, 'id');
    if (id == null) return null;
    SplitConfigDto? config;
    final configJson = readMap(json, 'split_config');
    if (configJson != null) {
      try {
        config = SplitConfigDto.fromJson(configJson);
      } on Object {
        // A run plan this app can't read is shown as missing.
        config = null;
      }
    }
    final status = config == null
        ? RunPlanStatus.missing
        : RunPlanStatus.fromWire(json['split_config_status']);
    return TrainingPlanStep(
      id: id,
      uid: readString(json, 'uid') ?? id,
      position: readInt(json, 'position') ?? 0,
      label: _nonBlank(readString(json, 'label')),
      repeats: (readInt(json, 'repeats') ?? 1).clamp(1, 1000),
      splitConfigId: readString(json, 'split_config_id'),
      runPlanStatus: status,
      runPlanName: config?.name,
      runPlan: config?.plan,
      runPlanIsTemplate: config?.isTemplate ?? false,
      runPlanSaveable: config != null && (!config.readOnly || config.customisable),
      runPlanFolder: config?.folderName,
      runPlanModified: config?.modified ?? false,
    );
  }

  static TrainingPlanAttempt? attemptFromJson(Map<String, dynamic> json) {
    final id = readString(json, 'id');
    final planId = readString(json, 'training_plan_id');
    final startedAt = _date(json, 'started_at');
    if (id == null || planId == null || startedAt == null) return null;
    return TrainingPlanAttempt(
      id: id,
      uid: readString(json, 'uid') ?? id,
      trainingPlanId: planId,
      status: AttemptStatus.fromWire(json['status']),
      startedAt: startedAt,
      endedAt: _date(json, 'ended_at'),
      nextStepId: readString(json, 'next_step_id'),
      nextRepeat: readInt(json, 'next_repeat'),
      done: readInt(json, 'done') ?? 0,
      total: readInt(json, 'total') ?? 0,
      completions: [for (final c in readMapList(json, 'completions')) ?completionFromJson(c)],
    );
  }

  static TrainingPlanCompletion? completionFromJson(Map<String, dynamic> json) {
    final uid = readString(json, 'uid');
    final stepId = readString(json, 'step_id');
    final completedAt = _date(json, 'completed_at');
    if (uid == null || stepId == null || completedAt == null) return null;
    return TrainingPlanCompletion(
      id: readString(json, 'id'),
      uid: uid,
      stepId: stepId,
      repeat: readInt(json, 'repeat') ?? 1,
      activityId: readString(json, 'activity_id'),
      completedAt: completedAt,
      tolerance: ToleranceVerdict.fromWire(json['tolerance']),
      toleranceRatio: readDouble(readMap(json, 'tolerance_detail'), 'ratio'),
      counted: json['counted'] != false,
    );
  }

  /// `GET /training-plans/{id}/attempts`, newest first.
  static List<TrainingPlanAttempt> attemptsFromJson(Map<String, dynamic> json) => [
    for (final item in readMapList(json, 'attempts')) ?attemptFromJson(item),
  ];

  /// `POST /training-plan-attempts/{id}/tolerance-check`.
  static TrainingPlanToleranceCheckDto toleranceCheckFromJson(Map<String, dynamic> json) {
    final detail = readMap(json, 'detail');
    return TrainingPlanToleranceCheckDto(
      verdict: ToleranceVerdict.fromWire(json['verdict']),
      ratio: readDouble(detail, 'ratio'),
      message: readString(json, 'message') ?? '',
    );
  }

  static DateTime? _date(Map<String, dynamic> json, String key) {
    final value = readString(json, key);
    return value == null ? null : DateTime.tryParse(value);
  }

  static String? _nonBlank(String? value) =>
      value == null || value.trim().isEmpty ? null : value.trim();
}

/// `GET /training-plans`, parsed, and the response as it came, which the
/// phone keeps for offline use (§4.3) and parses again with [fromCache].
class TrainingPlanListDto {
  final List<TrainingPlan> plans;
  final Map<String, dynamic> raw;

  const TrainingPlanListDto({required this.plans, required this.raw});

  factory TrainingPlanListDto.fromJson(Map<String, dynamic> json) =>
      TrainingPlanListDto(plans: TrainingPlanJson.listFromJson(json), raw: json);

  static TrainingPlanListDto fromCache(Map<String, dynamic> json) =>
      TrainingPlanListDto.fromJson(json);
}

/// Whether an activity matches a step (T9), before assigning it.
class TrainingPlanToleranceCheckDto {
  /// Null for a verdict this app doesn't know.
  final ToleranceVerdict? verdict;
  final double? ratio;

  /// The server's wording, e.g. "didn't match the plan (12% short)".
  final String message;

  const TrainingPlanToleranceCheckDto({required this.verdict, this.ratio, this.message = ''});
}

/// One step as the editor sends the whole list: [id] of an existing step
/// (keeps its ticks), or none for a new one.
class TrainingPlanStepRequestDto {
  final String? id;
  final String? splitConfigId;
  final int repeats;
  final String? label;

  const TrainingPlanStepRequestDto({
    required this.repeats,
    this.id,
    this.splitConfigId,
    this.label,
  });

  // Every field is sent: one left out is cleared (§3.5).
  Map<String, Object?> toJson() => {
    'id': ?id,
    'split_config_id': splitConfigId,
    'repeats': repeats,
    'label': label,
  };
}

/// Create (`POST`) or the whole of an edit (`PATCH`): name, description and
/// the step list in order.
class TrainingPlanSaveRequestDto {
  final String name;
  final String? description;
  final List<TrainingPlanStepRequestDto> steps;

  const TrainingPlanSaveRequestDto({required this.name, required this.steps, this.description});

  Map<String, Object?> toJson() => {
    'name': name,
    'description': description,
    'steps': [for (final s in steps) s.toJson()],
  };
}

/// Ticking one run of a step (`PUT .../completions/{uid}`).
class TrainingPlanCompletionRequestDto {
  final String stepId;
  final int? repeat;

  /// Null: marked done with no activity.
  final String? activityId;
  final DateTime? completedAt;

  const TrainingPlanCompletionRequestDto({
    required this.stepId,
    this.repeat,
    this.activityId,
    this.completedAt,
  });

  Map<String, Object?> toJson() => {
    'step_id': stepId,
    'repeat': ?repeat,
    'activity_id': activityId,
    'completed_at': ?completedAt?.toUtc().toIso8601String(),
  };
}
