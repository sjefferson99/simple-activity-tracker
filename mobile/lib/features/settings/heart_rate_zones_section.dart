import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../../core/heart_rate/max_heart_rate_controller.dart';
import '../../domain/tracking/heart_rate_zones.dart';
import '../heart_rate/heart_rate_zone_colors.dart';

/// Settings → Heart rate zones (issue #245): the max heart rate the zones are
/// worked out from, and the zones themselves. Synced with the server's
/// Settings page from API level 6; otherwise kept on this phone.
class HeartRateZonesSection extends ConsumerStatefulWidget {
  const HeartRateZonesSection({super.key});

  @override
  ConsumerState<HeartRateZonesSection> createState() => _HeartRateZonesSectionState();
}

class _HeartRateZonesSectionState extends ConsumerState<HeartRateZonesSection> {
  @override
  void initState() {
    super.initState();
    // Opening Settings picks up a change made on the web, or a new recorded
    // max, and sends anything still waiting.
    Future.microtask(() => ref.read(maxHeartRateControllerProvider.notifier).refresh());
  }

  @override
  Widget build(BuildContext context) {
    final settings = ref.watch(maxHeartRateControllerProvider);
    final theme = Theme.of(context);
    final effective = settings.effectiveBpm;

    final subtitle = switch ((settings.setBpm, settings.observedBpm)) {
      (final int set, _) => '$set bpm, set by you',
      (null, final int observed) => '$observed bpm, the highest held in the past year',
      (null, null) =>
        'Not set. Set it here, or record an activity with a heart rate strap and '
            'sync it to your server.',
    };
    final note = settings.serverUnsupported
        ? 'Your server is too old to sync this, so it is kept on this phone.'
        : settings.pendingSync
        ? 'Not synced to your server yet.'
        : null;

    return Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        Text('Heart rate zones', style: theme.textTheme.titleMedium),
        ListTile(
          key: const Key('max_heart_rate_tile'),
          contentPadding: EdgeInsets.zero,
          title: const Text('Max heart rate'),
          subtitle: Text(subtitle),
          trailing: const Icon(Icons.edit_outlined),
          onTap: () => _edit(context, settings),
        ),
        if (note != null)
          Text(note, style: theme.textTheme.bodySmall?.copyWith(color: theme.hintColor)),
        if (effective != null) ...[
          const SizedBox(height: 8),
          for (final zone in heartRateZones(effective).reversed)
            Padding(
              padding: const EdgeInsets.symmetric(vertical: 2),
              child: Row(
                children: [
                  Container(
                    width: 14,
                    height: 14,
                    decoration: BoxDecoration(
                      color: heartRateZoneColor(zone.number),
                      borderRadius: BorderRadius.circular(3),
                    ),
                  ),
                  const SizedBox(width: 8),
                  SizedBox(width: 64, child: Text('Zone ${zone.number}')),
                  Text(zone.rangeText),
                ],
              ),
            ),
        ],
      ],
    );
  }

  Future<void> _edit(BuildContext context, MaxHeartRateSettings settings) async {
    final result = await showDialog<_MaxHeartRateChoice>(
      context: context,
      builder: (_) => _MaxHeartRateDialog(settings: settings),
    );
    if (result == null) return;
    await ref.read(maxHeartRateControllerProvider.notifier).setMaxHeartRate(result.bpm);
  }
}

class _MaxHeartRateChoice {
  final int? bpm;

  const _MaxHeartRateChoice(this.bpm);
}

class _MaxHeartRateDialog extends StatefulWidget {
  final MaxHeartRateSettings settings;

  const _MaxHeartRateDialog({required this.settings});

  @override
  State<_MaxHeartRateDialog> createState() => _MaxHeartRateDialogState();
}

class _MaxHeartRateDialogState extends State<_MaxHeartRateDialog> {
  late final TextEditingController _controller = TextEditingController(
    text: widget.settings.setBpm?.toString() ?? '',
  );
  String? _error;

  @override
  void dispose() {
    _controller.dispose();
    super.dispose();
  }

  void _save() {
    final text = _controller.text.trim();
    if (text.isEmpty) {
      Navigator.of(context).pop(const _MaxHeartRateChoice(null));
      return;
    }
    final bpm = int.tryParse(text);
    if (bpm == null || !isValidMaxHeartRate(bpm)) {
      setState(
        () => _error = 'Enter a whole number from $kMaxHeartRateMinBpm to $kMaxHeartRateMaxBpm',
      );
      return;
    }
    Navigator.of(context).pop(_MaxHeartRateChoice(bpm));
  }

  @override
  Widget build(BuildContext context) {
    final observed = widget.settings.observedBpm;
    return AlertDialog(
      title: const Text('Max heart rate'),
      content: Column(
        mainAxisSize: MainAxisSize.min,
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          TextField(
            key: const Key('max_heart_rate_field'),
            controller: _controller,
            autofocus: true,
            keyboardType: TextInputType.number,
            inputFormatters: [FilteringTextInputFormatter.digitsOnly],
            decoration: InputDecoration(
              suffixText: 'bpm',
              hintText: observed?.toString(),
              errorText: _error,
            ),
            onSubmitted: (_) => _save(),
          ),
          const SizedBox(height: 12),
          Text(
            observed != null
                ? 'Leave blank to use the highest held in the past year ($observed bpm).'
                : 'Leave blank to use the highest recorded, once there is one.',
          ),
        ],
      ),
      actions: [
        TextButton(onPressed: () => Navigator.of(context).pop(), child: const Text('Cancel')),
        TextButton(onPressed: _save, child: const Text('Save')),
      ],
    );
  }
}
