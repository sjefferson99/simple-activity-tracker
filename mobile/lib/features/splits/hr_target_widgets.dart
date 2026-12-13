import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../../core/heart_rate/heart_rate_zone_controller.dart';
import '../../domain/tracking/heart_rate_zones.dart';
import '../../domain/tracking/hr_target.dart';

/// A split's heart rate target in the run plan editor (issue #249): a small
/// button showing the target ("HR: ≤ Z4 (161)") that opens [HrTargetDialog].
/// A zone target shows the user's bpm for it, or "no max HR" in the error
/// colour when there are no zones (the run won't start, D3).
class HrTargetButton extends ConsumerWidget {
  final HrTarget? target;

  /// Called with the new target, or null when it's removed.
  final ValueChanged<HrTarget?> onChanged;

  const HrTargetButton({super.key, required this.target, required this.onChanged});

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final floors = ref.watch(heartRateZoneControllerProvider).floorsBpm;
    final colors = Theme.of(context).colorScheme;
    final current = target;
    final missingZones = current != null && current.isZone && floors == null;
    final label = switch (current) {
      null => 'Heart rate',
      _ when missingZones => '${hrTargetLabel(current)} (no max HR)',
      _ => hrTargetLabel(current.withZoneFilled(floors)),
    };
    final color = current == null
        ? colors.onSurfaceVariant
        : missingZones
        ? colors.error
        : colors.primary;
    return TextButton.icon(
      onPressed: () async {
        final result = await showDialog<(HrTarget?,)>(
          context: context,
          builder: (context) => HrTargetDialog(initial: current, floors: floors),
        );
        if (result != null && result.$1 != current) onChanged(result.$1);
      },
      style: TextButton.styleFrom(
        foregroundColor: color,
        padding: const EdgeInsets.symmetric(horizontal: 4),
        minimumSize: const Size(0, 32),
        tapTargetSize: MaterialTapTargetSize.shrinkWrap,
        visualDensity: VisualDensity.compact,
      ),
      icon: Icon(current == null ? Icons.favorite_border : Icons.favorite, size: 16),
      label: Text(label, overflow: TextOverflow.ellipsis),
    );
  }
}

enum _HrTargetKind { zone, range, around }

/// Edits a heart rate target: a zone (in, at most or at least), a bpm range
/// (either end optional), or a bpm ± tolerance (D1). Pops a record: `(target,)`
/// to set it, `(null,)` to remove it; nothing (null) on Cancel.
class HrTargetDialog extends StatefulWidget {
  final HrTarget? initial;

  /// The user's zone floors, to show each zone's bpm; null with no zones.
  final List<double>? floors;

  const HrTargetDialog({super.key, required this.initial, required this.floors});

  @override
  State<HrTargetDialog> createState() => _HrTargetDialogState();
}

class _HrTargetDialogState extends State<HrTargetDialog> {
  late _HrTargetKind _kind;
  late int _zone;
  late HrZoneBound _bound;
  final _min = TextEditingController();
  final _max = TextEditingController();
  final _bpm = TextEditingController();
  final _tolerance = TextEditingController(text: '$kHrTargetDefaultTolerance');
  String? _error;

  @override
  void initState() {
    super.initState();
    final initial = widget.initial;
    _zone = initial?.zone ?? 2;
    _bound = initial?.bound ?? HrZoneBound.inZone;
    if (initial == null) {
      _kind = widget.floors != null ? _HrTargetKind.zone : _HrTargetKind.range;
    } else if (initial.isZone) {
      _kind = _HrTargetKind.zone;
    } else {
      _kind = _HrTargetKind.range;
      _min.text = initial.minBpm?.toString() ?? '';
      _max.text = initial.maxBpm?.toString() ?? '';
    }
  }

  @override
  void dispose() {
    _min.dispose();
    _max.dispose();
    _bpm.dispose();
    _tolerance.dispose();
    super.dispose();
  }

  int? _read(TextEditingController controller) => int.tryParse(controller.text.trim());

  /// The target entered, or null with [_error] set.
  HrTarget? _target() {
    switch (_kind) {
      case _HrTargetKind.zone:
        return HrTarget.zone(_zone, bound: _bound);
      case _HrTargetKind.range:
        final lo = _read(_min);
        final hi = _read(_max);
        if ((_min.text.trim().isNotEmpty && lo == null) ||
            (_max.text.trim().isNotEmpty && hi == null)) {
          _error = 'Give whole numbers of bpm';
          return null;
        }
        _error = hrTargetRangeError(lo, hi);
        return _error == null ? HrTarget.range(minBpm: lo, maxBpm: hi) : null;
      case _HrTargetKind.around:
        final bpm = _read(_bpm);
        final tolerance = _read(_tolerance);
        if (bpm == null || tolerance == null || tolerance < 1) {
          _error = 'Give a heart rate and a tolerance of at least 1 bpm';
          return null;
        }
        final target = HrTarget.around(bpm, tolerance: tolerance);
        _error = hrTargetRangeError(target.minBpm, target.maxBpm);
        return _error == null ? target : null;
    }
  }

  void _submit() {
    final target = _target();
    if (target == null) {
      setState(() {});
      return;
    }
    Navigator.of(context).pop((target,));
  }

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final floors = widget.floors;
    final zones = floors == null ? null : heartRateZones(floors);
    return AlertDialog(
      title: const Text('Heart rate target'),
      content: SingleChildScrollView(
        child: Column(
          mainAxisSize: MainAxisSize.min,
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            SegmentedButton<_HrTargetKind>(
              showSelectedIcon: false,
              segments: const [
                ButtonSegment(value: _HrTargetKind.zone, label: Text('Zone')),
                ButtonSegment(value: _HrTargetKind.range, label: Text('Range')),
                ButtonSegment(value: _HrTargetKind.around, label: Text('bpm ±')),
              ],
              selected: {_kind},
              onSelectionChanged: (s) => setState(() {
                _kind = s.single;
                _error = null;
              }),
            ),
            const SizedBox(height: 16),
            ...switch (_kind) {
              _HrTargetKind.zone => [
                // Labelled, and outlined like the pace picker (PacePickerButton)
                // so it reads as a choice rather than a heading above the zones.
                Row(
                  children: [
                    const Text('Target type:'),
                    const SizedBox(width: 12),
                    DecoratedBox(
                      decoration: BoxDecoration(
                        border: Border.all(color: theme.colorScheme.primary),
                        borderRadius: BorderRadius.circular(8),
                      ),
                      child: Padding(
                        padding: const EdgeInsets.fromLTRB(8, 6, 2, 6),
                        child: DropdownButton<HrZoneBound>(
                          key: const ValueKey('hr_target_bound'),
                          value: _bound.offeredFor(_zone) ? _bound : HrZoneBound.inZone,
                          isDense: true,
                          underline: const SizedBox.shrink(),
                          icon: const Icon(Icons.arrow_drop_down, size: 18),
                          iconEnabledColor: theme.colorScheme.primary,
                          // Teal when closed, like the pace picker; the open
                          // menu keeps the normal text colour.
                          selectedItemBuilder: (context) => [
                            for (final bound in HrZoneBound.values)
                              if (bound.offeredFor(_zone))
                                Text(
                                  _boundLabel(bound),
                                  style: TextStyle(color: theme.colorScheme.primary),
                                ),
                          ],
                          items: [
                            for (final bound in HrZoneBound.values)
                              if (bound.offeredFor(_zone))
                                DropdownMenuItem(value: bound, child: Text(_boundLabel(bound))),
                          ],
                          onChanged: (bound) => setState(() => _bound = bound!),
                        ),
                      ),
                    ),
                  ],
                ),
                const SizedBox(height: 8),
                RadioGroup<int>(
                  groupValue: _zone,
                  onChanged: (zone) => setState(() {
                    _zone = zone!;
                    if (!_bound.offeredFor(_zone)) _bound = HrZoneBound.inZone;
                  }),
                  child: Column(
                    children: [
                      for (var z = 1; z <= kHeartRateZoneCount; z++)
                        RadioListTile<int>(
                          key: ValueKey('hr_target_zone-$z'),
                          value: z,
                          dense: true,
                          contentPadding: EdgeInsets.zero,
                          title: Text('Zone $z'),
                          subtitle: zones == null ? null : Text(zones[z - 1].rangeText),
                        ),
                    ],
                  ),
                ),
                if (zones == null)
                  Text(
                    'Set your max heart rate in Settings to use zone targets. '
                    'A run plan with one can be saved, but won\'t start until then.',
                    style: theme.textTheme.bodySmall?.copyWith(color: theme.colorScheme.error),
                  ),
              ],
              _HrTargetKind.range => [
                Row(
                  children: [
                    Expanded(child: _bpmField(_min, 'Lowest', key: 'hr_target_min')),
                    const SizedBox(width: 12),
                    Expanded(child: _bpmField(_max, 'Highest', key: 'hr_target_max')),
                  ],
                ),
                const SizedBox(height: 8),
                Text(
                  'Leave one empty for "at least" or "no more than".',
                  style: theme.textTheme.bodySmall,
                ),
              ],
              _HrTargetKind.around => [
                Row(
                  children: [
                    Expanded(child: _bpmField(_bpm, 'Heart rate', key: 'hr_target_bpm')),
                    const SizedBox(width: 12),
                    Expanded(child: _bpmField(_tolerance, '± bpm', key: 'hr_target_tolerance')),
                  ],
                ),
              ],
            },
            if (_error != null) ...[
              const SizedBox(height: 8),
              Text(
                _error!,
                style: theme.textTheme.bodySmall?.copyWith(color: theme.colorScheme.error),
              ),
            ],
          ],
        ),
      ),
      actions: [
        if (widget.initial != null)
          TextButton(
            onPressed: () => Navigator.of(context).pop((null,)),
            child: const Text('Remove'),
          ),
        TextButton(onPressed: () => Navigator.of(context).pop(), child: const Text('Cancel')),
        FilledButton(onPressed: _submit, child: const Text('Set')),
      ],
    );
  }

  Widget _bpmField(TextEditingController controller, String label, {required String key}) =>
      TextField(
        key: ValueKey(key),
        controller: controller,
        keyboardType: TextInputType.number,
        inputFormatters: [FilteringTextInputFormatter.digitsOnly],
        decoration: InputDecoration(labelText: label, suffixText: 'bpm'),
        onSubmitted: (_) => _submit(),
      );

  static String _boundLabel(HrZoneBound bound) => switch (bound) {
    HrZoneBound.inZone => 'In zone',
    HrZoneBound.atMost => 'No more than',
    HrZoneBound.atLeast => 'At least',
  };
}
