import 'dart:async';

import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../../core/audio/split_audio_settings_controller.dart';
import '../../core/tracking/core_paces_controller.dart';
import '../../core/tracking/longest_run_controller.dart';
import '../../core/tracking/split_plan_controller.dart';
import '../../core/units/units.dart';
import '../../domain/tracking/run_paces.dart';
import '../../domain/tracking/split_plan.dart';
import '../../domain/tracking/split_plan_estimate.dart';
import '../../domain/tracking/split_preference.dart';
import '../../domain/tracking/split_target.dart';
import 'longest_run_note.dart';
import 'hr_target_widgets.dart';
import 'pace_widgets.dart';
import 'saved_split_configs_section.dart';

/// Configuration screen for the run's split plan (issue #99): split
/// type/size, a pace-or-speed preference for targets, and either a rolling
/// (repeating) plan with an optional single target or a custom plan of
/// individually sized/targeted splits. Reached from the home screen (a
/// summary row shown while idle) and from Settings — see docs/
/// SPLIT-TARGETS-PLAN.md §5.5. Persistence is immediate on every committed
/// field, same as the old Settings section this replaces; there is no Save
/// button.
class SplitsScreen extends ConsumerWidget {
  const SplitsScreen({super.key});

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    // Named targets (issue #277) shown with today's values; edits keep the
    // names, and the run fills the numbers in again when it starts.
    final plan = ref
        .watch(splitPlanControllerProvider)
        .withPacesFilled(ref.watch(corePacesControllerProvider).paces);
    final notifier = ref.read(splitPlanControllerProvider.notifier);

    return Scaffold(
      appBar: AppBar(title: const Text('Run plan')),
      body: SafeArea(
        child: RefreshIndicator(
          // Pull-to-refresh reloads the saved-configs list from the server
          // (issue #126 follow-up) — the rest of the screen has nothing to
          // "refresh" (it's all local, immediately-persisted state), so this
          // only ever needs to touch the saved-configs provider.
          onRefresh: () {
            // Issue #227's longest run updates on its own; the spinner
            // only waits for the saved configs.
            unawaited(ref.read(longestRunControllerProvider.notifier).refresh());
            return refreshSavedSplitConfigs(ref);
          },
          // One scrolling column, not a ListView: the screen is a handful of
          // tall sections (the saved run plans, up to 50 split rows), and a
          // lazy list estimated its length from whichever were built and
          // rebuilt each one as it came back into view, so scrolling jumped.
          // The content is bounded, so building it all is cheap.
          child: SingleChildScrollView(
            // Always scrollable so pull-to-refresh works even when the
            // content is shorter than the screen.
            physics: const AlwaysScrollableScrollPhysics(),
            padding: const EdgeInsets.all(16),
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.stretch,
              children: [
                const SavedSplitConfigsSection(),
                const SizedBox(height: 24),
                const Divider(),
                const SizedBox(height: 16),
                _SplitTypeSection(plan: plan, notifier: notifier),
                if (plan.base.kind == SplitKind.timeMin) ...[
                  const SizedBox(height: 24),
                  _DisplayUnitsSection(plan: plan, notifier: notifier),
                ],
                const SizedBox(height: 24),
                const Divider(),
                const SizedBox(height: 16),
                _TargetsAsSection(plan: plan, notifier: notifier),
                const SizedBox(height: 24),
                const Divider(),
                const SizedBox(height: 16),
                _RunPacesSection(plan: plan, notifier: notifier),
                const SizedBox(height: 24),
                const Divider(),
                const SizedBox(height: 16),
                _PlanTypeSection(plan: plan, notifier: notifier),
                const SizedBox(height: 16),
                if (plan.isCustom)
                  _CustomPlanSection(plan: plan, notifier: notifier)
                else
                  _RollingPlanSection(plan: plan, notifier: notifier),
                // Issue #227: runs only; the phone's runs, plus the server's
                // history when there's one that can say.
                const SizedBox(height: 16),
                const LongestRunNote(),
                const SizedBox(height: 8),
                const Divider(),
                const SizedBox(height: 16),
                const _AudioCuesSection(),
              ],
            ),
          ),
        ),
      ),
    );
  }
}

/// Audio cue toggles (issue #125): a beep on split change, a beep pattern on
/// a target-verdict change, and optional spoken announcements. Lives here
/// rather than in a separate screen since it's one more piece of "how a run
/// is captured/experienced" configuration, same reasoning as every other
/// section on this screen (see the class doc above).
///
/// No separate master on/off (removed 2026-09-21, issue #125 follow-up) —
/// each toggle below is independently visible and effective; "audio cues
/// enabled at all" is just whether any of the four is on
/// ([SplitAudioSettings.anyEnabled]), so a fifth switch that only gated the
/// other four would have been a step with no real choice behind it.
class _AudioCuesSection extends ConsumerWidget {
  const _AudioCuesSection();

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final settings = ref.watch(splitAudioSettingsControllerProvider);
    final notifier = ref.read(splitAudioSettingsControllerProvider.notifier);

    return Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        Text('Audio cues', style: Theme.of(context).textTheme.titleMedium),
        const SizedBox(height: 8),
        Text(
          'Beeps and optional spoken announcements as splits change during a '
          'run. Not available for cycling, which has no split targets.',
          style: Theme.of(context).textTheme.bodySmall,
        ),
        const SizedBox(height: 8),
        SwitchListTile(
          contentPadding: EdgeInsets.zero,
          title: const Text('Beep on split change'),
          value: settings.beepOnSplitChange,
          onChanged: (value) =>
              notifier.update(settings.copyWith(beepOnSplitChange: value)),
        ),
        SwitchListTile(
          contentPadding: EdgeInsets.zero,
          title: const Text('Beep on target correction'),
          subtitle: const Text(
            'Two beeps too fast, three too slow (repeated every minute '
            'while off target), one long beep back on target — only fires '
            'for a split with a target set.',
          ),
          value: settings.beepOnVerdictChange,
          onChanged: (value) =>
              notifier.update(settings.copyWith(beepOnVerdictChange: value)),
        ),
        SwitchListTile(
          contentPadding: EdgeInsets.zero,
          title: const Text('Announce current split target'),
          subtitle: const Text(
            'Speak the target pace/speed whenever a split starts, including '
            'the first on Start — "No target" with none set.',
          ),
          value: settings.announceSplitTarget,
          onChanged: (value) =>
              notifier.update(settings.copyWith(announceSplitTarget: value)),
        ),
        SwitchListTile(
          contentPadding: EdgeInsets.zero,
          title: const Text('Announce pace correction'),
          subtitle: const Text(
            'Speak too-fast/too-slow, by how much, and the target (repeated '
            'every minute while off target) — or "back on target" — only '
            'fires for a split with a target set.',
          ),
          value: settings.announceVerdictCorrection,
          onChanged: (value) => notifier.update(
            settings.copyWith(announceVerdictCorrection: value),
          ),
        ),
      ],
    );
  }
}

/// The [SpeedUnit] targets are entered/shown in, per [SplitPlan.targetsAsPace]
/// and the plan's effective distance unit — one member reused across every
/// target field on this screen.
SpeedUnit _targetUnit(SplitPlan plan) => targetUnitOf(plan);

class _SplitTypeSection extends StatelessWidget {
  final SplitPlan plan;
  final SplitPlanController notifier;

  const _SplitTypeSection({required this.plan, required this.notifier});

  @override
  Widget build(BuildContext context) {
    return Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        Text('Split type', style: Theme.of(context).textTheme.titleMedium),
        const SizedBox(height: 8),
        Text(
          'Choose how splits are measured for new activities, recorded with '
          'each activity and used as the default when viewing it on the web.',
          style: Theme.of(context).textTheme.bodySmall,
        ),
        const SizedBox(height: 12),
        SegmentedButton<SplitKind>(
          segments: const [
            ButtonSegment(
              value: SplitKind.distanceKm,
              label: SizedBox(
                width: 88,
                child: Center(child: Text('Km', softWrap: false)),
              ),
            ),
            ButtonSegment(
              value: SplitKind.distanceMi,
              label: SizedBox(
                width: 88,
                child: Center(child: Text('Miles', softWrap: false)),
              ),
            ),
            ButtonSegment(
              value: SplitKind.timeMin,
              label: SizedBox(
                width: 88,
                child: Center(child: Text('Minutes', softWrap: false)),
              ),
            ),
          ],
          showSelectedIcon: false,
          selected: {plan.base.kind},
          onSelectionChanged: (selection) =>
              _changeKind(context, selection.first),
        ),
        const SizedBox(height: 12),
        if (!plan.isCustom)
          Row(
            children: [
              const Text('Every'),
              const SizedBox(width: 8),
              SizedBox(
                width: 72,
                child: _CommittingTextField(
                  key: ValueKey(plan.base.value),
                  initialValue: '${plan.base.value}',
                  parse: (text) =>
                      int.tryParse(text)?.let((v) => v > 0 ? v : null),
                  format: (v) => '$v',
                  onCommit: (value) => notifier.select(
                    plan.copyWith(
                      base: SplitPreference(
                        kind: plan.base.kind,
                        value: value,
                        timeSplitDisplayUnit: plan.base.timeSplitDisplayUnit,
                      ),
                    ),
                  ),
                ),
              ),
              const SizedBox(width: 8),
              Text(_unitLabel(plan.base.kind)),
            ],
          ),
      ],
    );
  }

  /// Changing the split type when a custom plan is defined makes every
  /// existing custom size meaningless (a 400m rep has no sensible reading
  /// once the plan becomes minutes-based) — confirm before clearing it.
  Future<void> _changeKind(BuildContext context, SplitKind kind) async {
    if (kind == plan.base.kind) return;

    if (plan.isCustom) {
      final confirmed = await showDialog<bool>(
        context: context,
        builder: (context) => AlertDialog(
          title: const Text('Change split type?'),
          content: const Text(
            'Changing the split type clears the custom splits, since their '
            'sizes only make sense for the current type.',
          ),
          actions: [
            TextButton(
              onPressed: () => Navigator.of(context).pop(false),
              child: const Text('Cancel'),
            ),
            FilledButton(
              onPressed: () => Navigator.of(context).pop(true),
              child: const Text('Change'),
            ),
          ],
        ),
      );
      if (confirmed != true) return;
    }

    await notifier.select(
      plan.copyWith(
        base: SplitPreference(
          kind: kind,
          value: plan.base.value,
          timeSplitDisplayUnit: plan.base.timeSplitDisplayUnit,
        ),
        customSplits: const [],
      ),
    );
  }

  String _unitLabel(SplitKind kind) => switch (kind) {
    SplitKind.distanceKm => 'km',
    SplitKind.distanceMi => 'mi',
    SplitKind.timeMin => 'min',
  };
}

class _DisplayUnitsSection extends StatelessWidget {
  final SplitPlan plan;
  final SplitPlanController notifier;

  const _DisplayUnitsSection({required this.plan, required this.notifier});

  @override
  Widget build(BuildContext context) {
    return Row(
      children: [
        const Text('Display units'),
        const SizedBox(width: 8),
        SegmentedButton<DistanceUnit>(
          segments: const [
            ButtonSegment(
              value: DistanceUnit.km,
              label: SizedBox(
                width: 72,
                child: Center(child: Text('Km', softWrap: false)),
              ),
            ),
            ButtonSegment(
              value: DistanceUnit.mi,
              label: SizedBox(
                width: 72,
                child: Center(child: Text('Miles', softWrap: false)),
              ),
            ),
          ],
          showSelectedIcon: false,
          selected: {plan.base.timeSplitDisplayUnit},
          onSelectionChanged: (selection) => notifier.select(
            plan.copyWith(
              base: SplitPreference(
                kind: plan.base.kind,
                value: plan.base.value,
                timeSplitDisplayUnit: selection.first,
              ),
            ),
          ),
        ),
      ],
    );
  }
}

class _TargetsAsSection extends StatelessWidget {
  final SplitPlan plan;
  final SplitPlanController notifier;

  const _TargetsAsSection({required this.plan, required this.notifier});

  @override
  Widget build(BuildContext context) {
    final unit = plan.base.effectiveDistanceUnit;
    final paceLabel = unit == DistanceUnit.mi ? 'min/mi' : 'min/km';
    final speedLabel = unit == DistanceUnit.mi ? 'mph' : 'km/h';

    return Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        Text('Targets as', style: Theme.of(context).textTheme.titleMedium),
        const SizedBox(height: 8),
        Text(
          'How split targets are entered and shown, and the live screen\'s '
          'starting speed/pace toggle.',
          style: Theme.of(context).textTheme.bodySmall,
        ),
        const SizedBox(height: 12),
        SegmentedButton<bool>(
          segments: [
            ButtonSegment(value: true, label: Text(paceLabel)),
            ButtonSegment(value: false, label: Text(speedLabel)),
          ],
          showSelectedIcon: false,
          selected: {plan.targetsAsPace},
          onSelectionChanged: (selection) =>
              notifier.select(plan.copyWith(targetsAsPace: selection.first)),
        ),
        const SizedBox(height: 8),
        // Issue #271: recorded in the GPX, so the server judges the
        // activity the same way after upload.
        SwitchListTile(
          contentPadding: EdgeInsets.zero,
          title: const Text('Judge targets on grade adjusted pace'),
          subtitle: const Text(
            'Compare each split with its target as if it were run on flat '
            'ground, so a slow climb isn\'t counted as a miss. Live, this '
            'needs a phone with a barometer; without one, splits are judged '
            'on actual pace.',
          ),
          value: plan.targetsOnGap,
          onChanged: (value) =>
              notifier.select(plan.copyWith(targetsOnGap: value)),
        ),
      ],
    );
  }
}

class _PlanTypeSection extends StatelessWidget {
  final SplitPlan plan;
  final SplitPlanController notifier;

  const _PlanTypeSection({required this.plan, required this.notifier});

  @override
  Widget build(BuildContext context) {
    return Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        Text('Run plan', style: Theme.of(context).textTheme.titleMedium),
        const SizedBox(height: 8),
        Text(
          plan.isCustom
              ? 'A custom run plan: each split below can have its own size and '
                    'target, and a repeat runs a group of splits several '
                    'times (intervals). Once the run plan ends, splits continue '
                    'at the base size above with no target.'
              : 'A rolling run plan: every split is the base size above, '
                    'optionally with one target that applies to all of them.',
          style: Theme.of(context).textTheme.bodySmall,
        ),
        const SizedBox(height: 12),
        SegmentedButton<bool>(
          segments: const [
            ButtonSegment(value: false, label: Text('Rolling')),
            ButtonSegment(value: true, label: Text('Custom')),
          ],
          showSelectedIcon: false,
          selected: {plan.isCustom},
          onSelectionChanged: (selection) {
            final wantsCustom = selection.first;
            if (wantsCustom == plan.isCustom) return;
            notifier.select(
              wantsCustom
                  ? plan.copyWith(
                      customSplits: [
                        PlannedSplit(
                          size: _rollingSizeInPlanUnits(plan.base),
                          targetSpeedMps: plan.rollingTargetSpeedMps,
                          targetMode: plan.rollingTargetMode,
                          paceName: plan.rollingTargetPace,
                          hrTarget: plan.rollingHrTarget,
                        ),
                      ],
                    )
                  : plan.copyWith(customSplits: const []),
            );
          },
        ),
      ],
    );
  }
}

double _rollingSizeInPlanUnits(SplitPreference base) => switch (base.kind) {
  SplitKind.distanceKm => base.value * 1000.0,
  SplitKind.distanceMi => base.value * metersPerMile,
  SplitKind.timeMin => base.value * 60.0,
};

class _RollingPlanSection extends StatelessWidget {
  final SplitPlan plan;
  final SplitPlanController notifier;

  const _RollingPlanSection({required this.plan, required this.notifier});

  @override
  Widget build(BuildContext context) {
    final unit = _targetUnit(plan);
    final target = plan.rollingTargetSpeedMps;

    return Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        Row(
          children: [
            const Text('Target'),
            const SizedBox(width: 4),
            _TargetModeButton(
              key: const ValueKey('rolling_target_mode'),
              mode: plan.rollingTargetMode,
              unit: unit,
              onChanged: (mode) =>
                  notifier.select(plan.copyWith(rollingTargetMode: mode)),
            ),
            const SizedBox(width: 4),
            // As on the web: what the target follows, then the number.
            Flexible(
              child: PacePickerButton(
                key: const ValueKey('rolling_target_pace'),
                plan: plan,
                paceName: plan.rollingTargetPace,
                unit: unit,
                onSelected: (name) => notifier.select(
                  name == pacePickerNumber
                      ? plan.copyWith(clearRollingPace: true)
                      : plan.copyWith(rollingTargetPace: name),
                ),
              ),
            ),
            if (plan.rollingTargetPace == null) ...[
              const SizedBox(width: 8),
              SizedBox(
                width: 72,
                child: _CommittingTextField(
                  key: ValueKey(
                    'rolling_target-${plan.rollingTargetSpeedMps}-${unit.name}',
                  ),
                  initialValue: target != null
                      ? formatTargetForEditing(target, unit)
                      : '',
                  hintText: unit.isPace ? 'm:ss' : '0.0',
                  parse: (text) => unit.isPace
                      ? parsePaceToMps(text, unit)
                      : parseSpeedToMps(text, unit),
                  format: (v) => formatTargetForEditing(v, unit),
                  onCommit: (value) => notifier.select(
                    plan.copyWith(rollingTargetSpeedMps: value),
                  ),
                ),
              ),
              const SizedBox(width: 4),
              Text(unit.suffix),
            ],
            if (target != null || plan.rollingTargetPace != null) ...[
              IconButton(
                icon: const Icon(Icons.close, size: 18),
                tooltip: 'Clear target',
                onPressed: () =>
                    notifier.select(plan.copyWith(clearRollingTarget: true)),
              ),
            ],
          ],
        ),
        if (plan.rollingTargetPace != null && target == null) ...[
          const SizedBox(height: 4),
          _UnsetPaceHint(name: plan.rollingTargetPace!),
        ],
        if (target != null) ...[
          const SizedBox(height: 4),
          Text(
            '= ${_equivalentHint(plan, target, unit)}',
            style: Theme.of(context).textTheme.bodySmall,
          ),
          if (plan.rollingTargetMode.isBound)
            Text(
              _boundHint(plan.rollingTargetMode),
              style: Theme.of(context).textTheme.bodySmall,
            ),
        ],
        // Every rolling split's heart rate target (issue #249).
        HrTargetButton(
          key: const ValueKey('rolling_hr_target'),
          target: plan.rollingHrTarget,
          onChanged: (target) => notifier.select(
            target == null
                ? plan.copyWith(clearRollingHrTarget: true)
                : plan.copyWith(rollingHrTarget: target),
          ),
        ),
      ],
    );
  }

  String _equivalentHint(SplitPlan plan, double targetMps, SpeedUnit unit) =>
      _formatEstimate(
        plan,
        estimateSplit(
          plan.base.kind,
          _rollingSizeInPlanUnits(plan.base),
          targetMps,
        ),
        suffix: ' per split',
      );
}

/// The "other" dimension of a split estimate — the time a distance split
/// takes at its target, or the distance a time split covers — or an empty
/// string when there's no target. [suffix] is only appended to a time.
String _formatEstimate(
  SplitPlan plan,
  SplitEstimate estimate, {
  String suffix = '',
}) {
  if (plan.base.kind == SplitKind.timeMin) {
    final meters = estimate.distanceMeters;
    return meters == null
        ? ''
        : formatSplitSizeMeters(meters, plan.base.effectiveDistanceUnit);
  }
  final seconds = estimate.durationSeconds;
  return seconds == null
      ? ''
      : '${formatMinSec(Duration(milliseconds: (seconds * 1000).round()))}$suffix';
}

class _CustomPlanSection extends StatelessWidget {
  final SplitPlan plan;
  final SplitPlanController notifier;

  const _CustomPlanSection({required this.plan, required this.notifier});

  @override
  Widget build(BuildContext context) {
    final unit = _targetUnit(plan);
    final entries = plan.customEntries;
    final total = plan.customSplits.length;
    final firstSplit = plan.customSplits.first;
    final last = plan.customSplits.last;

    void selectEntries(List<PlanEntry> updated) =>
        notifier.select(plan.copyWith(customEntries: updated));

    void replaceEntry(int e, PlanEntry? updated) {
      final next = [...entries];
      if (updated == null) {
        next.removeAt(e);
      } else {
        next[e] = updated;
      }
      selectEntries(next);
    }

    // "Apply target to all" sits on the plan's first row, whichever kind of
    // entry that is.
    // The first split's heart rate target goes with it (issue #249).
    final VoidCallback? applyFirstTargetToAll =
        firstSplit.targetSpeedMps == null &&
            firstSplit.paceName == null &&
            firstSplit.hrTarget == null
        ? null
        : () {
            PlannedSplit withTarget(PlannedSplit s) => PlannedSplit(
              size: s.size,
              targetSpeedMps: firstSplit.targetSpeedMps,
              targetMode: firstSplit.targetMode,
              paceName: firstSplit.paceName,
              hrTarget: firstSplit.hrTarget,
            );
            selectEntries([
              for (final entry in entries)
                switch (entry) {
                  SingleSplitEntry(:final split) => SingleSplitEntry(
                    withTarget(split),
                  ),
                  RepeatBlock() => entry.copyWith(
                    splits: [for (final s in entry.splits) withTarget(s)],
                  ),
                },
            ]);
          };

    final rows = <Widget>[];
    var position = 0; // 0-based flat index of the entry's first split
    for (var e = 0; e < entries.length; e++) {
      final entry = entries[e];
      final isFirst = e == 0;
      switch (entry) {
        case SingleSplitEntry(:final split):
          final index = position;
          rows.add(
            _CustomSplitRow(
              key: ValueKey(index),
              id: '$index',
              label: '#${index + 1}',
              split: split,
              plan: plan,
              unit: unit,
              onChanged: (updated) =>
                  replaceEntry(e, SingleSplitEntry(updated)),
              onDelete: entries.length > 1 ? () => replaceEntry(e, null) : null,
              onApplyTargetToAll: isFirst ? applyFirstTargetToAll : null,
            ),
          );
        case RepeatBlock():
          rows.add(
            _RepeatBlockCard(
              key: ValueKey('repeat_block-$e'),
              blockIndex: e,
              firstPosition: position,
              block: entry,
              plan: plan,
              unit: unit,
              onChanged: (updated) => replaceEntry(e, updated),
              onDelete: entries.length > 1 ? () => replaceEntry(e, null) : null,
              onApplyTargetToAll: isFirst ? applyFirstTargetToAll : null,
            ),
          );
      }
      position += entry.expand().length;
    }

    return Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        // The count field resizes a flat list of splits; once the plan has
        // a repeat block, "how many splits" is the blocks' business, so
        // just show the expanded total against the cap.
        if (plan.hasRepeatBlocks)
          Text(
            '$total of $maxCustomSplits splits after repeats',
            key: const ValueKey('custom_plan_expanded_count'),
          )
        else
          Row(
            children: [
              const Text('Number of splits'),
              const SizedBox(width: 8),
              SizedBox(
                width: 64,
                child: _CommittingTextField(
                  key: ValueKey(plan.customSplits.length),
                  initialValue: '${plan.customSplits.length}',
                  parse: (text) => int.tryParse(text)
                      ?.let((v) => (v > 0 && v <= maxCustomSplits) ? v : null),
                  format: (v) => '$v',
                  onCommit: (count) => _changeCount(context, count),
                ),
              ),
            ],
          ),
        const SizedBox(height: 12),
        ...rows,
        const SizedBox(height: 8),
        Wrap(
          spacing: 8,
          runSpacing: 8,
          children: [
            OutlinedButton.icon(
              onPressed: total >= maxCustomSplits
                  ? null
                  : () => selectEntries([...entries, SingleSplitEntry(last)]),
              icon: const Icon(Icons.add),
              label: const Text('Add split'),
            ),
            // A new block starts as 2 x [last split, last split]: the
            // smallest block that's actually a repeat of a work/rest pair.
            OutlinedButton.icon(
              onPressed: total + 4 > maxCustomSplits
                  ? null
                  : () => selectEntries([
                      ...entries,
                      RepeatBlock(count: 2, splits: [last, last]),
                    ]),
              icon: const Icon(Icons.repeat),
              label: const Text('Add repeat'),
            ),
          ],
        ),
        const SizedBox(height: 12),
        _CustomPlanTotals(plan: plan),
      ],
    );
  }

  Future<void> _changeCount(BuildContext context, int count) async {
    final splits = plan.customSplits;
    if (count < splits.length) {
      final confirmed = await showDialog<bool>(
        context: context,
        builder: (context) => AlertDialog(
          title: const Text('Remove splits?'),
          content: Text(
            'Reducing the split count to $count discards the last '
            '${splits.length - count} configured split'
            '${splits.length - count == 1 ? '' : 's'}, including any targets '
            'set on them.',
          ),
          actions: [
            TextButton(
              onPressed: () => Navigator.of(context).pop(false),
              child: const Text('Cancel'),
            ),
            FilledButton(
              onPressed: () => Navigator.of(context).pop(true),
              child: const Text('Remove'),
            ),
          ],
        ),
      );
      if (confirmed != true) return;
    }
    await notifier.select(plan.copyWith(customSplits: _resized(splits, count)));
  }

  List<PlannedSplit> _resized(List<PlannedSplit> splits, int count) {
    if (count == splits.length) return splits;
    if (count < splits.length) return splits.sublist(0, count);
    final fill = splits.isEmpty
        ? PlannedSplit(size: _rollingSizeInPlanUnits(plan.base))
        : splits.last;
    return [...splits, for (var i = splits.length; i < count; i++) fill];
  }
}

/// Issue #134: the whole custom plan summed — total distance and time at the
/// splits' targets. The dimension the plan is measured in is always shown;
/// the derived one needs a target on every split, since a partial sum would
/// understate it.
class _CustomPlanTotals extends StatelessWidget {
  final SplitPlan plan;

  const _CustomPlanTotals({required this.plan});

  @override
  Widget build(BuildContext context) {
    final totals = estimateCustomPlanTotals(plan);
    final distance = totals.distanceMeters;
    final duration = totals.durationSeconds;
    final missing = totals.untargetedCount;
    final missingNote =
        '$missing split${missing == 1 ? '' : 's'} without a target';

    final distanceText = distance != null
        ? formatSplitSizeMeters(distance, plan.base.effectiveDistanceUnit)
        : '— ($missingNote)';
    final durationText = duration != null
        ? formatDuration(Duration(milliseconds: (duration * 1000).round()))
        : '— ($missingNote)';

    return Column(
      key: const ValueKey('custom_plan_totals'),
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        Text('Total', style: Theme.of(context).textTheme.titleSmall),
        const SizedBox(height: 4),
        Text('Distance: $distanceText'),
        Text('Time: $durationText'),
      ],
    );
  }
}

/// Issue #225: one `N x [split, split, ...]` entry of a custom plan, drawn
/// as an outlined box holding its repeat count and its own split rows. The
/// 50-split cap applies to the expanded plan, so the count and "Add split
/// to repeat" both refuse anything that would push the total past it.
class _RepeatBlockCard extends StatelessWidget {
  final int blockIndex;

  /// 0-based flat index of this block's first split in the expanded plan.
  final int firstPosition;
  final RepeatBlock block;
  final SplitPlan plan;
  final SpeedUnit unit;
  final ValueChanged<RepeatBlock> onChanged;
  final VoidCallback? onDelete;
  final VoidCallback? onApplyTargetToAll;

  const _RepeatBlockCard({
    super.key,
    required this.blockIndex,
    required this.firstPosition,
    required this.block,
    required this.plan,
    required this.unit,
    required this.onChanged,
    required this.onDelete,
    required this.onApplyTargetToAll,
  });

  @override
  Widget build(BuildContext context) {
    final total = plan.customSplits.length;
    final others = total - block.count * block.splits.length;
    final first = firstPosition + 1;
    final lastPosition = firstPosition + block.count * block.splits.length;

    return Container(
      margin: const EdgeInsets.symmetric(vertical: 6),
      padding: const EdgeInsets.fromLTRB(8, 4, 0, 4),
      decoration: BoxDecoration(
        border: Border.all(color: Theme.of(context).colorScheme.outlineVariant),
        borderRadius: BorderRadius.circular(8),
      ),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Row(
            children: [
              const Text('Repeat'),
              const SizedBox(width: 8),
              SizedBox(
                width: 48,
                child: _CommittingTextField(
                  key: ValueKey('repeat_count-$blockIndex-${block.count}'),
                  initialValue: '${block.count}',
                  parse: (text) => int.tryParse(text)?.let(
                    (v) =>
                        v >= 1 &&
                            others + v * block.splits.length <= maxCustomSplits
                        ? v
                        : null,
                  ),
                  format: (v) => '$v',
                  onCommit: (count) => onChanged(block.copyWith(count: count)),
                ),
              ),
              const SizedBox(width: 8),
              Expanded(
                child: Text(
                  'times (splits #$first–#$lastPosition)',
                  style: Theme.of(context).textTheme.bodySmall,
                ),
              ),
              if (onDelete != null)
                IconButton(
                  icon: const Icon(Icons.delete_sweep_outlined, size: 20),
                  tooltip: 'Delete repeat',
                  onPressed: onDelete,
                ),
            ],
          ),
          for (var j = 0; j < block.splits.length; j++)
            _CustomSplitRow(
              key: ValueKey('repeat_split-$blockIndex-$j'),
              id: 'r$blockIndex.$j',
              label: j < 26 ? String.fromCharCode(0x61 + j) : '${j + 1}',
              split: block.splits[j],
              plan: plan,
              unit: unit,
              onChanged: (updated) {
                final splits = [...block.splits];
                splits[j] = updated;
                onChanged(block.copyWith(splits: splits));
              },
              onDelete: block.splits.length > 1
                  ? () {
                      final splits = [...block.splits]..removeAt(j);
                      onChanged(block.copyWith(splits: splits));
                    }
                  : null,
              onApplyTargetToAll: j == 0 ? onApplyTargetToAll : null,
            ),
          TextButton.icon(
            onPressed: total + block.count > maxCustomSplits
                ? null
                : () => onChanged(
                    block.copyWith(
                      splits: [...block.splits, block.splits.last],
                    ),
                  ),
            icon: const Icon(Icons.add, size: 18),
            label: const Text('Add split to repeat'),
          ),
        ],
      ),
    );
  }
}

class _CustomSplitRow extends StatelessWidget {
  /// Stable id for this row's field keys: the flat index for a single split
  /// (`custom_size-3-…`), `r<block>.<split>` for a split inside a repeat.
  final String id;

  /// Shown at the row's start: `#4` for a single split, `a`/`b`/… inside a
  /// repeat block.
  final String label;
  final PlannedSplit split;
  final SplitPlan plan;
  final SpeedUnit unit;
  final ValueChanged<PlannedSplit> onChanged;
  final VoidCallback? onDelete;
  final VoidCallback? onApplyTargetToAll;

  const _CustomSplitRow({
    super.key,
    required this.id,
    required this.label,
    required this.split,
    required this.plan,
    required this.unit,
    required this.onChanged,
    required this.onDelete,
    required this.onApplyTargetToAll,
  });

  @override
  Widget build(BuildContext context) {
    final isTimeKind = plan.base.kind == SplitKind.timeMin;
    final sizeHint = isTimeKind
        ? formatSplitSizeSeconds(split.size)
        : formatSplitSizeMeters(split.size, plan.base.effectiveDistanceUnit);

    return Padding(
      padding: const EdgeInsets.symmetric(vertical: 6),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Row(
            children: [
              SizedBox(
                width: 28,
                child: Text(
                  label,
                  style: Theme.of(context).textTheme.bodySmall,
                ),
              ),
              SizedBox(
                width: 72,
                child: _CommittingTextField(
                  // Keyed on the row's own committed value (same pattern as
                  // the rolling target field) — without this, editing one
                  // row while another row's field keeps the same widget
                  // identity across a rebuild can leave a field showing
                  // stale text whose underlying model value never actually
                  // matched what was typed (a real bug found on-device: a
                  // custom split's size field silently reverted to an
                  // earlier value instead of the one just committed).
                  key: ValueKey('custom_size-$id-${split.size}'),
                  initialValue: isTimeKind
                      ? formatMinSec(
                          Duration(milliseconds: (split.size * 1000).round()),
                        )
                      : _sizeToDecimalText(
                          split.size,
                          plan.base.effectiveDistanceUnit,
                        ),
                  hintText: isTimeKind ? 'm:ss' : sizeHint,
                  parse: (text) => isTimeKind
                      ? parseMinSec(
                          text,
                          bareNumberAsSeconds: true,
                        )?.inMilliseconds.let((ms) => ms / 1000)
                      : _parseDecimalSize(
                          text,
                          plan.base.effectiveDistanceUnit,
                        ),
                  format: (v) => isTimeKind
                      ? formatMinSec(Duration(milliseconds: (v * 1000).round()))
                      : _sizeToDecimalText(v, plan.base.effectiveDistanceUnit),
                  onCommit: (size) => onChanged(split.copyWith(size: size)),
                ),
              ),
              Text(isTimeKind ? '' : plan.base.effectiveDistanceUnit.label),
              const Spacer(),
              if (onDelete != null)
                IconButton(
                  icon: const Icon(Icons.delete_outline, size: 20),
                  onPressed: onDelete,
                ),
            ],
          ),
          // The target on its own line, ordered as on the web: how it's
          // judged, what it follows (a number or a named pace), the number.
          Padding(
            padding: const EdgeInsets.only(left: 28),
            child: Row(
              children: [
                _TargetModeButton(
                  key: ValueKey('custom_target_mode-$id'),
                  mode: split.targetMode,
                  unit: unit,
                  onChanged: (mode) =>
                      onChanged(split.copyWith(targetMode: mode)),
                ),
                const SizedBox(width: 4),
                Flexible(
                  child: PacePickerButton(
                    key: ValueKey('custom_target_pace-$id'),
                    plan: plan,
                    paceName: split.paceName,
                    unit: unit,
                    // "Number" keeps the pace's value as a typed target.
                    onSelected: (name) => onChanged(
                      name == pacePickerNumber
                          ? split.copyWith(clearPace: true)
                          : split.copyWith(paceName: name),
                    ),
                  ),
                ),
                if (split.paceName == null) ...[
                  const SizedBox(width: 8),
                  SizedBox(
                    width: 80,
                    child: _CommittingTextField(
                      key: ValueKey(
                        'custom_target-$id-${split.targetSpeedMps}-${unit.name}',
                      ),
                      initialValue: split.targetSpeedMps != null
                          ? formatTargetForEditing(split.targetSpeedMps!, unit)
                          : '',
                      hintText: unit.isPace ? 'm:ss' : '0.0',
                      parse: (text) => unit.isPace
                          ? parsePaceToMps(text, unit)
                          : parseSpeedToMps(text, unit),
                      format: (v) => formatTargetForEditing(v, unit),
                      onCommit: (target) =>
                          onChanged(split.copyWith(targetSpeedMps: target)),
                      allowEmpty: true,
                      onCleared: () =>
                          onChanged(split.copyWith(clearTarget: true)),
                    ),
                  ),
                  const SizedBox(width: 4),
                  Text(
                    unit.suffix,
                    style: Theme.of(context).textTheme.bodySmall,
                  ),
                ],
              ],
            ),
          ),
          if (split.paceName != null && split.targetSpeedMps == null)
            Padding(
              padding: const EdgeInsets.only(left: 28),
              child: _UnsetPaceHint(name: split.paceName!),
            ),
          if (split.targetSpeedMps != null)
            Padding(
              padding: const EdgeInsets.only(left: 28),
              child: Text(
                '= ${_formatEstimate(plan, estimateSplit(plan.base.kind, split.size, split.targetSpeedMps))}'
                '${split.targetMode.isBound ? ' · ${_boundHint(split.targetMode)}' : ''}',
                style: Theme.of(context).textTheme.bodySmall,
              ),
            ),
          // The heart rate target (issue #249) on a line of its own: split
          // rows already take two lines, and the pace line is full on a
          // narrow phone.
          Padding(
            padding: const EdgeInsets.only(left: 24),
            child: HrTargetButton(
              key: ValueKey('custom_hr_target-$id'),
              target: split.hrTarget,
              onChanged: (target) => onChanged(
                target == null
                    ? split.copyWith(clearHrTarget: true)
                    : split.copyWith(hrTarget: target),
              ),
            ),
          ),
          if (onApplyTargetToAll != null)
            Padding(
              padding: const EdgeInsets.only(left: 28),
              child: TextButton(
                onPressed: onApplyTargetToAll,
                style: TextButton.styleFrom(
                  padding: EdgeInsets.zero,
                  minimumSize: const Size(0, 32),
                  tapTargetSize: MaterialTapTargetSize.shrinkWrap,
                ),
                child: const Text('Apply target to all'),
              ),
            ),
        ],
      ),
    );
  }

  String _sizeToDecimalText(double meters, DistanceUnit unit) {
    final value = unit == DistanceUnit.mi
        ? meters / metersPerMile
        : meters / 1000;
    final fixed = value.toStringAsFixed(3);
    return fixed
        .replaceFirst(RegExp(r'0+$'), '')
        .replaceFirst(RegExp(r'\.$'), '');
  }

  double? _parseDecimalSize(String text, DistanceUnit unit) {
    final value = double.tryParse(text.trim());
    if (value == null || value <= 0) return null;
    return unit == DistanceUnit.mi ? value * metersPerMile : value * 1000;
  }
}

/// Under a target that names a pace with no value: why there's no target,
/// and that the run won't start like this (P4).
class _UnsetPaceHint extends StatelessWidget {
  final String name;

  const _UnsetPaceHint({required this.name});

  @override
  Widget build(BuildContext context) {
    final core = CorePace.fromKey(name);
    return Text(
      core != null
          ? '${core.label} isn\'t set: set it in Settings before you start'
          : '"$name" isn\'t defined in this run plan',
      style: Theme.of(
        context,
      ).textTheme.bodySmall?.copyWith(color: Theme.of(context).colorScheme.error),
    );
  }
}

/// The run plan's own named paces (issue #277): add, edit (rename or change
/// the value; splits follow a rename) and remove one no split uses. The
/// core paces are listed too, with where to set them.
class _RunPacesSection extends ConsumerWidget {
  final SplitPlan plan;
  final SplitPlanController notifier;

  const _RunPacesSection({required this.plan, required this.notifier});

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final unit = _targetUnit(plan);
    final core = ref.watch(corePacesControllerProvider).paces;
    final theme = Theme.of(context);

    String? nameErrorFor(String name, {String? except}) => paceNameError(
      name,
      plan.paces.map((p) => p.name).where((n) => n != except),
    );

    Future<void> edit(RunPace pace) async {
      final updated = await showPaceDialog(
        context,
        title: 'Edit pace',
        unit: unit,
        initial: pace,
        nameError: (name) => nameErrorFor(name, except: pace.name),
      );
      if (updated == null) return;
      var next = updated.name == pace.name
          ? plan
          : plan.withPaceRenamed(pace.name, updated.name);
      next = next.copyWith(
        paces: [
          for (final p in next.paces)
            p.name == updated.name ? updated : p,
        ],
      );
      await notifier.select(next);
    }

    Future<void> add() async {
      final added = await showPaceDialog(
        context,
        title: 'Add pace',
        unit: unit,
        nameError: nameErrorFor,
      );
      if (added == null) return;
      await notifier.select(plan.copyWith(paces: [...plan.paces, added]));
    }

    void remove(RunPace pace) {
      if (plan.namesPace(pace.name)) {
        ScaffoldMessenger.of(context).showSnackBar(
          SnackBar(
            content: Text(
              '"${pace.name}" is still used by a target. Pick another for '
              'those splits first.',
            ),
          ),
        );
        return;
      }
      notifier.select(
        plan.copyWith(
          paces: [for (final p in plan.paces) if (p.name != pace.name) p],
        ),
      );
    }

    final coreSummary = [
      for (final pace in CorePace.values)
        paceOptionLabel(pace.key, core.of(pace), unit),
    ].join(', ');

    return Column(
      key: const ValueKey('run_paces_section'),
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        Text('Paces', style: theme.textTheme.titleMedium),
        const SizedBox(height: 8),
        Text(
          'Name a pace here to use it in several splits. Your core paces are '
          'set in Settings and can always be chosen: $coreSummary.',
          style: theme.textTheme.bodySmall,
        ),
        for (final pace in plan.paces)
          ListTile(
            key: ValueKey('run_pace-${pace.name}'),
            contentPadding: EdgeInsets.zero,
            dense: true,
            title: Text(pace.name),
            subtitle: Text(formatPaceValue(pace.targetMps, unit)),
            onTap: () => edit(pace),
            trailing: IconButton(
              icon: const Icon(Icons.delete_outline, size: 20),
              tooltip: 'Remove pace',
              onPressed: () => remove(pace),
            ),
          ),
        const SizedBox(height: 8),
        OutlinedButton.icon(
          key: const ValueKey('add_run_pace'),
          onPressed: plan.paces.length >= runPacesMax ? null : add,
          icon: const Icon(Icons.add),
          label: const Text('Add pace'),
        ),
      ],
    );
  }
}

/// What a bounded target (issue #226) means for the tile's colour.
String _boundHint(SplitTargetMode mode) => switch (mode) {
  SplitTargetMode.noFaster => 'red only when too fast',
  SplitTargetMode.noSlower => 'red only when too slow',
  SplitTargetMode.exact => '',
};

/// Picks how a target is judged (issue #226). Shows "@" for an exact target
/// and "≤"/"≥" for a bounded one, as the number beside it reads in [unit]
/// (see [targetBoundSymbol]), so the row still reads like "1 km ≥ 6:00".
class _TargetModeButton extends StatelessWidget {
  final SplitTargetMode mode;
  final SpeedUnit unit;
  final ValueChanged<SplitTargetMode> onChanged;

  const _TargetModeButton({
    super.key,
    required this.mode,
    required this.unit,
    required this.onChanged,
  });

  @override
  Widget build(BuildContext context) {
    final symbol = mode.isBound ? targetBoundSymbol(mode, unit).trim() : '@';
    final colors = Theme.of(context).colorScheme;
    return PopupMenuButton<SplitTargetMode>(
      tooltip: 'Target: ${mode.label.toLowerCase()}',
      initialValue: mode,
      onSelected: (selected) {
        if (selected != mode) onChanged(selected);
      },
      itemBuilder: (context) => [
        for (final option in SplitTargetMode.values)
          PopupMenuItem(
            value: option,
            child: Text(
              option.isBound
                  ? '${option.label} (${targetBoundSymbol(option, unit).trim()})'
                  : '${option.label} (@)',
            ),
          ),
      ],
      // Drawn as a small outlined dropdown (symbol + ▾) so it reads as
      // something to tap, not as fixed punctuation before the target.
      child: Padding(
        padding: const EdgeInsets.symmetric(horizontal: 4, vertical: 6),
        child: DecoratedBox(
          decoration: BoxDecoration(
            border: Border.all(
              color: mode.isBound ? colors.primary : colors.outline,
            ),
            borderRadius: BorderRadius.circular(8),
          ),
          child: Padding(
            padding: const EdgeInsets.fromLTRB(8, 4, 2, 4),
            child: Row(
              mainAxisSize: MainAxisSize.min,
              children: [
                Text(
                  symbol,
                  style: TextStyle(
                    fontWeight: mode.isBound ? FontWeight.bold : null,
                    color: mode.isBound ? colors.primary : null,
                  ),
                ),
                Icon(
                  Icons.arrow_drop_down,
                  size: 20,
                  color: mode.isBound ? colors.primary : colors.onSurfaceVariant,
                ),
              ],
            ),
          ),
        ),
      ),
    );
  }
}

/// A text field that commits on submit *and* on losing focus (tapping away
/// to another field or control) — a plain TextFormField only fires
/// onFieldSubmitted on the keyboard's submit key, so a typed edit dismissed
/// any other way would otherwise be silently discarded. Generalizes the old
/// Settings screen's `_SplitValueField` to any parse/format pair (plain
/// integers, decimal distances, "m:ss" pace/duration strings) rather than
/// just integers.
class _CommittingTextField<T> extends StatefulWidget {
  final String initialValue;
  final String? hintText;
  final T? Function(String text) parse;
  final String Function(T value) format;
  final ValueChanged<T> onCommit;

  /// When true, an emptied field calls [onCleared] instead of reverting —
  /// used for an optional target field's own "clear" affordance via
  /// deleting the text, in addition to the explicit clear button.
  final bool allowEmpty;
  final VoidCallback? onCleared;

  const _CommittingTextField({
    super.key,
    required this.initialValue,
    this.hintText,
    required this.parse,
    required this.format,
    required this.onCommit,
    this.allowEmpty = false,
    this.onCleared,
  });

  @override
  State<_CommittingTextField<T>> createState() =>
      _CommittingTextFieldState<T>();
}

class _CommittingTextFieldState<T> extends State<_CommittingTextField<T>> {
  late final _controller = TextEditingController(text: widget.initialValue);
  late final _focusNode = FocusNode()..addListener(_onFocusChange);

  // Guards against double-committing the same text: onFieldSubmitted (the
  // keyboard's Done key) and the focus-loss listener below can both fire for
  // a single edit — e.g. Done triggers a commit whose onCommit callback
  // opens a dialog, which itself steals focus and re-triggers the listener
  // before the text has changed again. Without this, a commit that shows a
  // confirmation dialog would show it twice (found via a widget test).
  // Cleared on the next focus gain so a deliberate retry of the same text
  // (e.g. after cancelling that confirmation dialog) is never suppressed.
  String? _suppressedCommitText;

  // A real on-device bug: this screen has many stacked fields and no
  // navigation guard, so onTapOutside/onFieldSubmitted alone were not
  // enough — tapping a *different* field (rather than empty space) doesn't
  // reliably fire onTapOutside for the field being left, and popping the
  // route (back button/gesture) fires neither at all, silently discarding
  // whatever was typed but never explicitly submitted. Listening for focus
  // loss itself is the one signal that fires in every one of those cases,
  // since the framework always unfocuses a field before it's disposed.
  void _onFocusChange() {
    if (_focusNode.hasFocus) {
      _suppressedCommitText = null;
    } else {
      _commit();
    }
  }

  void _commit() {
    final text = _controller.text.trim();
    if (text == _suppressedCommitText) return;
    _suppressedCommitText = text;
    if (widget.allowEmpty && text.isEmpty) {
      widget.onCleared?.call();
      return;
    }
    final value = widget.parse(text);
    if (value != null) {
      widget.onCommit(value);
    } else {
      // Reject invalid/garbage input by reverting to the last known-good
      // value, rather than leaving the field showing something that was
      // never actually persisted.
      _controller.text = widget.initialValue;
    }
  }

  @override
  void dispose() {
    _focusNode.removeListener(_onFocusChange);
    _focusNode.dispose();
    _controller.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    return TextFormField(
      controller: _controller,
      focusNode: _focusNode,
      textAlign: TextAlign.center,
      decoration: InputDecoration(hintText: widget.hintText, isDense: true),
      onFieldSubmitted: (_) => _commit(),
      onTapOutside: (_) => FocusManager.instance.primaryFocus?.unfocus(),
    );
  }
}

extension _Let<T> on T {
  R let<R>(R Function(T) block) => block(this);
}
