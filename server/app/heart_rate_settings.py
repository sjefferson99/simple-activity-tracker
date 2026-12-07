"""Max heart rate and the zones shown from it (issue #245).

Max HR doesn't change with fitness and only declines slowly with age, so
unless the user sets one, it defaults to the highest heart rate *held*
(heart_rate.peak_bpm, a 10 s rolling median, see app.analysis.v1._peak_hr)
in any of their activities over the past year. No set value and no heart rate
recorded in that time means no zones.
"""

from dataclasses import dataclass
from datetime import UTC, datetime, timedelta
from typing import Any

from sqlalchemy import func, select
from sqlalchemy.orm import Session

from app.analysis.hr_zones import (
    BELOW_ZONES_COLOUR,
    Zone,
    seconds_in_zones,
    zone_floor_bpm,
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
    return f"{zone.min_bpm}\N{EN DASH}{zone.max_bpm} bpm"


def zone_times(result: dict[str, Any] | None, max_hr: int | None) -> list[ZoneTime] | None:
    """Time in each zone for an analysis result, highest zone last, or None
    when there's no max HR or the result has no time at any heart rate (no
    HR, or analysed before ANALYSIS_VERSION 16). "Below Z1" is listed only
    when some time was spent there."""
    if max_hr is None or result is None:
        return None
    heart_rate = result.get("heart_rate")
    histogram = heart_rate.get("seconds_by_bpm") if isinstance(heart_rate, dict) else None
    if not isinstance(histogram, list):
        return None
    totals = seconds_in_zones(histogram, max_hr)
    total = sum(totals)
    if total <= 0:
        return None
    first = zones(max_hr)[0]
    rows = []
    if totals[0] > 0:
        rows.append(
            ZoneTime(
                label="Below Z1",
                range_text=f"under {first.min_bpm} bpm",
                colour=BELOW_ZONES_COLOUR,
                seconds=totals[0],
                percent=totals[0] / total * 100,
            )
        )
    for zone in zones(max_hr):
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


def chart_zone_bands(max_hr: int | None) -> list[dict[str, object]] | None:
    """Zone floors for the activity chart's HR line colouring: each zone's
    starting bpm (fractional, exactly as zone_for() decides) and colour, with
    the below-Z1 colour from 0."""
    if max_hr is None:
        return None
    bands: list[dict[str, object]] = [{"from_bpm": 0, "colour": BELOW_ZONES_COLOUR}]
    for zone in zones(max_hr):
        bands.append({"from_bpm": zone_floor_bpm(max_hr, zone.number), "colour": zone.colour})
    return bands


def activity_zone_context(
    session: Session, owner: User | None, analysis: ActivityAnalysis | None
) -> dict[str, object]:
    """Template context for an activity page's zones: the time-in-zone rows
    and the chart's zone bands, both from the *owner's* max HR (a shared
    page shows the owner's zones). Empty values when there are none."""
    result = analysis.result if analysis is not None else None
    if owner is None or not isinstance(result, dict) or not result.get("heart_rate"):
        return {"hr_zone_times": None, "hr_zone_bands": None, "hr_max": None}
    max_hr = max_heart_rate(session, owner)
    return {
        "hr_zone_times": zone_times(result, max_hr.effective_bpm),
        "hr_zone_bands": chart_zone_bands(max_hr.effective_bpm),
        "hr_max": max_hr,
    }
