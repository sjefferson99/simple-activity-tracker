/// Heart rate zones (issues #245, #248). Pure Dart, mirrored by the server's
/// `app/analysis/hr_zones.py` (same boundaries, same rounding) and checked
/// against the same fixture, `contract/hr-zones/zones.json`; keep the two in
/// step.
///
/// There are always five zones. A [HeartRateZoneScheme] gives each zone's
/// floor in one of three ways ([HeartRateZoneBasis]): % of max HR (the
/// default, 50/60/70/80/90), % of heart rate reserve (Karvonen:
/// `rest + (max − rest) × pct / 100`, falling back to % of max HR without a
/// resting HR), or bpm (needing no max HR at all).
///
/// A reading belongs to the highest zone whose (fractional) floor it reaches.
/// Below zone 1 is zone 0; above max HR stays zone 5.
library;

const int kHeartRateZoneCount = 5;

/// Lower bound of each default zone, % of max HR: Z1 50–60, … Z5 90–100.
const List<int> kHeartRateZoneLowerPcts = [50, 60, 70, 80, 90];

/// What a user may set as max HR. Wide enough for any adult; narrow enough to
/// catch a typo (a resting HR, or 1850). Same range as the server accepts.
const int kMaxHeartRateMinBpm = 100;
const int kMaxHeartRateMaxBpm = 240;

/// What a user may set as resting HR (#248). Always below the lowest max HR,
/// so the heart rate reserve is never zero.
const int kRestingHeartRateMinBpm = 30;
const int kRestingHeartRateMaxBpm = 99;

/// Zone floors set in bpm (#248): the plausible range of a heart rate.
const int kZoneFloorMinBpm = kRestingHeartRateMinBpm;
const int kZoneFloorMaxBpm = kMaxHeartRateMaxBpm;

enum HeartRateZoneBasis {
  percentMaxHr('percent_max_hr', '% of max heart rate'),
  percentHrReserve('percent_hr_reserve', '% of heart rate reserve'),
  bpm('bpm', 'Set in bpm');

  /// The server's name for it (`/me/settings`' `hr_zones.basis`).
  final String wire;

  /// For a sentence or a list: "% of max heart rate".
  final String label;

  const HeartRateZoneBasis(this.wire, this.label);

  bool get isPercent => this != bpm;

  /// Null for a basis this app doesn't know (a newer server's).
  static HeartRateZoneBasis? fromWire(String? wire) {
    for (final basis in values) {
      if (basis.wire == wire) return basis;
    }
    return null;
  }
}

/// How a user's five zone floors are set (#248).
class HeartRateZoneScheme {
  final HeartRateZoneBasis basis;

  /// Five whole numbers, strictly increasing: % for a % basis, else bpm.
  final List<int> floors;

  const HeartRateZoneScheme({required this.basis, required this.floors});

  /// The standard 50/60/70/80/90 % of max HR.
  static const defaults = HeartRateZoneScheme(
    basis: HeartRateZoneBasis.percentMaxHr,
    floors: kHeartRateZoneLowerPcts,
  );

  bool get isDefault => this == defaults;

  @override
  bool operator ==(Object other) =>
      other is HeartRateZoneScheme &&
      other.basis == basis &&
      other.floors.length == floors.length &&
      [for (var i = 0; i < floors.length; i++) other.floors[i] == floors[i]].every((e) => e);

  @override
  int get hashCode => Object.hash(basis, Object.hashAll(floors));

  @override
  String toString() => 'HeartRateZoneScheme(${basis.wire}, $floors)';
}

/// Why [floors] aren't a valid scheme on [basis], or null. Same rules and
/// wording as the server: five whole numbers, strictly increasing, within
/// 0–100 % or the plausible bpm range.
String? heartRateZoneSchemeError(HeartRateZoneBasis basis, List<int> floors) {
  if (floors.length != kHeartRateZoneCount) {
    return 'Give $kHeartRateZoneCount zone floors, each a whole number';
  }
  final (low, high, unit) = basis.isPercent
      ? (0, 100, '%')
      : (kZoneFloorMinBpm, kZoneFloorMaxBpm, ' bpm');
  if (floors.any((f) => f < low || f > high)) {
    return 'Each zone floor must be from $low to $high$unit';
  }
  for (var i = 1; i < floors.length; i++) {
    if (floors[i] <= floors[i - 1]) return 'Each zone must start above the one before it';
  }
  return null;
}

/// The basis the floors are actually worked out on: % of reserve without a
/// resting heart rate falls back to % of max HR.
HeartRateZoneBasis effectiveHeartRateZoneBasis(HeartRateZoneScheme scheme, int? restingHrBpm) =>
    scheme.basis == HeartRateZoneBasis.percentHrReserve && restingHrBpm == null
    ? HeartRateZoneBasis.percentMaxHr
    : scheme.basis;

/// The (fractional) bpm at which each of the five zones starts, or null when
/// there are no zones (a % basis with no max HR). Same arithmetic, in the same
/// order, as the server, so a reading on a floor lands in the same zone.
List<double>? heartRateZoneFloorsBpm(
  HeartRateZoneScheme scheme, {
  required int? maxHrBpm,
  int? restingHrBpm,
}) {
  final basis = effectiveHeartRateZoneBasis(scheme, restingHrBpm);
  if (basis == HeartRateZoneBasis.bpm) return [for (final f in scheme.floors) f.toDouble()];
  if (maxHrBpm == null) return null;
  if (basis == HeartRateZoneBasis.percentHrReserve && restingHrBpm != null) {
    return [for (final f in scheme.floors) restingHrBpm + (maxHrBpm - restingHrBpm) * f / 100];
  }
  return [for (final f in scheme.floors) maxHrBpm * f / 100];
}

class HeartRateZone {
  /// 1–5.
  final int number;

  /// Lowest whole bpm in the zone.
  final int minBpm;

  /// Highest whole bpm in the zone; null for zone 5, which is open-ended.
  /// Below [minBpm] when two floors fall within the same whole bpm: an empty
  /// zone.
  final int? maxBpm;

  const HeartRateZone({required this.number, required this.minBpm, this.maxBpm});

  bool get isEmpty => maxBpm != null && maxBpm! < minBpm;

  /// "131–149 bpm", "168+ bpm" for zone 5, or "none" for an empty zone.
  String get rangeText => maxBpm == null
      ? '$minBpm+ bpm'
      : isEmpty
      ? 'none'
      : '$minBpm–$maxBpm bpm';
}

/// 0 (below zone 1) to 5, for a reading against [floors] from
/// [heartRateZoneFloorsBpm].
int heartRateZoneFor(num bpm, List<double> floors) {
  var zone = 0;
  for (var i = 0; i < floors.length; i++) {
    if (bpm >= floors[i]) zone = i + 1;
  }
  return zone;
}

/// The five zones in whole bpm, for display. Each fractional floor rounds up,
/// and a zone's max is one below the next zone's min, so the ranges read
/// without overlap.
List<HeartRateZone> heartRateZones(List<double> floors) {
  final mins = [for (final f in floors) f.ceil()];
  return [
    for (var i = 0; i < mins.length; i++)
      HeartRateZone(
        number: i + 1,
        minBpm: mins[i],
        maxBpm: i + 1 < mins.length ? mins[i + 1] - 1 : null,
      ),
  ];
}

/// [scheme]'s floors re-expressed on [to] at the same bpm (for an editor
/// switching basis), or null when that needs a max or resting HR there isn't.
/// Rounded to whole numbers, so the result may need checking with
/// [heartRateZoneSchemeError].
List<int>? convertHeartRateZoneFloors(
  HeartRateZoneScheme scheme,
  HeartRateZoneBasis to, {
  required int? maxHrBpm,
  int? restingHrBpm,
}) {
  if (scheme.basis == to) return scheme.floors;
  if (scheme.basis == HeartRateZoneBasis.percentHrReserve && restingHrBpm == null) return null;
  if (to == HeartRateZoneBasis.percentHrReserve && restingHrBpm == null) return null;
  final bpm = heartRateZoneFloorsBpm(scheme, maxHrBpm: maxHrBpm, restingHrBpm: restingHrBpm);
  if (bpm == null) return null;
  switch (to) {
    case HeartRateZoneBasis.bpm:
      return [for (final b in bpm) b.round()];
    case HeartRateZoneBasis.percentMaxHr:
      if (maxHrBpm == null) return null;
      return [for (final b in bpm) (b / maxHrBpm * 100).round()];
    case HeartRateZoneBasis.percentHrReserve:
      if (maxHrBpm == null) return null;
      final rest = restingHrBpm!;
      return [for (final b in bpm) ((b - rest) / (maxHrBpm - rest) * 100).round()];
  }
}

/// Whether [bpm] is an acceptable max HR setting.
bool isValidMaxHeartRate(int bpm) => bpm >= kMaxHeartRateMinBpm && bpm <= kMaxHeartRateMaxBpm;

/// Whether [bpm] is an acceptable resting HR setting.
bool isValidRestingHeartRate(int bpm) =>
    bpm >= kRestingHeartRateMinBpm && bpm <= kRestingHeartRateMaxBpm;
