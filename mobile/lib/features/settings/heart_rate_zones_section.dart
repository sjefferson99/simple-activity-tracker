import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../../core/heart_rate/heart_rate_zone_controller.dart';
import '../../domain/tracking/heart_rate_zones.dart';
import '../heart_rate/heart_rate_zone_colors.dart';
import 'heart_rate_zones_editor_screen.dart';

/// Settings → Heart rate zones (issues #245, #248): the max and resting heart
/// rate, how the zones are set, and the zones themselves. Synced with the
/// server's Settings page (max HR from API level 6, the rest from level 9);
/// otherwise kept on this phone.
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
    Future.microtask(() => ref.read(heartRateZoneControllerProvider.notifier).refresh());
  }

  @override
  Widget build(BuildContext context) {
    final settings = ref.watch(heartRateZoneControllerProvider);
    final theme = Theme.of(context);
    final floors = settings.floorsBpm;
    final muted = theme.textTheme.bodySmall?.copyWith(color: theme.hintColor);

    final maxSubtitle = switch ((settings.setBpm, settings.observedBpm)) {
      (final int set, _) => '$set bpm, set by you',
      (null, final int observed) => '$observed bpm, the highest held in the past year',
      (null, null) =>
        'Not set. Set it here, or record an activity with a heart rate strap and '
            'sync it to your server.',
    };
    final restingSubtitle = settings.restingBpm != null
        ? '${settings.restingBpm} bpm'
        : 'Not set. Needed for zones on heart rate reserve.';
    final customised = !settings.scheme.isDefault || settings.restingBpm != null;
    final note = settings.serverUnsupported
        ? 'Your server is too old to sync this, so it is kept on this phone.'
        : settings.zonesServerUnsupported && customised
        ? 'Your server is too old to sync resting heart rate and zones, so they are '
              'kept on this phone.'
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
          subtitle: Text(maxSubtitle),
          trailing: const Icon(Icons.edit_outlined),
          onTap: () => _editMax(context, settings),
        ),
        ListTile(
          key: const Key('resting_heart_rate_tile'),
          contentPadding: EdgeInsets.zero,
          title: const Text('Resting heart rate'),
          subtitle: Text(restingSubtitle),
          trailing: const Icon(Icons.edit_outlined),
          onTap: () => _editResting(context, settings),
        ),
        ListTile(
          key: const Key('heart_rate_zones_tile'),
          contentPadding: EdgeInsets.zero,
          title: const Text('Zones'),
          subtitle: Text(describeHeartRateZoneScheme(settings.scheme)),
          trailing: const Icon(Icons.chevron_right),
          onTap: () => _editZones(context),
        ),
        if (note != null) Text(note, style: muted),
        if (settings.reserveFallback)
          Text(
            'Your zones are on heart rate reserve, but there is no resting heart rate, '
            'so they are % of max heart rate until you set one.',
            key: const Key('heart_rate_reserve_fallback'),
            style: muted,
          ),
        if (floors != null) ...[
          const SizedBox(height: 8),
          for (final zone in heartRateZones(floors).reversed)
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

  Future<void> _editMax(BuildContext context, HeartRateZoneSettings settings) async {
    final observed = settings.observedBpm;
    final result = await showDialog<_BpmChoice>(
      context: context,
      builder: (_) => _BpmDialog(
        title: 'Max heart rate',
        fieldKey: const Key('max_heart_rate_field'),
        initial: settings.setBpm,
        hint: observed,
        min: kMaxHeartRateMinBpm,
        max: kMaxHeartRateMaxBpm,
        help: observed != null
            ? 'Leave blank to use the highest held in the past year ($observed bpm).'
            : 'Leave blank to use the highest recorded, once there is one.',
      ),
    );
    if (result == null) return;
    await ref.read(heartRateZoneControllerProvider.notifier).setMaxHeartRate(result.bpm);
  }

  Future<void> _editResting(BuildContext context, HeartRateZoneSettings settings) async {
    final result = await showDialog<_BpmChoice>(
      context: context,
      builder: (_) => _BpmDialog(
        title: 'Resting heart rate',
        fieldKey: const Key('resting_heart_rate_field'),
        initial: settings.restingBpm,
        min: kRestingHeartRateMinBpm,
        max: kRestingHeartRateMaxBpm,
        help:
            'Best taken on waking, before getting up. Needed for zones on heart rate '
            'reserve. Leave blank to clear it.',
      ),
    );
    if (result == null) return;
    await ref.read(heartRateZoneControllerProvider.notifier).setRestingHeartRate(result.bpm);
  }

  Future<void> _editZones(BuildContext context) async {
    final scheme = await Navigator.of(context).push<HeartRateZoneScheme>(
      MaterialPageRoute(builder: (_) => const HeartRateZonesEditorScreen()),
    );
    if (scheme == null || scheme == ref.read(heartRateZoneControllerProvider).scheme) return;
    await ref.read(heartRateZoneControllerProvider.notifier).setZones(scheme);
  }
}

/// "Default: 50, 60, 70, 80, 90 % of max heart rate", for the Zones tile.
String describeHeartRateZoneScheme(HeartRateZoneScheme scheme) {
  final floors = scheme.floors.join(', ');
  if (scheme.isDefault) return 'Default: $floors % of max heart rate';
  return switch (scheme.basis) {
    HeartRateZoneBasis.percentMaxHr => '$floors % of max heart rate',
    HeartRateZoneBasis.percentHrReserve => '$floors % of heart rate reserve',
    HeartRateZoneBasis.bpm => 'From $floors bpm',
  };
}

class _BpmChoice {
  final int? bpm;

  const _BpmChoice(this.bpm);
}

/// A whole-bpm setting; blank clears it.
class _BpmDialog extends StatefulWidget {
  final String title;
  final Key fieldKey;
  final int? initial;
  final int? hint;
  final int min;
  final int max;
  final String help;

  const _BpmDialog({
    required this.title,
    required this.fieldKey,
    required this.initial,
    required this.min,
    required this.max,
    required this.help,
    this.hint,
  });

  @override
  State<_BpmDialog> createState() => _BpmDialogState();
}

class _BpmDialogState extends State<_BpmDialog> {
  late final TextEditingController _controller = TextEditingController(
    text: widget.initial?.toString() ?? '',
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
      Navigator.of(context).pop(const _BpmChoice(null));
      return;
    }
    final bpm = int.tryParse(text);
    if (bpm == null || bpm < widget.min || bpm > widget.max) {
      setState(() => _error = 'Enter a whole number from ${widget.min} to ${widget.max}');
      return;
    }
    Navigator.of(context).pop(_BpmChoice(bpm));
  }

  @override
  Widget build(BuildContext context) {
    return AlertDialog(
      title: Text(widget.title),
      content: Column(
        mainAxisSize: MainAxisSize.min,
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          TextField(
            key: widget.fieldKey,
            controller: _controller,
            autofocus: true,
            keyboardType: TextInputType.number,
            inputFormatters: [FilteringTextInputFormatter.digitsOnly],
            decoration: InputDecoration(
              suffixText: 'bpm',
              hintText: widget.hint?.toString(),
              errorText: _error,
            ),
            onSubmitted: (_) => _save(),
          ),
          const SizedBox(height: 12),
          Text(widget.help),
        ],
      ),
      actions: [
        TextButton(onPressed: () => Navigator.of(context).pop(), child: const Text('Cancel')),
        TextButton(onPressed: _save, child: const Text('Save')),
      ],
    );
  }
}
