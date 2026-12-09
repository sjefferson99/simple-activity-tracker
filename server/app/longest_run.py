"""The longest run in the past 30 days (issue #227).

A 2025 BJSM cohort study of 5,205 runners found overuse injuries rose when a
single run was more than 10% longer than the longest run in the previous 30
days, while week-to-week changes in distance showed no such link. The phone
warns before a planned session goes past that (GET /api/v1/me/longest-activity),
and a run's web page says whether it did.

Distances are the server's own analysed ones (activity_analyses.distance_meters),
so pending or failed analyses don't count. Virtual activities (a treadmill run)
do: the distance is still run, which is what the guideline is about.
"""

from dataclasses import dataclass
from datetime import UTC, datetime, timedelta

from sqlalchemy import select
from sqlalchemy.orm import Session

from app.models.activity import Activity
from app.models.activity_analysis import ActivityAnalysis, AnalysisStatus

LONGEST_RUN_WINDOW_DAYS = 30
# Warn when a run is more than this many times the window's longest.
LONGEST_RUN_WARN_RATIO = 1.10


@dataclass(frozen=True)
class LongestActivity:
    activity_id: str
    title: str | None
    started_at: datetime
    distance_m: float


def _as_utc(value: datetime) -> datetime:
    return value if value.tzinfo is not None else value.replace(tzinfo=UTC)


def longest_activity(
    session: Session,
    user_id: str,
    activity_type: str,
    *,
    since: datetime,
    before: datetime | None = None,
    exclude_id: str | None = None,
) -> LongestActivity | None:
    """The user's longest analysed activity of this type that started at or
    after `since` (and before `before`, when given), or None when there's
    none with any distance. On equal distances, the most recent wins."""
    conditions = [
        Activity.user_id == user_id,
        Activity.activity_type == activity_type,
        Activity.started_at >= since,
        ActivityAnalysis.status == AnalysisStatus.done,
        ActivityAnalysis.distance_meters > 0,
    ]
    if before is not None:
        conditions.append(Activity.started_at < before)
    if exclude_id is not None:
        conditions.append(Activity.id != exclude_id)
    row = session.execute(
        select(Activity.id, Activity.title, Activity.started_at, ActivityAnalysis.distance_meters)
        .join(ActivityAnalysis, ActivityAnalysis.activity_id == Activity.id)
        .where(*conditions)
        .order_by(ActivityAnalysis.distance_meters.desc(), Activity.started_at.desc())
        .limit(1)
    ).first()
    if row is None:
        return None
    return LongestActivity(
        activity_id=row[0], title=row[1], started_at=_as_utc(row[2]), distance_m=row[3]
    )


@dataclass(frozen=True)
class LongestRunComparison:
    """An activity's distance against the longest in the window before it."""

    previous: LongestActivity | None
    distance_m: float
    days: int = LONGEST_RUN_WINDOW_DAYS

    @property
    def percent_longer(self) -> float | None:
        """How much longer this run was, in percent (negative when shorter).
        None with nothing to compare against."""
        if self.previous is None:
            return None
        return (self.distance_m / self.previous.distance_m - 1) * 100

    @property
    def over_guideline(self) -> bool:
        return (
            self.previous is not None
            and self.distance_m > self.previous.distance_m * LONGEST_RUN_WARN_RATIO
        )


def compare_with_previous_longest(
    session: Session, activity: Activity, distance_m: float
) -> LongestRunComparison:
    """The longest activity of the same type in the 30 days before this one
    started, for the activity page."""
    started_at = _as_utc(activity.started_at)
    previous = longest_activity(
        session,
        activity.user_id,
        activity.activity_type,
        since=started_at - timedelta(days=LONGEST_RUN_WINDOW_DAYS),
        before=started_at,
        exclude_id=activity.id,
    )
    return LongestRunComparison(previous=previous, distance_m=distance_m)
