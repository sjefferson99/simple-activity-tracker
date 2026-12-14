from dataclasses import replace
from datetime import UTC, datetime
from pathlib import Path
from typing import Annotated, Any

from fastapi import (
    APIRouter,
    BackgroundTasks,
    Depends,
    File,
    Form,
    HTTPException,
    Query,
    Request,
    Response,
    UploadFile,
)
from sqlalchemy.orm import Session

from app.activity_export import (
    ImportArchiveError,
    export_activities_archive,
    read_import_archive,
)
from app.activity_import_jobs import (
    create_job,
    get_job,
    run_backup_import_job,
    run_strava_import_job,
)
from app.activity_import_strava import (
    StravaImportError,
    parse_activities_csv,
    read_strava_export_archive,
)
from app.analysis.gpx_parser import GpxParseError, guess_device_name, parse_gpx, parse_split_plan
from app.analysis.v1 import AnalyzerV1
from app.api.v1.activities import (
    _insert_activity_with_gpx,
    _NewActivity,
)
from app.audit import log_audit_event
from app.cascades import delete_activity_dependents
from app.config import get_settings
from app.deps import db_session
from app.heart_rate_settings import activity_zone_context
from app.longest_run import LongestRunComparison, compare_with_previous_longest
from app.models.activity import Activity
from app.models.activity_analysis import ActivityAnalysis, AnalysisStatus
from app.models.user import User, _new_uuid
from app.records import best_effort_ranks
from app.repositories.activities import (
    ActivityListDirection,
    ActivityListFilters,
    ActivityListGeoMode,
    ActivityListSensor,
    ActivityListSort,
    ActivityListType,
    SqlAlchemyActivityRepository,
)
from app.repositories.activity_analyses import SqlAlchemyActivityAnalysisRepository
from app.repositories.live import SqlAlchemyLiveSessionRepository
from app.repositories.tags import SqlAlchemyTagRepository
from app.sharing import live_sessions_visible_to, owners_visible_to
from app.storage.blob_store import LocalFileBlobStore
from app.terrain import terrain_correct
from app.validation import (
    NAME_MAX_LENGTH,
    NOTES_MAX_LENGTH,
    TITLE_MAX_LENGTH,
    ValidationFailedError,
    validate_tag_name,
)
from app.web.deps import WebUser, require_htmx_header
from app.web.list_query import ActivityListQuery
from app.web.sharing import activity_share_context
from app.web.templating import templates
from app.web.training_plans import activity_section_context

router = APIRouter(tags=["web"], include_in_schema=False)


def _activity_view(activity: Activity, analysis: ActivityAnalysis | None) -> dict[str, Any]:
    """Shapes an Activity + ActivityAnalysis pair the way activity_detail.html
    expects — mirrors app.api.v1.activities._activity_out()/_analysis_out()
    but as a plain dict for template access rather than a Pydantic model."""
    if analysis is None or analysis.status == AnalysisStatus.pending:
        analysis_view: dict[str, Any] = {"status": "pending", "result": None}
    elif analysis.status == AnalysisStatus.failed:
        analysis_view = {"status": "failed", "result": None}
    else:
        analysis_view = {"status": "done", "result": analysis.result}
    return {
        "id": activity.id,
        "title": activity.title,
        "notes": activity.notes,
        "device_name": activity.device_name,
        "source_platform": activity.source_platform,
        "activity_type": activity.activity_type,
        "is_virtual": activity.is_virtual,
        "started_at": activity.started_at,
        "ended_at": activity.ended_at,
        "client_summary": activity.client_summary,
        "analysis": analysis_view,
        "tags": activity.tags,
        # Truthy iff the activity was uploaded with a split plan/targets
        # (issue #100) — only used to decide whether to show the "Reset to
        # my uploaded plan" link next to the split-size control, so the raw
        # stored dict is enough; the splits table itself always reads
        # target_speed_mps/verdict from analysis.result, not from this.
        "split_plan": activity.split_plan,
        "recovered_from_live": activity.recovered_from_live,
    }


def _activity_list_view(
    activity: Activity, analysis: ActivityAnalysis | None, owner_name: str | None = None
) -> dict[str, Any]:
    """Shapes an Activity + ActivityAnalysis pair for
    partials/activity_list_items.html — distance/duration come from the
    server's own GPX analysis (issue #75), not the phone-reported
    client_summary, so every row shows real numbers regardless of what
    uploaded it (a phone, a manual GPX upload, an import)."""
    return {
        "id": activity.id,
        "title": activity.title,
        "started_at": activity.started_at,
        "device_name": activity.device_name,
        "activity_type": activity.activity_type,
        "tags": activity.tags,
        "distance_meters": analysis.distance_meters if analysis is not None else 0.0,
        "moving_seconds": analysis.moving_seconds if analysis is not None else 0.0,
        "avg_hr_bpm": analysis.avg_hr_bpm if analysis is not None else None,
        # Set only on the "Shared with me" tab (issue #130).
        "owner_name": owner_name,
    }


_PER_PAGE_CHOICES = (20, 100)
_MAX_QUERY_CHARS = 200
_MAX_KM = 10000.0
_MIN_RADIUS_KM = 0.05
_MAX_RADIUS_KM = 100.0
_DEFAULT_RADIUS_KM = 1.0
_GEO_MODES = ("start", "finish", "either", "both")
_ACTIVITY_TYPES = ("running", "cycling", "walking")
_SENSORS = ("heart_rate", "cadence", "wheel")


def _parse_per_page(raw: str) -> int | None:
    """None means "all" — see ActivityListPage.per_page. Any value other than
    the offered choices (tampered URL, stale bookmark) falls back to the
    default rather than 400ing a page a human is just browsing."""
    if raw == "all":
        return None
    try:
        value = int(raw)
    except ValueError:
        return _PER_PAGE_CHOICES[0]
    return value if value in _PER_PAGE_CHOICES else _PER_PAGE_CHOICES[0]


def _parse_km(raw: str, *, field_label: str, errors: list[str]) -> float | None:
    """Parses an optional min_km/max_km query param into meters. Blank means
    "not set" (None, no error). An invalid or out-of-range value is skipped
    (filter not applied) with a message appended to `errors` — never a 422,
    since this is a page a human is just browsing (matches _parse_per_page's
    reasoning), but silently ignoring a value the user actually typed would
    leave them wondering why the filter did nothing."""
    raw = raw.strip()
    if not raw:
        return None
    try:
        km = float(raw)
    except ValueError:
        errors.append(f"{field_label} must be a number.")
        return None
    if km < 0 or km > _MAX_KM:
        errors.append(f"{field_label} must be between 0 and {_MAX_KM:g} km.")
        return None
    return km * 1000.0


def _parse_geo_filter(
    *, lat: str, lon: str, radius_km: str, geo: str, errors: list[str]
) -> tuple[float | None, float | None, float | None, ActivityListGeoMode]:
    """Parses the location-search params into (lat, lon, radius_m, geo_mode).
    The geo filter only applies when *both* lat and lon parse successfully —
    a lat with no lon (or vice versa) is treated the same as neither being
    set, with a notice explaining why, rather than silently guessing. `geo`
    always resolves to a valid mode (defaulting to "either") since it's a
    fixed set of radio values, not free text — an unrecognized value can
    only come from a tampered URL, so it's corrected silently like
    _parse_per_page does for an unknown sort key."""
    geo_mode: ActivityListGeoMode = geo if geo in _GEO_MODES else "either"  # type: ignore[assignment]

    lat = lat.strip()
    lon = lon.strip()
    if not lat and not lon:
        return None, None, None, geo_mode

    lat_value: float | None = None
    lon_value: float | None = None
    ok = True
    if lat:
        try:
            lat_value = float(lat)
        except ValueError:
            ok = False
        else:
            if not (-90.0 <= lat_value <= 90.0):
                ok = False
    else:
        ok = False
    if lon:
        try:
            lon_value = float(lon)
        except ValueError:
            ok = False
        else:
            if not (-180.0 <= lon_value <= 180.0):
                ok = False
    else:
        ok = False

    if not ok:
        errors.append("Latitude must be between -90 and 90, and longitude between -180 and 180.")
        return None, None, None, geo_mode

    radius_km = radius_km.strip()
    radius_value = _DEFAULT_RADIUS_KM
    if radius_km:
        try:
            radius_value = float(radius_km)
        except ValueError:
            errors.append("Search radius must be a number.")
            return None, None, None, geo_mode
        if not (_MIN_RADIUS_KM <= radius_value <= _MAX_RADIUS_KM):
            errors.append(
                f"Search radius must be between {_MIN_RADIUS_KM:g} and {_MAX_RADIUS_KM:g} km."
            )
            return None, None, None, geo_mode

    return lat_value, lon_value, radius_value * 1000.0, geo_mode


def _parse_activity_filters(
    *,
    q: str,
    min_km: str,
    max_km: str,
    lat: str,
    lon: str,
    radius_km: str,
    geo: str,
    activity_type: str,
    sensor: str = "",
) -> tuple[str, ActivityListFilters, list[str]]:
    """Shared by `activity_list` and `export_filtered` (issue #111) — both
    need to turn the same raw query params into an `ActivityListFilters` the
    repository understands, so the export button reuses exactly the list
    page's own filter semantics rather than a second, divergent copy."""
    q = q.strip()[:_MAX_QUERY_CHARS]
    filter_errors: list[str] = []
    min_m = _parse_km(min_km, field_label="Minimum distance", errors=filter_errors)
    max_m = _parse_km(max_km, field_label="Maximum distance", errors=filter_errors)
    if min_m is not None and max_m is not None and min_m > max_m:
        filter_errors.append("Minimum distance must not be greater than maximum distance.")
        min_m = max_m = None

    lat_value, lon_value, radius_m, geo_mode = _parse_geo_filter(
        lat=lat, lon=lon, radius_km=radius_km, geo=geo, errors=filter_errors
    )

    # A fixed set of <select> values, same treatment as `geo` above — an
    # unrecognized value can only come from a tampered URL, so it's treated
    # as "no filter" rather than surfacing an error for something a human
    # never typed.
    activity_type_value: ActivityListType | None = (
        activity_type if activity_type in _ACTIVITY_TYPES else None  # type: ignore[assignment]
    )
    # Same: a fixed <select> (issue #250), anything else is "any".
    sensor_value: ActivityListSensor | None = (
        sensor if sensor in _SENSORS else None  # type: ignore[assignment]
    )

    filters = ActivityListFilters(
        text=q or None,
        min_m=min_m,
        max_m=max_m,
        lat=lat_value,
        lon=lon_value,
        radius_m=radius_m,
        geo=geo_mode,
        activity_type=activity_type_value,
        sensor=sensor_value,
    )
    return q, filters, filter_errors


@router.get("/")
def activity_list(
    request: Request,
    user: WebUser,
    session: Annotated[Session, Depends(db_session)],
    page: str = "1",
    per_page: str = "20",
    sort: str = "date",
    dir: str = "desc",
    q: str = "",
    min_km: str = "",
    max_km: str = "",
    lat: str = "",
    lon: str = "",
    radius_km: str = "",
    geo: str = "",
    activity_type: str = "",
    sensor: str = "",
    tab: str = "",
    owner: str = "",
) -> Response:
    # Every param is read as a plain str and validated/defaulted here rather
    # than via FastAPI's own type/Literal coercion, so a tampered or stale
    # query string (bad page number, unknown sort key) falls back to a
    # sane default instead of 422ing a page a human is just browsing —
    # matches the old cursor-based fallback's reasoning.
    try:
        page_num = max(int(page), 1)
    except ValueError:
        page_num = 1
    per_page_value = _parse_per_page(per_page)
    sort_value: ActivityListSort = "distance" if sort == "distance" else "date"
    dir_value: ActivityListDirection = "asc" if dir == "asc" else "desc"

    q, filters, filter_errors = _parse_activity_filters(
        q=q,
        min_km=min_km,
        max_km=max_km,
        lat=lat,
        lon=lon,
        radius_km=radius_km,
        geo=geo,
        activity_type=activity_type,
        sensor=sensor,
    )
    geo_mode = filters.geo

    # Mine / Shared with me (issue #130). Both tabs share every filter; the
    # Shared tab adds an owner filter, limited to owners the viewer can
    # actually see — an unknown or no-longer-visible id is just ignored.
    tab_value = "shared" if tab == "shared" else "mine"
    owners = owners_visible_to(session, user.id) if tab_value == "shared" else []
    owner_names = {o.id: o.display_name for o in owners}
    if owner in owner_names:
        filters = replace(filters, owner_id=owner)

    activities_repo = SqlAlchemyActivityRepository(session)
    # list_for_user_page clamps page to [1, total_pages] itself, so a stale
    # page number (rows deleted since, activities deleted, or a filter that
    # now matches fewer rows) never needs a second query here — one call
    # always returns a valid page.
    list_page = (
        activities_repo.list_shared_with_user_page
        if tab_value == "shared"
        else activities_repo.list_for_user_page
    )
    result = list_page(
        user.id,
        page=page_num,
        per_page=per_page_value,
        sort=sort_value,
        direction=dir_value,
        filters=filters,
    )

    list_query = ActivityListQuery(
        page=result.page,
        per_page="all" if result.per_page is None else str(result.per_page),
        sort=sort_value,
        dir=dir_value,
        q=q,
        min_km=min_km.strip(),
        max_km=max_km.strip(),
        lat=lat.strip(),
        lon=lon.strip(),
        radius_km=radius_km.strip(),
        geo=geo_mode,
        activity_type=filters.activity_type or "",
        sensor=filters.sensor or "",
        tab=tab_value,
        owner=filters.owner_id or "",
    )
    context = {
        "user": user,
        "activities": [
            _activity_list_view(activity, analysis, owner_names.get(activity.user_id))
            for activity, analysis in result.activities
        ],
        "tab": tab_value,
        "owners": owners,
        "page": result.page,
        "per_page": "all" if result.per_page is None else str(result.per_page),
        "total_pages": result.total_pages,
        "total": result.total,
        "sort": sort_value,
        "dir": dir_value,
        "list_query": list_query,
        "filters_active": filters.is_active(),
        "filter_errors": filter_errors,
    }
    # Sort/page/per-page/search controls all target #activity-list-region —
    # for an htmx request from one of them, render just that fragment
    # (activity_list_or_empty.html) instead of the whole page (upload/import/
    # Strava/export cards included), so a sort/page/search action stays
    # cheap even as more cards get added to the page over time.
    if request.headers.get("hx-request") == "true":
        return templates.TemplateResponse(request, "partials/activity_list_or_empty.html", context)

    # The map picker (partials/activity_search_form.html) only exists on the
    # full page render, not the htmx fragment above — so this extra query is
    # skipped on every sort/page/search click, which is by far the more
    # common request.
    context["map_default_center"] = activities_repo.most_recent_start_point(user.id)
    context["live_sessions"] = _live_now(session, user, tab_value)
    return templates.TemplateResponse(request, "activities_list.html", context)


@router.get("/live-now")
def live_now_fragment(
    request: Request,
    user: WebUser,
    session: Annotated[Session, Depends(db_session)],
    tab: str = "",
) -> Response:
    """The Live now list on its own, polled by the activities page every 30 s
    (partials/live_now.html) so runs appear and drop off without a reload."""
    tab_value = "shared" if tab == "shared" else "mine"
    return templates.TemplateResponse(
        request,
        "partials/live_now.html",
        {"user": user, "tab": tab_value, "live_sessions": _live_now(session, user, tab_value)},
    )


_TYPE_NOUNS = {"cycling": "ride", "walking": "walk"}


def _live_now(session: Session, user: User, tab: str) -> list[dict[str, Any]]:
    """The Live now list above the activity list (issue #130): on Mine, the
    owner's sessions not yet saved as an activity; on Shared, the sessions
    this user may watch right now (app.sharing decides which)."""
    if tab == "shared":
        return [
            {
                "id": live.id,
                "title": f"{owner.display_name}'s {_TYPE_NOUNS.get(live.activity_type, 'run')}",
                "state": live.state,
                "state_label": "Paused" if live.state == "paused" else "Live",
                "started_at": live.started_at,
                "last_update_at": live.last_update_at,
            }
            for live, owner in live_sessions_visible_to(session, user.id)
        ]
    labels = {"active": "Live", "paused": "Paused", "finished": "Finished, not uploaded yet"}
    return [
        {
            "id": live.id,
            "title": f"Your {_TYPE_NOUNS.get(live.activity_type, 'run')}",
            "state": live.state,
            "state_label": labels.get(live.state, live.state),
            "started_at": live.started_at,
            "last_update_at": live.last_update_at,
        }
        for live in SqlAlchemyLiveSessionRepository(session).list_open_for_owner(user.id)
    ]


@router.post("/upload", dependencies=[Depends(require_htmx_header)])
def upload_gpx(
    request: Request,
    user: WebUser,
    session: Annotated[Session, Depends(db_session)],
    gpx: Annotated[UploadFile, File()],
    activity_type: Annotated[str, Form()] = "running",
) -> Response:
    """Manual GPX upload for a user without the mobile app (issue #38) — no
    phone-reported client_summary exists, so it's stored empty and the
    activity detail page's "(phone)" stat tiles render "—" via the existing
    `.get(...)` fallback (see docs/SERVER-PRODUCTION-PLAN.md R6/R7). device_name
    is best-effort guessed from the GPX file's own creator/author metadata and
    is editable afterward like title/notes."""
    if activity_type not in ("running", "cycling", "walking"):
        return templates.TemplateResponse(
            request,
            "partials/upload_result.html",
            {"user": user, "error": "Invalid activity type"},
            status_code=400,
        )

    settings = get_settings()
    gpx_bytes = gpx.file.read(settings.max_gpx_bytes + 1)
    if len(gpx_bytes) > settings.max_gpx_bytes:
        return templates.TemplateResponse(
            request,
            "partials/upload_result.html",
            {"user": user, "error": f"GPX exceeds the {settings.max_gpx_bytes}-byte limit"},
            status_code=413,
        )

    try:
        track = parse_gpx(gpx_bytes)
    except GpxParseError as exc:
        return templates.TemplateResponse(
            request,
            "partials/upload_result.html",
            {"user": user, "error": str(exc)},
            status_code=400,
        )

    first_segment = track.segments[0]
    last_segment = track.segments[-1]

    activity, _analysis, _created = _insert_activity_with_gpx(
        session,
        user.id,
        _NewActivity(
            client_activity_id=_new_uuid(),
            activity_type=activity_type,
            started_at=first_segment.points[0].time,
            ended_at=last_segment.points[-1].time,
            client_summary={},
            source_platform="manual",
            source_app_version="",
            device_name=guess_device_name(gpx_bytes),
        ),
        gpx_bytes,
    )
    log_audit_event(
        "activity.uploaded_manual",
        actor_id=user.id,
        target_id=activity.id,
        client_ip=request.client.host if request.client else "unknown",
    )
    return Response(status_code=200, headers={"HX-Redirect": f"/activities/{activity.id}"})


@router.get("/activities/{activity_id}")
def activity_detail(
    activity_id: str,
    request: Request,
    user: WebUser,
    session: Annotated[Session, Depends(db_session)],
) -> Response:
    activity = SqlAlchemyActivityRepository(session).get_by_id_for_user(user.id, activity_id)
    if activity is None:
        return templates.TemplateResponse(
            request, "not_found.html", {"user": user}, status_code=404
        )
    analysis = SqlAlchemyActivityAnalysisRepository(session).get_by_activity_id(activity.id)
    return templates.TemplateResponse(
        request,
        "activity_detail.html",
        {
            "user": user,
            "activity": _activity_view(activity, analysis),
            # Owner's page only: on a shared page the ranks would tell the
            # viewer about activities they can't open.
            "best_effort_ranks": best_effort_ranks(session, activity),
            # Owner's page only, for the same reason.
            "longest_run": _longest_run_comparison(session, activity, analysis),
            **activity_zone_context(session, user, analysis),
            **activity_share_context(session, user, activity.id),
            **activity_section_context(session, user, activity),
        },
    )


def _longest_run_comparison(
    session: Session, activity: Activity, analysis: ActivityAnalysis | None
) -> LongestRunComparison | None:
    """Issue #227: a run against the longest run in the 30 days before it.
    Runs only: the guideline is from a study of runners."""
    if activity.activity_type != "running":
        return None
    if analysis is None or analysis.status != AnalysisStatus.done:
        return None
    if analysis.distance_meters <= 0:
        return None
    return compare_with_previous_longest(session, activity, analysis.distance_meters)


@router.get("/activities/{activity_id}/splits")
def activity_splits_fragment(
    activity_id: str,
    request: Request,
    user: WebUser,
    session: Annotated[Session, Depends(db_session)],
    split_type: Annotated[str, Query(pattern="^(distance_km|distance_mi|time_min)$")] = (
        "distance_km"
    ),
    split_value: Annotated[int, Query(ge=1, le=1000)] = 1,
) -> Response:
    """Recomputes just the splits table for the htmx split-size control on
    activity_detail.html — reuses AnalyzerV1 the same "recompute, don't
    persist" way as the JSON API's analysis?split_type=... variant, but
    returns an HTML fragment instead of JSON since htmx needs markup to swap
    in, not a JSON response it would have to render itself."""
    activity = SqlAlchemyActivityRepository(session).get_by_id_for_user(user.id, activity_id)
    if activity is None:
        return templates.TemplateResponse(
            request, "not_found.html", {"user": user}, status_code=404
        )
    return splits_fragment_response(
        request, session, activity, split_type, split_value, f"/activities/{activity.id}"
    )


def splits_fragment_response(
    request: Request,
    session: Session,
    activity: Activity,
    split_type: str,
    split_value: int,
    base_path: str,
) -> Response:
    """The re-sliced splits table for an already-authorized activity —
    shared by the owner's route above and the read-only shared-activity page
    (issue #130). Recomputes only; nothing is saved."""
    data = LocalFileBlobStore(Path(get_settings().data_dir)).get(activity.gpx_blob_key)
    try:
        track = parse_gpx(data)
    except GpxParseError:
        return templates.TemplateResponse(
            request,
            "partials/splits_table.html",
            {
                "splits": [],
                "split_type": split_type,
                "split_value": split_value,
                "split_targets_as": None,
                "is_custom_plan": False,
                "base_path": base_path,
            },
        )
    # Re-slicing at an explicit size drops any split plan/targets — they
    # only apply to the plan's own sizes (issue #100 scope), same as the
    # JSON API's analysis?split_type=... variant. is_custom_plan is always
    # False here (never True) for the same reason: whatever the activity's
    # own plan was, this is a plain rolling slice at the size the user just
    # picked, so the heading/controls should say exactly that.
    # Terrain-corrected like the stored analysis and the API's re-split, or
    # a track whose heights come only from terrain data loses its elevation
    # deltas and GAP column here (issue #273).
    stored = SqlAlchemyActivityAnalysisRepository(session).get_by_activity_id(activity.id)
    corrected, terrain = terrain_correct(track, stored.result if stored is not None else None)
    result = AnalyzerV1().analyze(
        corrected, split_type, split_value, activity_type=activity.activity_type, terrain=terrain
    )
    return templates.TemplateResponse(
        request,
        "partials/splits_table.html",
        {
            "splits": result["splits"],
            "split_type": split_type,
            "split_value": split_value,
            "split_targets_as": None,
            "is_custom_plan": False,
            "base_path": base_path,
        },
    )


@router.get("/activities/{activity_id}/splits/reset")
def activity_splits_reset(
    activity_id: str,
    request: Request,
    user: WebUser,
    session: Annotated[Session, Depends(db_session)],
) -> Response:
    """Issue #100 follow-up: undoes a re-slice done via the split-size
    control above, returning to the activity's own uploaded split plan
    (targets included) with no page reload. Re-slicing at an explicit size
    always drops the plan (see activity_splits_fragment), and nothing else
    on the page previously offered a way back short of reloading — this
    just re-serves the already-stored, plan-aware ActivityAnalysis.result
    rather than recomputing anything, so it's guaranteed to match what a
    fresh page load would show. Also swaps the split-size controls
    (out-of-band) back to the activity's own split_type/split_value, since
    otherwise they'd keep showing whatever size the user last picked even
    though the table beneath them no longer matches it."""
    activity = SqlAlchemyActivityRepository(session).get_by_id_for_user(user.id, activity_id)
    if activity is None:
        return templates.TemplateResponse(
            request, "not_found.html", {"user": user}, status_code=404
        )
    return splits_reset_response(request, session, activity, f"/activities/{activity.id}")


@router.get("/activities/{activity_id}/splits/judged")
def activity_splits_judged(
    activity_id: str,
    request: Request,
    user: WebUser,
    session: Annotated[Session, Depends(db_session)],
    on_gap: Annotated[bool, Query()] = False,
) -> Response:
    """Issue #254: the plan's splits with targets judged on grade adjusted
    pace or not, whatever the plan says. Recomputes only; "Reset" goes back
    to the plan's own choice."""
    activity = SqlAlchemyActivityRepository(session).get_by_id_for_user(user.id, activity_id)
    if activity is None:
        return templates.TemplateResponse(
            request, "not_found.html", {"user": user}, status_code=404
        )
    return splits_judged_response(
        request, session, activity, on_gap=on_gap, base_path=f"/activities/{activity.id}"
    )


def splits_judged_response(
    request: Request, session: Session, activity: Activity, *, on_gap: bool, base_path: str
) -> Response:
    """The plan's splits re-judged with targets_on_gap set to `on_gap`, for
    an already-authorized activity (shared with the read-only page). Falls
    back to the stored table when the GPX has no plan or can't be read."""
    stored = SqlAlchemyActivityAnalysisRepository(session).get_by_activity_id(activity.id)
    data = LocalFileBlobStore(Path(get_settings().data_dir)).get(activity.gpx_blob_key)
    plan = parse_split_plan(data)
    try:
        track = parse_gpx(data)
    except GpxParseError:
        plan = None
    if plan is None:
        return splits_reset_response(request, session, activity, base_path)
    corrected, terrain = terrain_correct(track, stored.result if stored is not None else None)
    result = AnalyzerV1().analyze(
        corrected,
        plan.split_type,
        plan.split_value,
        activity_type=activity.activity_type,
        split_plan=replace(plan, targets_on_gap=on_gap),
        terrain=terrain,
    )
    return _plan_splits_response(request, activity, dict(result), base_path)


def splits_reset_response(
    request: Request, session: Session, activity: Activity, base_path: str
) -> Response:
    """The activity's own stored splits table, for an already-authorized
    activity — shared with the read-only shared-activity page (issue #130)."""
    analysis = SqlAlchemyActivityAnalysisRepository(session).get_by_activity_id(activity.id)
    result = None
    if analysis is not None and analysis.status == AnalysisStatus.done:
        result = analysis.result
    return _plan_splits_response(request, activity, result, base_path)


def _plan_splits_response(
    request: Request, activity: Activity, result: dict[str, Any] | None, base_path: str
) -> Response:
    """The splits table for the activity's own plan, with the split-size
    controls swapped back to the plan's size."""
    splits = result["splits"] if result else []
    split_type = (result or {}).get("split_type") or "distance_km"
    split_value = (result or {}).get("split_value") or 1
    return templates.TemplateResponse(
        request,
        "partials/splits_table.html",
        {
            "splits": splits,
            "split_type": split_type,
            "split_value": split_value,
            "split_targets_as": (result or {}).get("split_targets_as"),
            "split_targets_on_gap": (result or {}).get("split_targets_on_gap"),
            "reset_controls": True,
            "is_custom_plan": bool((activity.split_plan or {}).get("custom_splits")),
            "base_path": base_path,
        },
    )


@router.patch("/activities/{activity_id}", dependencies=[Depends(require_htmx_header)])
def activity_patch(
    activity_id: str,
    user: WebUser,
    session: Annotated[Session, Depends(db_session)],
    title: Annotated[str, Form()] = "",
    notes: Annotated[str, Form()] = "",
    device_name: Annotated[str, Form()] = "",
    # A checkbox: present ("on") when ticked, absent when not. The edit form
    # always posts every field, so absent means "not virtual".
    is_virtual: Annotated[str | None, Form()] = None,
) -> Response:
    activities = SqlAlchemyActivityRepository(session)
    activity = activities.get_by_id_for_user(user.id, activity_id)
    if activity is None:
        return Response(status_code=404)
    title = title.strip()
    notes = notes.strip()
    device_name = device_name.strip()
    if (
        len(title) > TITLE_MAX_LENGTH
        or len(notes) > NOTES_MAX_LENGTH
        or len(device_name) > NAME_MAX_LENGTH
    ):
        return Response(status_code=400)
    activity.title = title or None
    activity.notes = notes or None
    activity.device_name = device_name or None
    activity.is_virtual = is_virtual is not None
    activity.updated_at = datetime.now(UTC)
    return Response(status_code=200, headers={"HX-Refresh": "true"})


@router.post("/activities/{activity_id}/tags", dependencies=[Depends(require_htmx_header)])
def activity_add_tag(
    activity_id: str,
    request: Request,
    user: WebUser,
    session: Annotated[Session, Depends(db_session)],
    name: Annotated[str, Form()] = "",
) -> Response:
    activity = SqlAlchemyActivityRepository(session).get_by_id_for_user(user.id, activity_id)
    if activity is None:
        return Response(status_code=404)
    try:
        tag_name = validate_tag_name(name)
    except ValidationFailedError:
        return Response(status_code=400)

    tag = SqlAlchemyTagRepository(session).get_or_create(user.id, tag_name)
    if tag not in activity.tags:
        activity.tags.append(tag)
    activity.updated_at = datetime.now(UTC)
    return Response(status_code=200, headers={"HX-Refresh": "true"})


@router.delete(
    "/activities/{activity_id}/tags/{tag_id}", dependencies=[Depends(require_htmx_header)]
)
def activity_remove_tag(
    activity_id: str,
    tag_id: str,
    request: Request,
    user: WebUser,
    session: Annotated[Session, Depends(db_session)],
) -> Response:
    activity = SqlAlchemyActivityRepository(session).get_by_id_for_user(user.id, activity_id)
    if activity is None:
        return Response(status_code=404)
    activity.tags = [t for t in activity.tags if t.id != tag_id]
    activity.updated_at = datetime.now(UTC)
    return Response(status_code=200, headers={"HX-Refresh": "true"})


@router.delete("/activities/{activity_id}", dependencies=[Depends(require_htmx_header)])
def activity_delete(
    activity_id: str,
    request: Request,
    user: WebUser,
    session: Annotated[Session, Depends(db_session)],
) -> Response:
    activities = SqlAlchemyActivityRepository(session)
    activity = activities.get_by_id_for_user(user.id, activity_id)
    if activity is None:
        return Response(status_code=404)

    analyses = SqlAlchemyActivityAnalysisRepository(session)
    analysis = analyses.get_by_activity_id(activity.id)
    if analysis is not None:
        analyses.delete(analysis)
        # See app/api/v1/activities.py:delete_activity — no relationship()
        # means the analysis delete must be flushed before the activity delete.
        session.flush()

    # See app/api/v1/activities.py:delete_activity for why this is explicit.
    activity.tags.clear()
    delete_activity_dependents(session, activity.id)
    session.flush()

    blob_key = activity.gpx_blob_key
    activity_id_for_audit = activity.id
    activities.delete(activity)
    # See app/api/v1/activities.py:delete_activity — committed explicitly
    # (rather than relying on db_session's post-return commit) before the
    # synchronous blob delete, since a BackgroundTask runs as part of
    # sending the response, which happens before db_session's dependency
    # cleanup/commit — not after.
    session.commit()
    log_audit_event(
        "activity.deleted",
        actor_id=user.id,
        target_id=activity_id_for_audit,
        client_ip=request.client.host if request.client else "unknown",
    )
    LocalFileBlobStore(Path(get_settings().data_dir)).delete(blob_key)
    return Response(status_code=200, headers={"HX-Redirect": "/"})


@router.post("/activities/bulk-delete", dependencies=[Depends(require_htmx_header)])
def activities_bulk_delete(
    request: Request,
    user: WebUser,
    session: Annotated[Session, Depends(db_session)],
    activity_ids: Annotated[list[str] | None, Form()] = None,
) -> Response:
    """Deletes every selected activity in one request (issue #65) — the same
    per-activity cleanup as activity_delete above (analysis, tags, blob),
    just looped. Unknown/foreign/already-deleted ids are silently skipped
    rather than 404ing the whole request, matching export_activities'
    reasoning: these ids only ever come from checkboxes rendered on the page
    itself (partials/activity_list_items.html), so one going stale between
    page load and submit should just shrink the batch, not error it out."""
    if not activity_ids:
        raise HTTPException(status_code=400, detail="Select at least one activity to delete")

    activities_repo = SqlAlchemyActivityRepository(session)
    analyses_repo = SqlAlchemyActivityAnalysisRepository(session)
    blob_store = LocalFileBlobStore(Path(get_settings().data_dir))

    blob_keys: list[str] = []
    deleted_ids: list[str] = []
    for activity_id in activity_ids:
        activity = activities_repo.get_by_id_for_user(user.id, activity_id)
        if activity is None:
            continue
        analysis = analyses_repo.get_by_activity_id(activity.id)
        if analysis is not None:
            analyses_repo.delete(analysis)
        activity.tags.clear()
        delete_activity_dependents(session, activity.id)
        # Single flush per activity: the FK-ordering requirement (see
        # activity_delete above) is only that the analysis delete lands
        # before the activity delete, which one flush covering both
        # already-queued deletes satisfies just as well as two.
        session.flush()
        blob_keys.append(activity.gpx_blob_key)
        deleted_ids.append(activity.id)
        activities_repo.delete(activity)

    if not deleted_ids:
        # Every submitted id was already gone (e.g. deleted from another
        # tab between page load and submit) — nothing to commit, and a
        # silent 200 would look identical to a real bulk delete succeeding.
        raise HTTPException(
            status_code=400, detail="None of the selected activities could be found"
        )

    # See activity_delete above for why this is committed explicitly before
    # the synchronous blob deletes.
    session.commit()
    client_ip = request.client.host if request.client else "unknown"
    for activity_id in deleted_ids:
        log_audit_event(
            "activity.deleted", actor_id=user.id, target_id=activity_id, client_ip=client_ip
        )
    for blob_key in blob_keys:
        blob_store.delete(blob_key)
    return Response(status_code=200, headers={"HX-Redirect": "/"})


@router.get("/export")
def export_activities(
    user: WebUser,
    session: Annotated[Session, Depends(db_session)],
    activity_ids: Annotated[list[str] | None, Query()] = None,
    selection: Annotated[str | None, Query()] = None,
) -> Response:
    """A plain GET (not htmx, no CSRF header) so a native <a>/<form method="get">
    submission triggers a real browser file download — matches the existing
    GPX-download link, and GET is exempt from require_htmx_header the same
    way every other read-only route already is.

    `selection=1` is a hidden field on #export-form (activities_list.html) —
    its only purpose is telling "the Export-selected form submitted with
    every checkbox unchecked" (no activity_ids at all) apart from "the plain
    Export-all link" (also no activity_ids). Without it, both cases look
    identical to this route and an empty selection would silently export
    every activity instead of the empty set the user actually asked for.

    Unlike the API's export_activities, an unknown/foreign id here is
    silently dropped rather than 404ing the whole request — the ids in this
    query string only ever come from checkboxes rendered on the page itself
    (see partials/activity_list_items.html), so one going stale (e.g. the
    activity was deleted in another tab between page load and submit) should
    just shrink the export, not error the button out entirely."""
    if selection is not None and not activity_ids:
        raise HTTPException(status_code=400, detail="Select at least one activity to export")

    if activity_ids is not None:
        activities_repo = SqlAlchemyActivityRepository(session)
        activity_ids = [
            activity_id
            for activity_id in activity_ids
            if activities_repo.get_by_id_for_user(user.id, activity_id) is not None
        ]
    return _export_archive_response(session, user.id, activity_ids)


def _export_archive_response(
    session: Session, user_id: str, activity_ids: list[str] | None
) -> Response:
    blob_store = LocalFileBlobStore(Path(get_settings().data_dir))
    archive_bytes = export_activities_archive(session, blob_store, user_id, activity_ids)

    filename = f"simple-activity-tracker-export-{datetime.now(UTC).strftime('%Y%m%dT%H%M%SZ')}.zip"
    return Response(
        content=archive_bytes,
        media_type="application/zip",
        headers={"Content-Disposition": f'attachment; filename="{filename}"'},
    )


@router.get("/export/filtered")
def export_filtered(
    user: WebUser,
    session: Annotated[Session, Depends(db_session)],
    q: str = "",
    min_km: str = "",
    max_km: str = "",
    lat: str = "",
    lon: str = "",
    radius_km: str = "",
    geo: str = "",
    activity_type: str = "",
    sensor: str = "",
) -> Response:
    """Export every activity matching the activity list's current search/
    distance/location/type filter (issue #111, extended for #129). A plain
    GET for the same reason as `export_activities` above (real browser
    download, no CSRF header). Reuses `_parse_activity_filters`, the exact
    parsing `activity_list` uses to build the filter shown on screen, so
    this always exports what the list page is currently showing. Sort/page/
    per_page are irrelevant here: every matching activity is included
    regardless of which page it would land on, so `list_for_user_page` is
    called with `per_page=None` to get them all in one query rather than
    exporting just the visible page."""
    _q, filters, _filter_errors = _parse_activity_filters(
        q=q,
        min_km=min_km,
        max_km=max_km,
        lat=lat,
        lon=lon,
        radius_km=radius_km,
        geo=geo,
        activity_type=activity_type,
        sensor=sensor,
    )
    activities_repo = SqlAlchemyActivityRepository(session)
    result = activities_repo.list_for_user_page(
        user.id, page=1, per_page=None, sort="date", direction="desc", filters=filters
    )
    activity_ids = [activity.id for activity, _analysis in result.activities]
    return _export_archive_response(session, user.id, activity_ids)


@router.post("/import", dependencies=[Depends(require_htmx_header)])
def import_activities(
    request: Request,
    user: WebUser,
    background_tasks: BackgroundTasks,
    archive: Annotated[UploadFile, File()],
) -> Response:
    """Imports a backup archive made by /export. Same shape as import_strava
    below (issue #114): the cheap validation stays synchronous so a bad
    upload still 400/413s immediately, then the per-entry import runs as a
    BackgroundTask and the browser polls GET /import/{job_id}/status for
    progress. No db_session dependency for the same reason as there."""
    settings = get_settings()
    data = archive.file.read(settings.max_import_bytes + 1)
    if len(data) > settings.max_import_bytes:
        return templates.TemplateResponse(
            request,
            "partials/import_result.html",
            {"user": user, "error": f"Archive exceeds the {settings.max_import_bytes}-byte limit"},
            status_code=413,
        )

    try:
        manifest, zip_archive = read_import_archive(data, settings.max_import_bytes)
    except ImportArchiveError as exc:
        return templates.TemplateResponse(
            request,
            "partials/import_result.html",
            {"user": user, "error": str(exc)},
            status_code=400,
        )

    job = create_job(user.id, total=len(manifest.activities))
    background_tasks.add_task(
        run_backup_import_job,
        job.id,
        user.id,
        request.client.host if request.client else "unknown",
        manifest,
        zip_archive,
    )
    return _import_progress_response(request, user, job.id, "import", processed=0, total=job.total)


@router.get("/import/{job_id}/status")
def import_status(job_id: str, request: Request, user: WebUser) -> Response:
    """Polled by partials/import_progress.html while a background backup
    import (see import_activities above) is running — see
    _import_job_status_response."""
    return _import_job_status_response(request, user, job_id, "import")


@router.post("/import/strava", dependencies=[Depends(require_htmx_header)])
def import_strava(
    request: Request,
    user: WebUser,
    background_tasks: BackgroundTasks,
    archive: Annotated[UploadFile, File()],
    update_existing: Annotated[str | None, Form()] = None,
) -> Response:
    """Imports activities from a Strava account export .zip (issue #61) —
    see app/activity_import_strava.py for the CSV-matching/format-conversion
    logic. The upfront validation (size check, read_strava_export_archive,
    parse_activities_csv) is fast/cheap and stays synchronous so a malformed
    upload still 400/413s immediately with a friendly message. Once
    validated, the actual per-row import — CPU-bound and, for a real export,
    slow enough to blow past nginx's proxy_read_timeout (see
    deploy/standalone-tls/nginx.conf) — is handed to a BackgroundTask so this
    handler can return right away; the browser then polls
    GET /import/strava/{job_id}/status (partials/import_progress.html)
    until it's done. No db_session dependency here (unlike every other route
    in this file) — the import doesn't touch the DB until the background task
    runs, well after this request's session would already be closed.

    The update_existing checkbox (issue #244) also refreshes activities
    already imported from this export, when the file now carries data the
    stored one lacks (heart rate, which TCX/FIT imports used to drop)."""
    settings = get_settings()
    data = archive.file.read(settings.max_strava_import_bytes + 1)
    if len(data) > settings.max_strava_import_bytes:
        return templates.TemplateResponse(
            request,
            "partials/import_result.html",
            {
                "user": user,
                "error": (
                    f"Archive exceeds the {settings.max_strava_import_bytes}-byte limit. "
                    "Your Strava export only needs to keep activities.csv and the "
                    "activities/ folder for this import — try removing everything else "
                    "(photos, routes, segments, and other data this feature doesn't use) "
                    "and re-uploading."
                ),
            },
            status_code=413,
        )

    try:
        zip_archive = read_strava_export_archive(data, settings.max_strava_import_bytes)
    except StravaImportError as exc:
        return templates.TemplateResponse(
            request,
            "partials/import_result.html",
            {"user": user, "error": str(exc)},
            status_code=400,
        )

    try:
        csv_rows = parse_activities_csv(zip_archive.read("activities.csv"))
    except StravaImportError as exc:
        zip_archive.close()
        return templates.TemplateResponse(
            request,
            "partials/import_result.html",
            {"user": user, "error": str(exc)},
            status_code=400,
        )

    job = create_job(user.id, total=len(csv_rows))
    background_tasks.add_task(
        run_strava_import_job,
        job.id,
        user.id,
        request.client.host if request.client else "unknown",
        csv_rows,
        zip_archive,
        update_existing is not None,
    )

    return _import_progress_response(
        request, user, job.id, "import/strava", processed=0, total=job.total
    )


@router.get("/import/strava/{job_id}/status")
def import_strava_status(
    job_id: str,
    request: Request,
    user: WebUser,
) -> Response:
    """Polled by partials/import_progress.html while a background Strava
    import (see import_strava above) is running — see
    _import_job_status_response."""
    return _import_job_status_response(request, user, job_id, "import/strava")


# Which result box each import's progress fragment swaps into
# (activities_list.html).
_IMPORT_RESULT_TARGETS = {"import": "import-result", "import/strava": "import-strava-result"}


def _import_progress_response(
    request: Request, user: User, job_id: str, route: str, *, processed: int, total: int
) -> Response:
    return templates.TemplateResponse(
        request,
        "partials/import_progress.html",
        {
            "user": user,
            "status_url": f"/{route}/{job_id}/status",
            "result_target": _IMPORT_RESULT_TARGETS[route],
            "processed": processed,
            "total": total,
        },
    )


def _import_job_status_response(request: Request, user: User, job_id: str, route: str) -> Response:
    """Shared by both import status routes. Once the job reaches a terminal
    state, renders the exact same partials/import_result.html the old
    synchronous path rendered — that fragment has no polling trigger of its
    own, so swapping it in naturally stops the polling (htmx convention:
    polling continues only as long as the polling element itself keeps being
    re-rendered)."""
    job = get_job(job_id)
    if job is None or job.user_id != user.id:
        # Unknown/expired job (process restarted, evicted, or someone else's
        # id) shouldn't 500 a page a human is sitting in front of — render a
        # plain error fragment with no further polling instead.
        return templates.TemplateResponse(
            request,
            "partials/import_result.html",
            {"user": user, "error": "This import job could not be found. It may have expired."},
            status_code=404,
        )

    if job.status in ("pending", "running"):
        return _import_progress_response(
            request, user, job.id, route, processed=job.processed, total=job.total
        )

    if job.status == "error":
        return templates.TemplateResponse(
            request,
            "partials/import_result.html",
            {"user": user, "error": f"Import failed: {job.error}"},
            status_code=500,
        )

    summary = job.summary
    if summary is None:
        # Shouldn't happen — mark_done always sets summary together with
        # status="done" — but rendering a friendly error beats a 500 if the
        # registry is ever in an inconsistent state.
        return templates.TemplateResponse(
            request,
            "partials/import_result.html",
            {"user": user, "error": "This import job finished in an unexpected state."},
            status_code=500,
        )
    return templates.TemplateResponse(
        request,
        "partials/import_result.html",
        {
            "user": user,
            "imported": summary.imported,
            "updated": summary.updated,
            "skipped": summary.skipped,
            "failed": summary.failed,
            "items": summary.items,
        },
    )
