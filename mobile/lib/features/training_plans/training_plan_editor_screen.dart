import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../../core/api/api_client.dart';
import '../../core/api/api_exception.dart';
import '../../core/api/dto/split_config_dto.dart';
import '../../core/api/dto/training_plan_dto.dart';
import '../../core/auth/auth_state_controller.dart';
import '../../core/training_plans/training_plan_service.dart';
import '../../domain/training_plans/training_plan.dart';
import '../splits/saved_split_configs_section.dart' show groupSplitConfigs;
import 'training_plans_providers.dart';

/// The run plans a step can use: the user's own and the templates they can
/// see, as on the Splits screen.
final _runPlansProvider = FutureProvider.autoDispose<List<SplitConfigDto>>((ref) async {
  final auth = await ref.watch(authStateControllerProvider.future);
  if (!auth.isSignedIn || !auth.hasServerUrl) {
    throw const TrainingPlanOfflineException('Sign in to a server first.');
  }
  return ref.read(apiClientProvider).listSplitConfigs(baseUrl: auth.serverUrl!, token: auth.token!);
}, retry: noServerRetry);

const _maxRepeats = 50;

class _EditableStep {
  /// An existing step's id (it keeps its ticks), or null for a new one.
  final String? id;
  String? splitConfigId;
  String? runPlanName;
  int repeats;
  final TextEditingController label;

  _EditableStep({this.id, this.splitConfigId, this.runPlanName, this.repeats = 1, String? label})
    : label = TextEditingController(text: label ?? '');
}

/// Builds or edits a training plan (issue #312, T12): name, description and
/// steps, each a run plan, how many runs of it and an optional label
/// ("Week 1"). Saving needs the server. Editing a plan in progress keeps
/// each step's ticks (§2.2); a removed step's stay as history.
class TrainingPlanEditorScreen extends ConsumerStatefulWidget {
  /// Null for a new training plan.
  final TrainingPlan? plan;

  const TrainingPlanEditorScreen({super.key, this.plan});

  @override
  ConsumerState<TrainingPlanEditorScreen> createState() => _TrainingPlanEditorScreenState();
}

class _TrainingPlanEditorScreenState extends ConsumerState<TrainingPlanEditorScreen> {
  late final TextEditingController _name;
  late final TextEditingController _description;
  late final List<_EditableStep> _steps;
  String? _nameError;
  String? _error;
  bool _saving = false;

  @override
  void initState() {
    super.initState();
    final plan = widget.plan;
    _name = TextEditingController(text: plan?.name ?? '');
    _description = TextEditingController(text: plan?.description ?? '');
    _steps = [
      for (final s in plan?.steps ?? const <TrainingPlanStep>[])
        _EditableStep(
          id: s.id,
          splitConfigId: s.splitConfigId,
          runPlanName: s.runPlanStatus == RunPlanStatus.missing ? null : s.runPlanName,
          repeats: s.repeats,
          label: s.label,
        ),
    ];
  }

  @override
  void dispose() {
    _name.dispose();
    _description.dispose();
    for (final s in _steps) {
      s.label.dispose();
    }
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    final editing = widget.plan != null;
    return Scaffold(
      appBar: AppBar(
        title: Text(editing ? 'Edit training plan' : 'New training plan'),
        actions: [TextButton(onPressed: _saving ? null : _save, child: const Text('Save'))],
      ),
      body: ListView(
        padding: const EdgeInsets.fromLTRB(16, 8, 16, 32),
        children: [
          if (ref.watch(trainingPlansProvider).value case final plans?
              when plans.error != null && !plans.refreshing)
            Padding(
              padding: const EdgeInsets.only(bottom: 8),
              child: Text(
                'Your server can\'t be reached just now. Building or changing a training '
                'plan needs it, for your run plans and to save.',
                style: TextStyle(color: Theme.of(context).colorScheme.error),
              ),
            ),
          TextField(
            controller: _name,
            maxLength: 200,
            decoration: InputDecoration(labelText: 'Name', errorText: _nameError),
          ),
          TextField(
            controller: _description,
            maxLength: 2000,
            minLines: 1,
            maxLines: 4,
            decoration: const InputDecoration(labelText: 'Description (optional)'),
          ),
          const SizedBox(height: 8),
          Text('Steps', style: Theme.of(context).textTheme.titleMedium),
          const Text('Worked through in order. Each is a run plan done a number of times.'),
          for (var i = 0; i < _steps.length; i++) _stepCard(context, i),
          const SizedBox(height: 8),
          OutlinedButton.icon(
            onPressed: _steps.length >= 200 ? null : _addStep,
            icon: const Icon(Icons.add),
            label: const Text('Add step'),
          ),
          if (_error != null) ...[
            const SizedBox(height: 12),
            Text(_error!, style: TextStyle(color: Theme.of(context).colorScheme.error)),
          ],
        ],
      ),
    );
  }

  Widget _stepCard(BuildContext context, int index) {
    final step = _steps[index];
    final theme = Theme.of(context);
    return Card(
      margin: const EdgeInsets.only(top: 8),
      child: Padding(
        padding: const EdgeInsets.fromLTRB(12, 4, 4, 8),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            Row(
              children: [
                Expanded(child: Text('Step ${index + 1}', style: theme.textTheme.titleSmall)),
                IconButton(
                  tooltip: 'Move up',
                  icon: const Icon(Icons.arrow_upward),
                  onPressed: index == 0 ? null : () => _move(index, -1),
                ),
                IconButton(
                  tooltip: 'Move down',
                  icon: const Icon(Icons.arrow_downward),
                  onPressed: index == _steps.length - 1 ? null : () => _move(index, 1),
                ),
                IconButton(
                  tooltip: 'Remove step',
                  icon: const Icon(Icons.delete_outline),
                  onPressed: () => setState(() => _steps.removeAt(index).label.dispose()),
                ),
              ],
            ),
            ListTile(
              contentPadding: EdgeInsets.zero,
              dense: true,
              title: Text(
                step.runPlanName ??
                    (step.splitConfigId == null ? 'Pick a run plan' : 'Run plan missing'),
                style: step.runPlanName == null ? TextStyle(color: theme.colorScheme.error) : null,
              ),
              subtitle: const Text('Run plan'),
              trailing: const Icon(Icons.arrow_drop_down),
              onTap: () => _pickRunPlan(step),
            ),
            Row(
              children: [
                const Text('Runs'),
                IconButton(
                  tooltip: 'Fewer runs',
                  icon: const Icon(Icons.remove),
                  onPressed: step.repeats <= 1 ? null : () => setState(() => step.repeats--),
                ),
                Text('${step.repeats}', style: theme.textTheme.titleMedium),
                IconButton(
                  tooltip: 'More runs',
                  icon: const Icon(Icons.add),
                  onPressed: step.repeats >= _maxRepeats
                      ? null
                      : () => setState(() => step.repeats++),
                ),
                const SizedBox(width: 8),
                Expanded(
                  child: TextField(
                    controller: step.label,
                    maxLength: 100,
                    decoration: const InputDecoration(
                      labelText: 'Label (optional)',
                      hintText: 'Week 1',
                      counterText: '',
                    ),
                  ),
                ),
                const SizedBox(width: 8),
              ],
            ),
          ],
        ),
      ),
    );
  }

  void _move(int index, int by) => setState(() {
    final step = _steps.removeAt(index);
    _steps.insert(index + by, step);
  });

  Future<void> _addStep() async {
    final step = _EditableStep();
    // A new step usually follows the last: start from its run plan.
    if (_steps.isNotEmpty) {
      step
        ..splitConfigId = _steps.last.splitConfigId
        ..runPlanName = _steps.last.runPlanName
        ..repeats = _steps.last.repeats;
    }
    setState(() => _steps.add(step));
    if (step.splitConfigId == null) await _pickRunPlan(step);
  }

  Future<void> _pickRunPlan(_EditableStep step) async {
    final picked = await showModalBottomSheet<SplitConfigDto>(
      context: context,
      showDragHandle: true,
      isScrollControlled: true,
      builder: (_) => const _RunPlanPicker(),
    );
    if (picked == null || !mounted) return;
    setState(() {
      step
        ..splitConfigId = picked.id
        ..runPlanName = picked.name;
    });
  }

  Future<void> _save() async {
    final name = _name.text.trim();
    setState(() {
      _nameError = name.isEmpty ? 'Give the training plan a name' : null;
      _error = null;
    });
    if (name.isEmpty) return;
    // A new step must have a run plan; an existing one whose run plan was
    // deleted may stay without one (§3.5).
    if (_steps.any((s) => s.splitConfigId == null && s.id == null)) {
      setState(() => _error = 'Pick a run plan for every new step.');
      return;
    }
    final description = _description.text.trim();
    final request = TrainingPlanSaveRequestDto(
      name: name,
      description: description.isEmpty ? null : description,
      steps: [
        for (final s in _steps)
          TrainingPlanStepRequestDto(
            id: s.id,
            splitConfigId: s.splitConfigId,
            repeats: s.repeats,
            label: s.label.text.trim().isEmpty ? null : s.label.text.trim(),
          ),
      ],
    );
    setState(() => _saving = true);
    final service = ref.read(trainingPlanServiceProvider);
    try {
      final plan = widget.plan;
      if (plan == null) {
        await service.create(request);
      } else {
        await service.update(plan.id, request);
      }
      if (mounted) Navigator.of(context).pop();
    } on TrainingPlanOfflineException catch (e) {
      setState(() => _error = e.message);
    } on ApiRejectedException catch (e) {
      setState(() {
        if (e.errorField('code') == 'name_conflict') {
          _nameError = 'You already have a training plan with this name';
        } else {
          _error = e.message;
        }
      });
    } on ApiException catch (e) {
      setState(() => _error = 'Couldn\'t save: ${e.message}');
    } finally {
      if (mounted) setState(() => _saving = false);
    }
  }
}

class _RunPlanPicker extends ConsumerWidget {
  const _RunPlanPicker();

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final runPlans = ref.watch(_runPlansProvider);
    return DraggableScrollableSheet(
      expand: false,
      initialChildSize: 0.7,
      builder: (context, controller) => runPlans.when(
        loading: () => const ServerWait('Getting your run plans from your server…'),
        error: (error, _) => ServerWaitFailed(
          'Couldn\'t reach your server to get your run plans: ${serverErrorText(error)}',
          onRetry: () => ref.invalidate(_runPlansProvider),
        ),
        data: (list) {
          final groups = groupSplitConfigs(list);
          return ListView(
            controller: controller,
            children: [
              ListTile(
                title: Text('Pick a run plan', style: Theme.of(context).textTheme.titleMedium),
              ),
              if (list.isEmpty)
                const ListTile(
                  title: Text('No run plans yet. Build one on the Splits screen and save it.'),
                ),
              for (final group in groups) ...[
                if (group.title != null || group.sourceName != null)
                  ListTile(
                    dense: true,
                    title: Text(
                      [?group.title, ?group.sourceName].join(' · '),
                      style: Theme.of(context).textTheme.labelLarge,
                    ),
                  ),
                for (final config in group.configs)
                  ListTile(
                    title: Text(config.name),
                    subtitle: config.isTemplate ? const Text('Template') : null,
                    onTap: () => Navigator.pop(context, config),
                  ),
              ],
            ],
          );
        },
      ),
    );
  }
}
