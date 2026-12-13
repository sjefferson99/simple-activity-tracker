/// Heart rate split targets (issue #249, docs/HR-SPLIT-TARGETS-PLAN.md).
///
/// One shape (D1): a bpm range with either end optional. A zone, a range and
/// a bpm ± tolerance are only ways of entering it. A zone target is kept as
/// the zone (a run plan carries no one's personal bpm, D3) and turned into
/// bpm at Start from the zones in force ([HrTarget.withZoneFilled]).
library;

import 'heart_rate_zones.dart';

/// The plausible range of a heart rate target's bpm, as the server accepts.
const int kHrTargetMinBpm = 30;
const int kHrTargetMaxBpm = 240;

/// The tolerance a single bpm target is entered with by default (D1).
const int kHrTargetDefaultTolerance = 5;

/// How a zone target is judged against its zone. [wireName] is the run plan
/// format's `bound`; never change one.
enum HrZoneBound {
  inZone('in'),
  atMost('at_most'),
  atLeast('at_least');

  const HrZoneBound(this.wireName);

  final String wireName;

  /// Null for anything this app doesn't know.
  static HrZoneBound? fromWire(Object? value) {
    for (final bound in values) {
      if (bound.wireName == value) return bound;
    }
    return null;
  }

  /// Whether this bound means anything for [zone]: "at most Z5" and "at
  /// least Z1" exclude nothing a strap reads in practice, so the editor
  /// doesn't offer them.
  bool offeredFor(int zone) => switch (this) {
    inZone => true,
    atMost => zone < kHeartRateZoneCount,
    atLeast => zone > 1,
  };
}

/// A split's heart rate target. Either a bpm range ([zone] null), or a zone
/// with a [bound]. [minBpm]/[maxBpm] are the bpm it's judged on: always set
/// (at least one) for a range; for a zone, filled in at Start (and by the
/// editor for display) and null until then.
class HrTarget {
  final int? minBpm;
  final int? maxBpm;

  /// 1–5, or null for a bpm range.
  final int? zone;

  /// How [zone] is judged; [HrZoneBound.inZone] for a bpm range.
  final HrZoneBound bound;

  const HrTarget._({this.minBpm, this.maxBpm, this.zone, this.bound = HrZoneBound.inZone});

  /// A bpm range, either end optional (but not both).
  const HrTarget.range({int? minBpm, int? maxBpm}) : this._(minBpm: minBpm, maxBpm: maxBpm);

  /// [bpm] ± [tolerance].
  HrTarget.around(int bpm, {int tolerance = kHrTargetDefaultTolerance})
    : this._(minBpm: bpm - tolerance, maxBpm: bpm + tolerance);

  /// A zone target, its bpm not filled in yet.
  const HrTarget.zone(int zone, {HrZoneBound bound = HrZoneBound.inZone})
    : this._(zone: zone, bound: bound);

  /// A target as a run was judged on it: its bpm, and for a zone target the
  /// zone and bound it was entered as. Used to show the server's
  /// `analysis.result` `hr_target` (issue #301).
  const HrTarget.judged({
    int? minBpm,
    int? maxBpm,
    int? zone,
    HrZoneBound bound = HrZoneBound.inZone,
  }) : this._(minBpm: minBpm, maxBpm: maxBpm, zone: zone, bound: bound);

  bool get isZone => zone != null;

  /// Whether there are bpm to judge on: always for a valid range, and for a
  /// zone once filled in from zones.
  bool get hasBpm => minBpm != null || maxBpm != null;

  /// This target with its zone's bpm worked out from [floors] (from
  /// [heartRateZoneFloorsBpm]), or cleared when there are no zones. A bpm
  /// range is returned as it is.
  HrTarget withZoneFilled(List<double>? floors) {
    final z = zone;
    if (z == null) return this;
    if (floors == null || floors.length != kHeartRateZoneCount) {
      return HrTarget.zone(z, bound: bound);
    }
    final range = heartRateZones(floors)[z - 1];
    return HrTarget._(
      zone: z,
      bound: bound,
      minBpm: bound == HrZoneBound.atMost ? null : range.minBpm,
      maxBpm: bound == HrZoneBound.atLeast ? null : range.maxBpm,
    );
  }

  /// Whether [bpm] is within the target (both ends inclusive). False with no
  /// bpm to judge on.
  bool contains(num bpm) {
    if (!hasBpm) return false;
    final lo = minBpm;
    final hi = maxBpm;
    return (lo == null || bpm >= lo) && (hi == null || bpm <= hi);
  }

  /// The GPX `sat:split_hr_targets` entry (`lo-hi`, `-hi`, `lo-`), or empty
  /// with no bpm.
  String get gpxBpmValue => hasBpm ? '${minBpm ?? ''}-${maxBpm ?? ''}' : '';

  /// The GPX `sat:split_hr_target_zones` entry (`z2`, `z4-`, `z2+`), or
  /// empty for a bpm range.
  String get gpxZoneValue {
    final z = zone;
    if (z == null) return '';
    return switch (bound) {
      HrZoneBound.inZone => 'z$z',
      HrZoneBound.atMost => 'z$z-',
      HrZoneBound.atLeast => 'z$z+',
    };
  }

  /// The run plan format: `{"min_bpm": …, "max_bpm": …}` or
  /// `{"zone": 2, "bound": "in"}`. A zone's filled-in bpm aren't stored: they
  /// belong to whoever runs the plan, when they run it.
  Map<String, Object?> toJson() =>
      isZone ? {'zone': zone, 'bound': bound.wireName} : {'min_bpm': ?minBpm, 'max_bpm': ?maxBpm};

  /// Read tolerantly: null for anything missing or malformed (the split then
  /// has no heart rate target), so a newer format never breaks a plan.
  static HrTarget? fromJson(Object? json) {
    if (json is! Map) return null;
    final zone = json['zone'];
    if (zone != null) {
      final bound = HrZoneBound.fromWire(json['bound']);
      if (zone is! int || zone < 1 || zone > kHeartRateZoneCount || bound == null) return null;
      return HrTarget.zone(zone, bound: bound);
    }
    final lo = json['min_bpm'];
    final hi = json['max_bpm'];
    if ((lo != null && lo is! int) || (hi != null && hi is! int)) return null;
    final target = HrTarget.range(minBpm: lo as int?, maxBpm: hi as int?);
    return hrTargetRangeError(target.minBpm, target.maxBpm) == null ? target : null;
  }

  @override
  bool operator ==(Object other) =>
      other is HrTarget &&
      other.minBpm == minBpm &&
      other.maxBpm == maxBpm &&
      other.zone == zone &&
      other.bound == bound;

  @override
  int get hashCode => Object.hash(minBpm, maxBpm, zone, bound);

  @override
  String toString() => isZone ? 'HrTarget($gpxZoneValue, $gpxBpmValue)' : 'HrTarget($gpxBpmValue)';
}

/// How a target reads in the editor, on the Split tile and in summaries:
/// "Z2 (108–125)", "Z5 (162+)", "≤ Z4 (161)", "≥ Z2 (108)" for a zone (its bpm once
/// filled in, else just "Z2"), or "130–148 bpm", "≤ 162 bpm", "≥ 120 bpm".
String hrTargetLabel(HrTarget target) {
  final lo = target.minBpm;
  final hi = target.maxBpm;
  final bpm = switch ((lo, hi)) {
    (final int lo, final int hi) => '$lo–$hi',
    (null, final int hi) => '$hi',
    (final int lo, null) => '$lo',
    (null, null) => null,
  };
  final zone = target.zone;
  if (zone != null) {
    final name = switch (target.bound) {
      HrZoneBound.inZone => 'Z$zone',
      HrZoneBound.atMost => '≤ Z$zone',
      HrZoneBound.atLeast => '≥ Z$zone',
    };
    if (bpm == null) return name;
    // Zone 5 is open-ended.
    final open = target.bound == HrZoneBound.inZone && hi == null ? '+' : '';
    return '$name ($bpm$open)';
  }
  return switch ((lo, hi)) {
    (int(), int()) => '$bpm bpm',
    (null, int()) => '≤ $bpm bpm',
    _ => '≥ $bpm bpm',
  };
}

/// Why a bpm range can't be a target, or null when it can: at least one end,
/// whole bpm within [kHrTargetMinBpm]–[kHrTargetMaxBpm], min below max. Same
/// rules as the server.
String? hrTargetRangeError(int? minBpm, int? maxBpm) {
  if (minBpm == null && maxBpm == null) return 'Give a lowest or highest heart rate';
  for (final bpm in [?minBpm, ?maxBpm]) {
    if (bpm < kHrTargetMinBpm || bpm > kHrTargetMaxBpm) {
      return 'Heart rate must be from $kHrTargetMinBpm to $kHrTargetMaxBpm bpm';
    }
  }
  if (minBpm != null && maxBpm != null && minBpm >= maxBpm) {
    return 'The lowest heart rate must be below the highest';
  }
  return null;
}
