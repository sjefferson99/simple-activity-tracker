import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../../core/ble/ble_sensor_controller.dart';
import '../../core/ble/paired_sensor_store.dart';
import 'sensor_kind.dart';

/// A label and value on a sensor's detail screen.
class SensorInfoRow extends StatelessWidget {
  final String label;
  final String value;
  final Color? valueColor;

  const SensorInfoRow(this.label, this.value, {this.valueColor, super.key});

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    return Padding(
      padding: const EdgeInsets.symmetric(vertical: 6),
      child: Row(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          SizedBox(
            width: 130,
            child: Text(
              label,
              style: TextStyle(color: theme.colorScheme.onSurfaceVariant),
            ),
          ),
          Expanded(
            child: Text(value, style: TextStyle(color: valueColor)),
          ),
        ],
      ),
    );
  }
}

/// The big live number at the top of a sensor's detail screen.
class SensorLiveValue extends StatelessWidget {
  final IconData icon;
  final Color color;
  final String value;
  final String unit;

  const SensorLiveValue({
    required this.icon,
    required this.color,
    required this.value,
    required this.unit,
    super.key,
  });

  @override
  Widget build(BuildContext context) {
    return Row(
      mainAxisAlignment: MainAxisAlignment.center,
      crossAxisAlignment: CrossAxisAlignment.baseline,
      textBaseline: TextBaseline.alphabetic,
      children: [
        Icon(icon, color: color, size: 40),
        const SizedBox(width: 12),
        Text(
          value,
          style: const TextStyle(fontSize: 72, fontWeight: FontWeight.w300),
        ),
        const SizedBox(width: 8),
        Text(
          unit,
          style: TextStyle(
            fontSize: 20,
            color: Theme.of(context).colorScheme.onSurfaceVariant,
          ),
        ),
      ],
    );
  }
}

/// "just now", "12 s ago", "3 min ago".
String sensorAgo(Duration elapsed) {
  final seconds = elapsed.inSeconds;
  if (seconds < 1) return 'just now';
  if (seconds < 60) return '$seconds s ago';
  return '${elapsed.inMinutes} min ago';
}

/// The app bar's rename button for sensor [id]: a name of the user's own
/// tells sensors apart, e.g. "Road bike crank" and "Commuter crank".
class SensorRenameButton extends ConsumerWidget {
  final SensorKind kind;
  final String id;

  const SensorRenameButton({required this.kind, required this.id, super.key});

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final current = kind.watch(ref).sensorById(id)?.name ?? '';
    return IconButton(
      icon: const Icon(Icons.edit),
      tooltip: 'Rename',
      onPressed: () async {
        final name = await showDialog<String>(
          context: context,
          builder: (_) => _RenameDialog(noun: kind.noun, initial: current),
        );
        if (name != null) await kind.controllerOf(ref).rename(id, name);
      },
    );
  }
}

class _RenameDialog extends StatefulWidget {
  final String noun;
  final String initial;

  const _RenameDialog({required this.noun, required this.initial});

  @override
  State<_RenameDialog> createState() => _RenameDialogState();
}

class _RenameDialogState extends State<_RenameDialog> {
  late final TextEditingController _text = TextEditingController(
    text: widget.initial,
  );

  @override
  void dispose() {
    _text.dispose();
    super.dispose();
  }

  void _save() {
    final name = _text.text.trim();
    if (name.isNotEmpty) Navigator.of(context).pop(name);
  }

  @override
  Widget build(BuildContext context) => AlertDialog(
    title: Text('Rename this ${widget.noun}'),
    content: TextField(
      controller: _text,
      autofocus: true,
      maxLength: 40,
      textCapitalization: TextCapitalization.sentences,
      decoration: const InputDecoration(hintText: 'e.g. Road bike'),
      onSubmitted: (_) => _save(),
    ),
    actions: [
      TextButton(
        onPressed: () => Navigator.of(context).pop(),
        child: const Text('Cancel'),
      ),
      TextButton(onPressed: _save, child: const Text('Save')),
    ],
  );
}

/// The buttons under a sensor's details: use it instead of the one in use,
/// reconnect now, or forget it.
class SensorActions extends ConsumerWidget {
  final SensorKind kind;
  final String id;

  const SensorActions({required this.kind, required this.id, super.key});

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final sensors = kind.watch(ref);
    final controller = kind.controllerOf(ref);
    final link = sensors.linkOf(id);
    final inUse = sensors.inUseId == id;
    // Another in use, this one set aside, or both connected: switching is a
    // choice. Nothing in use: just try this one again.
    final canSwitch =
        !inUse &&
        (sensors.inUseId != null ||
            sensors.setAside.contains(id) ||
            link.isConnected);
    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        if (canSwitch)
          FilledButton.icon(
            onPressed: () => controller.use(id),
            icon: const Icon(Icons.check),
            label: Text('Use this ${kind.noun}'),
          )
        else if (!inUse)
          OutlinedButton.icon(
            onPressed: link.connection == SensorConnection.connecting
                ? null
                : controller.reconnectNow,
            icon: const Icon(Icons.bluetooth_connected),
            label: const Text('Reconnect now'),
          ),
        TextButton(
          onPressed: () async {
            // Captured first: forgetting rebuilds the screen without these
            // buttons, unmounting this context before the pop.
            final navigator = Navigator.of(context);
            if (!await confirmForgetSensor(context, kind.noun)) return;
            await controller.forget(id);
            navigator.pop();
          },
          style: TextButton.styleFrom(
            foregroundColor: Theme.of(context).colorScheme.error,
          ),
          child: Text('Forget this ${kind.noun}'),
        ),
      ],
    );
  }
}

/// The Battery row: the live reading while connected, else the last one,
/// in the error colour once it's low.
class SensorBatteryRow extends StatelessWidget {
  final PairedSensor sensor;
  final SensorLinkState<Object?> link;

  const SensorBatteryRow({required this.sensor, required this.link, super.key});

  @override
  Widget build(BuildContext context) {
    final live = link.isConnected ? link.batteryPercent : null;
    final percent = live ?? sensor.batteryPercent;
    final low = isLowBattery(percent);
    final text = switch (percent) {
      null => 'Unknown',
      _ when low => '$percent%: low, replace the battery soon',
      _ when live == null => '$percent% when last connected',
      _ => '$percent%',
    };
    return SensorInfoRow(
      'Battery',
      text,
      valueColor: low ? Theme.of(context).colorScheme.error : null,
    );
  }
}

/// Asks before forgetting a sensor; true to go ahead. [noun] is "strap" or
/// "sensor".
Future<bool> confirmForgetSensor(BuildContext context, String noun) async {
  final confirmed = await showDialog<bool>(
    context: context,
    builder: (dialogContext) => AlertDialog(
      title: Text('Forget this $noun?'),
      content: const Text(
        'The app will disconnect and stop reconnecting to it. You can scan '
        'for it again any time.',
      ),
      actions: [
        TextButton(
          onPressed: () => Navigator.of(dialogContext).pop(false),
          child: const Text('Cancel'),
        ),
        TextButton(
          onPressed: () => Navigator.of(dialogContext).pop(true),
          child: const Text('Forget'),
        ),
      ],
    ),
  );
  return confirmed ?? false;
}
