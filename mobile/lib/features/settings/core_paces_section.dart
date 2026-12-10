import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../../core/tracking/core_paces_controller.dart';
import '../../core/tracking/split_plan_controller.dart';
import '../../domain/tracking/run_paces.dart';
import '../splits/pace_widgets.dart';

/// Settings → Paces (issue #277): the four core paces run plans can name.
/// Synced with the server's Settings page from API level 11; otherwise kept
/// on this phone. Entered in the current run plan's units (pace or speed,
/// km or mi).
class CorePacesSection extends ConsumerStatefulWidget {
  const CorePacesSection({super.key});

  @override
  ConsumerState<CorePacesSection> createState() => _CorePacesSectionState();
}

class _CorePacesSectionState extends ConsumerState<CorePacesSection> {
  @override
  void initState() {
    super.initState();
    // Picks up a change made on the web and sends anything still waiting.
    Future.microtask(() => ref.read(corePacesControllerProvider.notifier).refresh());
  }

  @override
  Widget build(BuildContext context) {
    final settings = ref.watch(corePacesControllerProvider);
    final unit = targetUnitOf(ref.watch(splitPlanControllerProvider));
    final theme = Theme.of(context);
    final note = settings.serverUnsupported
        ? 'Your server is too old to sync these, so they are kept on this phone.'
        : settings.pending
        ? 'Not synced to your server yet.'
        : null;

    Future<void> edit(CorePace pace) async {
      final current = settings.paces.of(pace);
      final result = await showPaceDialog(
        context,
        title: pace.label,
        unit: unit,
        askName: false,
        initial: current == null ? null : RunPace(name: '', targetMps: current),
        allowClear: current != null,
      );
      if (result == null) return;
      await ref
          .read(corePacesControllerProvider.notifier)
          .setPace(pace, result.targetMps > 0 ? result.targetMps : null);
    }

    return Column(
      key: const ValueKey('core_paces_section'),
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        Text('Paces', style: theme.textTheme.titleMedium),
        const SizedBox(height: 4),
        Text(
          'Run plans can use these as targets. Leave one unset if you don\'t '
          'use it; a run plan that needs it won\'t start until it\'s set.',
          style: theme.textTheme.bodySmall,
        ),
        for (final pace in CorePace.values)
          ListTile(
            key: ValueKey('core_pace-${pace.key}'),
            contentPadding: EdgeInsets.zero,
            title: Text(pace.label),
            subtitle: Text(switch (settings.paces.of(pace)) {
              final double mps => formatPaceValue(mps, unit),
              null => 'Not set',
            }),
            trailing: const Icon(Icons.edit_outlined),
            onTap: () => edit(pace),
          ),
        if (note != null) Text(note, style: theme.textTheme.bodySmall),
      ],
    );
  }
}
