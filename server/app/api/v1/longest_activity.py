"""The caller's longest activity of a type over recent days (issue #227, API
level 10): the phone warns when a planned run would be more than 10% longer
than the longest run in the last 30 days. See app.longest_run."""

from datetime import UTC, datetime, timedelta
from typing import Annotated

from fastapi import APIRouter, Depends, Query
from sqlalchemy.orm import Session

from app.api.v1.schemas import LongestActivityResponse
from app.auth.current_user import CurrentUser
from app.deps import db_session
from app.longest_run import LONGEST_RUN_WINDOW_DAYS, longest_activity

router = APIRouter(prefix="/api/v1/me", tags=["me"])


@router.get("/longest-activity", response_model=LongestActivityResponse)
def get_my_longest_activity(
    user: CurrentUser,
    session: Annotated[Session, Depends(db_session)],
    activity_type: Annotated[str, Query(min_length=1, max_length=20)] = "running",
    days: Annotated[int, Query(ge=1, le=365)] = LONGEST_RUN_WINDOW_DAYS,
) -> LongestActivityResponse:
    """The longest analysed `activity_type` activity that started in the past
    `days` days. An unknown type just has none."""
    since = datetime.now(UTC) - timedelta(days=days)
    longest = longest_activity(session, user.id, activity_type, since=since)
    return LongestActivityResponse(
        activity_type=activity_type,
        days=days,
        since=since,
        distance_meters=longest.distance_m if longest else None,
        activity_id=longest.activity_id if longest else None,
        started_at=longest.started_at if longest else None,
    )
