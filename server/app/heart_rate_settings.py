"""Max heart rate, resting heart rate and the zones shown from them (issues
#245, #248).

Max HR doesn't change with fitness and only declines slowly with age, so
unless the user sets one, it defaults to the highest heart rate *held*
(heart_rate.peak_bpm, a 10 s rolling median, see app.analysis.v1._peak_hr)
in any of their activities over the past year. No set value and no heart rate
recorded in that time means no zones, unless the zones are set in bpm.

The zones are the user's own scheme (users.hr_zones), or the default 50/60/
70/80/90 % of max HR when none is stored.
"""

from dataclasses import dataclass
from datetime import UTC, datetime, timedelta
from typing import Any

from sqlalchemy import func, select
from sqlalchemy.orm import Session

from app.analysis.hr_zones import (
    BELOW_ZONES_COLOUR,
    DEFAULT_ZONE_SCHEME,
    ZONE_BASES,
    Zone,
    ZoneBasis,
    ZoneScheme,
    effective_basis,
    seconds_in_zones,
    zone_floors_bpm,
    zone_scheme_error,
    zones,
)
from app.models.activity import Activity
from app.models.activity_analysis import ActivityAnalysis
from app.models.user import User

OBSERVED_MAX_HR_PERIOD = timedelta(days=365)


def observed_max_hr_bpm(session: Session, user_id: str, now: datetime | None = None) -> int | None:
    """The highest peak heart rate in the user's activities that started in
    the past year, to the nearest bpm. None when none of them has one."""
    since = (now or datetime.now(UTC)) - OBSERVED_MAX_HR_PERIOD
    peak = session.execute(
        select(func.max(ActivityAnalysis.peak_hr_bpm))
        .join(Activity, Activity.id == ActivityAnalysis.activity_id)
        .where(Activity.user_id == user_id, Activity.started_at >= since)
    ).scalar_one_or_none()
    return round(peak) if peak is not None else None


@dataclass(frozen=True)
class MaxHeartRate:
    set_bpm: int | None  # what the user set, if anything
    observed_bpm: int | None  # highest recorded in the past year

    @property
    def effective_bpm(self) -> int | None:
        return self.set_bpm if self.set_bpm is not None else self.observed_bpm


def max_heart_rate(session: Session, user: User) -> MaxHeartRate:
    return MaxHeartRate(set_bpm=user.max_hr_bpm, observed_bpm=observed_max_hr_bpm(session, user.id))


def zone_scheme(user: User) -> ZoneScheme:
    """The user's stored zone scheme, or the default when none is stored or
    the stored one doesn't validate (it always does when written through
    the API or the web form)."""
    stored = user.hr_zones
    if not isinstance(stored, dict):
        return DEFAULT_ZONE_SCHEME
    basis = stored.get("basis")
    floors = stored.get("floors")
    if not isinstance(basis, str) or not isinstance(floors, list):
        return DEFAULT_ZONE_SCHEME
    if zone_scheme_error(basis, floors) is not None:
        return DEFAULT_ZONE_SCHEME
    return ZoneScheme(basis=_as_basis(basis), floors=tuple(floors))


def _as_basis(basis: str) -> ZoneBasis:
    for known in ZONE_BASES:
        if basis == known:
            return known  # type: ignore[return-value]
    return DEFAULT_ZONE_SCHEME.basis


def stored_zone_scheme(scheme: ZoneScheme) -> dict[str, Any] | None:
    """What users.hr_zones holds for `scheme`: null for the default, so a
    user who resets is indistinguishable from one who never changed them."""
    if scheme.is_default:
        return None
    return {"basis": scheme.basis, "floors": list(scheme.floors)}


@dataclass(frozen=True)
class HeartRateZones:
    """Everything the pages need to show a user's zones."""

    max_hr: MaxHeartRate
    resting_bpm: int | None
    scheme: ZoneScheme
    # Each zone's (fractional) starting bpm; None when there are no zones.
    floors_bpm: tuple[float, ...] | None

    @property
    def basis(self) -> ZoneBasis:
        """The basis the floors were worked out on (% of reserve falls back
        to % of max HR without a resting HR)."""
        return effective_basis(self.scheme, self.resting_bpm)

    @property
    def reserve_fallback(self) -> bool:
        """Set on % of heart rate reserve, but there's no resting HR."""
        return self.scheme.basis != self.basis

    @property
    def zones(self) -> list[Zone] | None:
        return zones(self.floors_bpm) if self.floors_bpm is not None else None

    @property
    def description(self) -> str:
        """How the zones are set, for a sentence: "% of max heart rate"."""
        return zone_basis_description(self.basis)


def zone_basis_description(basis: str) -> str:
    return {
        "percent_max_hr": "% of max heart rate",
        "percent_hr_reserve": "% of heart rate reserve",
        "bpm": "set in bpm",
    }.get(basis, basis)


def heart_rate_zones(session: Session, user: User) -> HeartRateZones:
    max_hr = max_heart_rate(session, user)
    scheme = zone_scheme(user)
    return HeartRateZones(
        max_hr=max_hr,
        resting_bpm=user.resting_hr_bpm,
        scheme=scheme,
        floors_bpm=zone_floors_bpm(scheme, max_hr.effective_bpm, user.resting_hr_bpm),
    )


@dataclass(frozen=True)
class ZoneTime:
    label: str  # "Z1".."Z5", or "Below Z1"
    range_text: str  # "112-130 bpm"
    colour: str
    seconds: float
    percent: float  # of all time with heart rate, 0-100


def zone_range_text(zone: Zone) -> str:
    if zone.max_bpm is None:
        return f"{zone.min_bpm}+ bpm"
    if zone.max_bpm < zone.min_bpm:
        # Two floors within the same whole bpm (a tiny heart rate reserve).
        return "none"
    return f"{zone.min_bpm}\N{EN DASH}{zone.max_bpm} bpm"


def zone_times(
    result: dict[str, Any] | None, floors: tuple[float, ...] | None
) -> list[ZoneTime] | None:
    """Time in each zone for an analysis result, highest zone last, or None
    when there are no zones or the result has no time at any heart rate (no
    HR, or analysed before ANALYSIS_VERSION 16). "Below Z1" is listed only
    when some time was spent there."""
    if floors is None or result is None:
        return None
    heart_rate = result.get("heart_rate")
    histogram = heart_rate.get("seconds_by_bpm") if isinstance(heart_rate, dict) else None
    if not isinstance(histogram, list):
        return None
    totals = seconds_in_zones(histogram, floors)
    total = sum(totals)
    if total <= 0:
        return None
    rows_zones = zones(floors)
    rows = []
    if totals[0] > 0:
        rows.append(
            ZoneTime(
                label="Below Z1",
                range_text=f"under {rows_zones[0].min_bpm} bpm",
                colour=BELOW_ZONES_COLOUR,
                seconds=totals[0],
                percent=totals[0] / total * 100,
            )
        )
    for zone in rows_zones:
        seconds = totals[zone.number]
        rows.append(
            ZoneTime(
                label=f"Z{zone.number}",
                range_text=zone_range_text(zone),
                colour=zone.colour,
                seconds=seconds,
                percent=seconds / total * 100,
            )
        )
    return rows


def chart_zone_bands(floors: tuple[float, ...] | None) -> list[dict[str, object]] | None:
    """Zone floors for the activity chart's HR line colouring: each zone's
    starting bpm (fractional, exactly as zone_for() decides) and colour, with
    the below-Z1 colour from 0."""
    if floors is None:
        return None
    bands: list[dict[str, object]] = [{"from_bpm": 0, "colour": BELOW_ZONES_COLOUR}]
    for zone, floor in zip(zones(floors), floors, strict=True):
        bands.append({"from_bpm": floor, "colour": zone.colour})
    return bands


def activity_zone_context(
    session: Session, owner: User | None, analysis: ActivityAnalysis | None
) -> dict[str, object]:
    """Template context for an activity page's zones: the time-in-zone rows
    and the chart's zone bands, both from the *owner's* max HR and zones (a
    shared page shows the owner's zones). Empty values when there are none."""
    result = analysis.result if analysis is not None else None
    if owner is None or not isinstance(result, dict) or not result.get("heart_rate"):
        return {"hr_zone_times": None, "hr_zone_bands": None, "hr_max": None, "hr_zones": None}
    hr_zones = heart_rate_zones(session, owner)
    return {
        "hr_zone_times": zone_times(result, hr_zones.floors_bpm),
        "hr_zone_bands": chart_zone_bands(hr_zones.floors_bpm),
        "hr_max": hr_zones.max_hr,
        "hr_zones": hr_zones,
    }
