"""Generates contract/hr-zones/zones.json: heart rate zones for a spread of
zone schemes, max and resting heart rates, the zone of sample readings, and
which schemes validate. The server (tests/test_hr_zone_settings.py) and the
app (mobile/test/domain/tracking/heart_rate_zones_test.dart) both check it,
so the live HR tile and the web pages always agree on a zone (issue #248).
Run from server/ after a deliberate model change:

    uv run python -m tests.fixtures.generate_hr_zones_contract
"""

import json
from pathlib import Path

from app.analysis.hr_zones import (
    MAX_HR_MAX_BPM,
    MAX_HR_MIN_BPM,
    RESTING_HR_MAX_BPM,
    RESTING_HR_MIN_BPM,
    ZONE_FLOOR_MAX_BPM,
    ZONE_FLOOR_MIN_BPM,
    ZONE_LOWER_PCTS,
    ZoneBasis,
    ZoneScheme,
    zone_floors_bpm,
    zone_for,
    zone_scheme_error,
    zones,
)

_OUT = Path(__file__).resolve().parents[3] / "contract" / "hr-zones" / "zones.json"

_DEFAULT = list(ZONE_LOWER_PCTS)

# (basis, floors, max HR, resting HR)
CASES: tuple[tuple[ZoneBasis, list[int], int | None, int | None], ...] = (
    ("percent_max_hr", _DEFAULT, 200, None),
    ("percent_max_hr", _DEFAULT, 187, None),  # fractional floors round up
    ("percent_max_hr", _DEFAULT, None, None),  # no max HR: no zones
    ("percent_max_hr", [55, 72, 82, 89, 94], 183, 50),  # resting HR ignored
    ("percent_max_hr", [0, 25, 50, 75, 100], 190, None),
    ("percent_hr_reserve", _DEFAULT, 190, 50),
    ("percent_hr_reserve", [60, 70, 80, 85, 90], 177, 43),
    ("percent_hr_reserve", _DEFAULT, 190, None),  # falls back to % of max
    ("percent_hr_reserve", _DEFAULT, None, 50),  # no max HR: no zones
    ("percent_hr_reserve", [1, 2, 3, 4, 5], 100, 99),  # tiny reserve: empty zones
    ("bpm", [110, 130, 145, 160, 172], None, None),  # needs no max HR
    ("bpm", [110, 130, 145, 160, 172], 190, 50),
)

# Readings checked against every case: below, on and just under floors.
READINGS = (0, 40, 49.5, 94.9, 95, 99.9, 100, 100.5, 101, 109, 110, 130.9, 131, 133,
            145, 147.5, 160, 171, 172, 180, 200, 250)  # fmt: skip

# (basis, floors) and whether it's a valid scheme.
VALIDATION: tuple[tuple[str, list[object]], ...] = (
    ("percent_max_hr", _DEFAULT),
    ("percent_max_hr", [0, 1, 2, 3, 100]),
    ("percent_max_hr", [50, 60, 70, 80]),  # four
    ("percent_max_hr", [50, 60, 70, 80, 90, 95]),  # six
    ("percent_max_hr", [50, 60, 60, 80, 90]),  # not strictly increasing
    ("percent_max_hr", [50, 70, 60, 80, 90]),
    ("percent_max_hr", [-1, 60, 70, 80, 90]),
    ("percent_max_hr", [50, 60, 70, 80, 101]),
    ("percent_max_hr", [50.5, 60, 70, 80, 90]),  # not whole
    ("percent_hr_reserve", [60, 70, 80, 85, 90]),
    ("percent_hr_reserve", [60, 70, 80, 85, 120]),
    ("bpm", [110, 130, 145, 160, 172]),
    ("bpm", [30, 31, 32, 33, 240]),
    ("bpm", [29, 130, 145, 160, 172]),
    ("bpm", [110, 130, 145, 160, 241]),
    ("bpm", _DEFAULT),
    ("lactate", _DEFAULT),  # unknown basis
)


def _case(basis: ZoneBasis, floors: list[int], max_hr: int | None, resting: int | None) -> object:
    bpm_floors = zone_floors_bpm(ZoneScheme(basis=basis, floors=tuple(floors)), max_hr, resting)
    return {
        "basis": basis,
        "floors": floors,
        "max_hr_bpm": max_hr,
        "resting_hr_bpm": resting,
        # Each zone's fractional starting bpm (rounded to 6 places for the
        # fixture), or null for no zones.
        "floors_bpm": None if bpm_floors is None else [round(f, 6) for f in bpm_floors],
        # Each zone's whole-bpm [min, max] (max null for zone 5); a max below
        # its min is an empty zone.
        "zones": None
        if bpm_floors is None
        else [[z.min_bpm, z.max_bpm] for z in zones(bpm_floors)],
        "readings": None
        if bpm_floors is None
        else [[bpm, zone_for(bpm, bpm_floors)] for bpm in READINGS],
    }


def build() -> dict[str, object]:
    return {
        "_about": (
            "Heart rate zones (issues #245, #248): app and server must give these "
            "zones and accept exactly these schemes. See contract/README.md."
        ),
        "default_floors": _DEFAULT,
        "max_hr_range": [MAX_HR_MIN_BPM, MAX_HR_MAX_BPM],
        "resting_hr_range": [RESTING_HR_MIN_BPM, RESTING_HR_MAX_BPM],
        "zone_floor_bpm_range": [ZONE_FLOOR_MIN_BPM, ZONE_FLOOR_MAX_BPM],
        "cases": [_case(*case) for case in CASES],
        "validation": [
            {"basis": basis, "floors": floors, "valid": zone_scheme_error(basis, floors) is None}
            for basis, floors in VALIDATION
        ],
    }


def main() -> None:
    _OUT.parent.mkdir(parents=True, exist_ok=True)
    _OUT.write_text(json.dumps(build(), indent=2) + "\n", encoding="utf-8")


if __name__ == "__main__":
    main()
