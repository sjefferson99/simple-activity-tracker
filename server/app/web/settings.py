from datetime import UTC, datetime
from typing import Annotated

from fastapi import APIRouter, Depends, Form, Request, Response
from sqlalchemy.orm import Session

from app.analysis.hr_zones import (
    MAX_HR_MAX_BPM,
    MAX_HR_MIN_BPM,
    RESTING_HR_MAX_BPM,
    RESTING_HR_MIN_BPM,
    ZONE_BASES,
    ZONE_FLOOR_MAX_BPM,
    ZONE_FLOOR_MIN_BPM,
    ZONE_LOWER_PCTS,
    ZoneScheme,
    zone_scheme_error,
)
from app.audit import log_audit_event
from app.auth.passwords import hash_password, verify_password
from app.auth.rate_limit import account_action_rate_limiter
from app.deps import db_session
from app.heart_rate_settings import (
    heart_rate_zones,
    stored_zone_scheme,
    zone_basis_description,
    zone_range_text,
)
from app.models.user import User
from app.paces import CORE_PACES, core_paces_of, stored_core_paces
from app.repositories.device_tokens import SqlAlchemyDeviceTokenRepository
from app.repositories.web_sessions import SqlAlchemyWebSessionRepository
from app.validation import ValidationFailedError, validate_password
from app.web.deps import CurrentWebSessionId, WebUser, require_htmx_header
from app.web.login import set_session_cookie
from app.web.sharing import settings_share_context
from app.web.split_config_forms import SplitConfigFormError, parse_target_to_mps
from app.web.templating import templates

router = APIRouter(tags=["web"], include_in_schema=False)


def _session_list_context(
    session: Session, user_id: str, current_session_id: str | None
) -> dict[str, object]:
    return {
        "sessions": SqlAlchemyWebSessionRepository(session).list_active_for_user(user_id),
        "current_session_id": current_session_id,
    }


@router.get("/settings")
def settings_page(
    request: Request,
    user: WebUser,
    session: Annotated[Session, Depends(db_session)],
    current_session_id: CurrentWebSessionId,
) -> Response:
    context = {
        "user": user,
        **_session_list_context(session, user.id, current_session_id),
        **settings_share_context(session, user),
        **_heart_rate_context(session, user),
        **_paces_context(user),
    }
    return templates.TemplateResponse(request, "settings.html", context)


def _pace_text(mps: float | None, paces_as: str) -> str:
    if mps is None:
        return ""
    if paces_as == "speed":
        return f"{round(mps * 3.6, 1):g}"
    minutes, seconds = divmod(round(1000 / mps), 60)
    return f"{minutes}:{seconds:02d}"


def _paces_context(
    user: User, *, paces_as: str | None = None, values: dict[str, str] | None = None
) -> dict[str, object]:
    """The core paces card (issue #277). `values` holds submitted text to
    show again after an error or a units switch; otherwise the stored ones.
    `paces_as` defaults to the user's last choice."""
    if paces_as is None:
        paces_as = _paces_as(user.core_paces_as or "pace")
    stored = core_paces_of(user)
    shown = values or {key: _pace_text(stored[key], paces_as) for key, _ in CORE_PACES}
    return {
        "pace_fields": [(key, label, shown.get(key, "")) for key, label in CORE_PACES],
        "paces_as": paces_as,
    }


def _parse_core_paces(values: dict[str, str], paces_as: str) -> dict[str, float | None]:
    """m/s per core pace; blank is None. SplitConfigFormError names the bad one."""
    parsed: dict[str, float | None] = {}
    for key, label in CORE_PACES:
        text = values.get(key, "").strip()
        if not text:
            parsed[key] = None
            continue
        try:
            parsed[key] = parse_target_to_mps(
                text, field=key, targets_as=paces_as, distance_unit="km"
            )
        except SplitConfigFormError as exc:
            raise SplitConfigFormError(key, f"{label}: {exc}") from None
    return parsed


def _paces_as(value: str) -> str:
    return "speed" if value == "speed" else "pace"


@router.put("/settings/paces", dependencies=[Depends(require_htmx_header)])
def set_core_paces(
    request: Request,
    user: WebUser,
    paces_as: Annotated[str, Form()] = "pace",
    walk: Annotated[str, Form()] = "",
    slow_run: Annotated[str, Form()] = "",
    fast_run: Annotated[str, Form()] = "",
    sprint: Annotated[str, Form()] = "",
) -> Response:
    """Issue #277: the four core paces run plans can name. Blank clears one.
    Nothing changes unless all four are valid."""
    paces_as = _paces_as(paces_as)
    values = {"walk": walk, "slow_run": slow_run, "fast_run": fast_run, "sprint": sprint}
    try:
        parsed = _parse_core_paces(values, paces_as)
    except SplitConfigFormError as exc:
        return templates.TemplateResponse(
            request,
            "partials/core_paces_form.html",
            {**_paces_context(user, paces_as=paces_as, values=values), "error": str(exc)},
            status_code=400,
        )
    user.core_paces_as = paces_as
    stored = stored_core_paces(parsed)
    if stored != user.core_paces:
        user.core_paces = stored
        _audit_settings(request, user, "core_paces")
    return templates.TemplateResponse(
        request,
        "partials/core_paces_form.html",
        {**_paces_context(user, paces_as=paces_as), "success": True},
    )


@router.post("/settings/paces/units", dependencies=[Depends(require_htmx_header)])
def switch_core_pace_units(
    request: Request,
    user: WebUser,
    paces_as: Annotated[str, Form()] = "pace",
    prev_paces_as: Annotated[str, Form()] = "pace",
    walk: Annotated[str, Form()] = "",
    slow_run: Annotated[str, Form()] = "",
    fast_run: Annotated[str, Form()] = "",
    sprint: Annotated[str, Form()] = "",
) -> Response:
    """Re-renders the card in pace or speed, converting what's typed. Text
    that doesn't parse is kept as typed for Save to report."""
    paces_as, prev_paces_as = _paces_as(paces_as), _paces_as(prev_paces_as)
    values = {"walk": walk, "slow_run": slow_run, "fast_run": fast_run, "sprint": sprint}
    converted: dict[str, str] = {}
    for key, text in values.items():
        try:
            mps = _parse_core_paces({key: text}, prev_paces_as)[key]
        except SplitConfigFormError:
            converted[key] = text
            continue
        converted[key] = _pace_text(mps, paces_as)
    # Remembered so the card opens the same way next time.
    user.core_paces_as = paces_as
    return templates.TemplateResponse(
        request,
        "partials/core_paces_form.html",
        _paces_context(user, paces_as=paces_as, values=converted),
    )


@router.put("/settings/split-targets", dependencies=[Depends(require_htmx_header)])
def set_split_targets_default(
    request: Request,
    user: WebUser,
    session: Annotated[Session, Depends(db_session)],
    targets_on_gap: Annotated[bool, Form()] = False,
) -> Response:
    """Issue #254: whether new split plans start judged on grade adjusted
    pace. Existing plans keep their own setting."""
    user.split_targets_on_gap_default = targets_on_gap
    log_audit_event(
        "settings.updated",
        actor_id=user.id,
        target_id=user.id,
        client_ip=request.client.host if request.client else "unknown",
        fields="split_targets_on_gap_default",
    )
    return templates.TemplateResponse(
        request, "partials/split_targets_form.html", {"user": user, "success": True}
    )


def _heart_rate_context(
    session: Session, user: User, form: dict[str, object] | None = None
) -> dict[str, object]:
    """The heart rate card (issues #245, #248). `form` holds submitted values
    to show again after a validation error; otherwise the stored ones."""
    hr_zones = heart_rate_zones(session, user)
    stored_form: dict[str, object] = {
        "max_hr_bpm": "" if user.max_hr_bpm is None else str(user.max_hr_bpm),
        "resting_hr_bpm": "" if user.resting_hr_bpm is None else str(user.resting_hr_bpm),
        "zone_basis": hr_zones.scheme.basis,
        "zone_floors": [str(f) for f in hr_zones.scheme.floors],
    }
    return {
        "hr_max": hr_zones.max_hr,
        "hr": hr_zones,
        "hr_zones": hr_zones.zones,
        "hr_form": form or stored_form,
        "zone_bases": [(b, zone_basis_description(b)) for b in ZONE_BASES],
        "default_zone_pcts": ZONE_LOWER_PCTS,
        "zone_range_text": zone_range_text,
        "max_hr_min": MAX_HR_MIN_BPM,
        "max_hr_max": MAX_HR_MAX_BPM,
        "resting_hr_min": RESTING_HR_MIN_BPM,
        "resting_hr_max": RESTING_HR_MAX_BPM,
        "zone_floor_min_bpm": ZONE_FLOOR_MIN_BPM,
        "zone_floor_max_bpm": ZONE_FLOOR_MAX_BPM,
    }


def _parse_bpm(text: str, low: int, high: int) -> int | None:
    """A blank field is None; anything else must be a whole number in range
    (ValueError otherwise)."""
    text = text.strip()
    if not text:
        return None
    value = int(text)  # ValueError for "abc" or "150.5"
    if not low <= value <= high:
        raise ValueError(text)
    return value


def _audit_settings(request: Request, user: User, field: str) -> None:
    # Heart rate values are health data, so only the field name is logged.
    log_audit_event(
        "settings.updated",
        actor_id=user.id,
        target_id=user.id,
        client_ip=request.client.host if request.client else "unknown",
        fields=field,
    )


@router.put("/settings/heart-rate", dependencies=[Depends(require_htmx_header)])
def set_heart_rate_settings(
    request: Request,
    user: WebUser,
    session: Annotated[Session, Depends(db_session)],
    max_hr_bpm: Annotated[str, Form()] = "",
    resting_hr_bpm: Annotated[str | None, Form()] = None,
    zone_basis: Annotated[str | None, Form()] = None,
    zone_floor: Annotated[list[str] | None, Form()] = None,
) -> Response:
    """Max HR (#245), resting HR and zones (#248). Blank max HR goes back to
    the highest recorded; blank resting HR clears it. A field left out of
    the form is left alone. Nothing changes unless everything validates."""
    submitted: dict[str, object] = {
        "max_hr_bpm": max_hr_bpm,
        "resting_hr_bpm": resting_hr_bpm if resting_hr_bpm is not None else "",
        "zone_basis": zone_basis or "percent_max_hr",
        "zone_floors": list(zone_floor or []),
    }

    def error(message: str) -> Response:
        return templates.TemplateResponse(
            request,
            "partials/heart_rate_form.html",
            {**_heart_rate_context(session, user, submitted), "error": message},
            status_code=400,
        )

    try:
        max_value = _parse_bpm(max_hr_bpm, MAX_HR_MIN_BPM, MAX_HR_MAX_BPM)
    except ValueError:
        return error(
            f"Max heart rate must be a whole number from {MAX_HR_MIN_BPM} "
            f"to {MAX_HR_MAX_BPM}, or blank"
        )
    resting_value = user.resting_hr_bpm
    # FastAPI reads a blank form field as None, so a blank resting HR looks
    # like a missing one. The form always sends it with the zones, so it
    # counts as submitted (and blank clears it) whenever they are.
    if resting_hr_bpm is not None or zone_basis is not None:
        try:
            resting_value = _parse_bpm(resting_hr_bpm or "", RESTING_HR_MIN_BPM, RESTING_HR_MAX_BPM)
        except ValueError:
            return error(
                f"Resting heart rate must be a whole number from {RESTING_HR_MIN_BPM} "
                f"to {RESTING_HR_MAX_BPM}, or blank"
            )
    scheme: ZoneScheme | None = None
    if zone_basis is not None:
        floors: list[object] = []
        for text in zone_floor or []:
            try:
                floors.append(int(text.strip()))
            except ValueError:
                floors.append(text)
        message = zone_scheme_error(zone_basis, floors)
        if message is not None:
            return error(message)
        if zone_basis == "percent_hr_reserve" and resting_value is None:
            return error("Set a resting heart rate to use zones on heart rate reserve")
        scheme = ZoneScheme(basis=zone_basis, floors=tuple(floors))  # type: ignore[arg-type]

    if max_value != user.max_hr_bpm:
        user.max_hr_bpm = max_value
        _audit_settings(request, user, "max_hr_bpm")
    if resting_value != user.resting_hr_bpm:
        user.resting_hr_bpm = resting_value
        _audit_settings(request, user, "resting_hr_bpm")
    if scheme is not None and stored_zone_scheme(scheme) != user.hr_zones:
        user.hr_zones = stored_zone_scheme(scheme)
        _audit_settings(request, user, "hr_zones")
    return templates.TemplateResponse(
        request,
        "partials/heart_rate_form.html",
        {**_heart_rate_context(session, user), "success": True},
    )


@router.delete("/settings/heart-rate/zones", dependencies=[Depends(require_htmx_header)])
def reset_heart_rate_zones(
    request: Request,
    user: WebUser,
    session: Annotated[Session, Depends(db_session)],
) -> Response:
    """Issue #248: back to the default 50/60/70/80/90 % of max HR. Max and
    resting HR are kept."""
    if user.hr_zones is not None:
        user.hr_zones = None
        _audit_settings(request, user, "hr_zones")
    return templates.TemplateResponse(
        request,
        "partials/heart_rate_form.html",
        {**_heart_rate_context(session, user), "success": True},
    )


@router.delete("/settings/sessions/{session_id}", dependencies=[Depends(require_htmx_header)])
def revoke_session(
    session_id: str,
    request: Request,
    user: WebUser,
    session: Annotated[Session, Depends(db_session)],
    current_session_id: CurrentWebSessionId,
) -> Response:
    if session_id == current_session_id:
        # Revoking your own live session here would immediately invalidate
        # the cookie this very request is authenticated with — send the user
        # through the real logout flow instead, which handles that cleanly.
        return Response(status_code=400)

    row = SqlAlchemyWebSessionRepository(session).get_active_for_user(user.id, session_id)
    if row is not None:
        SqlAlchemyWebSessionRepository(session).revoke(row)
        log_audit_event(
            "session.revoked",
            actor_id=user.id,
            target_id=row.id,
            client_ip=request.client.host if request.client else "unknown",
        )

    context = {"user": user, **_session_list_context(session, user.id, current_session_id)}
    return templates.TemplateResponse(request, "partials/session_list.html", context)


@router.put("/settings/password", dependencies=[Depends(require_htmx_header)])
def change_password(
    request: Request,
    user: WebUser,
    session: Annotated[Session, Depends(db_session)],
    current_password: Annotated[str, Form()],
    new_password: Annotated[str, Form()],
) -> Response:
    client_ip = request.client.host if request.client else "unknown"
    if not account_action_rate_limiter.allow(f"ip:{client_ip}"):
        return templates.TemplateResponse(
            request,
            "partials/change_password_form.html",
            {"user": user, "error": "Too many attempts, try again shortly"},
            status_code=429,
        )

    if not verify_password(current_password, user.password_hash):
        return templates.TemplateResponse(
            request,
            "partials/change_password_form.html",
            {"user": user, "error": "Current password is incorrect"},
            status_code=401,
        )

    try:
        new_password = validate_password(new_password)
    except ValidationFailedError as exc:
        return templates.TemplateResponse(
            request,
            "partials/change_password_form.html",
            {"user": user, "error": str(exc)},
            status_code=400,
        )

    user.password_hash = hash_password(new_password)
    user.sessions_invalidated_at = datetime.now(UTC)
    SqlAlchemyDeviceTokenRepository(session).revoke_all_for_user(user.id)
    # Every WebSession row is revoked here, including this browser's current
    # one — set_session_cookie() below mints a brand new row (created_at >=
    # the sessions_invalidated_at bump above) rather than trying to spare the
    # old row, so there's never a stale row left active alongside the new one.
    SqlAlchemyWebSessionRepository(session).revoke_all_for_user(user.id)
    log_audit_event(
        "user.password_reset",
        actor_id=user.id,
        target_id=user.id,
        client_ip=request.client.host if request.client else "unknown",
    )

    response = templates.TemplateResponse(
        request, "partials/change_password_form.html", {"user": user, "success": True}
    )
    set_session_cookie(
        response, session, user_id=user.id, user_agent=request.headers.get("user-agent")
    )
    return response
