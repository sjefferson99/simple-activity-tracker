"""The caller's own settings: max heart rate (issue #245, API level 6), which
sets the heart rate zones on the phone and the web, whether new split plans
judge their targets on grade adjusted pace (issue #254, API level 8), and
resting heart rate and the user's own zones (issue #248, API level 9), and
core paces for run plans (issue #277, API level 10)."""

from typing import Annotated

from fastapi import APIRouter, Depends, Request
from sqlalchemy.orm import Session

from app.analysis.hr_zones import ZoneScheme
from app.api.v1.schemas import (
    CorePaces,
    HeartRateZonesSetting,
    UserSettingsPatch,
    UserSettingsResponse,
)
from app.audit import log_audit_event
from app.auth.current_user import CurrentUser
from app.deps import db_session
from app.heart_rate_settings import max_heart_rate, stored_zone_scheme, zone_scheme
from app.models.user import User
from app.paces import core_paces_of, stored_core_paces

router = APIRouter(prefix="/api/v1/me", tags=["me"])


def _settings(session: Session, user: User) -> UserSettingsResponse:
    max_hr = max_heart_rate(session, user)
    scheme = zone_scheme(user)
    return UserSettingsResponse(
        max_hr_bpm=max_hr.set_bpm,
        observed_max_hr_bpm=max_hr.observed_bpm,
        split_targets_on_gap_default=user.split_targets_on_gap_default,
        resting_hr_bpm=user.resting_hr_bpm,
        hr_zones=None
        if scheme.is_default
        else HeartRateZonesSetting(basis=scheme.basis, floors=list(scheme.floors)),
        core_paces=CorePaces(**core_paces_of(user)),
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
    changed: list[str] = []
    if "max_hr_bpm" in body.model_fields_set:
        user.max_hr_bpm = body.max_hr_bpm
        changed.append("max_hr_bpm")
    if "split_targets_on_gap_default" in body.model_fields_set:
        user.split_targets_on_gap_default = body.split_targets_on_gap_default
        changed.append("split_targets_on_gap_default")
    if "resting_hr_bpm" in body.model_fields_set:
        user.resting_hr_bpm = body.resting_hr_bpm
        changed.append("resting_hr_bpm")
    if "hr_zones" in body.model_fields_set:
        zones = body.hr_zones
        user.hr_zones = (
            None
            if zones is None
            else stored_zone_scheme(ZoneScheme(basis=zones.basis, floors=tuple(zones.floors)))
        )
        changed.append("hr_zones")
    if "core_paces" in body.model_fields_set:
        paces = body.core_paces.model_dump() if body.core_paces is not None else {}
        user.core_paces = stored_core_paces(paces)
        changed.append("core_paces")
    for field in changed:
        # Heart rate values are health data, so only field names are logged.
        log_audit_event(
            "settings.updated",
            actor_id=user.id,
            target_id=user.id,
            client_ip=request.client.host if request.client else "unknown",
            fields=field,
        )
    return _settings(session, user)
