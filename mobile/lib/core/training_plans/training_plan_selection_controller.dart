import 'dart:async';

import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../../domain/training_plans/training_plan_selection.dart';
import 'training_plan_store.dart';

final trainingPlanSelectionProvider =
    NotifierProvider<TrainingPlanSelectionController, TrainingPlanSelection?>(
      TrainingPlanSelectionController.new,
    );

/// The training plan run the next activity is for (issue #312, §4.2),
/// kept in [TrainingPlanStore] so it survives the app closing. Set by
/// "Start this run" on a training plan, taken by the run that starts with
/// it. Whether it still applies is [TrainingPlanSelection.appliesTo] the
/// run plan set at the time.
class TrainingPlanSelectionController extends Notifier<TrainingPlanSelection?> {
  late Future<void> _loaded;
  bool _set = false;

  @override
  TrainingPlanSelection? build() {
    _loaded = _load();
    return null;
  }

  Future<void> _load() async {
    final stored = (await ref.read(trainingPlanStoreProvider).read()).selection;
    if (!_set) state = stored;
  }

  Future<void> select(TrainingPlanSelection selection) async {
    _set = true;
    state = selection;
    await ref.read(trainingPlanStoreProvider).update((s) => s.copyWith(selection: selection));
  }

  Future<void> clear() async {
    await _loaded;
    _set = true;
    if (state == null) return;
    state = null;
    await ref.read(trainingPlanStoreProvider).update((s) => s.copyWith(clearSelection: true));
  }

  /// The selection once it's been read from storage: a run starting on a
  /// cold app mustn't miss it.
  Future<TrainingPlanSelection?> current() async {
    await _loaded;
    return state;
  }
}
