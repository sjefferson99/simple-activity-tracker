import 'dart:async';

import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../../core/api/api_exception.dart';
import '../../core/auth/auth_state_controller.dart';
import '../../core/tracking/activity_mode_controller.dart';
import '../../core/tracking/split_plan_controller.dart';
import '../../core/training_plans/training_plan_selection_controller.dart';
import '../../core/training_plans/training_plan_service.dart';
import '../../domain/tracking/activity_mode.dart';
import '../../domain/training_plans/training_plan.dart';
import '../../domain/training_plans/training_plan_selection.dart';

/// The training plans, refreshed from the server each time a training plan
/// screen opens (§4.3) and kept up to date with queued ticks as they change.
/// The phone's copy shows at once; the server's replaces it when it answers,
/// so a server that doesn't answer never leaves a screen spinning for the
/// whole request timeout.
final trainingPlansProvider =
    AsyncNotifierProvider.autoDispose<TrainingPlansController, TrainingPlansSnapshot>(
      TrainingPlansController.new,
    );

class TrainingPlansController extends AsyncNotifier<TrainingPlansSnapshot> {
  @override
  Future<TrainingPlansSnapshot> build() async {
    // Signing in or out, or another server: start again.
    await ref.watch(authStateControllerProvider.future);
    final service = ref.read(trainingPlanServiceProvider);
    final subscription = service.changes.listen((_) => _reloadLocal());
    ref.onDispose(subscription.cancel);
    final local = await service.load(refresh: false);
    if (local.availability == TrainingPlansAvailability.signedOut) return local;
    // After this build's result is the state (a microtask could finish
    // first and be overwritten by it, leaving "Updating…" for good).
    unawaited(Future(refresh));
    return local.copyWith(refreshing: true);
  }

  /// Asks the server again (on opening, pull to refresh, Retry).
  Future<void> refresh() async {
    final current = state.value;
    if (current != null && !current.refreshing) {
      state = AsyncData(current.copyWith(refreshing: true));
    }
    TrainingPlansSnapshot next;
    try {
      next = await ref.read(trainingPlanServiceProvider).load();
    } on Object catch (e) {
      // Not an ApiException (those come back as the snapshot's error): keep
      // what's shown and say it couldn't be refreshed.
      if (!ref.mounted) return;
      final shown = state.value;
      if (shown != null) state = AsyncData(shown.copyWith(refreshing: false, error: '$e'));
      return;
    }
    if (ref.mounted) state = AsyncData(next);
  }

  /// The cache and queue changed (a tick, a replay): show them without
  /// asking the server, keeping whether it could be reached.
  Future<void> _reloadLocal() async {
    final next = await ref.read(trainingPlanServiceProvider).load(refresh: false);
    if (!ref.mounted) return;
    // Read after the wait: a refresh may have finished meanwhile.
    final previous = state.value;
    state = AsyncData(
      TrainingPlansSnapshot(
        availability: previous?.availability ?? next.availability,
        plans: next.plans,
        fromCache: previous?.fromCache ?? false,
        cachedAt: next.cachedAt,
        error: previous?.error,
        notices: next.notices,
        queued: next.queued,
        refreshing: previous?.refreshing ?? false,
      ),
    );
  }
}

/// Whether the home screen offers training plans: signed in to a server new
/// enough, or with plans cached for offline use.
final trainingPlansAvailableProvider = FutureProvider<bool>((ref) async {
  await ref.watch(authStateControllerProvider.future);
  return ref.read(trainingPlanServiceProvider).isAvailable();
});

/// For a provider that asks the server: no automatic retry. Riverpod's
/// default retries up to 10 times, each one waiting out the request timeout
/// again when the server doesn't answer, so the screen would spin for
/// minutes. It fails at once instead and offers Retry.
Duration? noServerRetry(int retryCount, Object error) => null;

/// What a failed server request says, for the screen: never "Instance of …".
String serverErrorText(Object error) => switch (error) {
  ApiException(:final message) => message,
  TrainingPlanOfflineException(:final message) => message,
  _ => '$error',
};

/// Waiting on the server (a server that doesn't answer takes the whole
/// request timeout): says what for, never a bare spinner.
class ServerWait extends StatelessWidget {
  final String message;

  const ServerWait(this.message, {super.key});

  @override
  Widget build(BuildContext context) => Center(
    child: Padding(
      padding: const EdgeInsets.all(24),
      child: Column(
        mainAxisSize: MainAxisSize.min,
        children: [
          const CircularProgressIndicator(),
          const SizedBox(height: 16),
          Text(message, textAlign: TextAlign.center),
        ],
      ),
    ),
  );
}

/// The server didn't answer (or refused): why, and a way to ask again.
class ServerWaitFailed extends StatelessWidget {
  final String message;
  final VoidCallback onRetry;

  const ServerWaitFailed(this.message, {super.key, required this.onRetry});

  @override
  Widget build(BuildContext context) => Center(
    child: Padding(
      padding: const EdgeInsets.all(24),
      child: Column(
        mainAxisSize: MainAxisSize.min,
        children: [
          Text(message, textAlign: TextAlign.center),
          const SizedBox(height: 8),
          TextButton(onPressed: onRetry, child: const Text('Retry')),
        ],
      ),
    ),
  );
}

/// Runs an action that needs the server, showing why in a snackbar when it
/// fails. Returns whether it worked.
Future<bool> runTrainingPlanAction(
  BuildContext context,
  Future<void> Function() action, {
  String? done,
}) async {
  final messenger = ScaffoldMessenger.of(context);
  try {
    await action();
    if (done != null) messenger.showSnackBar(SnackBar(content: Text(done)));
    return true;
  } on TrainingPlanOfflineException catch (e) {
    messenger.showSnackBar(SnackBar(content: Text(e.message)));
  } on ApiException catch (e) {
    messenger.showSnackBar(SnackBar(content: Text(e.message)));
  }
  return false;
}

/// "Start this run" (§4.2): loads the step's run plan as picking a saved run
/// plan does, and remembers the run, so the next activity started from the
/// home screen counts toward it. Returns the selection, or null when the
/// step has no run plan to start.
Future<TrainingPlanSelection?> selectTrainingPlanRun(
  WidgetRef ref, {
  required TrainingPlan plan,
  required TrainingPlanAttempt attempt,
  required TrainingPlanStep step,
  required int repeat,
}) async {
  final runPlan = step.runPlan;
  if (runPlan == null || !step.canStart) return null;
  final selection = TrainingPlanSelection(
    trainingPlanId: plan.id,
    trainingPlanName: plan.name,
    attemptId: attempt.id,
    stepId: step.id,
    repeat: repeat,
    repeats: step.repeats,
    runTitle: runTitle(step, plan.steps, repeat),
    runPlan: runPlan,
  );
  final id = step.splitConfigId;
  await ref
      .read(splitPlanControllerProvider.notifier)
      .load(
        runPlan,
        source: step.runPlanSaveable && id != null
            ? LoadedSplitConfig(
                id: id,
                name: step.runPlanName ?? '',
                folder: step.runPlanFolder,
                template: step.runPlanIsTemplate,
                modified: step.runPlanModified,
              )
            : null,
      );
  // Run plans are for runs and walks: a ride would ignore it.
  if (!ref.read(activityModeControllerProvider).supportsSplits) {
    await ref.read(activityModeControllerProvider.notifier).select(ActivityMode.running);
  }
  await ref.read(trainingPlanSelectionProvider.notifier).select(selection);
  return selection;
}
