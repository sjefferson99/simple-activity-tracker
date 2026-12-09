import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../../core/tracking/activity_mode_controller.dart';
import '../../core/tracking/longest_run_controller.dart';
import '../../core/tracking/split_plan_controller.dart';
import '../../core/units/units.dart';
import '../../domain/tracking/activity_mode.dart';
import '../../domain/tracking/longest_run_guideline.dart';

/// The planned run against the longest run in the last 30 days (issue
/// #227), or null when there's nothing to compare: not a run, no planned
/// distance, or no longest run known.
final longestRunCheckProvider = Provider<LongestRunCheck?>((ref) {
  if (ref.watch(activityModeControllerProvider) != ActivityMode.running) {
    return null;
  }
  final longest = ref.watch(longestRunControllerProvider);
  if (!longest.known) return null;
  return checkAgainstLongestRun(
    plannedMeters: plannedRunDistanceMeters(
      ref.watch(splitPlanControllerProvider),
    ),
    longestMeters: longest.distanceMeters,
  );
});

/// The Splits screen's line about the longest run in the last 30 days, and
/// an advisory warning when the custom plan is more than 10% longer (issue
/// #227). Shown for runs only. Uses the runs recorded on this phone, plus
/// the server's history when signed in to one at API level 10 or newer.
/// Refreshes as the screen opens, so a run since the app started counts.
class LongestRunNote extends ConsumerStatefulWidget {
  const LongestRunNote({super.key});

  @override
  ConsumerState<LongestRunNote> createState() => _LongestRunNoteState();
}

class _LongestRunNoteState extends ConsumerState<LongestRunNote> {
  @override
  void initState() {
    super.initState();
    ref.read(longestRunControllerProvider.notifier).refresh();
  }

  @override
  Widget build(BuildContext context) {
    if (ref.watch(activityModeControllerProvider) != ActivityMode.running) {
      return const SizedBox.shrink();
    }
    final longest = ref.watch(longestRunControllerProvider);
    if (!longest.known) return const SizedBox.shrink();
    final unit = ref
        .watch(splitPlanControllerProvider)
        .base
        .effectiveDistanceUnit;
    final check = ref.watch(longestRunCheckProvider);
    final distance = longest.distanceMeters;
    final startedAt = longest.startedAt;
    final theme = Theme.of(context);

    // Without the server's history, say the phone's runs are all it knows.
    final where = longest.includesServer ? '' : ' on this phone';
    final info = distance == null
        ? 'No runs$where in the last $kLongestRunWindowDays days.'
        : 'Longest run$where in the last $kLongestRunWindowDays days: '
              '${formatSplitSizeMeters(distance, unit)}'
              '${startedAt == null ? '' : ' (${formatShortDate(startedAt)})'}';

    return Column(
      key: const ValueKey('longest_run_note'),
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        Text(
          info,
          style: theme.textTheme.bodyMedium?.copyWith(
            color: theme.colorScheme.onSurfaceVariant,
          ),
        ),
        if (check != null && check.overGuideline) ...[
          const SizedBox(height: 8),
          Container(
            key: const ValueKey('longest_run_warning'),
            padding: const EdgeInsets.all(12),
            decoration: BoxDecoration(
              color: theme.colorScheme.errorContainer,
              borderRadius: BorderRadius.circular(8),
            ),
            child: Row(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                Icon(
                  Icons.warning_amber,
                  color: theme.colorScheme.onErrorContainer,
                ),
                const SizedBox(width: 8),
                Expanded(
                  child: Text(
                    'This plan is ${check.displayPercent}% longer than your '
                    'longest run in the last $kLongestRunWindowDays days. Runs '
                    'more than 10% longer have been linked to more overuse '
                    'injuries. Consider a shorter plan.',
                    style: TextStyle(color: theme.colorScheme.onErrorContainer),
                  ),
                ),
              ],
            ),
          ),
        ],
      ],
    );
  }
}

/// The home screen's one-line version of the warning, under the splits
/// summary: shown only when the plan is more than 10% longer.
class LongestRunWarningLine extends ConsumerWidget {
  const LongestRunWarningLine({super.key});

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final check = ref.watch(longestRunCheckProvider);
    if (check == null || !check.overGuideline) return const SizedBox.shrink();
    final colour = Theme.of(context).colorScheme.error;
    return Row(
      key: const ValueKey('longest_run_warning_line'),
      mainAxisAlignment: MainAxisAlignment.center,
      mainAxisSize: MainAxisSize.min,
      children: [
        Icon(Icons.warning_amber, size: 16, color: colour),
        const SizedBox(width: 4),
        Flexible(
          child: Text(
            '${check.displayPercent}% longer than your longest run in '
            '$kLongestRunWindowDays days',
            overflow: TextOverflow.ellipsis,
            style: TextStyle(color: colour),
          ),
        ),
      ],
    );
  }
}
