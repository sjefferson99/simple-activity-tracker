import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../../core/api/api_client.dart';
import '../../core/api/dto/activity_list_item_dto.dart';
import '../../core/auth/auth_state_controller.dart';
import '../../core/training_plans/training_plan_service.dart';
import '../../core/units/units.dart';
import '../../domain/training_plans/training_plan.dart';
import '../../domain/training_plans/training_plan_tolerance.dart';
import 'training_plans_providers.dart';

/// Recent activities on the server, newest first, for "Assign an activity".
final _recentActivitiesProvider = FutureProvider.autoDispose<List<ActivityListItemDto>>((
  ref,
) async {
  final auth = await ref.watch(authStateControllerProvider.future);
  if (!auth.isSignedIn || !auth.hasServerUrl) {
    throw const TrainingPlanOfflineException('Sign in to a server first.');
  }
  final page = await ref
      .read(apiClientProvider)
      .listActivities(baseUrl: auth.serverUrl!, token: auth.token!, limit: 30);
  return page.activities;
}, retry: noServerRetry);

/// Counts an activity already on the server toward one run of a step (T9):
/// pick one, see whether it matches the run plan, then confirm. Always
/// allowed, a mismatch only warns. Needs a connection.
Future<void> showAssignActivitySheet(
  BuildContext context, {
  required TrainingPlan plan,
  required TrainingPlanAttempt attempt,
  required TrainingPlanStep step,
  required int repeat,
}) => showModalBottomSheet<void>(
  context: context,
  showDragHandle: true,
  isScrollControlled: true,
  builder: (_) => _AssignSheet(plan: plan, attempt: attempt, step: step, repeat: repeat),
);

class _AssignSheet extends ConsumerWidget {
  final TrainingPlan plan;
  final TrainingPlanAttempt attempt;
  final TrainingPlanStep step;
  final int repeat;

  const _AssignSheet({
    required this.plan,
    required this.attempt,
    required this.step,
    required this.repeat,
  });

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final activities = ref.watch(_recentActivitiesProvider);
    // One activity counts at most once per attempt (§2.4).
    final used = {
      for (final c in attempt.completions)
        if (c.activityId != null) c.activityId!,
    };
    return DraggableScrollableSheet(
      expand: false,
      initialChildSize: 0.7,
      builder: (context, controller) => activities.when(
        loading: () => const ServerWait('Getting your activities from your server…'),
        error: (error, _) => ServerWaitFailed(
          'Couldn\'t reach your server to get your activities: ${serverErrorText(error)}',
          onRetry: () => ref.invalidate(_recentActivitiesProvider),
        ),
        data: (list) => ListView(
          controller: controller,
          children: [
            ListTile(
              title: Text(
                'Count an activity toward ${runTitle(step, plan.steps, repeat)}',
                style: Theme.of(context).textTheme.titleMedium,
              ),
            ),
            if (list.isEmpty) const ListTile(title: Text('No activities on your server yet.')),
            for (final activity in list)
              ListTile(
                enabled: !used.contains(activity.id),
                title: Text(activity.title ?? formatActivityDate(activity.startedAt.toLocal())),
                subtitle: Text(
                  [
                    if (activity.title != null) formatActivityDate(activity.startedAt.toLocal()),
                    '${formatDistanceKm(activity.distanceMeters)} km',
                    formatDuration(Duration(milliseconds: (activity.movingSeconds * 1000).round())),
                    if (used.contains(activity.id)) 'already counts here',
                  ].join(' · '),
                ),
                onTap: () => _assign(context, ref, activity),
              ),
          ],
        ),
      ),
    );
  }

  Future<void> _assign(BuildContext context, WidgetRef ref, ActivityListItemDto activity) async {
    final service = ref.read(trainingPlanServiceProvider);
    final title = runTitle(step, plan.steps, repeat);
    final navigator = Navigator.of(context);
    var message = '';
    var tooShort = false;
    final checked = await runTrainingPlanAction(context, () async {
      final check = await service.checkActivity(
        attemptId: attempt.id,
        stepId: step.id,
        activityId: activity.id,
      );
      tooShort = check.verdict == ToleranceVerdict.tooShort;
      message = check.message.isNotEmpty
          ? check.message
          : describeTolerance(check.verdict, check.ratio);
    });
    if (!checked || !context.mounted) return;
    final confirmed = await showDialog<bool>(
      context: context,
      builder: (dialog) => AlertDialog(
        title: Text('Count this toward $title?'),
        content: Text(
          tooShort
              ? 'This activity $message. You can still count it.'
              : message.isEmpty
              ? 'It will count as this run.'
              : 'This activity $message.',
        ),
        actions: [
          TextButton(onPressed: () => Navigator.pop(dialog, false), child: const Text('Cancel')),
          FilledButton(onPressed: () => Navigator.pop(dialog, true), child: const Text('Count')),
        ],
      ),
    );
    if (confirmed != true || !context.mounted) return;
    final assigned = await runTrainingPlanAction(
      context,
      () => service.assign(
        attemptId: attempt.id,
        stepId: step.id,
        repeat: repeat,
        activityId: activity.id,
      ),
      done: 'Counted toward $title',
    );
    if (assigned) navigator.pop();
  }
}
