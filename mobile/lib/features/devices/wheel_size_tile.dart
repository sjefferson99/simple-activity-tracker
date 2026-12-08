import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../../core/ble/paired_sensor_store.dart';
import '../../core/speed/wheel_speed.dart';
import 'sensor_kind.dart';

/// A sensor's wheel size (issue #267), tapped to change: speed and distance
/// are wheel turns times this, so a wrong size is wrong by the same share.
class WheelSizeTile extends ConsumerWidget {
  final SensorKind kind;
  final PairedSensor sensor;

  const WheelSizeTile({required this.kind, required this.sensor, super.key});

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final mm = sensor.wheelCircumferenceMm ?? defaultWheelCircumferenceMm;
    return ListTile(
      contentPadding: EdgeInsets.zero,
      title: const Text('Wheel size'),
      subtitle: Text(wheelSizeLabel(mm)),
      trailing: const Icon(Icons.edit_outlined),
      onTap: () async {
        final chosen = await showDialog<int>(
          context: context,
          builder: (_) => WheelSizeDialog(initialMm: mm),
        );
        if (chosen == null || chosen == mm) return;
        await kind.controllerOf(ref).setWheelCircumference(sensor.id, chosen);
      },
    );
  }
}

/// Picks a wheel circumference: a common tyre size, or an exact one in mm.
/// Pops the chosen mm, or null when cancelled.
class WheelSizeDialog extends StatefulWidget {
  final int initialMm;

  const WheelSizeDialog({required this.initialMm, super.key});

  @override
  State<WheelSizeDialog> createState() => _WheelSizeDialogState();
}

class _WheelSizeDialogState extends State<WheelSizeDialog> {
  late final TextEditingController _mm = TextEditingController(
    text: '${widget.initialMm}',
  );
  String? _error;

  @override
  void dispose() {
    _mm.dispose();
    super.dispose();
  }

  void _save() {
    final mm = int.tryParse(_mm.text.trim());
    if (mm == null ||
        mm < minWheelCircumferenceMm ||
        mm > maxWheelCircumferenceMm) {
      setState(
        () => _error =
            'Enter $minWheelCircumferenceMm to $maxWheelCircumferenceMm mm',
      );
      return;
    }
    Navigator.of(context).pop(mm);
  }

  @override
  Widget build(BuildContext context) {
    final current = int.tryParse(_mm.text.trim());
    final muted = TextStyle(
      color: Theme.of(context).colorScheme.onSurfaceVariant,
    );
    return AlertDialog(
      title: const Text('Wheel size'),
      content: SingleChildScrollView(
        child: Column(
          mainAxisSize: MainAxisSize.min,
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: [
            Text(
              'The distance one turn of the wheel covers. Pick your tyre '
              'size, or for the best accuracy mark the tyre, roll the bike '
              'one full turn with your weight on it, and measure.',
              style: muted,
            ),
            const SizedBox(height: 12),
            TextField(
              key: const Key('wheel-size-mm'),
              controller: _mm,
              keyboardType: TextInputType.number,
              inputFormatters: [FilteringTextInputFormatter.digitsOnly],
              decoration: InputDecoration(
                labelText: 'Circumference',
                suffixText: 'mm',
                errorText: _error,
              ),
              onChanged: (_) => setState(() => _error = null),
              onSubmitted: (_) => _save(),
            ),
            const SizedBox(height: 12),
            for (final rim in {for (final p in wheelSizePresets) p.rim}) ...[
              const SizedBox(height: 8),
              Text(rim, style: Theme.of(context).textTheme.labelLarge),
              const SizedBox(height: 4),
              Wrap(
                spacing: 8,
                runSpacing: 4,
                children: [
                  for (final preset in wheelSizePresets)
                    if (preset.rim == rim)
                      ChoiceChip(
                        label: Text(preset.label),
                        selected: current == preset.circumferenceMm,
                        onSelected: (_) => setState(() {
                          _mm.text = '${preset.circumferenceMm}';
                          _error = null;
                        }),
                      ),
                ],
              ),
            ],
          ],
        ),
      ),
      actions: [
        TextButton(
          onPressed: () => Navigator.of(context).pop(),
          child: const Text('Cancel'),
        ),
        FilledButton(onPressed: _save, child: const Text('Save')),
      ],
    );
  }
}
