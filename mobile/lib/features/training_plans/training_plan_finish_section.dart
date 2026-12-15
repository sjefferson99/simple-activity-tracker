import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../../core/training_plans/training_plan_service.dart';
import '../live_run/live_run_state.dart';

enum _Answer { unanswered, counted, notCounted }

/// The finish screen's word on a run started from a training plan (issue
/// #312, T8). In tolerance: it counted, nothing to do. Short of the run
/// plan: "Count this toward …?", defaulting to Count. The tick is already
/// queued, so leaving without answering counts it (with the "didn't match
/// the plan" warning, which can be unchecked later); "Don't count" takes it
/// back.
class TrainingPlanFinishSection extends ConsumerStatefulWidget {
  final TrainingPlanRunResult result;

  const TrainingPlanFinishSection({super.key, required this.result});

  @override
  ConsumerState<TrainingPlanFinishSection> createState() => _TrainingPlanFinishSectionState();
}

class _TrainingPlanFinishSectionState extends ConsumerState<TrainingPlanFinishSection> {
  _Answer _answer = _Answer.unanswered;

  /// The tick that counts the run: the one queued at the finish, or a new
  /// one after "Count it after all".
  late String _tickUid = widget.result.tickUid;

  @override
  Widget build(BuildContext context) {
    final result = widget.result;
    final theme = Theme.of(context);
    final title = result.selection.runTitle;
    final plan = result.selection.trainingPlanName;
    final tolerance = result.tolerance;
    final Widget content;
    if (tolerance.countsAutomatically) {
      final why = tolerance.message == 'no size to check' ? '' : ': ${tolerance.message}';
      content = _line(theme, Icons.check_circle, 'Counted toward $plan, $title$why');
    } else {
      content = switch (_answer) {
        _Answer.unanswered => Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            _line(
              theme,
              Icons.warning_amber,
              'This run ${tolerance.message}. Count it toward $plan, $title?',
              error: true,
            ),
            Row(
              mainAxisAlignment: MainAxisAlignment.end,
              children: [
                TextButton(onPressed: _dontCount, child: const Text("Don't count")),
                const SizedBox(width: 8),
                FilledButton(
                  onPressed: () => setState(() => _answer = _Answer.counted),
                  child: const Text('Count'),
                ),
              ],
            ),
          ],
        ),
        _Answer.counted => _line(
          theme,
          Icons.check_circle,
          'Counted toward $plan, $title, marked as not matching the plan',
        ),
        _Answer.notCounted => Row(
          children: [
            Expanded(child: _line(theme, Icons.remove_circle_outline, 'Not counted toward $plan')),
            TextButton(onPressed: _countAfterAll, child: const Text('Count it')),
          ],
        ),
      };
    }
    return Padding(padding: const EdgeInsets.only(bottom: 8), child: content);
  }

  Widget _line(ThemeData theme, IconData icon, String text, {bool error = false}) => Row(
    crossAxisAlignment: CrossAxisAlignment.start,
    children: [
      Icon(icon, size: 20, color: error ? theme.colorScheme.error : theme.colorScheme.primary),
      const SizedBox(width: 8),
      Expanded(child: Text(text)),
    ],
  );

  Future<void> _dontCount() async {
    final selection = widget.result.selection;
    setState(() => _answer = _Answer.notCounted);
    await ref
        .read(trainingPlanServiceProvider)
        .uncheck(
          trainingPlanId: selection.trainingPlanId,
          attemptId: selection.attemptId,
          uid: _tickUid,
        );
  }

  Future<void> _countAfterAll() async {
    final result = widget.result;
    final selection = result.selection;
    setState(() => _answer = _Answer.counted);
    _tickUid = await ref
        .read(trainingPlanServiceProvider)
        .tick(
          trainingPlanId: selection.trainingPlanId,
          attemptId: selection.attemptId,
          stepId: selection.stepId,
          repeat: selection.repeat,
          clientRunId: _clientRunId,
          tolerance: ToleranceVerdictInfo(result.tolerance.verdict, result.tolerance.ratio),
        );
  }

  String? get _clientRunId => widget.result.clientRunId;
}
