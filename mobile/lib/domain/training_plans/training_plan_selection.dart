import '../tracking/split_plan.dart';

/// The training plan run the next activity is for (§4.2): picked on a
/// training plan's screen, which loads the step's run plan. Kept on the phone
/// until a run starts with it, or the run plan is changed (then it no longer
/// applies: [appliesTo] is false).
///
/// Pure Dart; persisted as local JSON, never sent as is.
class TrainingPlanSelection {
  final String trainingPlanId;
  final String trainingPlanName;
  final String attemptId;
  final String stepId;

  /// Which run of the step, 1 to [repeats].
  final int repeat;
  final int repeats;

  /// "Week 2, run 2 of 3".
  final String runTitle;

  /// The step's run plan as loaded, to tell whether it's still the one set.
  final SplitPlan runPlan;

  const TrainingPlanSelection({
    required this.trainingPlanId,
    required this.trainingPlanName,
    required this.attemptId,
    required this.stepId,
    required this.repeat,
    required this.repeats,
    required this.runTitle,
    required this.runPlan,
  });

  /// Still the run plan set for the next activity. Changing it afterwards
  /// (another run plan, or an edit) means the run isn't the step's any more.
  bool appliesTo(SplitPlan current) => current == runPlan;

  /// "C25K · Week 2, run 2 of 3".
  String get label => '$trainingPlanName · $runTitle';

  Map<String, Object?> toJson() => {
    'trainingPlanId': trainingPlanId,
    'trainingPlanName': trainingPlanName,
    'attemptId': attemptId,
    'stepId': stepId,
    'repeat': repeat,
    'repeats': repeats,
    'runTitle': runTitle,
    'runPlan': runPlan.toJson(),
  };

  static TrainingPlanSelection? fromJson(Object? json) {
    if (json is! Map) return null;
    final planJson = json['runPlan'];
    final runPlan = planJson is Map
        ? SplitPlan.fromJson(Map<String, Object?>.from(planJson))
        : null;
    final values = (
      json['trainingPlanId'],
      json['trainingPlanName'],
      json['attemptId'],
      json['stepId'],
      json['repeat'],
      json['repeats'],
      json['runTitle'],
    );
    if (values
        case (
          final String planId,
          final String planName,
          final String attemptId,
          final String stepId,
          final int repeat,
          final int repeats,
          final String runTitle,
        )
        when runPlan != null) {
      return TrainingPlanSelection(
        trainingPlanId: planId,
        trainingPlanName: planName,
        attemptId: attemptId,
        stepId: stepId,
        repeat: repeat,
        repeats: repeats,
        runTitle: runTitle,
        runPlan: runPlan,
      );
    }
    return null;
  }
}
