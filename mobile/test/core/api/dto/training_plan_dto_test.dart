import 'package:flutter_test/flutter_test.dart';
import 'package:simple_activity_tracker/core/api/dto/training_plan_dto.dart';
import 'package:simple_activity_tracker/domain/training_plans/training_plan.dart';
import 'package:simple_activity_tracker/domain/training_plans/training_plan_tolerance.dart';

import '../../../fakes/training_plans.dart';

void main() {
  test('reads a level 15 list: steps, run plans, the active attempt', () {
    final list = TrainingPlanListDto.fromJson(
      trainingPlansJson(
        completions: [completionJson(uid: 'c1', tolerance: 'too_short', ratio: 0.88)],
      ),
    );
    final plan = list.plans.first;
    expect(
      (plan.id, plan.name, plan.description, plan.totalRuns),
      ('tp-c25k', 'C25K', 'Couch to 5K', 5),
    );
    final week1 = plan.steps.first;
    expect(
      (week1.label, week1.repeats, week1.runPlanStatus, week1.runPlanName),
      ('Week 1', 2, RunPlanStatus.ok, 'C25K week 1'),
    );
    expect(week1.runPlan!.customSplits.length, 3);
    expect(week1.canStart, isTrue);
    expect(week1.runPlanSaveable, isTrue);
    final week2 = plan.steps.last;
    expect(
      (week2.runPlanStatus, week2.runPlan, week2.canStart),
      (RunPlanStatus.missing, null, false),
    );

    final attempt = plan.activeAttempt!;
    expect(
      (attempt.status, attempt.nextStepId, attempt.nextRepeat, attempt.done, attempt.total),
      (AttemptStatus.active, 'step-1', 2, 1, 5),
    );
    final tick = attempt.completions.single;
    expect(
      (tick.uid, tick.activityId, tick.tolerance, tick.toleranceRatio, tick.hasWarning),
      ('c1', 'act-1', ToleranceVerdict.tooShort, 0.88, true),
    );
    expect(list.plans.last.activeAttempt, isNull);
  });

  test('a level 16 template: read-only, with where it came from (#313)', () {
    final plans = TrainingPlanListDto.fromJson(trainingPlansWithTemplateJson()).plans;
    final template = plans.last;
    expect(
      (template.readOnly, template.sourceName, template.folderName),
      (true, 'Simple Activity Tracker templates', 'Couch to 5K'),
    );
    // Own plans, and every plan from a level 15 server, aren't templates.
    final own = plans.first;
    expect((own.readOnly, own.sourceName, own.folderName), (false, null, null));
    // Kept when an attempt is put on it.
    expect(template.withActiveAttempt(null).readOnly, isTrue);
  });

  test('unknown values fall back, and malformed entries are skipped', () {
    final json = trainingPlansJson(
      completions: [
        completionJson(uid: 'c1', tolerance: 'way_off'),
        {'uid': 'broken'},
      ],
    );
    final plans = json['training_plans'] as List;
    final steps = (plans.first as Map)['steps'] as List;
    (steps.first as Map)['split_config_status'] = 'quarantined';
    plans.add({'name': 'no id'});
    final list = TrainingPlanJson.listFromJson(json);
    expect(list.length, 2);
    expect(list.first.steps.first.runPlanStatus, RunPlanStatus.missing);
    final ticks = list.first.activeAttempt!.completions;
    expect(ticks.single.tolerance, isNull);
    expect(AttemptStatus.fromWire('paused'), AttemptStatus.abandoned);
  });

  test('requests: the whole step list, every field sent', () {
    const request = TrainingPlanSaveRequestDto(
      name: 'C25K',
      steps: [
        TrainingPlanStepRequestDto(
          id: 'step-1',
          splitConfigId: 'rp-w1',
          repeats: 3,
          label: 'Week 1',
        ),
        TrainingPlanStepRequestDto(splitConfigId: 'rp-w2', repeats: 2),
      ],
    );
    expect(request.toJson(), {
      'name': 'C25K',
      'description': null,
      'steps': [
        {'id': 'step-1', 'split_config_id': 'rp-w1', 'repeats': 3, 'label': 'Week 1'},
        {'split_config_id': 'rp-w2', 'repeats': 2, 'label': null},
      ],
    });
    final tick = TrainingPlanCompletionRequestDto(
      stepId: 'step-1',
      repeat: 2,
      completedAt: DateTime.utc(2026, 12, 14, 7, 30),
    );
    expect(tick.toJson(), {
      'step_id': 'step-1',
      'repeat': 2,
      'activity_id': null,
      'completed_at': '2026-12-14T07:30:00.000Z',
    });
  });
}
