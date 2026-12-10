import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../../core/tracking/core_paces_controller.dart';
import '../../core/units/units.dart';
import '../../domain/tracking/run_paces.dart';
import '../../domain/tracking/split_plan.dart';

/// Named paces (issue #277): widgets shared by the run plan editor and
/// Settings → Paces.

/// The unit a plan's targets are entered in: its "Targets as" choice, in
/// miles or kilometres per its split unit.
SpeedUnit targetUnitOf(SplitPlan plan) {
  final speedFirst = SpeedUnit.initialFor(plan.base.effectiveDistanceUnit);
  return plan.targetsAsPace ? speedFirst.toggled : speedFirst;
}

/// A pace value as shown beside its name, e.g. "6:40 min/km".
String formatPaceValue(double mps, SpeedUnit unit) =>
    '${formatTargetForEditing(mps, unit)} ${unit.suffix}';

double? parsePaceValue(String text, SpeedUnit unit) =>
    unit.isPace ? parsePaceToMps(text, unit) : parseSpeedToMps(text, unit);

/// What a name offers in a picker: its label and value, or "(not set)".
String paceOptionLabel(String name, double? mps, SpeedUnit unit) => mps == null
    ? '${paceLabel(name)} (not set)'
    : '${paceLabel(name)} · ${formatPaceValue(mps, unit)}';

/// Asks for a pace: a name (unless [askName] is false, for a core pace) and
/// a value in [unit]. Returns null when cancelled. [nameError] says why a
/// name can't be used; [allowClear] adds a Clear button, returning a pace
/// with a zero value.
Future<RunPace?> showPaceDialog(
  BuildContext context, {
  required String title,
  required SpeedUnit unit,
  RunPace? initial,
  bool askName = true,
  String? Function(String name)? nameError,
  bool allowClear = false,
}) => showDialog<RunPace>(
  context: context,
  builder: (context) => _PaceDialog(
    title: title,
    unit: unit,
    initial: initial,
    askName: askName,
    nameError: nameError,
    allowClear: allowClear,
  ),
);

class _PaceDialog extends StatefulWidget {
  final String title;
  final SpeedUnit unit;
  final RunPace? initial;
  final bool askName;
  final String? Function(String name)? nameError;
  final bool allowClear;

  const _PaceDialog({
    required this.title,
    required this.unit,
    required this.initial,
    required this.askName,
    required this.nameError,
    required this.allowClear,
  });

  @override
  State<_PaceDialog> createState() => _PaceDialogState();
}

class _PaceDialogState extends State<_PaceDialog> {
  late final _name = TextEditingController(text: widget.initial?.name ?? '');
  late final _value = TextEditingController(
    text: switch (widget.initial?.targetMps) {
      final double mps when mps > 0 => formatTargetForEditing(mps, widget.unit),
      _ => '',
    },
  );
  String? _nameError;
  String? _valueError;

  @override
  void dispose() {
    _name.dispose();
    _value.dispose();
    super.dispose();
  }

  void _save() {
    final name = _name.text.trim();
    final nameError = widget.askName ? widget.nameError?.call(name) : null;
    final mps = parsePaceValue(_value.text, widget.unit);
    setState(() {
      _nameError = nameError;
      _valueError = mps == null
          ? (widget.unit.isPace ? 'Enter a pace as m:ss' : 'Enter a speed')
          : null;
    });
    if (nameError != null || mps == null) return;
    Navigator.of(context).pop(RunPace(name: widget.askName ? name : '', targetMps: mps));
  }

  @override
  Widget build(BuildContext context) {
    return AlertDialog(
      title: Text(widget.title),
      content: Column(
        mainAxisSize: MainAxisSize.min,
        children: [
          if (widget.askName)
            TextField(
              key: const ValueKey('pace_dialog_name'),
              controller: _name,
              autofocus: widget.initial == null,
              maxLength: paceNameMaxLength,
              decoration: InputDecoration(
                labelText: 'Name',
                hintText: 'e.g. C25K stride',
                errorText: _nameError,
              ),
            ),
          TextField(
            key: const ValueKey('pace_dialog_value'),
            controller: _value,
            autofocus: !widget.askName || widget.initial != null,
            keyboardType: TextInputType.numberWithOptions(decimal: !widget.unit.isPace),
            decoration: InputDecoration(
              labelText: widget.unit.isPace ? 'Pace' : 'Speed',
              hintText: widget.unit.isPace ? 'm:ss' : '0.0',
              suffixText: widget.unit.suffix,
              errorText: _valueError,
            ),
            onSubmitted: (_) => _save(),
          ),
        ],
      ),
      actions: [
        if (widget.allowClear)
          TextButton(
            onPressed: () => Navigator.of(context).pop(const RunPace(name: '', targetMps: 0)),
            child: const Text('Clear'),
          ),
        TextButton(onPressed: () => Navigator.of(context).pop(), child: const Text('Cancel')),
        FilledButton(onPressed: _save, child: const Text('Save')),
      ],
    );
  }
}

/// The value used for "Number" in a [PacePickerButton]'s menu.
const String pacePickerNumber = '';

/// Picks what a target follows: a typed number, a core pace or one of
/// [plan]'s own paces. Drawn as a dropdown showing "Number" or the pace's
/// name, placed before the number box (as on the web). [unit] formats the
/// values in the menu. Calls [onSelected] with a pace name, or
/// [pacePickerNumber].
class PacePickerButton extends ConsumerWidget {
  final SplitPlan plan;
  final String? paceName;
  final SpeedUnit unit;
  final ValueChanged<String> onSelected;

  const PacePickerButton({
    super.key,
    required this.plan,
    required this.paceName,
    required this.unit,
    required this.onSelected,
  });

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final core = ref.watch(corePacesControllerProvider).paces;
    final colors = Theme.of(context).colorScheme;
    final current = paceName;
    final known =
        current == null ||
        CorePace.fromKey(current) != null ||
        plan.paces.any((p) => p.name == current);
    return PopupMenuButton<String>(
      tooltip: 'Target: a number or a named pace',
      initialValue: current ?? pacePickerNumber,
      onSelected: (selected) {
        if (selected != (current ?? pacePickerNumber)) onSelected(selected);
      },
      itemBuilder: (context) => [
        const PopupMenuItem(value: pacePickerNumber, child: Text('Number')),
        const PopupMenuDivider(),
        for (final pace in CorePace.values)
          PopupMenuItem(
            value: pace.key,
            child: Text(paceOptionLabel(pace.key, core.of(pace), unit)),
          ),
        if (plan.paces.isNotEmpty) const PopupMenuDivider(),
        for (final pace in plan.paces)
          PopupMenuItem(
            value: pace.name,
            child: Text(paceOptionLabel(pace.name, pace.targetMps, unit)),
          ),
        if (!known)
          PopupMenuItem(value: current, enabled: false, child: Text('$current (not defined)')),
      ],
      // A dropdown before the number box, like the web's select: "Number"
      // while a number is typed, else the pace's name.
      child: ConstrainedBox(
        constraints: const BoxConstraints(maxWidth: 140),
        child: DecoratedBox(
          decoration: BoxDecoration(
            border: Border.all(
              color: current == null
                  ? colors.outline
                  : known
                  ? colors.primary
                  : colors.error,
            ),
            borderRadius: BorderRadius.circular(8),
          ),
          child: Padding(
            padding: const EdgeInsets.fromLTRB(8, 6, 2, 6),
            child: Row(
              mainAxisSize: MainAxisSize.min,
              children: [
                Flexible(
                  child: Text(
                    current == null ? 'Number' : paceLabel(current),
                    overflow: TextOverflow.ellipsis,
                    style: TextStyle(
                      color: current == null
                          ? null
                          : known
                          ? colors.primary
                          : colors.error,
                    ),
                  ),
                ),
                Icon(
                  Icons.arrow_drop_down,
                  size: 18,
                  color: current == null ? colors.onSurfaceVariant : colors.primary,
                ),
              ],
            ),
          ),
        ),
      ),
    );
  }
}
