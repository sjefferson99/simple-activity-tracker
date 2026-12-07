/// Heart rate zones (issue #245): the standard five zones as a percentage of
/// max heart rate. Pure Dart, mirrored by the server's
/// `app/analysis/hr_zones.py` (same boundaries, same rounding); keep the two
/// in step.
///
/// A reading belongs to zone n when `bpm >= maxHr * lowerPct(n) / 100`, the
/// highest zone whose floor it reaches. Below zone 1 is zone 0; above max HR
/// stays zone 5.
library;

/// Lower bound of each zone, % of max HR: Z1 50–60, Z2 60–70, … Z5 90–100.
const List<int> kHeartRateZoneLowerPcts = [50, 60, 70, 80, 90];

/// What a user may set as max HR. Wide enough for any adult; narrow enough to
/// catch a typo (a resting HR, or 1850). Same range as the server accepts.
const int kMaxHeartRateMinBpm = 100;
const int kMaxHeartRateMaxBpm = 240;

class HeartRateZone {
  /// 1–5.
  final int number;

  /// Lowest whole bpm in the zone.
  final int minBpm;

  /// Highest whole bpm in the zone; null for zone 5, which is open-ended.
  final int? maxBpm;

  const HeartRateZone({required this.number, required this.minBpm, this.maxBpm});

  /// "131–149 bpm", or "168+ bpm" for zone 5.
  String get rangeText => maxBpm == null ? '$minBpm+ bpm' : '$minBpm–$maxBpm bpm';
}

/// The (fractional) bpm at which zone [number] (1–5) starts.
double heartRateZoneFloor(int maxHrBpm, int number) =>
    maxHrBpm * kHeartRateZoneLowerPcts[number - 1] / 100;

/// 0 (below zone 1) to 5.
int heartRateZoneFor(num bpm, int maxHrBpm) {
  var zone = 0;
  for (var number = 1; number <= kHeartRateZoneLowerPcts.length; number++) {
    if (bpm >= heartRateZoneFloor(maxHrBpm, number)) zone = number;
  }
  return zone;
}

/// The five zones in whole bpm, for display. A zone's max is one below the
/// next zone's min, so the ranges read without overlap.
List<HeartRateZone> heartRateZones(int maxHrBpm) {
  final mins = [
    for (var n = 1; n <= kHeartRateZoneLowerPcts.length; n++)
      heartRateZoneFloor(maxHrBpm, n).ceil(),
  ];
  return [
    for (var i = 0; i < mins.length; i++)
      HeartRateZone(
        number: i + 1,
        minBpm: mins[i],
        maxBpm: i + 1 < mins.length ? mins[i + 1] - 1 : null,
      ),
  ];
}

/// Whether [bpm] is an acceptable max HR setting.
bool isValidMaxHeartRate(int bpm) => bpm >= kMaxHeartRateMinBpm && bpm <= kMaxHeartRateMaxBpm;
