"""Heart rate zones (issues #245, #248). Pure functions, mirrored by the app's
`domain/tracking/heart_rate_zones.dart` (same boundaries, same rounding, same
colours) and checked against the same fixture, `contract/hr-zones/`; keep
the two in step.

There are always five zones. A user's zone scheme gives each zone's floor in
one of three ways (its *basis*):

- `percent_max_hr` (the default, 50/60/70/80/90): `max_hr * pct / 100`.
- `percent_hr_reserve` (Karvonen): `rest + (max_hr - rest) * pct / 100`. It
  needs a resting heart rate; without one it falls back to % of max HR.
- `bpm`: the floors themselves, which need no max HR at all.

A reading belongs to the highest zone whose (fractional) floor it reaches.
Readings below zone 1 are "zone 0" and readings above max HR stay in zone 5.

Zones are worked out when an activity is viewed, from the analysis' time at
each bpm (`heart_rate.seconds_by_bpm`), not stored in the analysis: changing
max HR or the zones re-zones every activity straight away, with no
re-analysis.
"""

import itertools
import math
from collections.abc import Iterable, Sequence
from dataclasses import dataclass
from typing import Literal, get_args

ZoneBasis = Literal["percent_max_hr", "percent_hr_reserve", "bpm"]
ZONE_BASES: tuple[str, ...] = get_args(ZoneBasis)

ZONE_COUNT = 5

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

# What a user may set as resting HR (#248). Always below the lowest max HR,
# so the heart rate reserve is never zero or negative.
RESTING_HR_MIN_BPM = 30
RESTING_HR_MAX_BPM = 99

# Zone floors set in bpm (#248): the plausible range of a heart rate.
ZONE_FLOOR_MIN_BPM = RESTING_HR_MIN_BPM
ZONE_FLOOR_MAX_BPM = MAX_HR_MAX_BPM


@dataclass(frozen=True)
class ZoneScheme:
    """How a user's five zone floors are set (#248). The default is the
    standard 50/60/70/80/90 % of max HR."""

    basis: ZoneBasis = "percent_max_hr"
    floors: tuple[int, ...] = ZONE_LOWER_PCTS

    @property
    def is_default(self) -> bool:
        return self == ZoneScheme()


DEFAULT_ZONE_SCHEME = ZoneScheme()


def zone_scheme_error(basis: str, floors: Sequence[object]) -> str | None:
    """Why `basis` and `floors` aren't a valid zone scheme, or None. Floors
    must be five whole numbers, strictly increasing, within 0-100 % or the
    plausible bpm range."""
    if basis not in ZONE_BASES:
        return f"Zone basis must be one of {', '.join(ZONE_BASES)}"
    values = [f for f in floors if isinstance(f, int) and not isinstance(f, bool)]
    if len(floors) != ZONE_COUNT or len(values) != ZONE_COUNT:
        return f"Give {ZONE_COUNT} zone floors, each a whole number"
    low, high, unit = (
        (ZONE_FLOOR_MIN_BPM, ZONE_FLOOR_MAX_BPM, " bpm") if basis == "bpm" else (0, 100, "%")
    )
    if any(not low <= v <= high for v in values):
        return f"Each zone floor must be from {low} to {high}{unit}"
    if any(b <= a for a, b in itertools.pairwise(values)):
        return "Each zone must start above the one before it"
    return None


def effective_basis(scheme: ZoneScheme, resting_hr: float | None) -> ZoneBasis:
    """The basis the floors are actually worked out on: % of reserve without
    a resting heart rate falls back to % of max HR."""
    if scheme.basis == "percent_hr_reserve" and resting_hr is None:
        return "percent_max_hr"
    return scheme.basis


def zone_floors_bpm(
    scheme: ZoneScheme, max_hr: float | None, resting_hr: float | None = None
) -> tuple[float, ...] | None:
    """The (fractional) bpm at which each of the five zones starts, or None
    when there are no zones (a % basis with no max HR)."""
    basis = effective_basis(scheme, resting_hr)
    if basis == "bpm":
        return tuple(float(f) for f in scheme.floors)
    if max_hr is None:
        return None
    if basis == "percent_hr_reserve" and resting_hr is not None:
        return tuple(resting_hr + (max_hr - resting_hr) * f / 100 for f in scheme.floors)
    return tuple(max_hr * f / 100 for f in scheme.floors)


@dataclass(frozen=True)
class Zone:
    number: int  # 1-5
    min_bpm: int  # lowest whole bpm in the zone
    max_bpm: int | None  # highest whole bpm in the zone; None for zone 5 (open-ended)
    colour: str


def zone_for(bpm: float, floors: Sequence[float]) -> int:
    """0 (below zone 1) to 5."""
    zone = 0
    for number, floor in enumerate(floors, start=1):
        if bpm >= floor:
            zone = number
    return zone


def zones(floors: Sequence[float]) -> list[Zone]:
    """The five zones in whole bpm, for display. Each fractional floor rounds
    up, and a zone's max is one below the next zone's min, so the ranges read
    without overlap."""
    mins = [math.ceil(f) for f in floors]
    return [
        Zone(
            number=i + 1,
            min_bpm=low,
            max_bpm=mins[i + 1] - 1 if i + 1 < len(mins) else None,
            colour=ZONE_COLOURS[i],
        )
        for i, low in enumerate(mins)
    ]


def seconds_in_zones(seconds_by_bpm: Iterable[object], floors: Sequence[float]) -> list[float]:
    """Seconds spent in [below Z1, Z1, ..., Z5] from an analysis'
    `heart_rate.seconds_by_bpm` ([[bpm, seconds], ...]). Malformed entries
    are skipped rather than failing the page."""
    totals = [0.0] * (len(floors) + 1)
    for entry in seconds_by_bpm:
        if not isinstance(entry, list | tuple) or len(entry) != 2:
            continue
        bpm, seconds = entry
        if not isinstance(bpm, int | float) or not isinstance(seconds, int | float):
            continue
        totals[zone_for(bpm, floors)] += float(seconds)
    return totals
