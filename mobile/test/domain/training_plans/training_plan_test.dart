import 'package:flutter_test/flutter_test.dart';
import 'package:simple_activity_tracker/domain/tracking/split_plan.dart';
import 'package:simple_activity_tracker/domain/tracking/split_preference.dart';
import 'package:simple_activity_tracker/domain/training_plans/training_plan.dart';
import 'package:simple_activity_tracker/domain/training_plans/training_plan_selection.dart';
import 'package:simple_activity_tracker/domain/training_plans/training_plan_tolerance.dart';

const _week1 = TrainingPlanStep(id: 's1', uid: 's1', position: 0, repeats: 2, label: 'Week 1');
const _week2 = TrainingPlanStep(id: 's2', uid: 's2', position: 1, repeats: 3);
const _steps = [_week1, _week2];

TrainingPlanCompletion _tick(String uid, String step, int repeat, int day) =>
    TrainingPlanCompletion(
      uid: uid,
      stepId: step,
      repeat: repeat,
      completedAt: DateTime.utc(2026, 12, day),
    );

TrainingPlanAttempt _attempt(List<TrainingPlanCompletion> completions, {AttemptStatus? status}) =>
    TrainingPlanAttempt(
      id: 'a1',
      uid: 'a1',
      trainingPlanId: 'tp',
      status: status ?? AttemptStatus.active,
      startedAt: DateTime.utc(2026, 12, 1),
      completions: completions,
    );

PendingTickPut _put(String uid, String step, int repeat, {int day = 20}) => PendingTickPut(
  uid: uid,
  attemptId: 'a1',
  trainingPlanId: 'tp',
  stepId: step,
  repeat: repeat,
  completedAt: DateTime.utc(2026, 12, day),
);

void main() {
  group('progressOf (§2.1)', () {
    test('nothing done: the first run of the first step is next', () {
      final p = progressOf(_steps, const []);
      expect((p.nextStepId, p.nextRepeat, p.done, p.total), ('s1', 1, 0, 5));
      expect(p.finished(_steps), isFalse);
    });

    test('runs can be ticked in any order; the first not done is next', () {
      final p = progressOf(_steps, [_tick('x', 's1', 2, 3), _tick('y', 's2', 1, 4)]);
      expect((p.nextStepId, p.nextRepeat, p.done), ('s1', 1, 2));
    });

    test('a second tick on a run is an extra run: kept, not counted', () {
      final p = progressOf(_steps, [_tick('late', 's1', 1, 9), _tick('early', 's1', 1, 2)]);
      expect(p.done, 1);
      final counted = {for (final c in p.completions) c.uid: c.counted};
      expect(counted, {'early': true, 'late': false});
    });

    test('ticks on a removed step or past the repeats do not count', () {
      final p = progressOf(_steps, [_tick('gone', 'removed', 1, 2), _tick('past', 's1', 3, 2)]);
      expect(p.done, 0);
      expect(p.completions.every((c) => !c.counted), isTrue);
    });

    test('every run done: finished, no next', () {
      final p = progressOf(_steps, [
        for (var r = 1; r <= 2; r++) _tick('a$r', 's1', r, r),
        for (var r = 1; r <= 3; r++) _tick('b$r', 's2', r, 5 + r),
      ]);
      expect((p.nextStepId, p.nextRepeat, p.done), (null, null, 5));
      expect(p.finished(_steps), isTrue);
    });

    test('a plan with no steps never finishes', () {
      expect(progressOf(const [], const []).finished(const []), isFalse);
    });
  });

  test('defaultRepeat: first run not done, else the last as an extra run', () {
    expect(defaultRepeat(_week1, const []), 1);
    expect(defaultRepeat(_week1, [_tick('x', 's1', 1, 1)]), 2);
    expect(defaultRepeat(_week1, [_tick('x', 's1', 1, 1), _tick('y', 's1', 2, 1)]), 2);
  });

  test('titles: the label, else the step number; runs only when repeated', () {
    expect(runTitle(_week1, _steps, 2), 'Week 1, run 2 of 2');
    expect(stepTitle(_week2, _steps), 'Step 2');
    const single = TrainingPlanStep(id: 's3', uid: 's3', position: 2, repeats: 1, label: 'Race');
    expect(runTitle(single, [..._steps, single], 1), 'Race');
  });

  group('withPendingTicks: queued ticks show as they will be', () {
    test('a queued tick counts and moves the next run on', () {
      final a = withPendingTicks(_attempt(const []), _steps, [_put('q', 's1', 1)]);
      expect((a.nextStepId, a.nextRepeat, a.done), ('s1', 2, 1));
      expect(a.completions.single.pending, isTrue);
      expect(a.hasPending, isTrue);
    });

    test('a queued uncheck takes a server tick away', () {
      final a = withPendingTicks(_attempt([_tick('x', 's1', 1, 2)]), _steps, const [
        PendingTickDelete(uid: 'x', attemptId: 'a1', trainingPlanId: 'tp'),
      ]);
      expect(a.done, 0);
      expect(a.completions, isEmpty);
    });

    test('the last run completes the attempt; an uncheck reopens it', () {
      final allButOne = [
        _tick('a1', 's1', 1, 1),
        _tick('a2', 's1', 2, 2),
        _tick('b1', 's2', 1, 3),
        _tick('b2', 's2', 2, 4),
      ];
      final done = withPendingTicks(_attempt(allButOne), _steps, [_put('q', 's2', 3)]);
      expect(done.status, AttemptStatus.completed);
      final reopened = withPendingTicks(
        _attempt([...allButOne, _tick('b3', 's2', 3, 5)], status: AttemptStatus.completed),
        _steps,
        const [PendingTickDelete(uid: 'b3', attemptId: 'a1', trainingPlanId: 'tp')],
      );
      expect(reopened.status, AttemptStatus.active);
    });

    test("another attempt's queue is left alone", () {
      final attempt = _attempt(const []);
      final other = PendingTickPut(
        uid: 'q',
        attemptId: 'other',
        trainingPlanId: 'tp',
        stepId: 's1',
        repeat: 1,
        completedAt: DateTime.utc(2026),
      );
      expect(identical(withPendingTicks(attempt, _steps, [other]), attempt), isTrue);
    });
  });

  test('queued ticks survive a round trip through local storage', () {
    final put = PendingTickPut(
      uid: 'u',
      attemptId: 'a1',
      trainingPlanId: 'tp',
      stepId: 's1',
      repeat: 2,
      completedAt: DateTime.utc(2026, 12, 14, 7),
      clientRunId: 'run-1',
      tolerance: ToleranceVerdict.tooShort,
      toleranceRatio: 0.9,
    );
    final back = PendingTick.fromJson(put.toJson())! as PendingTickPut;
    expect(
      (back.uid, back.stepId, back.repeat, back.completedAt, back.clientRunId, back.tolerance),
      ('u', 's1', 2, put.completedAt, 'run-1', ToleranceVerdict.tooShort),
    );
    expect(back.toleranceRatio, 0.9);
    const delete = PendingTickDelete(uid: 'u', attemptId: 'a1', trainingPlanId: 'tp');
    expect(PendingTick.fromJson(delete.toJson()), isA<PendingTickDelete>());
    expect(PendingTick.fromJson({'op': 'mystery'}), isNull);
  });

  group('TrainingPlanSelection', () {
    final runPlan = SplitPlan(
      base: SplitPreference.defaultPreference,
      customSplits: const [PlannedSplit(size: 60), PlannedSplit(size: 90)],
    );
    final selection = TrainingPlanSelection(
      trainingPlanId: 'tp',
      trainingPlanName: 'C25K',
      attemptId: 'a1',
      stepId: 's1',
      repeat: 2,
      repeats: 3,
      runTitle: 'Week 2, run 2 of 3',
      runPlan: runPlan,
    );

    test('applies only while its run plan is the one set', () {
      expect(selection.appliesTo(runPlan), isTrue);
      expect(selection.appliesTo(SplitPlan.defaultPlan), isFalse);
      expect(selection.label, 'C25K · Week 2, run 2 of 3');
    });

    test('round trips through local storage', () {
      final back = TrainingPlanSelection.fromJson(selection.toJson())!;
      expect(
        (back.attemptId, back.stepId, back.repeat, back.runTitle),
        ('a1', 's1', 2, 'Week 2, run 2 of 3'),
      );
      expect(back.appliesTo(runPlan), isTrue);
      expect(TrainingPlanSelection.fromJson({'stepId': 's1'}), isNull);
    });
  });
}
