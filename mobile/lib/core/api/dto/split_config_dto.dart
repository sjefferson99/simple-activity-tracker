import '../../../domain/tracking/hr_target.dart';
import '../../../domain/tracking/run_paces.dart';
import '../../../domain/tracking/split_plan.dart';
import '../../../domain/tracking/split_preference.dart';
import '../../../domain/tracking/split_target.dart';
import '../../version/api_compat.dart';
import '../tolerant_json.dart';

/// A saved, named split plan (issue #126) — mirrors the server's
/// SplitConfigOut schema. Unlike [SplitPlanDto] (which mirrors the
/// read-only SplitPlanOut an *activity* was uploaded with, and has no
/// split_type/split_value of its own since those live on the activity
/// directly), a SplitConfig is a standalone plan: its own `plan` object on
/// the wire carries split_type/split_value alongside the target/custom-split
/// fields, matching the server's SplitPlanIn. [toSplitPlan]/[fromSplitPlan]
/// convert to/from the app's own [SplitPlan] domain model, whose JSON shape
/// (used for local persistence) is different from this wire shape — see
/// docs/SPLIT-CONFIGS-PLAN.md §1.
class SplitConfigDto {
  final String id;
  final String name;
  final SplitPlan plan;
  final DateTime createdAt;
  final DateTime updatedAt;

  // Split library (issue #143, API level 4). Older servers send none of
  // these, so each is read tolerantly with a default.

  /// The folder the config is grouped under, as shown (a template's folder
  /// display name), or null when it isn't in one.
  final String? folderName;

  /// A template synced from a split repo: load-only, never saved over.
  final bool readOnly;

  /// The split repo a template came from.
  final String? sourceName;

  // Editable templates (issue #298, API level 12). Older servers send none
  // of these, which leaves a template load-only, as before.

  /// A template the user can change in place: saved through
  /// [ApiClient.customiseSplitConfig], reset and copied. [readOnly] stays
  /// true for it, which is what keeps older apps from editing it.
  final bool customisable;

  /// A template with the user's changes saved on top of its original:
  /// [name] and [plan] are the customised ones.
  final bool modified;

  /// The original changed in its repo after the user's changes were saved.
  final bool originalUpdated;

  /// A modified template's original name.
  final String? originalName;

  /// An own config that used to be a modified template: why it moved to
  /// the default folder (its template was deleted, or its repo removed).
  final String? templateNote;

  const SplitConfigDto({
    required this.id,
    required this.name,
    required this.plan,
    required this.createdAt,
    required this.updatedAt,
    this.folderName,
    this.readOnly = false,
    this.sourceName,
    this.customisable = false,
    this.modified = false,
    this.originalUpdated = false,
    this.originalName,
    this.templateNote,
  });

  /// From a split repo, whether or not it can be changed here.
  bool get isTemplate => readOnly || customisable;

  factory SplitConfigDto.fromJson(Map<String, dynamic> json) => SplitConfigDto(
    id: json['id'] as String,
    name: json['name'] as String,
    plan: _planFromJson(json['plan'] as Map<String, dynamic>),
    createdAt: DateTime.parse(json['created_at'] as String),
    updatedAt: DateTime.parse(json['updated_at'] as String),
    folderName: _nonBlank(readString(json, 'folder_name') ?? readString(json, 'folder')),
    readOnly: json['read_only'] == true,
    sourceName: readString(readMap(json, 'source'), 'name'),
    customisable: json['customisable'] == true,
    modified: json['modified'] == true,
    originalUpdated: json['original_updated'] == true,
    originalName: _nonBlank(readString(json, 'original_name')),
    templateNote: _nonBlank(readString(json, 'template_note')),
  );

  static String? _nonBlank(String? value) =>
      value == null || value.trim().isEmpty ? null : value.trim();

  static SplitPlan _planFromJson(Map<String, dynamic> json) {
    final base =
        SplitPreference.fromGpxValues(
          json['split_type'] as String?,
          '${json['split_value']}',
        ) ??
        SplitPreference.defaultPreference;
    final customSplitsJson =
        json['custom_splits'] as List<dynamic>? ?? const [];
    // Target modes (issue #226; API level 7+), one per custom split. Missing
    // on older servers, and a list that doesn't line up is ignored: every
    // target is then judged exactly, as before #226.
    final modesJson = json['custom_target_modes'];
    final modes = modesJson is List && modesJson.length == customSplitsJson.length
        ? [for (final m in modesJson) SplitTargetMode.fromWire(m)]
        : null;
    // Pace names (issue #277; API level 11+), the same way: one per custom
    // split, ignored when missing or not lined up. The numbers beside them
    // are the server's, filled in from this user's paces.
    final pacesJson = json['custom_target_paces'];
    final paceNames =
        pacesJson is List && pacesJson.length == customSplitsJson.length
        ? [for (final p in pacesJson) p is String && p.isNotEmpty ? p : null]
        : null;
    // Heart rate targets (issue #308; API level 14+), the same way. A
    // malformed entry is no target (HrTarget.fromJson).
    final hrJson = json['custom_hr_targets'];
    final hrTargets = hrJson is List && hrJson.length == customSplitsJson.length
        ? [for (final t in hrJson) HrTarget.fromJson(t)]
        : null;
    final customSplits = [
      for (var i = 0; i < customSplitsJson.length; i++)
        PlannedSplit(
          size: (customSplitsJson[i][0] as num).toDouble(),
          targetSpeedMps: (customSplitsJson[i][1] as num?)?.toDouble(),
          targetMode: modes?[i] ?? SplitTargetMode.exact,
          paceName: paceNames?[i],
          hrTarget: hrTargets?[i],
        ),
    ];
    return SplitPlan(
      base: base,
      rollingTargetSpeedMps: (json['rolling_target_mps'] as num?)?.toDouble(),
      rollingTargetMode: SplitTargetMode.fromWire(json['rolling_target_mode']),
      customSplits: customSplits,
      customLayout: SplitPlan.validLayout(
        _withModes(_layoutFromWire(json['layout']), customSplits),
        customSplits,
      ),
      targetsAsPace: (json['targets_as'] as String?) != 'speed',
      // Issue #271 (API level 8+): absent from older servers, i.e. false.
      targetsOnGap: json['targets_on_gap'] == true,
      paces: switch (json['paces']) {
        final List<dynamic> list => [for (final p in list) ?RunPace.fromJson(p)],
        _ => const [],
      },
      rollingTargetPace: customSplits.isEmpty ? readString(json, 'rolling_target_pace') : null,
      rollingHrTarget: customSplits.isEmpty ? HrTarget.fromJson(json['rolling_hr_target']) : null,
    );
  }

  /// [layout] with each split's target mode, pace name and heart rate
  /// target filled in from
  /// [customSplits] (the layout is read for its sizes and grouping): a
  /// single split takes its own position's, a repeat block's splits their
  /// first repetition's. [SplitPlan.validLayout] then drops the grouping if
  /// the repetitions disagree, never the plan.
  static List<PlanEntry> _withModes(
    List<PlanEntry> layout,
    List<PlannedSplit> customSplits,
  ) {
    PlannedSplit fill(PlannedSplit split, int position) {
      if (position >= customSplits.length) return split;
      final source = customSplits[position];
      return PlannedSplit(
        size: split.size,
        targetSpeedMps: split.targetSpeedMps,
        targetMode: source.targetMode,
        paceName: source.paceName,
        hrTarget: source.hrTarget,
      );
    }

    final result = <PlanEntry>[];
    var position = 0;
    for (final entry in layout) {
      switch (entry) {
        case SingleSplitEntry(:final split):
          result.add(SingleSplitEntry(fill(split, position)));
          position += 1;
        case RepeatBlock(:final count, :final splits):
          result.add(
            RepeatBlock(
              count: count,
              splits: [
                for (var j = 0; j < splits.length; j++)
                  fill(splits[j], position + j),
              ],
            ),
          );
          position += count * splits.length;
      }
    }
    return result;
  }

  /// The repeat-block layout (issue #233; API level 3+), read tolerantly:
  /// missing on older servers, and anything malformed costs only the
  /// grouping (empty list), never the config.
  static List<PlanEntry> _layoutFromWire(Object? json) {
    if (json is! List) return const [];
    PlannedSplit? pair(Object? value) {
      if (value is! List || value.length < 2) return null;
      final size = value[0];
      final target = value[1];
      if (size is! num || (target != null && target is! num)) return null;
      return PlannedSplit(
        size: size.toDouble(),
        targetSpeedMps: (target as num?)?.toDouble(),
      );
    }

    final entries = <PlanEntry>[];
    for (final item in json) {
      if (item is! Map) return const [];
      final repeat = item['repeat'];
      if (repeat == null) {
        final split = pair(item['split']);
        if (split == null) return const [];
        entries.add(SingleSplitEntry(split));
        continue;
      }
      final splitsJson = item['splits'];
      if (repeat is! int || splitsJson is! List) return const [];
      final splits = <PlannedSplit>[];
      for (final value in splitsJson) {
        final split = pair(value);
        if (split == null) return const [];
        splits.add(split);
      }
      entries.add(RepeatBlock(count: repeat, splits: splits));
    }
    return entries;
  }
}

/// Request body for POST/PATCH /api/v1/split-configs — see
/// docs/SPLIT-CONFIGS-PLAN.md §3. [overwrite] is only meaningful on create.
/// The repeat-block layout is only sent to a server at
/// [ApiLevels.splitConfigLayout] or later (issue #233): a level-0 server
/// rejects unknown fields, and older ones would just drop it.
class SplitConfigSaveRequestDto {
  final String name;
  final SplitPlan plan;
  final bool overwrite;
  final int serverApiLevel;

  /// The folder to file the config in (issue #143), sent only to a server
  /// at [ApiLevels.splitLibrary] or later. Null leaves it unset (a new
  /// config) or unchanged (an overwrite); blank clears it.
  final String? folder;

  const SplitConfigSaveRequestDto({
    required this.name,
    required this.plan,
    this.overwrite = false,
    this.serverApiLevel = kLegacyServerApiLevel,
    this.folder,
  });

  /// Whether this save keeps [plan]'s repeat blocks on the server.
  bool get sendsLayout =>
      plan.hasRepeatBlocks && serverApiLevel >= ApiLevels.splitConfigLayout;

  /// Whether this save sends [folder].
  bool get sendsFolder => folder != null && serverApiLevel >= ApiLevels.splitLibrary;

  /// Whether this save keeps [plan]'s target modes (issue #226) on the
  /// server. An older server judges every target exactly.
  bool get sendsTargetModes =>
      plan.hasBoundTargets && serverApiLevel >= ApiLevels.splitTargetModes;

  /// Whether this save keeps [plan]'s "judge targets on GAP" (issue #271)
  /// on the server. An older server judges actual pace; a level-0 one
  /// rejects unknown fields.
  bool get sendsTargetsOnGap =>
      plan.targetsOnGap && serverApiLevel >= ApiLevels.splitTargetsOnGap;

  /// Whether this save keeps [plan]'s named paces (issue #277). An older
  /// server gets the numbers only, so the names are lost (P7, #289).
  bool get sendsPaces =>
      plan.usesPaces && serverApiLevel >= ApiLevels.namedPaces;

  /// Whether this save keeps [plan]'s heart rate targets (issue #308).
  bool get sendsHrTargets =>
      plan.hasHrTargets && serverApiLevel >= ApiLevels.hrRunPlans;

  /// Whether this save would lose [plan]'s heart rate targets (issue #249
  /// D11), so it's refused: unlike a pace name there's no number to fall
  /// back on. Only a server at [ApiLevels.hrRunPlans]+ stores them.
  bool get losesHrTargets => plan.hasHrTargets && !sendsHrTargets;

  /// What to tell the user when [losesHrTargets].
  static const hrTargetsUnsupportedMessage =
      'This server needs updating to save heart rate targets';

  Map<String, dynamic> toJson() => {
    'name': name,
    'plan': splitPlanWireJson(
      plan,
      includeLayout: sendsLayout,
      includeTargetModes: sendsTargetModes,
      includeTargetsOnGap: sendsTargetsOnGap,
      includePaces: sendsPaces,
      includeHrTargets: sendsHrTargets,
    ),
    if (overwrite) 'overwrite': true,
    if (sendsFolder) 'folder': folder!.trim(),
  };

  /// The PATCH body for Save (issue #256): only the plan, so a name or
  /// folder changed elsewhere (the web) since loading isn't put back.
  Map<String, dynamic> toPlanPatchJson() => {'plan': toJson()['plan']};
}

/// [plan] in the server's SplitPlanIn wire shape — shared by saved split
/// configs (issue #126) and a live session's metadata (issue #130). Only a
/// saved config sends the repeat-block `layout` ([includeLayout]), and only
/// to a server new enough for it. Target modes (issue #226) are only sent
/// with [includeTargetModes] (a server at [ApiLevels.splitTargetModes]+),
/// and only when some target isn't exact. `targets_on_gap` (issue #271) is
/// only sent with [includeTargetsOnGap] (a server at
/// [ApiLevels.splitTargetsOnGap]+), and only when set. Named paces (issue
/// #277) only with [includePaces] (a server at [ApiLevels.namedPaces]+); the
/// numbers beside them are always sent, so the plan still runs without them.
/// Heart rate targets (issue #308) only with [includeHrTargets] (a server at
/// [ApiLevels.hrRunPlans]+), and only when the plan has some.
Map<String, dynamic> splitPlanWireJson(
  SplitPlan plan, {
  bool includeLayout = false,
  bool includeTargetModes = false,
  bool includeTargetsOnGap = false,
  bool includePaces = false,
  bool includeHrTargets = false,
}) {
  final splitPaces = includePaces && plan.isCustom && plan.customSplits.any((s) => s.paceName != null);
  final splitHr = includeHrTargets && plan.isCustom && plan.customSplits.any((s) => s.hrTarget != null);
  return {
  'split_type': plan.base.gpxSplitType,
  'split_value': plan.base.value,
  if (!plan.isCustom && plan.rollingTargetSpeedMps != null)
    'rolling_target_mps': plan.rollingTargetSpeedMps,
  'custom_splits': [
    for (final split in plan.customSplits) [split.size, split.targetSpeedMps],
  ],
  'targets_as': plan.targetsAsPace ? 'pace' : 'speed',
  if (includeTargetModes && plan.hasBoundTargets) ...{
    if (plan.isCustom)
      'custom_target_modes': [
        for (var i = 0; i < plan.customSplits.length; i++)
          plan.targetModeOf(i).wireName,
      ]
    else
      'rolling_target_mode': plan.rollingTargetMode.wireName,
  },
  if (includeTargetsOnGap && plan.targetsOnGap) 'targets_on_gap': true,
  if (includePaces && plan.paces.isNotEmpty)
    'paces': [for (final p in plan.paces) p.toJson()],
  if (splitPaces)
    'custom_target_paces': [for (final s in plan.customSplits) s.paceName],
  if (includePaces && !plan.isCustom && plan.rollingTargetPace != null)
    'rolling_target_pace': plan.rollingTargetPace,
  if (splitHr)
    'custom_hr_targets': [for (final s in plan.customSplits) s.hrTarget?.toJson()],
  if (includeHrTargets && !plan.isCustom && plan.rollingHrTarget != null)
    'rolling_hr_target': plan.rollingHrTarget!.toJson(),
  if (includeLayout && plan.hasRepeatBlocks)
    'layout': [
      for (final entry in plan.customLayout)
        switch (entry) {
          SingleSplitEntry(:final split) => {
            'split': [split.size, split.targetSpeedMps],
            if (splitPaces) 'pace': split.paceName,
            if (splitHr) 'hr_target': split.hrTarget?.toJson(),
          },
          RepeatBlock(:final count, :final splits) => {
            'repeat': count,
            'splits': [
              for (final s in splits) [s.size, s.targetSpeedMps],
            ],
            if (splitPaces) 'paces': [for (final s in splits) s.paceName],
            if (splitHr) 'hr_targets': [for (final s in splits) s.hrTarget?.toJson()],
          },
        },
    ],
  };
}
