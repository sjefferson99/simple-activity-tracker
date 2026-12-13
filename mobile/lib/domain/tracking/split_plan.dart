import '../../core/units/units.dart' show DistanceUnit;
import 'hr_target.dart';
import 'run_paces.dart';
import 'split_preference.dart';
import 'split_target.dart';

/// Maximum number of splits a custom plan may define — generous for any
/// real workout (an interval session rarely has more than a couple dozen
/// reps) while bounding storage/GPX size and the editor's list length.
const int maxCustomSplits = 50;

/// One split of a custom [SplitPlan]: a size (in metres for a distance-kind
/// plan, seconds for a time-kind plan — always finer than
/// [SplitPreference]'s whole-unit rolling size, since a workout may want
/// e.g. a 90-second interval) and an optional target speed.
class PlannedSplit {
  /// Metres (distance-kind plan) or seconds (time-kind plan). Must be > 0.
  final double size;

  /// Target average speed for this split, in m/s, or null for no target.
  final double? targetSpeedMps;

  /// How [targetSpeedMps] is judged (issue #226). Kept when the target is
  /// cleared, so re-entering a target keeps the mode the split had.
  final SplitTargetMode targetMode;

  /// The named pace this split's target follows (issue #277): a core pace's
  /// key or one of the run plan's own paces. [targetSpeedMps] then holds the
  /// value it was last filled in with (null when unset); it's filled in
  /// again at run start ([SplitPlan.withPacesFilled]).
  final String? paceName;

  /// This split's heart rate target (issue #249), alongside or instead of
  /// [targetSpeedMps]. A zone target's bpm are filled in at run start
  /// ([SplitPlan.withHrZonesFilled]).
  final HrTarget? hrTarget;

  const PlannedSplit({
    required this.size,
    this.targetSpeedMps,
    this.targetMode = SplitTargetMode.exact,
    this.paceName,
    this.hrTarget,
  });

  /// [clearTarget] also drops the pace: a typed number replaces both. It
  /// leaves the heart rate target, which [clearHrTarget] clears.
  PlannedSplit copyWith({
    double? size,
    double? targetSpeedMps,
    bool clearTarget = false,
    SplitTargetMode? targetMode,
    String? paceName,
    bool clearPace = false,
    HrTarget? hrTarget,
    bool clearHrTarget = false,
  }) => PlannedSplit(
    size: size ?? this.size,
    targetSpeedMps: clearTarget
        ? null
        : (targetSpeedMps ?? this.targetSpeedMps),
    targetMode: targetMode ?? this.targetMode,
    paceName: clearTarget || clearPace ? null : (paceName ?? this.paceName),
    hrTarget: clearHrTarget ? null : (hrTarget ?? this.hrTarget),
  );

  Map<String, Object?> toJson() => {
    'size': size,
    if (targetSpeedMps != null) 'targetSpeedMps': targetSpeedMps,
    if (targetMode.isBound) 'targetMode': targetMode.wireName,
    if (paceName != null) 'pace': paceName,
    if (hrTarget != null) 'hrTarget': hrTarget!.toJson(),
  };

  factory PlannedSplit.fromJson(Map<String, Object?> json) => PlannedSplit(
    size: (json['size'] as num).toDouble(),
    targetSpeedMps: (json['targetSpeedMps'] as num?)?.toDouble(),
    targetMode: SplitTargetMode.fromWire(json['targetMode']),
    paceName: switch (json['pace']) {
      final String name when name.isNotEmpty => name,
      _ => null,
    },
    hrTarget: HrTarget.fromJson(json['hrTarget']),
  );

  @override
  bool operator ==(Object other) =>
      other is PlannedSplit &&
      other.size == size &&
      other.targetSpeedMps == targetSpeedMps &&
      other.targetMode == targetMode &&
      other.paceName == paceName &&
      other.hrTarget == hrTarget;

  @override
  int get hashCode =>
      Object.hash(size, targetSpeedMps, targetMode, paceName, hrTarget);
}

/// One entry of a custom plan as the editor lays it out (issue #225): a
/// single split, or a [RepeatBlock] of several splits repeated N times.
/// Entries only exist for editing: everything that runs, logs or uploads a
/// plan reads the flat, expanded [SplitPlan.customSplits].
sealed class PlanEntry {
  const PlanEntry();

  /// The flat splits this entry stands for, in run order.
  List<PlannedSplit> expand();

  Map<String, Object?> toJson();

  /// Parses one persisted entry, or throws on malformed JSON (caught by
  /// [SplitPlan.fromJson]).
  static PlanEntry fromJson(Map<String, Object?> json) {
    final repeat = json['repeat'];
    if (repeat == null) {
      return SingleSplitEntry(
        PlannedSplit.fromJson(
          Map<String, Object?>.from(json['split']! as Map<Object?, Object?>),
        ),
      );
    }
    return RepeatBlock(
      count: repeat as int,
      splits: [
        for (final entry in json['splits']! as List<Object?>)
          PlannedSplit.fromJson(
            Map<String, Object?>.from(entry! as Map<Object?, Object?>),
          ),
      ],
    );
  }
}

/// A single split in the editor's layout.
class SingleSplitEntry extends PlanEntry {
  final PlannedSplit split;

  const SingleSplitEntry(this.split);

  @override
  List<PlannedSplit> expand() => [split];

  @override
  Map<String, Object?> toJson() => {'split': split.toJson()};

  @override
  bool operator ==(Object other) =>
      other is SingleSplitEntry && other.split == split;

  @override
  int get hashCode => split.hashCode;
}

/// `count x [splits...]`, e.g. 5 x [3:00 @ 10 km/h, 2:00 @ 7 km/h]
/// (issue #225). [count] >= 1 and [splits] non-empty.
class RepeatBlock extends PlanEntry {
  final int count;
  final List<PlannedSplit> splits;

  const RepeatBlock({required this.count, required this.splits});

  RepeatBlock copyWith({int? count, List<PlannedSplit>? splits}) =>
      RepeatBlock(count: count ?? this.count, splits: splits ?? this.splits);

  @override
  List<PlannedSplit> expand() => [for (var i = 0; i < count; i++) ...splits];

  @override
  Map<String, Object?> toJson() => {
    'repeat': count,
    'splits': [for (final s in splits) s.toJson()],
  };

  @override
  bool operator ==(Object other) =>
      other is RepeatBlock &&
      other.count == count &&
      _listEquals(other.splits, splits);

  @override
  int get hashCode => Object.hash(count, Object.hashAll(splits));
}

/// The flat split list [entries] expand to, in run order.
List<PlannedSplit> expandPlanEntries(List<PlanEntry> entries) => [
  for (final entry in entries) ...entry.expand(),
];

/// A run's full split configuration (issue #99): the split kind/size that
/// was already configurable ([base]), plus optional targets and an optional
/// custom (variable-size) plan replacing the rolling one.
///
/// [base]'s kind/value are still the wire format written to
/// `sat:split_type`/`sat:split_value` and read by the server's analyzer —
/// see [SplitPreference]'s own doc. A custom plan's [customSplits] are
/// additional, server-ignored-for-now GPX extensions (issue #99 §4.2); the
/// server keeps analyzing at [base]'s rolling size regardless.
class SplitPlan {
  final SplitPreference base;

  /// Target applied to every rolling split when [customSplits] is empty.
  /// Null = no target. Ignored (and roll-on splits after a custom plan ends
  /// get no target either — see [targetOf]) when [isCustom].
  final double? rollingTargetSpeedMps;

  /// How [rollingTargetSpeedMps] is judged (issue #226).
  final SplitTargetMode rollingTargetMode;

  /// Empty = rolling plan (every split sized/targeted per [base] and
  /// [rollingTargetSpeedMps]). Non-empty = a custom plan: splits 1..N sized
  /// and targeted individually, then rolling on at [base]'s size with no
  /// target once exhausted (see [sizeOf]/[targetOf]).
  final List<PlannedSplit> customSplits;

  /// How the editor groups [customSplits] (issue #225): empty when the plan
  /// is just a list of single splits (always the case for a plan from an
  /// older install, or a saved config from an older server), else entries whose expansion is
  /// exactly [customSplits]. Never written to the GPX or the upload; a saved
  /// config carries it as `layout` on servers at API level 3+ (issue #233).
  /// Read it through [customEntries].
  final List<PlanEntry> customLayout;

  /// Whether targets are entered/displayed as pace (true) or speed (false).
  /// Display-only — targets are always stored as speed in m/s.
  final bool targetsAsPace;

  /// Judge the targets on grade adjusted pace rather than actual pace
  /// (issue #271), on runs and walks with a barometer; without one the run
  /// is judged on actual pace. Written to the GPX as
  /// `sat:split_targets_on_gap` so the server judges it the same way.
  final bool targetsOnGap;

  /// The run plan's own named paces (issue #277), which its splits can name
  /// alongside the core paces from Settings.
  final List<RunPace> paces;

  /// The named pace the rolling target follows, like
  /// [PlannedSplit.paceName]; ignored for a custom plan.
  final String? rollingTargetPace;

  /// The heart rate target of every rolling split (issue #249), like
  /// [rollingTargetSpeedMps]; ignored for a custom plan.
  final HrTarget? rollingHrTarget;

  const SplitPlan({
    required this.base,
    this.rollingTargetSpeedMps,
    this.rollingTargetMode = SplitTargetMode.exact,
    this.customSplits = const [],
    this.customLayout = const [],
    this.targetsAsPace = true,
    this.targetsOnGap = false,
    this.paces = const [],
    this.rollingTargetPace,
    this.rollingHrTarget,
  });

  static const SplitPlan defaultPlan = SplitPlan(
    base: SplitPreference.defaultPreference,
  );

  bool get isCustom => customSplits.isNotEmpty;

  /// The custom plan as the editor shows it: [customLayout] when it holds a
  /// repeat block, else one [SingleSplitEntry] per custom split.
  List<PlanEntry> get customEntries => customLayout.isNotEmpty
      ? customLayout
      : [for (final s in customSplits) SingleSplitEntry(s)];

  /// Whether the custom plan contains at least one [RepeatBlock].
  bool get hasRepeatBlocks => customLayout.any((e) => e is RepeatBlock);

  /// Number of splits explicitly planned for a custom plan (the "/6" in
  /// "Split 3/6"), or null for a rolling plan (which has no fixed count).
  int? get plannedCount => isCustom ? customSplits.length : null;

  /// Size (metres for a distance-kind [base], seconds for a time-kind one)
  /// of the 0-based [splitIndex]th split: the matching custom entry while
  /// inside a custom plan, else [base]'s rolling size.
  double sizeOf(int splitIndex) {
    if (isCustom && splitIndex < customSplits.length) {
      return customSplits[splitIndex].size;
    }
    return _baseSizeInPlanUnits;
  }

  /// Target speed (m/s) for the 0-based [splitIndex]th split: the matching
  /// custom entry's target while inside a custom plan (may itself be null),
  /// [rollingTargetSpeedMps] for a rolling plan, or null once a custom
  /// plan's splits are exhausted (roll-on has no target — issue #99 D5).
  double? targetOf(int splitIndex) {
    if (isCustom) {
      return splitIndex < customSplits.length
          ? customSplits[splitIndex].targetSpeedMps
          : null;
    }
    return rollingTargetSpeedMps;
  }

  /// How [targetOf] the same split is judged (issue #226): the custom
  /// split's own mode, [rollingTargetMode] for a rolling plan, or exact
  /// where there's no target at all.
  SplitTargetMode targetModeOf(int splitIndex) {
    if (targetOf(splitIndex) == null) return SplitTargetMode.exact;
    if (isCustom) return customSplits[splitIndex].targetMode;
    return rollingTargetMode;
  }

  /// Heart rate target for the 0-based [splitIndex]th split (issue #249),
  /// following the same rules as [targetOf]: none once a custom plan's
  /// splits are exhausted.
  HrTarget? hrTargetOf(int splitIndex) {
    if (isCustom) {
      return splitIndex < customSplits.length
          ? customSplits[splitIndex].hrTarget
          : null;
    }
    return rollingHrTarget;
  }

  /// The heart rate targets in run order: the custom splits' (null where a
  /// split has none), or the rolling target.
  List<HrTarget?> get _hrTargets => isCustom
      ? [for (final s in customSplits) s.hrTarget]
      : [rollingHrTarget];

  /// Whether any split has a heart rate target.
  bool get hasHrTargets => _hrTargets.any((t) => t != null);

  /// Whether any heart rate target is a zone, needing zones to run.
  bool get usesHrZones => _hrTargets.any((t) => t?.isZone ?? false);

  /// Why this plan can't start with [zoneFloors] (D3): it has zone targets
  /// and there are no zones. Empty when it can.
  List<String> missingHrZones(List<double>? zoneFloors) =>
      usesHrZones && zoneFloors == null
      ? const ['Set your max heart rate in Settings to use zone targets']
      : const [];

  /// This plan with every zone target's bpm filled in from [zoneFloors]
  /// (cleared without zones). Used at run start alongside
  /// [withPacesFilled], and by the editor to show current values.
  SplitPlan withHrZonesFilled(List<double>? zoneFloors) => _mapSplits(
    (s) => s.hrTarget?.isZone ?? false
        ? s.copyWith(hrTarget: s.hrTarget!.withZoneFilled(zoneFloors))
        : s,
    rollingHrTarget: rollingHrTarget?.withZoneFilled(zoneFloors),
  );

  /// The value written to the GPX's `sat:split_hr_targets` extension (issue
  /// #249): the bpm each split was judged on, one entry for a rolling plan
  /// or one per `sat:split_plan` entry, joined by `;`; an entry is empty for
  /// a split with no heart rate target. Null (no element) without any, so
  /// such a GPX is unchanged.
  String? get gpxHrTargetsValue {
    if (!_hrTargets.any((t) => t?.hasBpm ?? false)) return null;
    return [for (final t in _hrTargets) t?.gpxBpmValue ?? ''].join(';');
  }

  /// The value written to `sat:split_hr_target_zones`, for display: same
  /// layout as [gpxHrTargetsValue], with each zone target's zone. Null
  /// without zone targets.
  String? get gpxHrTargetZonesValue {
    if (!usesHrZones) return null;
    return [for (final t in _hrTargets) t?.gpxZoneValue ?? ''].join(';');
  }

  /// The pace names the plan's targets follow, in run order (repeats
  /// included): the custom splits', or the rolling target's.
  Iterable<String> get usedPaceNames => isCustom
      ? customSplits.map((s) => s.paceName).nonNulls
      : [?rollingTargetPace];

  /// Whether the plan defines or names any pace, so a save keeps them.
  bool get usesPaces => paces.isNotEmpty || usedPaceNames.isNotEmpty;

  /// Why this plan can't start with [core] (P4): one message per pace it
  /// names that isn't set or defined. Empty when it can.
  List<String> missingPaces(CorePaces core) =>
      missingPaceMessages(usedPaceNames, core, paces);

  /// This plan with every named target's number filled in from [core] and
  /// [paces]; a pace that isn't set or defined leaves no target. Names are
  /// kept. Used at run start, and by the editor to show current values.
  SplitPlan withPacesFilled(CorePaces core) {
    double? valueOf(String name) => paceValue(name, core, paces);
    PlannedSplit fill(PlannedSplit split) {
      final name = split.paceName;
      if (name == null) return split;
      return PlannedSplit(
        size: split.size,
        targetSpeedMps: valueOf(name),
        targetMode: split.targetMode,
        paceName: name,
        hrTarget: split.hrTarget,
      );
    }

    final rollingPace = rollingTargetPace;
    return _mapSplits(
      fill,
      rollingTarget: rollingPace != null ? (valueOf(rollingPace),) : null,
    );
  }

  /// This plan with every target that names [from] naming [to] instead, and
  /// the run plan pace itself renamed: a rename in the editor.
  SplitPlan withPaceRenamed(String from, String to) => _mapSplits(
    (s) => s.paceName == from ? s.copyWith(paceName: to) : s,
    paces: [for (final p in paces) p.name == from ? p.copyWith(name: to) : p],
    rollingTargetPace: rollingTargetPace == from ? to : rollingTargetPace,
  );

  /// Whether a target names [name] (custom splits, or the rolling target).
  bool namesPace(String name) => usedPaceNames.contains(name);

  /// A copy with [map] applied to every custom split, in both the flat list
  /// and the layout, so the layout still expands to the list. A
  /// [rollingTarget] record replaces the rolling target, null included.
  SplitPlan _mapSplits(
    PlannedSplit Function(PlannedSplit) map, {
    (double?,)? rollingTarget,
    List<RunPace>? paces,
    String? rollingTargetPace,
    HrTarget? rollingHrTarget,
  }) => SplitPlan(
    base: base,
    rollingTargetSpeedMps: rollingTarget != null
        ? rollingTarget.$1
        : rollingTargetSpeedMps,
    rollingTargetMode: rollingTargetMode,
    customSplits: [for (final s in customSplits) map(s)],
    customLayout: [
      for (final entry in customLayout)
        switch (entry) {
          SingleSplitEntry(:final split) => SingleSplitEntry(map(split)),
          RepeatBlock(:final count, :final splits) => RepeatBlock(
            count: count,
            splits: [for (final s in splits) map(s)],
          ),
        },
    ],
    targetsAsPace: targetsAsPace,
    targetsOnGap: targetsOnGap,
    paces: paces ?? this.paces,
    rollingTargetPace: rollingTargetPace ?? this.rollingTargetPace,
    rollingHrTarget: rollingHrTarget ?? this.rollingHrTarget,
  );

  /// Whether any target in the plan is judged other than exactly.
  bool get hasBoundTargets => isCustom
      ? customSplits.any((s) => s.targetSpeedMps != null && s.targetMode.isBound)
      : rollingTargetSpeedMps != null && rollingTargetMode.isBound;

  /// The value written to the GPX's `sat:split_target_modes` extension
  /// (issue #226): one mode per `sat:split_plan` entry for a custom plan, or
  /// the rolling target's mode, joined by `;`. Null (no element written)
  /// when every target is exact, so such a GPX is unchanged from before
  /// #226. A split without a target is written as `exact`. New meaning gets
  /// a new extension (docs/VERSIONING.md §5): `sat:split_plan` is unchanged.
  String? get gpxTargetModesValue {
    if (!hasBoundTargets) return null;
    if (!isCustom) return rollingTargetMode.wireName;
    return [
      for (final s in customSplits)
        (s.targetSpeedMps == null ? SplitTargetMode.exact : s.targetMode)
            .wireName,
    ].join(';');
  }

  /// The value written to the GPX's `sat:split_targets_on_gap` extension
  /// (issues #254, #271): the literal `true`, or null (no element) when the
  /// targets are judged on actual pace, so such a GPX is unchanged.
  String? get gpxTargetsOnGapValue => targetsOnGap ? 'true' : null;

  double get _baseSizeInPlanUnits => switch (base.kind) {
    SplitKind.distanceKm => base.value * 1000.0,
    SplitKind.distanceMi => base.value * metersPerMile,
    SplitKind.timeMin => base.value * 60.0,
  };

  /// The value written to the GPX's `sat:split_plan` extension for a custom
  /// plan — `size@target;size@target;size` (target omitted when null),
  /// sizes in metres/seconds per [base.kind], speeds in m/s — or null for a
  /// rolling plan, which writes no `sat:split_plan` element at all.
  String? get gpxPlanValue {
    if (!isCustom) return null;
    return customSplits
        .map(
          (s) => s.targetSpeedMps != null
              ? '${_num(s.size)}@${_num(s.targetSpeedMps!)}'
              : _num(s.size),
        )
        .join(';');
  }

  static String _num(double value) {
    // Avoid trailing ".0" noise for whole numbers while still writing full
    // precision fractional values (e.g. a target speed of 2.7778 m/s).
    return value == value.roundToDouble()
        ? value.toStringAsFixed(0)
        : value.toString();
  }

  Map<String, Object?> toJson() => {
    'base': {
      'kind': base.kind.name,
      'value': base.value,
      'timeSplitDisplayUnit': base.timeSplitDisplayUnit.name,
    },
    if (rollingTargetSpeedMps != null)
      'rollingTargetSpeedMps': rollingTargetSpeedMps,
    if (rollingTargetMode.isBound)
      'rollingTargetMode': rollingTargetMode.wireName,
    'customSplits': [for (final s in customSplits) s.toJson()],
    if (customLayout.isNotEmpty)
      'customLayout': [for (final e in customLayout) e.toJson()],
    'targetsAsPace': targetsAsPace,
    if (targetsOnGap) 'targetsOnGap': true,
    if (paces.isNotEmpty) 'paces': [for (final p in paces) p.toJson()],
    if (rollingTargetPace != null) 'rollingTargetPace': rollingTargetPace,
    if (rollingHrTarget != null) 'rollingHrTarget': rollingHrTarget!.toJson(),
  };

  /// Parses a previously-persisted plan, or null if the JSON is malformed —
  /// callers should fall back to [defaultPlan] on null, same convention as
  /// [SplitPreference.fromGpxValues].
  static SplitPlan? fromJson(Map<String, Object?> json) {
    try {
      final baseJson = json['base'] as Map<Object?, Object?>;
      final kind = SplitKind.values.byName(baseJson['kind']! as String);
      final value = baseJson['value']! as int;
      final displayUnitName = baseJson['timeSplitDisplayUnit'] as String?;
      final base = SplitPreference(
        kind: kind,
        value: value,
        timeSplitDisplayUnit: displayUnitName == 'mi'
            ? DistanceUnit.mi
            : DistanceUnit.km,
      );
      final customSplitsJson = json['customSplits'] as List<Object?>? ?? [];
      final customSplits = [
        for (final entry in customSplitsJson)
          PlannedSplit.fromJson(
            Map<String, Object?>.from(entry! as Map<Object?, Object?>),
          ),
      ];
      if (value <= 0) return null;
      for (final s in customSplits) {
        if (s.size <= 0) return null;
        if (s.targetSpeedMps != null && s.targetSpeedMps! <= 0) return null;
      }
      if (customSplits.length > maxCustomSplits) return null;
      final customLayout = _layoutFromJson(json['customLayout'], customSplits);
      final rollingTargetSpeedMps = (json['rollingTargetSpeedMps'] as num?)
          ?.toDouble();
      if (rollingTargetSpeedMps != null && rollingTargetSpeedMps <= 0) {
        return null;
      }
      return SplitPlan(
        base: base,
        rollingTargetSpeedMps: rollingTargetSpeedMps,
        rollingTargetMode: SplitTargetMode.fromWire(json['rollingTargetMode']),
        customSplits: customSplits,
        customLayout: customLayout,
        targetsAsPace: json['targetsAsPace'] as bool? ?? true,
        targetsOnGap: json['targetsOnGap'] == true,
        paces: switch (json['paces']) {
          final List<Object?> list => [
            for (final p in list) ?RunPace.fromJson(p),
          ],
          _ => const [],
        },
        rollingTargetPace: switch (json['rollingTargetPace']) {
          final String name when name.isNotEmpty => name,
          _ => null,
        },
        rollingHrTarget: HrTarget.fromJson(json['rollingHrTarget']),
      );
    } catch (_) {
      return null;
    }
  }

  /// The persisted editor layout, or empty when it's missing, malformed or
  /// doesn't expand to exactly [customSplits]. The flat list is what runs,
  /// so a bad layout only costs the grouping, never the plan itself.
  static List<PlanEntry> _layoutFromJson(
    Object? json,
    List<PlannedSplit> customSplits,
  ) {
    if (json == null) return const [];
    try {
      final layout = [
        for (final entry in json as List<Object?>)
          PlanEntry.fromJson(
            Map<String, Object?>.from(entry! as Map<Object?, Object?>),
          ),
      ];
      return validLayout(layout, customSplits);
    } catch (_) {
      return const [];
    }
  }

  /// [layout] normalised for use as [customLayout], or empty when it
  /// doesn't expand to exactly [customSplits] (or has no repeat block). Used
  /// for both the local copy and a saved config's layout from the server
  /// (issue #233): a bad layout only costs the grouping, never the plan.
  static List<PlanEntry> validLayout(
    List<PlanEntry> layout,
    List<PlannedSplit> customSplits,
  ) {
    var expandedLength = 0;
    for (final entry in layout) {
      switch (entry) {
        case RepeatBlock(:final count, :final splits):
          if (count < 1 || splits.isEmpty) return const [];
          expandedLength += count * splits.length;
        case SingleSplitEntry():
          expandedLength += 1;
      }
    }
    // Check the size before expanding, so a corrupt huge repeat count
    // can't allocate a huge list.
    if (expandedLength != customSplits.length) return const [];
    if (!_listEquals(expandPlanEntries(layout), customSplits)) {
      return const [];
    }
    return _normalizedLayout(layout);
  }

  /// Drops a layout with no repeat block, so a plan of single splits is
  /// stored and compared the same way whether or not it came from entries.
  static List<PlanEntry> _normalizedLayout(List<PlanEntry> entries) =>
      entries.any((e) => e is RepeatBlock)
      ? List.unmodifiable(entries)
      : const [];

  SplitPlan copyWith({
    SplitPreference? base,
    double? rollingTargetSpeedMps,
    bool clearRollingTarget = false,
    SplitTargetMode? rollingTargetMode,
    List<PlannedSplit>? customSplits,
    List<PlanEntry>? customEntries,
    bool? targetsAsPace,
    bool? targetsOnGap,
    List<RunPace>? paces,
    String? rollingTargetPace,
    bool clearRollingPace = false,
    HrTarget? rollingHrTarget,
    bool clearRollingHrTarget = false,
  }) {
    // [customEntries] (the editor's grouped form) sets both the flat list
    // and the layout; a bare [customSplits] replaces the plan with single
    // splits, so any old grouping no longer applies.
    assert(customSplits == null || customEntries == null);
    final List<PlannedSplit> splits;
    final List<PlanEntry> layout;
    if (customEntries != null) {
      splits = expandPlanEntries(customEntries);
      layout = _normalizedLayout(customEntries);
    } else if (customSplits != null) {
      splits = customSplits;
      layout = const [];
    } else {
      splits = this.customSplits;
      layout = customLayout;
    }
    return SplitPlan(
      base: base ?? this.base,
      rollingTargetSpeedMps: clearRollingTarget
          ? null
          : (rollingTargetSpeedMps ?? this.rollingTargetSpeedMps),
      rollingTargetMode: rollingTargetMode ?? this.rollingTargetMode,
      customSplits: splits,
      customLayout: layout,
      targetsAsPace: targetsAsPace ?? this.targetsAsPace,
      targetsOnGap: targetsOnGap ?? this.targetsOnGap,
      paces: paces ?? this.paces,
      // Clearing the rolling target (or typing a number) drops its pace.
      rollingTargetPace: clearRollingTarget || clearRollingPace
          ? null
          : (rollingTargetPace ?? this.rollingTargetPace),
      rollingHrTarget: clearRollingHrTarget
          ? null
          : (rollingHrTarget ?? this.rollingHrTarget),
    );
  }

  @override
  bool operator ==(Object other) =>
      other is SplitPlan &&
      other.base == base &&
      other.rollingTargetSpeedMps == rollingTargetSpeedMps &&
      other.rollingTargetMode == rollingTargetMode &&
      _listEquals(other.customSplits, customSplits) &&
      _listEquals(other.customLayout, customLayout) &&
      other.targetsAsPace == targetsAsPace &&
      other.targetsOnGap == targetsOnGap &&
      _listEquals(other.paces, paces) &&
      other.rollingTargetPace == rollingTargetPace &&
      other.rollingHrTarget == rollingHrTarget;

  @override
  int get hashCode => Object.hash(
    base,
    rollingTargetSpeedMps,
    rollingTargetMode,
    Object.hashAll(customSplits),
    Object.hashAll(customLayout),
    targetsAsPace,
    targetsOnGap,
    Object.hashAll(paces),
    rollingTargetPace,
    rollingHrTarget,
  );
}

bool _listEquals<T>(List<T> a, List<T> b) {
  if (a.length != b.length) return false;
  for (var i = 0; i < a.length; i++) {
    if (a[i] != b[i]) return false;
  }
  return true;
}

const double metersPerMile = 1609.344;
