"""The caller's own settings: max heart rate (issue #245, API level 6), which
sets the heart rate zones on the phone and the web, and whether new split
plans judge their targets on grade adjusted pace (issue #254, API level 8)."""

from typing import Annotated

from fastapi import APIRouter, Depends, Request
from sqlalchemy.orm import Session

from app.api.v1.schemas import UserSettingsPatch, UserSettingsResponse
from app.audit import log_audit_event
from app.auth.current_user import CurrentUser
from app.deps import db_session
from app.heart_rate_settings import max_heart_rate
from app.models.user import User

router = APIRouter(prefix="/api/v1/me", tags=["me"])


def _settings(session: Session, user: User) -> UserSettingsResponse:
    max_hr = max_heart_rate(session, user)
    return UserSettingsResponse(
        max_hr_bpm=max_hr.set_bpm,
        observed_max_hr_bpm=max_hr.observed_bpm,
        split_targets_on_gap_default=user.split_targets_on_gap_default,
    )


@router.get("/settings", response_model=UserSettingsResponse)
def get_my_settings(
    user: CurrentUser, session: Annotated[Session, Depends(db_session)]
) -> UserSettingsResponse:
    return _settings(session, user)


@router.patch("/settings", response_model=UserSettingsResponse)
def patch_my_settings(
    body: UserSettingsPatch,
    request: Request,
    user: CurrentUser,
    session: Annotated[Session, Depends(db_session)],
) -> UserSettingsResponse:
    if "max_hr_bpm" in body.model_fields_set:
        user.max_hr_bpm = body.max_hr_bpm
        # The value itself is health data, so only the field name is logged.
        log_audit_event(
            "settings.updated",
            actor_id=user.id,
            target_id=user.id,
            client_ip=request.client.host if request.client else "unknown",
            fields="max_hr_bpm",
        )
    if "split_targets_on_gap_default" in body.model_fields_set:
        user.split_targets_on_gap_default = body.split_targets_on_gap_default
        log_audit_event(
            "settings.updated",
            actor_id=user.id,
            target_id=user.id,
            client_ip=request.client.host if request.client else "unknown",
            fields="split_targets_on_gap_default",
        )
    return _settings(session, user)
