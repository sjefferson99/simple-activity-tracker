import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../../core/training_plans/training_plan_service.dart';
import '../../core/units/units.dart';
import '../../domain/training_plans/training_plan.dart';
import '../settings/settings_screen.dart';
import 'training_plan_editor_screen.dart';
import 'training_plan_screen.dart';
import 'training_plans_providers.dart';

/// Training plans (issue #312, §4.1): those in progress first, with how far
/// along they are and what's next, then the rest. Opened from the home
/// screen. Shown from the phone's cache when the server can't be reached.
class TrainingPlansScreen extends ConsumerWidget {
  const TrainingPlansScreen({super.key});

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final snapshot = ref.watch(trainingPlansProvider);
    final available = snapshot.value?.availability == TrainingPlansAvailability.available;
    return Scaffold(
      appBar: AppBar(title: const Text('Training plans')),
      floatingActionButton: available
          ? FloatingActionButton.extended(
              // The app's filled buttons' colour (Start, Save), not the
              // default pale container colour.
              backgroundColor: Theme.of(context).colorScheme.primary,
              foregroundColor: Theme.of(context).colorScheme.onPrimary,
              onPressed: () =>
                  Navigator.of(context)
                      .push(MaterialPageRoute(builder: (_) => const TrainingPlanEditorScreen())),
              icon: const Icon(Icons.add),
              label: const Text('New'),
            )
          : null,
      body: snapshot.when(
        loading: () => const Center(child: CircularProgressIndicator()),
        error: (error, _) => Center(child: Text('Could not load training plans: $error')),
        data: (data) => RefreshIndicator(
          onRefresh: ref.read(trainingPlansProvider.notifier).refresh,
          child: ListView(
            padding: const EdgeInsets.fromLTRB(16, 8, 16, 88),
            children: _content(context, ref, data),
          ),
        ),
      ),
    );
  }

  List<Widget> _content(BuildContext context, WidgetRef ref, TrainingPlansSnapshot data) {
    switch (data.availability) {
      case TrainingPlansAvailability.signedOut:
        return [
          const Text('Training plans are kept on your server.'),
          TextButton(
            onPressed: () =>
                Navigator.of(context)
                    .push(MaterialPageRoute(builder: (_) => const SettingsScreen())),
            child: const Text('Sign in to use training plans'),
          ),
        ];
      case TrainingPlansAvailability.unsupported:
        return const [Text('Your server is too old for training plans. Update it to use them.')];
      case TrainingPlansAvailability.available:
        break;
    }
    final active = [
      for (final p in data.plans)
        if (p.activeAttempt != null) p,
    ];
    final others = [
      for (final p in data.plans)
        if (p.activeAttempt == null && !p.readOnly) p,
    ];
    // Library templates (#313), not started yet.
    final templates = [
      for (final p in data.plans)
        if (p.activeAttempt == null && p.readOnly) p,
    ];
    return [
      TrainingPlanNotices(snapshot: data),
      if (active.isNotEmpty) ...[
        _heading(context, 'In progress'),
        for (final plan in active) _ActivePlanTile(plan: plan),
      ],
      if (others.isNotEmpty) ...[
        _heading(context, active.isEmpty ? 'Your training plans' : 'Other training plans'),
        for (final plan in others)
          ListTile(
            contentPadding: EdgeInsets.zero,
            title: Text(plan.name),
            subtitle: Text(_planSize(plan)),
            trailing: const Icon(Icons.chevron_right),
            onTap: () => _open(context, plan),
          ),
      ],
      if (templates.isNotEmpty) ...[
        _heading(context, 'From the library'),
        for (final plan in templates)
          ListTile(
            contentPadding: EdgeInsets.zero,
            title: Text(plan.name),
            subtitle: Text([?plan.folderName, _planSize(plan)].join(' · ')),
            trailing: const Icon(Icons.chevron_right),
            onTap: () => _open(context, plan),
          ),
      ],
      if (data.plans.isEmpty && data.error == null && !data.refreshing)
        const Padding(
          padding: EdgeInsets.symmetric(vertical: 24),
          child: Text(
            'No training plans yet. Tap New to build one from your run plans: '
            'each step is a run plan and how many times to do it.',
          ),
        ),
    ];
  }

  static String _planSize(TrainingPlan plan) {
    final steps = plan.steps.length;
    final runs = plan.totalRuns;
    return '$steps step${steps == 1 ? '' : 's'} · $runs run${runs == 1 ? '' : 's'}';
  }

  Widget _heading(BuildContext context, String text) => Padding(
    padding: const EdgeInsets.only(top: 16, bottom: 4),
    child: Text(text, style: Theme.of(context).textTheme.titleMedium),
  );
}

void _open(BuildContext context, TrainingPlan plan) =>
    Navigator.of(context)
        .push(MaterialPageRoute(builder: (_) => TrainingPlanScreen(planId: plan.id)));

class _ActivePlanTile extends StatelessWidget {
  final TrainingPlan plan;

  const _ActivePlanTile({required this.plan});

  @override
  Widget build(BuildContext context) {
    final attempt = plan.activeAttempt!;
    final next = plan.stepById(attempt.nextStepId);
    final warnings = attempt.warnings;
    final details = [
      '${attempt.done} of ${attempt.total} runs done',
      if (next != null && attempt.nextRepeat != null)
        'next: ${runTitle(next, plan.steps, attempt.nextRepeat!)}',
      if (warnings > 0) '$warnings didn\'t match the plan',
    ];
    return ListTile(
      contentPadding: EdgeInsets.zero,
      title: Text(plan.name),
      subtitle: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          const SizedBox(height: 4),
          LinearProgressIndicator(value: attempt.total == 0 ? 0 : attempt.done / attempt.total),
          const SizedBox(height: 4),
          Text(details.join(' · ')),
        ],
      ),
      trailing: const Icon(Icons.chevron_right),
      onTap: () => _open(context, plan),
    );
  }
}

/// What the screens say about where the plans came from and what didn't
/// sync: offline (with when they were saved), ticks not sent yet, and queued
/// writes the server wouldn't take.
class TrainingPlanNotices extends ConsumerWidget {
  final TrainingPlansSnapshot snapshot;

  const TrainingPlanNotices({super.key, required this.snapshot});

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final theme = Theme.of(context);
    final cachedAt = snapshot.cachedAt;
    return Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        if (snapshot.refreshing)
          Padding(
            padding: const EdgeInsets.only(bottom: 8),
            child: Row(
              children: [
                const SizedBox.square(
                  dimension: 14,
                  child: CircularProgressIndicator(strokeWidth: 2),
                ),
                const SizedBox(width: 8),
                Expanded(
                  child: Text(
                    cachedAt == null
                        ? 'Getting your training plans from your server…'
                        : 'Updating from your server…',
                    style: theme.textTheme.bodySmall,
                  ),
                ),
              ],
            ),
          )
        else if (snapshot.error != null)
          Padding(
            padding: const EdgeInsets.only(bottom: 8),
            child: Row(
              children: [
                Expanded(
                  child: Text(
                    cachedAt == null
                        ? 'Couldn\'t reach your server: ${snapshot.error}'
                        : 'Couldn\'t reach your server: showing training plans as of '
                              '${formatActivityDate(cachedAt.toLocal())}. Ticks you add are '
                              'sent when you\'re back online.',
                    style: theme.textTheme.bodySmall,
                  ),
                ),
                TextButton(
                  onPressed: () => ref.read(trainingPlansProvider.notifier).refresh(),
                  child: const Text('Retry'),
                ),
              ],
            ),
          ),
        if (snapshot.queued > 0)
          Padding(
            padding: const EdgeInsets.only(bottom: 8),
            child: Text(
              '${snapshot.queued} change${snapshot.queued == 1 ? '' : 's'} not sent yet '
              '(a run\'s tick is sent once the run has uploaded).',
              style: theme.textTheme.bodySmall,
            ),
          ),
        if (snapshot.notices.isNotEmpty)
          Card(
            color: theme.colorScheme.errorContainer,
            child: Padding(
              padding: const EdgeInsets.fromLTRB(12, 8, 4, 0),
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  for (final notice in snapshot.notices) Text(notice),
                  Align(
                    alignment: Alignment.centerRight,
                    child: TextButton(
                      onPressed: () => ref.read(trainingPlanServiceProvider).dismissNotices(),
                      child: const Text('Dismiss'),
                    ),
                  ),
                ],
              ),
            ),
          ),
      ],
    );
  }
}
