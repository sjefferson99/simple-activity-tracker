import 'dart:async';

import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../../core/cadence/cadence_sensor_controller.dart';
import '../../core/heart_rate/heart_rate_controller.dart';
import '../../core/speed/speed_sensor_controller.dart';
import 'sensor_kind.dart';

final Set<SensorKind> _open = {};

/// Asks which sensor to use whenever two or more of a kind connect at once
/// (two bikes' cadence sensors in range, a friend's strap). Call from the
/// build of a screen that's always mounted (the home screen).
void listenForSensorConflicts(WidgetRef ref, BuildContext context) {
  void onChange(SensorKind kind, bool? was, bool now) {
    if (now && was != true) unawaited(_show(context, kind));
  }

  ref.listen(
    heartRateControllerProvider.select((s) => s.needsChoice),
    (was, now) => onChange(SensorKind.heartRate, was, now),
  );
  ref.listen(
    cadenceSensorControllerProvider.select((s) => s.needsChoice),
    (was, now) => onChange(SensorKind.cadence, was, now),
  );
  ref.listen(
    speedSensorControllerProvider.select((s) => s.needsChoice),
    (was, now) => onChange(SensorKind.speed, was, now),
  );
}

Future<void> _show(BuildContext context, SensorKind kind) async {
  if (!context.mounted || !_open.add(kind)) return;
  try {
    await showDialog<void>(
      context: context,
      barrierDismissible: false,
      builder: (_) => SensorConflictDialog(kind: kind),
    );
  } finally {
    _open.remove(kind);
  }
}

/// The connected sensors of [kind] side by side with their live readings,
/// so the right one is easy to spot, each with a button to use it. Closes
/// itself if the question goes away (one drops out).
class SensorConflictDialog extends ConsumerStatefulWidget {
  final SensorKind kind;

  const SensorConflictDialog({required this.kind, super.key});

  @override
  ConsumerState<SensorConflictDialog> createState() =>
      _SensorConflictDialogState();
}

class _SensorConflictDialogState extends ConsumerState<SensorConflictDialog> {
  /// Refreshes the readings' staleness (a crank stopping reads 0) between
  /// notifications.
  Timer? _timer;
  bool _closing = false;

  @override
  void initState() {
    super.initState();
    _timer = Timer.periodic(const Duration(seconds: 1), (_) {
      if (mounted) setState(() {});
    });
  }

  @override
  void dispose() {
    _timer?.cancel();
    super.dispose();
  }

  void _close() {
    if (_closing) return;
    _closing = true;
    Navigator.of(context).pop();
  }

  @override
  Widget build(BuildContext context) {
    final kind = widget.kind;
    final sensors = kind.watch(ref);
    final controller = kind.controllerOf(ref);
    final theme = Theme.of(context);
    final now = DateTime.now();

    if (!sensors.needsChoice) {
      WidgetsBinding.instance.addPostFrameCallback((_) {
        if (mounted) _close();
      });
    }

    return AlertDialog(
      title: Text('Which ${kind.title.toLowerCase()}?'),
      content: SingleChildScrollView(
        child: Column(
          mainAxisSize: MainAxisSize.min,
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: [
            Text(
              '${sensors.conflict.length} of your ${kind.noun}s are '
              'connected. ${kind.identifyHint}',
            ),
            const SizedBox(height: 12),
            for (final id in sensors.conflict)
              Card(
                margin: const EdgeInsets.only(bottom: 8),
                child: ListTile(
                  title: Text(sensors.sensorById(id)?.name ?? id),
                  subtitle: Text(
                    sensors.inUseId == id ? 'In use now' : 'Connected',
                  ),
                  trailing: Text(
                    kind.liveValue(
                          sensors.linkOf(id),
                          now,
                          wheelCircumferenceMm: sensors
                              .sensorById(id)
                              ?.wheelCircumferenceMm,
                        ) ??
                        '--',
                    style: theme.textTheme.titleLarge,
                  ),
                  onTap: () {
                    controller.use(id);
                    _close();
                  },
                ),
              ),
            Text(
              'Tap the one to use. The other is disconnected until you pick '
              'it in Connected devices, or until none has been connected for '
              '10 minutes.',
              style: TextStyle(color: theme.colorScheme.onSurfaceVariant),
            ),
          ],
        ),
      ),
      actions: [
        TextButton(
          onPressed: () {
            controller.dismissConflict();
            _close();
          },
          child: const Text('Decide later'),
        ),
      ],
    );
  }
}
