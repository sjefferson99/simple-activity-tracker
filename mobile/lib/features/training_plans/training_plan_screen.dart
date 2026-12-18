import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../../core/training_plans/training_plan_selection_controller.dart';
import '../../core/training_plans/training_plan_service.dart';
import '../../core/units/units.dart';
import '../../domain/training_plans/training_plan.dart';
import '../../domain/training_plans/training_plan_tolerance.dart';
import 'assign_activity_sheet.dart';
import 'training_plan_editor_screen.dart';
import 'training_plans_providers.dart';
import 'training_plans_screen.dart';

/// One training plan (issue #312, §4.1): its steps and their runs, ticked
/// off for the attempt in progress. Tap a run to start it, mark it done,
/// assign an activity or uncheck a tick. Ticks and unchecks work offline;
/// starting, abandoning, assigning and editing need the server.
class TrainingPlanScreen extends ConsumerWidget {
  final String planId;

  const TrainingPlanScreen({super.key, required this.planId});

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final snapshot = ref.watch(trainingPlansProvider);
    final data = snapshot.value;
    final plan = data?.planById(planId);
    return Scaffold(
      appBar: AppBar(
        title: Text(plan?.name ?? 'Training plan'),
        actions: [if (plan != null) _Menu(plan: plan)],
      ),
      body: switch ((data, plan)) {
        (null, _) when snapshot.isLoading => const Center(child: CircularProgressIndicator()),
        (_, null) => const Center(child: Text('This training plan is no longer there.')),
        (final data?, final plan?) => RefreshIndicator(
          onRefresh: ref.read(trainingPlansProvider.notifier).refresh,
          child: ListView(
            padding: const EdgeInsets.fromLTRB(16, 8, 16, 32),
            children: [
              TrainingPlanNotices(snapshot: data),
              if (plan.readOnly) _TemplateNote(plan: plan),
              if (plan.description != null)
                Padding(padding: const EdgeInsets.only(bottom: 12), child: Text(plan.description!)),
              _Header(plan: plan),
              const SizedBox(height: 8),
              for (final step in plan.steps) _StepSection(plan: plan, step: step),
            ],
          ),
        ),
        _ => const SizedBox.shrink(),
      },
    );
  }
}

/// Where a template came from, and that it's changed by copying (#313).
class _TemplateNote extends StatelessWidget {
  final TrainingPlan plan;

  const _TemplateNote({required this.plan});

  @override
  Widget build(BuildContext context) {
    final from = [?plan.folderName, if (plan.sourceName != null) 'from ${plan.sourceName}'];
    return Padding(
      padding: const EdgeInsets.only(bottom: 12),
      child: Text(
        'Template${from.isEmpty ? '' : ': ${from.join(', ')}'}. Templates can\'t be changed '
        'here: copy one (menu) to make your own. Your progress is kept either way.',
        style: Theme.of(context).textTheme.bodySmall,
      ),
    );
  }
}

class _Header extends ConsumerWidget {
  final TrainingPlan plan;

  const _Header({required this.plan});

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final attempt = plan.activeAttempt;
    if (attempt == null) {
      return Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          Text(
            plan.steps.isEmpty
                ? 'Add steps to this training plan to start it.'
                : 'Not started. Starting it keeps track of each run as you do it.',
          ),
          const SizedBox(height: 8),
          FilledButton(
            onPressed: plan.steps.isEmpty
                ? null
                : () => runTrainingPlanAction(
                    context,
                    () => ref.read(trainingPlanServiceProvider).start(plan.id),
                    done: 'Started ${plan.name}',
                  ),
            child: const Text('Start training plan'),
          ),
        ],
      );
    }
    final next = plan.stepById(attempt.nextStepId);
    final nextRepeat = attempt.nextRepeat;
    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        Text(
          '${attempt.done} of ${attempt.total} runs done · started '
          '${formatShortDate(attempt.startedAt.toLocal())}',
        ),
        const SizedBox(height: 6),
        LinearProgressIndicator(value: attempt.total == 0 ? 0 : attempt.done / attempt.total),
        if (attempt.status == AttemptStatus.completed) ...[
          const SizedBox(height: 8),
          const Text('Every run is done: this training plan is complete.'),
        ],
        if (next != null && nextRepeat != null) ...[
          const SizedBox(height: 12),
          FilledButton.icon(
            onPressed: next.canStart
                ? () => _startRun(context, ref, plan, attempt, next, nextRepeat)
                : null,
            icon: const Icon(Icons.directions_run),
            label: Text('Start next run: ${runTitle(next, plan.steps, nextRepeat)}'),
          ),
        ],
      ],
    );
  }
}

Future<void> _startRun(
  BuildContext context,
  WidgetRef ref,
  TrainingPlan plan,
  TrainingPlanAttempt attempt,
  TrainingPlanStep step,
  int repeat,
) async {
  final selection = await selectTrainingPlanRun(
    ref,
    plan: plan,
    attempt: attempt,
    step: step,
    repeat: repeat,
  );
  if (selection == null || !context.mounted) return;
  Navigator.of(context).popUntil((route) => route.isFirst);
  ScaffoldMessenger.of(context).showSnackBar(
    SnackBar(content: Text('Ready for ${selection.label}. Press Start when you are.')),
  );
}

class _StepSection extends ConsumerWidget {
  final TrainingPlan plan;
  final TrainingPlanStep step;

  const _StepSection({required this.plan, required this.step});

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final theme = Theme.of(context);
    final attempt = plan.activeAttempt;
    final runPlan = switch (step.runPlanStatus) {
      RunPlanStatus.missing => 'run plan missing',
      RunPlanStatus.hidden => '${step.runPlanName ?? 'run plan'} (hidden)',
      RunPlanStatus.ok => step.runPlanName ?? 'run plan',
    };
    return Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        Padding(
          padding: const EdgeInsets.only(top: 12),
          child: Text(stepTitle(step, plan.steps), style: theme.textTheme.titleMedium),
        ),
        Text(
          '$runPlan · ${step.repeats} run${step.repeats == 1 ? '' : 's'}',
          style: theme.textTheme.bodySmall?.copyWith(
            color: step.runPlanStatus == RunPlanStatus.ok ? null : theme.colorScheme.error,
          ),
        ),
        if (attempt != null)
          for (var run = 1; run <= step.repeats; run++)
            _RunTile(plan: plan, attempt: attempt, step: step, repeat: run),
      ],
    );
  }
}

class _RunTile extends ConsumerWidget {
  final TrainingPlan plan;
  final TrainingPlanAttempt attempt;
  final TrainingPlanStep step;
  final int repeat;

  const _RunTile({
    required this.plan,
    required this.attempt,
    required this.step,
    required this.repeat,
  });

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final theme = Theme.of(context);
    final ticks = attempt.ticksFor(step.id, repeat);
    final counted = ticks.where((t) => t.counted).firstOrNull;
    final isNext = attempt.nextStepId == step.id && attempt.nextRepeat == repeat;
    final icon = counted == null
        ? Icon(Icons.radio_button_unchecked, color: isNext ? theme.colorScheme.primary : null)
        : counted.hasWarning
        ? Icon(Icons.warning_amber, color: theme.colorScheme.error)
        : Icon(Icons.check_circle, color: theme.colorScheme.primary);
    final lines = [
      if (counted != null) describeTick(counted),
      if (ticks.length > 1) '+${ticks.length - 1} extra run${ticks.length == 2 ? '' : 's'}',
      if (counted == null && isNext) 'Next',
    ];
    return ListTile(
      contentPadding: EdgeInsets.zero,
      dense: true,
      leading: icon,
      title: Text(
        'Run $repeat',
        style: isNext ? const TextStyle(fontWeight: FontWeight.bold) : null,
      ),
      subtitle: lines.isEmpty ? null : Text(lines.join(' · ')),
      trailing: const Icon(Icons.more_vert),
      onTap: () => _actions(context, ref, ticks),
    );
  }

  Future<void> _actions(
    BuildContext context,
    WidgetRef ref,
    List<TrainingPlanCompletion> ticks,
  ) async {
    final service = ref.read(trainingPlanServiceProvider);
    final title = runTitle(step, plan.steps, repeat);
    final done = ticks.isNotEmpty;
    await showModalBottomSheet<void>(
      context: context,
      showDragHandle: true,
      builder: (sheet) => SafeArea(
        child: ListView(
          shrinkWrap: true,
          children: [
            ListTile(title: Text(title, style: Theme.of(sheet).textTheme.titleMedium)),
            ListTile(
              leading: const Icon(Icons.directions_run),
              title: const Text('Start this run'),
              subtitle: step.canStart ? null : const Text('Its run plan is missing'),
              enabled: step.canStart,
              onTap: () {
                Navigator.pop(sheet);
                _startRun(context, ref, plan, attempt, step, repeat);
              },
            ),
            ListTile(
              leading: const Icon(Icons.check),
              title: const Text('Mark done'),
              subtitle: Text(
                done
                    ? 'Already done: this adds an extra run, which doesn\'t count again'
                    : 'A run you didn\'t track in this app',
              ),
              onTap: () {
                Navigator.pop(sheet);
                service.tick(
                  trainingPlanId: plan.id,
                  attemptId: attempt.id,
                  stepId: step.id,
                  repeat: repeat,
                );
              },
            ),
            ListTile(
              leading: const Icon(Icons.link),
              title: const Text('Assign an activity'),
              subtitle: done ? const Text('Already done: it would be an extra run') : null,
              onTap: () {
                Navigator.pop(sheet);
                showAssignActivitySheet(
                  context,
                  plan: plan,
                  attempt: attempt,
                  step: step,
                  repeat: repeat,
                );
              },
            ),
            for (final tick in ticks)
              ListTile(
                leading: Icon(Icons.close, color: Theme.of(sheet).colorScheme.error),
                title: Text(tick.markedDone ? 'Uncheck' : 'Unlink the activity'),
                subtitle: Text(describeTick(tick)),
                onTap: () {
                  Navigator.pop(sheet);
                  service.uncheck(trainingPlanId: plan.id, attemptId: attempt.id, uid: tick.uid);
                },
              ),
          ],
        ),
      ),
    );
  }
}

/// "Activity, 14 Dec · didn't match the plan (12% short)", "Marked done,
/// 14 Dec", with "not sent yet" while queued.
String describeTick(TrainingPlanCompletion tick) {
  final date = formatShortDate(tick.completedAt.toLocal());
  final what = tick.markedDone ? 'Marked done, $date' : 'Activity, $date';
  final verdict = describeTolerance(tick.tolerance, tick.toleranceRatio);
  return [
    what,
    if (verdict.isNotEmpty && tick.tolerance != ToleranceVerdict.noCheck) verdict,
    if (tick.pending) 'not sent yet',
  ].join(' · ');
}

enum _MenuAction { edit, copy, history, abandon, delete }

class _Menu extends ConsumerWidget {
  final TrainingPlan plan;

  const _Menu({required this.plan});

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final attempt = plan.activeAttempt;
    return PopupMenuButton<_MenuAction>(
      onSelected: (action) => switch (action) {
        _MenuAction.edit => Navigator.of(
          context,
        ).push(MaterialPageRoute(builder: (_) => TrainingPlanEditorScreen(plan: plan))),
        _MenuAction.copy => _copy(context, ref),
        _MenuAction.history => _showHistory(context, ref),
        _MenuAction.abandon => _abandon(context, ref, attempt!),
        _MenuAction.delete => _delete(context, ref),
      },
      itemBuilder: (_) => [
        // A template (#313) is copied to change it, and hidden (not
        // deleted) from the library.
        if (plan.readOnly)
          const PopupMenuItem(value: _MenuAction.copy, child: Text('Copy to edit'))
        else
          const PopupMenuItem(value: _MenuAction.edit, child: Text('Edit')),
        const PopupMenuItem(value: _MenuAction.history, child: Text('Previous attempts')),
        if (attempt != null)
          const PopupMenuItem(value: _MenuAction.abandon, child: Text('Abandon this attempt')),
        if (!plan.readOnly)
          const PopupMenuItem(value: _MenuAction.delete, child: Text('Delete training plan')),
      ],
    );
  }

  Future<void> _abandon(BuildContext context, WidgetRef ref, TrainingPlanAttempt attempt) async {
    final ok = await _confirm(
      context,
      title: 'Abandon this attempt?',
      body: 'Its ticks are kept as history. You can start the training plan again afterwards.',
      action: 'Abandon',
    );
    if (!ok || !context.mounted) return;
    final abandoned = await runTrainingPlanAction(
      context,
      () => ref.read(trainingPlanServiceProvider).abandon(attempt.id),
      done: 'Attempt abandoned',
    );
    final selection = ref.read(trainingPlanSelectionProvider);
    if (abandoned && selection?.attemptId == attempt.id) {
      await ref.read(trainingPlanSelectionProvider.notifier).clear();
    }
  }

  /// Makes an own copy and opens it in the editor.
  Future<void> _copy(BuildContext context, WidgetRef ref) async {
    final navigator = Navigator.of(context);
    TrainingPlan? copy;
    final copied = await runTrainingPlanAction(context, () async {
      copy = await ref.read(trainingPlanServiceProvider).copy(plan.id);
    }, done: 'Copied ${plan.name} to your training plans');
    final made = copy;
    if (!copied || made == null) return;
    await navigator.push(
      MaterialPageRoute<void>(builder: (_) => TrainingPlanEditorScreen(plan: made)),
    );
  }

  Future<void> _delete(BuildContext context, WidgetRef ref) async {
    final ok = await _confirm(
      context,
      title: 'Delete ${plan.name}?',
      body:
          'This deletes the training plan and every attempt at it, with their ticks. '
          'Your run plans and activities are kept.',
      action: 'Delete',
    );
    if (!ok || !context.mounted) return;
    final navigator = Navigator.of(context);
    final deleted = await runTrainingPlanAction(
      context,
      () => ref.read(trainingPlanServiceProvider).delete(plan.id),
      done: 'Deleted ${plan.name}',
    );
    if (deleted) navigator.pop();
  }

  Future<void> _showHistory(BuildContext context, WidgetRef ref) async {
    final attempts = ref.read(trainingPlanServiceProvider).attempts(plan.id);
    await showModalBottomSheet<void>(
      context: context,
      showDragHandle: true,
      builder: (sheet) => SafeArea(
        child: FutureBuilder<List<TrainingPlanAttempt>>(
          future: attempts,
          builder: (context, result) {
            if (result.hasError) {
              return Padding(
                padding: const EdgeInsets.all(16),
                child: Text(
                  'Couldn\'t reach your server to get previous attempts: '
                  '${serverErrorText(result.error!)}',
                ),
              );
            }
            final list = result.data;
            if (list == null) {
              return const ServerWait('Getting previous attempts from your server…');
            }
            if (list.isEmpty) {
              return const Padding(padding: EdgeInsets.all(16), child: Text('Not started yet.'));
            }
            return ListView(
              shrinkWrap: true,
              children: [
                for (final a in list)
                  ListTile(
                    title: Text('Started ${formatShortDate(a.startedAt.toLocal())}'),
                    subtitle: Text(
                      [
                        switch (a.status) {
                          AttemptStatus.active => 'In progress',
                          AttemptStatus.completed => 'Completed',
                          AttemptStatus.abandoned => 'Abandoned',
                        },
                        if (a.endedAt != null) formatShortDate(a.endedAt!.toLocal()),
                        '${a.done} of ${a.total} runs',
                      ].join(' · '),
                    ),
                  ),
              ],
            );
          },
        ),
      ),
    );
  }
}

Future<bool> _confirm(
  BuildContext context, {
  required String title,
  required String body,
  required String action,
}) async =>
    await showDialog<bool>(
      context: context,
      builder: (dialog) => AlertDialog(
        title: Text(title),
        content: Text(body),
        actions: [
          TextButton(onPressed: () => Navigator.pop(dialog, false), child: const Text('Cancel')),
          TextButton(onPressed: () => Navigator.pop(dialog, true), child: Text(action)),
        ],
      ),
    ) ??
    false;
