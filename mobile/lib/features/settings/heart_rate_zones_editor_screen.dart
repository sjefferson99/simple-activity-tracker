import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../../core/heart_rate/heart_rate_zone_controller.dart';
import '../../domain/tracking/heart_rate_zones.dart';
import '../heart_rate/heart_rate_zone_colors.dart';

/// Settings → Heart rate zones → Zones (issue #248): how the five zones are
/// set (% of max HR, % of heart rate reserve, or bpm) and where each starts.
/// Pops the new [HeartRateZoneScheme], already validated, or null to cancel.
/// Switching basis keeps each floor at the same bpm where it can.
class HeartRateZonesEditorScreen extends ConsumerStatefulWidget {
  const HeartRateZonesEditorScreen({super.key});

  @override
  ConsumerState<HeartRateZonesEditorScreen> createState() => _HeartRateZonesEditorScreenState();
}

class _HeartRateZonesEditorScreenState extends ConsumerState<HeartRateZonesEditorScreen> {
  late final HeartRateZoneSettings _settings = ref.read(heartRateZoneControllerProvider);
  late HeartRateZoneBasis _basis = _settings.scheme.basis;
  late final List<TextEditingController> _fields = [
    for (final f in _settings.scheme.floors) TextEditingController(text: '$f'),
  ];
  String? _error;

  @override
  void dispose() {
    for (final field in _fields) {
      field.dispose();
    }
    super.dispose();
  }

  /// The typed floors, or null while any isn't a whole number.
  List<int>? get _floors {
    final values = [for (final f in _fields) int.tryParse(f.text.trim())];
    return values.contains(null) ? null : values.cast<int>();
  }

  void _setFloors(List<int>? floors) {
    for (var i = 0; i < _fields.length; i++) {
      _fields[i].text = floors == null ? '' : '${floors[i]}';
    }
  }

  void _switchBasis(HeartRateZoneBasis to) {
    final floors = _floors;
    final converted = floors == null
        ? null
        : convertHeartRateZoneFloors(
            HeartRateZoneScheme(basis: _basis, floors: floors),
            to,
            maxHrBpm: _settings.effectiveBpm,
            restingHrBpm: _settings.restingBpm,
          );
    setState(() {
      _basis = to;
      _error = null;
      // Without what a conversion needs: a % basis starts from the default
      // percentages, bpm starts blank.
      _setFloors(converted ?? (to.isPercent ? kHeartRateZoneLowerPcts : null));
    });
  }

  void _reset() {
    setState(() {
      _basis = HeartRateZoneScheme.defaults.basis;
      _error = null;
      _setFloors(HeartRateZoneScheme.defaults.floors);
    });
  }

  void _save() {
    final floors = _floors;
    final error = floors == null
        ? 'Give $kHeartRateZoneCount zone floors, each a whole number'
        : heartRateZoneSchemeError(_basis, floors);
    if (error != null) {
      setState(() => _error = error);
      return;
    }
    Navigator.of(context).pop(HeartRateZoneScheme(basis: _basis, floors: floors!));
  }

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final noResting = _settings.restingBpm == null;
    final floors = _floors;
    final preview = floors == null || heartRateZoneSchemeError(_basis, floors) != null
        ? null
        : heartRateZoneFloorsBpm(
            HeartRateZoneScheme(basis: _basis, floors: floors),
            maxHrBpm: _settings.effectiveBpm,
            restingHrBpm: _settings.restingBpm,
          );
    final unit = _basis.isPercent ? '%' : 'bpm';

    return Scaffold(
      appBar: AppBar(
        title: const Text('Heart rate zones'),
        actions: [
          TextButton(
            key: const Key('heart_rate_zones_save'),
            onPressed: _save,
            child: const Text('Save'),
          ),
        ],
      ),
      body: ListView(
        padding: const EdgeInsets.all(16),
        children: [
          Text('Zones are set as', style: theme.textTheme.titleSmall),
          const SizedBox(height: 8),
          SegmentedButton<HeartRateZoneBasis>(
            key: const Key('heart_rate_zone_basis'),
            segments: [
              const ButtonSegment(value: HeartRateZoneBasis.percentMaxHr, label: Text('% max')),
              ButtonSegment(
                value: HeartRateZoneBasis.percentHrReserve,
                label: const Text('% reserve'),
                enabled: !noResting || _basis == HeartRateZoneBasis.percentHrReserve,
              ),
              const ButtonSegment(value: HeartRateZoneBasis.bpm, label: Text('bpm')),
            ],
            selected: {_basis},
            onSelectionChanged: (selected) => _switchBasis(selected.single),
          ),
          const SizedBox(height: 8),
          Text(switch (_basis) {
            HeartRateZoneBasis.percentMaxHr =>
              'Each zone starts at a percentage of your max heart rate.',
            HeartRateZoneBasis.percentHrReserve =>
              'Each zone starts at a percentage of your heart rate reserve (max minus '
                  'resting), added to your resting heart rate: the Karvonen method.',
            HeartRateZoneBasis.bpm => 'Each zone starts at a heart rate you choose.',
          }, style: theme.textTheme.bodySmall),
          if (noResting)
            Text(
              'Set a resting heart rate to use heart rate reserve.',
              style: theme.textTheme.bodySmall?.copyWith(color: theme.hintColor),
            ),
          const SizedBox(height: 16),
          for (var i = 0; i < _fields.length; i++)
            Padding(
              padding: const EdgeInsets.symmetric(vertical: 4),
              child: Row(
                children: [
                  Container(
                    width: 14,
                    height: 14,
                    decoration: BoxDecoration(
                      color: heartRateZoneColor(i + 1),
                      borderRadius: BorderRadius.circular(3),
                    ),
                  ),
                  const SizedBox(width: 8),
                  SizedBox(width: 120, child: Text('Zone ${i + 1} starts at')),
                  SizedBox(
                    width: 96,
                    child: TextField(
                      key: Key('heart_rate_zone_floor_${i + 1}'),
                      controller: _fields[i],
                      keyboardType: TextInputType.number,
                      inputFormatters: [FilteringTextInputFormatter.digitsOnly],
                      decoration: InputDecoration(suffixText: unit, isDense: true),
                      onChanged: (_) => setState(() => _error = null),
                    ),
                  ),
                  const SizedBox(width: 12),
                  if (preview != null)
                    Expanded(
                      child: Text(
                        heartRateZones(preview)[i].rangeText,
                        style: theme.textTheme.bodySmall,
                      ),
                    ),
                ],
              ),
            ),
          if (_error != null) ...[
            const SizedBox(height: 8),
            Text(
              _error!,
              key: const Key('heart_rate_zones_error'),
              style: theme.textTheme.bodyMedium?.copyWith(color: theme.colorScheme.error),
            ),
          ],
          const SizedBox(height: 8),
          Text(
            _basis.isPercent
                ? 'Each zone starts above the one before, from 0 to 100%.'
                : 'Each zone starts above the one before, from $kZoneFloorMinBpm to '
                      '$kZoneFloorMaxBpm bpm.',
            style: theme.textTheme.bodySmall?.copyWith(color: theme.hintColor),
          ),
          if (preview == null && _basis.isPercent && _settings.effectiveBpm == null)
            Text(
              'Set a max heart rate to see these in bpm.',
              style: theme.textTheme.bodySmall?.copyWith(color: theme.hintColor),
            ),
          const SizedBox(height: 16),
          Align(
            alignment: Alignment.centerLeft,
            child: OutlinedButton(
              key: const Key('heart_rate_zones_reset'),
              onPressed: _reset,
              child: const Text('Reset to defaults'),
            ),
          ),
        ],
      ),
    );
  }
}
