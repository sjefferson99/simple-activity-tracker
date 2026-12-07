"""Heart rate zones (issue #245): the standard five zones as a percentage of
max heart rate. Pure functions, mirrored by the app's
`domain/tracking/heart_rate_zones.dart` (same boundaries, same rounding, same
colours); keep the two in step.

A reading belongs to zone n when `bpm >= max_hr * lower_pct(n) / 100`, and to
the highest zone whose lower bound it reaches. Readings below zone 1 are
"zone 0" and readings above max HR stay in zone 5.

Zones are worked out when an activity is viewed, from the analysis' time at
each bpm (`heart_rate.seconds_by_bpm`), not stored in the analysis: changing
max HR then re-zones every activity straight away, with no re-analysis.
"""

import math
from collections.abc import Iterable
from dataclasses import dataclass

# Lower bound of each zone, % of max HR: Z1 50-60, Z2 60-70, ... Z5 90-100.
ZONE_LOWER_PCTS: tuple[int, ...] = (50, 60, 70, 80, 90)

# Grey, blue, green, amber, red: the common convention for Z1-Z5. Below Z1
# is a paler grey. Same values as the app's zone colours.
ZONE_COLOURS: tuple[str, ...] = ("#94a3b8", "#3b82f6", "#22c55e", "#f59e0b", "#ef4444")
BELOW_ZONES_COLOUR = "#cbd5e1"

# What a user may set as max HR. Wide enough for any adult; narrow enough to
# catch a typo (a resting HR, or 1850).
MAX_HR_MIN_BPM = 100
MAX_HR_MAX_BPM = 240


@dataclass(frozen=True)
class Zone:
    number: int  # 1-5
    min_bpm: int  # lowest whole bpm in the zone
    max_bpm: int | None  # highest whole bpm in the zone; None for zone 5 (open-ended)
    colour: str


def zone_floor_bpm(max_hr: float, number: int) -> float:
    """The (fractional) bpm at which zone `number` (1-5) starts."""
    return max_hr * ZONE_LOWER_PCTS[number - 1] / 100


def zone_for(bpm: float, max_hr: float) -> int:
    """0 (below zone 1) to 5."""
    zone = 0
    for number in range(1, len(ZONE_LOWER_PCTS) + 1):
        if bpm >= zone_floor_bpm(max_hr, number):
            zone = number
    return zone


def zones(max_hr: float) -> list[Zone]:
    """The five zones in whole bpm, for display. A zone's max is one below
    the next zone's min, so the ranges read without overlap."""
    mins = [math.ceil(zone_floor_bpm(max_hr, n)) for n in range(1, len(ZONE_LOWER_PCTS) + 1)]
    return [
        Zone(
            number=i + 1,
            min_bpm=low,
            max_bpm=mins[i + 1] - 1 if i + 1 < len(mins) else None,
            colour=ZONE_COLOURS[i],
        )
        for i, low in enumerate(mins)
    ]


def seconds_in_zones(seconds_by_bpm: Iterable[object], max_hr: float) -> list[float]:
    """Seconds spent in [below Z1, Z1, ..., Z5] from an analysis'
    `heart_rate.seconds_by_bpm` ([[bpm, seconds], ...]). Malformed entries
    are skipped rather than failing the page."""
    totals = [0.0] * (len(ZONE_LOWER_PCTS) + 1)
    for entry in seconds_by_bpm:
        if not isinstance(entry, list | tuple) or len(entry) != 2:
            continue
        bpm, seconds = entry
        if not isinstance(bpm, int | float) or not isinstance(seconds, int | float):
            continue
        totals[zone_for(bpm, max_hr)] += float(seconds)
    return totals
