import hashlib
import json
from dataclasses import dataclass, field
from datetime import UTC, datetime
from pathlib import Path
from typing import Annotated

from fastapi import (
    APIRouter,
    BackgroundTasks,
    Depends,
    File,
    Form,
    Query,
    Request,
    Response,
    UploadFile,
)
from pydantic import ValidationError
from sqlalchemy.exc import IntegrityError
from sqlalchemy.orm import Session

from app.activity_export import (
    ActivityNotFoundError,
    ImportArchiveError,
    export_activities_archive,
    read_import_archive,
    run_import,
)
from app.activity_import_jobs import create_job, get_job, run_strava_import_job
from app.activity_import_strava import (
    StravaImportError,
    StravaInsertOutcome,
    parse_activities_csv,
    read_strava_export_archive,
)
from app.analysis.gpx_parser import (
    GpxParseError,
    SplitPlanData,
    parse_gpx,
    parse_split_plan,
    parse_target_mode,
)
from app.analysis.track import Track
from app.analysis.track_sampling import DEFAULT_MAX_POINTS, sample_track
from app.analysis.v1 import (
    ANALYSIS_VERSION,
    AnalyzerV1,
    avg_cadence_from_result,
    avg_hr_from_result,
    distance_and_duration_from_result,
    elapsed_and_gain_from_result,
    endpoints_from_result,
    peak_hr_from_result,
    wheel_sensor_from_result,
)
from app.api.v1.errors import api_error
from app.api.v1.schemas import (
    ActivityListItem,
    ActivityListResponse,
    ActivityOut,
    ActivityPatchRequest,
    ActivitySummary,
    AddTagRequest,
    AnalysisOut,
    ExportManifestEntry,
    ExportRequest,
    ImportResult,
    SplitPlanOut,
    StravaImportJobCreated,
    StravaImportJobStatus,
    TagOut,
    TrackOut,
    known_summary_fields,
)
from app.audit import log_audit_event
from app.auth.current_user import CurrentDeviceName, CurrentUser
from app.cascades import delete_activity_dependents
from app.config import get_settings
from app.deps import db_session
from app.models.activity import Activity
from app.models.activity_analysis import ActivityAnalysis, AnalysisStatus
from app.models.tag import Tag
from app.records import replace_best_efforts
from app.repositories.activities import InvalidCursorError, SqlAlchemyActivityRepository
from app.repositories.activity_analyses import SqlAlchemyActivityAnalysisRepository
from app.repositories.live import SqlAlchemyLiveSessionRepository
from app.repositories.tags import SqlAlchemyTagRepository
from app.storage.blob_store import LocalFileBlobStore
from app.terrain import terrain_correct
from app.validation import SUMMARY_MAX_BYTES, ValidationFailedError, validate_tag_name

router = APIRouter(prefix="/api/v1/activities", tags=["activities"])


def _blob_store() -> LocalFileBlobStore:
    return LocalFileBlobStore(Path(get_settings().data_dir))


def _tag_out(tag: Tag) -> TagOut:
    return TagOut(id=tag.id, name=tag.name)


def _split_plan_out(activity: Activity) -> SplitPlanOut | None:
    if activity.split_plan is None:
        return None
    return SplitPlanOut(
        rolling_target_mps=activity.split_plan.get("rolling_target_mps"),
        custom_splits=[tuple(entry) for entry in activity.split_plan.get("custom_splits", [])],
        targets_as=activity.split_plan.get("targets_as", "pace"),
        rolling_target_mode=parse_target_mode(activity.split_plan.get("rolling_target_mode")),
        custom_target_modes=[
            parse_target_mode(m) for m in activity.split_plan.get("custom_target_modes") or []
        ],
        targets_on_gap=activity.split_plan.get("targets_on_gap") is True,
    )


def _activity_out(activity: Activity, analysis: ActivityAnalysis | None) -> ActivityOut:
    return ActivityOut(
        id=activity.id,
        client_activity_id=activity.client_activity_id,
        activity_type=activity.activity_type,  # type: ignore[arg-type]
        started_at=activity.started_at,
        ended_at=activity.ended_at,
        title=activity.title,
        notes=activity.notes,
        device_name=activity.device_name,
        client_summary=activity.client_summary,
        source_platform=activity.source_platform,
        source_app_version=activity.source_app_version,
        created_at=activity.created_at,
        updated_at=activity.updated_at,
        analysis=_analysis_out(analysis),
        tags=[_tag_out(t) for t in activity.tags],
        split_plan=_split_plan_out(activity),
    )


def _split_plan_to_json(plan: SplitPlanData) -> dict[str, object]:
    """Serializes SplitPlanData for Activity.split_plan — see the column's
    own docstring (app/models/activity.py) for the shape. Target modes
    (issue #226) are only stored when some target isn't "exact", so a plan
    without them is stored exactly as before."""
    stored: dict[str, object] = {
        "rolling_target_mps": plan.rolling_target_mps,
        "custom_splits": [[size, target] for size, target in plan.custom_splits],
        "targets_as": plan.targets_as,
    }
    if plan.rolling_target_mode != "exact":
        stored["rolling_target_mode"] = plan.rolling_target_mode
    if any(m != "exact" for m in plan.custom_target_modes):
        stored["custom_target_modes"] = list(plan.custom_target_modes)
    if plan.targets_on_gap:  # issue #254, likewise only when set
        stored["targets_on_gap"] = True
    return stored


def _analysis_out(analysis: ActivityAnalysis | None) -> AnalysisOut:
    if analysis is None or analysis.status == AnalysisStatus.pending:
        return AnalysisOut(status="pending")
    if analysis.status == AnalysisStatus.failed:
        return AnalysisOut(status="failed")
    return AnalysisOut(status="done", result=analysis.result)


@router.get("", response_model=ActivityListResponse)
def list_activities(
    user: CurrentUser,
    session: Annotated[Session, Depends(db_session)],
    limit: Annotated[int, Query(ge=1, le=200)] = 50,
    cursor: str | None = None,
) -> ActivityListResponse:
    try:
        page = SqlAlchemyActivityRepository(session).list_for_user(
            user.id, limit=limit, cursor=cursor
        )
    except InvalidCursorError as exc:
        raise api_error(400, "invalid_cursor", str(exc)) from exc
    items = [
        ActivityListItem(
            id=activity.id,
            activity_type=activity.activity_type,  # type: ignore[arg-type]
            started_at=activity.started_at,
            ended_at=activity.ended_at,
            title=activity.title,
            distance_meters=activity.client_summary.get("distance_meters", 0.0),
            moving_seconds=activity.client_summary.get("moving_seconds", 0.0),
            tags=[_tag_out(t) for t in activity.tags],
        )
        for activity in page.activities
    ]
    return ActivityListResponse(activities=items, next_cursor=page.next_cursor)


@dataclass
class _NewActivity:
    client_activity_id: str
    activity_type: str
    started_at: datetime
    ended_at: datetime
    client_summary: dict[str, object]
    source_platform: str
    source_app_version: str
    title: str | None = None
    notes: str | None = None
    device_name: str | None = None
    tags: list[str] = field(default_factory=list)
    is_virtual: bool = False


def _build_analysis(
    activity_id: str, track: Track, split_plan: SplitPlanData | None, activity_type: str
) -> ActivityAnalysis:
    """Analyzes a parsed track into a new ActivityAnalysis row (not yet
    added). Shared by a first insert and by replacing a converted live
    activity's GPX (issue #130)."""
    try:
        analyzer = AnalyzerV1()
        corrected, terrain = terrain_correct(track)
        result = (
            analyzer.analyze(
                corrected,
                split_plan.split_type,
                split_plan.split_value,
                activity_type=activity_type,
                split_plan=split_plan,
                terrain=terrain,
            )
            if split_plan
            else analyzer.analyze(corrected, activity_type=activity_type, terrain=terrain)
        )
        distance_meters, moving_seconds = distance_and_duration_from_result(result)
        start_lat, start_lon, end_lat, end_lon = endpoints_from_result(result)
        elapsed_seconds, elevation_gain_m = elapsed_and_gain_from_result(result)
        return ActivityAnalysis(
            activity_id=activity_id,
            analysis_version=ANALYSIS_VERSION,
            status=AnalysisStatus.done,
            result=result,
            distance_meters=distance_meters,
            moving_seconds=moving_seconds,
            start_lat=start_lat,
            start_lon=start_lon,
            end_lat=end_lat,
            end_lon=end_lon,
            elapsed_seconds=elapsed_seconds,
            elevation_gain_m=elevation_gain_m,
            avg_hr_bpm=avg_hr_from_result(result),
            peak_hr_bpm=peak_hr_from_result(result),
            avg_cadence=avg_cadence_from_result(result),
            has_wheel_sensor=wheel_sensor_from_result(result),
            track=sample_track(track, max_points=DEFAULT_MAX_POINTS),
            computed_at=datetime.now(UTC),
        )
    except Exception as exc:  # analysis failure must never fail the upload/import
        return ActivityAnalysis(
            activity_id=activity_id,
            analysis_version=ANALYSIS_VERSION,
            status=AnalysisStatus.failed,
            error=str(exc),
            computed_at=datetime.now(UTC),
        )


def _replace_recovered_activity(
    session: Session,
    activity: Activity,
    new_activity: _NewActivity,
    gpx_bytes: bytes,
) -> tuple[ActivityAnalysis, str]:
    """The phone's own upload has arrived for an activity that was saved
    from its live session (issue #130 D6): the upload replaces the GPX,
    summary, timings, split fields and analysis in place. The id, title,
    notes, tags and shares stay, so links and anything the owner added
    survive. Returns the new analysis and the old blob key, which the caller
    deletes only after committing."""
    try:
        track = parse_gpx(gpx_bytes)
    except GpxParseError as exc:
        raise api_error(400, "invalid_gpx", str(exc)) from exc
    split_plan = parse_split_plan(gpx_bytes)

    old_blob_key = activity.gpx_blob_key
    activity.gpx_blob_key = _blob_store().put(activity.user_id, gpx_bytes)
    activity.gpx_sha256 = hashlib.sha256(gpx_bytes).hexdigest()
    activity.gpx_bytes = len(gpx_bytes)
    activity.activity_type = new_activity.activity_type
    activity.started_at = new_activity.started_at
    activity.ended_at = new_activity.ended_at
    activity.client_summary = new_activity.client_summary
    activity.source_platform = new_activity.source_platform
    activity.source_app_version = new_activity.source_app_version
    activity.device_name = activity.device_name or new_activity.device_name
    activity.split_type = split_plan.split_type if split_plan else None
    activity.split_value = split_plan.split_value if split_plan else None
    activity.split_plan = _split_plan_to_json(split_plan) if split_plan else None
    activity.recovered_from_live = False
    activity.updated_at = datetime.now(UTC)

    analyses = SqlAlchemyActivityAnalysisRepository(session)
    old_analysis = analyses.get_by_activity_id(activity.id)
    if old_analysis is not None:
        analyses.delete(old_analysis)
        # No relationship() to order the delete before the insert of a row
        # with the same primary key (see delete_activity).
        session.flush()
    analysis = _build_analysis(activity.id, track, split_plan, new_activity.activity_type)
    analyses.add(analysis)
    session.flush()
    replace_best_efforts(session, activity.id, analysis.result)
    return analysis, old_blob_key


def _insert_activity_with_gpx(
    session: Session,
    user_id: str,
    new_activity: _NewActivity,
    gpx_bytes: bytes,
) -> tuple[Activity, ActivityAnalysis, bool]:
    """Race-safe insert shared by upload and import: returns the existing row
    unchanged (created=False) if client_activity_id already exists for this
    user, otherwise parses+analyzes the GPX and inserts a new row+analysis
    (created=True). See upload_activity's original inline comments for why
    the begin_nested()/IntegrityError dance is needed — a concurrent retry of
    the same client_activity_id can race the initial existence check."""
    activities = SqlAlchemyActivityRepository(session)
    analyses = SqlAlchemyActivityAnalysisRepository(session)

    existing = activities.get_by_client_activity_id(user_id, new_activity.client_activity_id)
    if existing is not None:
        return existing, analyses.get_by_activity_id(existing.id), False  # type: ignore[return-value]

    try:
        track = parse_gpx(gpx_bytes)
    except GpxParseError as exc:
        raise api_error(400, "invalid_gpx", str(exc)) from exc
    split_plan = parse_split_plan(gpx_bytes)

    blob_store = _blob_store()
    blob_key = blob_store.put(user_id, gpx_bytes)

    now = datetime.now(UTC)
    activity = Activity(
        user_id=user_id,
        client_activity_id=new_activity.client_activity_id,
        activity_type=new_activity.activity_type,
        started_at=new_activity.started_at,
        ended_at=new_activity.ended_at,
        title=new_activity.title,
        notes=new_activity.notes,
        device_name=new_activity.device_name,
        client_summary=new_activity.client_summary,
        gpx_blob_key=blob_key,
        gpx_sha256=hashlib.sha256(gpx_bytes).hexdigest(),
        gpx_bytes=len(gpx_bytes),
        source_platform=new_activity.source_platform,
        source_app_version=new_activity.source_app_version,
        split_type=split_plan.split_type if split_plan else None,
        split_value=split_plan.split_value if split_plan else None,
        split_plan=_split_plan_to_json(split_plan) if split_plan else None,
        is_virtual=new_activity.is_virtual,
        created_at=now,
        updated_at=now,
    )
    activities.add(activity)
    try:
        with session.begin_nested():
            if new_activity.tags:
                tags_repo = SqlAlchemyTagRepository(session)
                for tag_name in new_activity.tags:
                    activity.tags.append(tags_repo.get_or_create(user_id, tag_name))
            session.flush()
    except IntegrityError:
        # begin_nested() only rolls back to the SAVEPOINT; the Session itself
        # is left in a "rollback required" state until this runs, or the
        # very next statement (the lookup below) raises PendingRollbackError
        # instead of the IntegrityError we actually want to handle.
        session.rollback()
        blob_store.delete(blob_key)
        winner = activities.get_by_client_activity_id(user_id, new_activity.client_activity_id)
        if winner is None:  # pragma: no cover - defensive, should be unreachable
            raise
        return winner, analyses.get_by_activity_id(winner.id), False  # type: ignore[return-value]
    except Exception:
        # Any other failure (e.g. "database is locked") rolls the row back,
        # so the file just written would be orphaned.
        blob_store.delete(blob_key)
        raise

    analysis = _build_analysis(activity.id, track, split_plan, new_activity.activity_type)
    analyses.add(analysis)
    try:
        session.flush()
    except Exception:
        # A failure here (e.g. the analysis flush) leaves the blob written
        # but the activity row rolled back by db_session's outer except —
        # clean it up rather than orphaning it. This path re-raises (no
        # response is ever returned), so a BackgroundTask would never run;
        # delete synchronously instead.
        blob_store.delete(blob_key)
        raise
    replace_best_efforts(session, activity.id, analysis.result)

    return activity, analysis, True


def _insert_from_manifest_entry(
    session: Session, user_id: str, entry: ExportManifestEntry, gpx_bytes: bytes
) -> bool:
    """Adapts _insert_activity_with_gpx to the ActivityInserter shape
    run_import() expects — see app/activity_export.py."""
    _activity, _analysis, created = _insert_activity_with_gpx(
        session,
        user_id,
        _NewActivity(
            client_activity_id=entry.client_activity_id,
            activity_type=entry.activity_type,
            started_at=entry.started_at,
            ended_at=entry.ended_at,
            client_summary=entry.client_summary,
            source_platform=entry.source_platform,
            source_app_version=entry.source_app_version,
            title=entry.title,
            notes=entry.notes,
            device_name=entry.device_name,
            is_virtual=entry.is_virtual,
        ),
        gpx_bytes,
    )
    return created


def _insert_from_strava_row(
    session: Session,
    user_id: str,
    client_activity_id: str,
    activity_type: str,
    started_at: datetime,
    ended_at: datetime,
    title: str | None,
    tags: list[str],
    gpx_bytes: bytes,
    is_virtual: bool = False,
    update_existing: bool = False,
) -> StravaInsertOutcome:
    """Adapts _insert_activity_with_gpx to the StravaActivityInserter shape
    run_strava_import() expects — see app/activity_import_strava.py. Follows
    the same client_summary={}/source_platform convention as upload_gpx
    (app/web/activities.py) for a non-phone source: no phone-reported
    summary exists, so the activity list page's distance/time columns show
    0.0 for these rows the same way they already do for manual GPX
    uploads — pre-existing, accepted behavior, not new to this feature.
    update_existing: see _update_from_strava_row (issue #244)."""
    if update_existing:
        existing = SqlAlchemyActivityRepository(session).get_by_client_activity_id(
            user_id, client_activity_id
        )
        if existing is not None:
            return _update_from_strava_row(session, existing, gpx_bytes)
    _activity, _analysis, created = _insert_activity_with_gpx(
        session,
        user_id,
        _NewActivity(
            client_activity_id=client_activity_id,
            activity_type=activity_type,
            started_at=started_at,
            ended_at=ended_at,
            client_summary={},
            source_platform="strava_import",
            source_app_version="",
            title=title,
            tags=tags,
            is_virtual=is_virtual,
        ),
        gpx_bytes,
    )
    if created:
        return StravaInsertOutcome(status="imported")
    return StravaInsertOutcome(status="skipped", reason="Activity already exists")


def _point_data_counts(track: Track) -> tuple[int, int, int, int]:
    """(points, points with heart rate, points with altitude, points with
    cadence): what a re-import compares to decide whether a regenerated GPX
    is better."""
    points = [p for segment in track.segments for p in segment.points]
    return (
        len(points),
        sum(1 for p in points if p.hr_bpm is not None),
        sum(1 for p in points if p.ele is not None),
        sum(1 for p in points if p.cadence is not None),
    )


def _update_from_strava_row(
    session: Session, activity: Activity, gpx_bytes: bytes
) -> StravaInsertOutcome:
    """Strava re-import (issue #244): replaces an already-imported activity's
    GPX with the one regenerated from the export, and reanalyses it, but
    only when the new file adds data the stored one lacks (heart rate and
    cadence, chiefly, which TCX and FIT conversions used to drop) without losing any
    points, so re-running an import never makes an activity worse. The
    title, notes, tags, type, virtual flag and split fields stay as they
    are. The old GPX is returned for the caller to delete after committing."""
    if hashlib.sha256(gpx_bytes).hexdigest() == activity.gpx_sha256:
        return StravaInsertOutcome(status="skipped", reason="Already up to date")
    new_track = parse_gpx(gpx_bytes)
    try:
        old_counts = _point_data_counts(parse_gpx(_blob_store().get(activity.gpx_blob_key)))
    except (GpxParseError, OSError):
        old_counts = None  # the stored file is missing or broken: anything is better
    new_counts = _point_data_counts(new_track)
    if old_counts is not None and not (
        new_counts[0] >= old_counts[0]
        and any(new > old for new, old in zip(new_counts[1:], old_counts[1:], strict=True))
    ):
        return StravaInsertOutcome(status="skipped", reason="No new data")

    old_blob_key = activity.gpx_blob_key
    blob_store = _blob_store()
    activity.gpx_blob_key = blob_store.put(activity.user_id, gpx_bytes)
    activity.gpx_sha256 = hashlib.sha256(gpx_bytes).hexdigest()
    activity.gpx_bytes = len(gpx_bytes)
    activity.updated_at = datetime.now(UTC)
    try:
        analyses = SqlAlchemyActivityAnalysisRepository(session)
        old_analysis = analyses.get_by_activity_id(activity.id)
        if old_analysis is not None:
            analyses.delete(old_analysis)
            # No relationship() to order the delete before the insert of a
            # row with the same primary key (see delete_activity).
            session.flush()
        analysis = _build_analysis(
            activity.id, new_track, parse_split_plan(gpx_bytes), activity.activity_type
        )
        analyses.add(analysis)
        session.flush()
        replace_best_efforts(session, activity.id, analysis.result)
    except Exception:
        # The row's transaction rolls back to the old GPX, so the new file
        # would be orphaned.
        blob_store.delete(activity.gpx_blob_key)
        raise
    return StravaInsertOutcome(status="updated", replaced_blob_key=old_blob_key)


@router.post("", response_model=ActivityOut, status_code=201)
def upload_activity(
    request: Request,
    user: CurrentUser,
    device_name: CurrentDeviceName,
    session: Annotated[Session, Depends(db_session)],
    response: Response,
    summary: Annotated[str, Form()],
    gpx: Annotated[UploadFile, File()],
) -> ActivityOut:
    if len(summary.encode()) > SUMMARY_MAX_BYTES:
        raise api_error(
            400, "invalid_summary", f"summary exceeds the {SUMMARY_MAX_BYTES}-byte limit"
        )
    try:
        summary_model = ActivitySummary.model_validate_json(summary)
    except ValidationError as exc:
        raise api_error(400, "invalid_summary", str(exc)) from exc

    settings = get_settings()
    gpx_bytes = gpx.file.read(settings.max_gpx_bytes + 1)
    if len(gpx_bytes) > settings.max_gpx_bytes:
        raise api_error(
            413, "gpx_too_large", f"GPX file exceeds the {settings.max_gpx_bytes}-byte limit"
        )

    new_activity = _NewActivity(
        client_activity_id=summary_model.client_activity_id,
        activity_type=summary_model.activity_type,
        started_at=summary_model.started_at,
        ended_at=summary_model.ended_at,
        client_summary=known_summary_fields(json.loads(summary)),
        source_platform=summary_model.source.platform,
        source_app_version=summary_model.source.app_version,
        device_name=device_name,
    )
    recovered = SqlAlchemyActivityRepository(session).get_by_client_activity_id(
        user.id, summary_model.client_activity_id
    )
    if recovered is not None and recovered.recovered_from_live:
        replaced_analysis, old_blob_key = _replace_recovered_activity(
            session, recovered, new_activity, gpx_bytes
        )
        # Committed before the old blob goes, same ordering as delete_activity:
        # an orphaned blob is harmless, a row pointing at a deleted one isn't.
        session.commit()
        _blob_store().delete(old_blob_key)
        log_audit_event(
            "activity.replaced_recovered",
            actor_id=user.id,
            target_id=recovered.id,
            client_ip=request.client.host if request.client else "unknown",
        )
        response.status_code = 200
        return _activity_out(recovered, replaced_analysis)

    activity, analysis, created = _insert_activity_with_gpx(
        session,
        user.id,
        new_activity,
        gpx_bytes,
    )
    # The phone's live session for this activity (issue #130), if any, is now
    # finished and points at the real activity; its points are dropped. Runs
    # on a retried upload too, so a link missed by an interrupted request
    # still happens. Idempotent.
    SqlAlchemyLiveSessionRepository(session).link_to_activity(
        user.id, summary_model.client_activity_id, activity.id
    )
    if not created:
        response.status_code = 200
    return _activity_out(activity, analysis)


@router.get("/{activity_id}", response_model=ActivityOut)
def get_activity(
    activity_id: str, user: CurrentUser, session: Annotated[Session, Depends(db_session)]
) -> ActivityOut:
    activity = SqlAlchemyActivityRepository(session).get_by_id_for_user(user.id, activity_id)
    if activity is None:
        raise api_error(404, "not_found", "Activity not found")
    analysis = SqlAlchemyActivityAnalysisRepository(session).get_by_activity_id(activity.id)
    return _activity_out(activity, analysis)


@router.patch("/{activity_id}", response_model=ActivityOut)
def patch_activity(
    activity_id: str,
    body: ActivityPatchRequest,
    user: CurrentUser,
    session: Annotated[Session, Depends(db_session)],
) -> ActivityOut:
    activity = SqlAlchemyActivityRepository(session).get_by_id_for_user(user.id, activity_id)
    if activity is None:
        raise api_error(404, "not_found", "Activity not found")
    if body.title is not None:
        activity.title = body.title
    if body.notes is not None:
        activity.notes = body.notes
    if body.device_name is not None:
        activity.device_name = body.device_name
    activity.updated_at = datetime.now(UTC)
    analysis = SqlAlchemyActivityAnalysisRepository(session).get_by_activity_id(activity.id)
    return _activity_out(activity, analysis)


@router.delete("/{activity_id}", status_code=204)
def delete_activity(
    activity_id: str,
    request: Request,
    user: CurrentUser,
    session: Annotated[Session, Depends(db_session)],
) -> None:
    activities = SqlAlchemyActivityRepository(session)
    activity = activities.get_by_id_for_user(user.id, activity_id)
    if activity is None:
        raise api_error(404, "not_found", "Activity not found")

    analysis = SqlAlchemyActivityAnalysisRepository(session).get_by_activity_id(activity.id)
    if analysis is not None:
        SqlAlchemyActivityAnalysisRepository(session).delete(analysis)
        # Without a configured relationship(), SQLAlchemy's unit-of-work has
        # no FK dependency graph between Activity and ActivityAnalysis, so it
        # can't be trusted to order two session.delete() calls correctly on
        # flush — flushing the analysis delete now guarantees it happens first.
        session.flush()

    # Activity.tags IS a relationship(secondary=...), so SQLAlchemy does
    # delete the activity_tags association rows automatically on activity
    # delete — clearing explicitly here is defensive/explicit rather than
    # strictly required, matching this file's general style of not relying
    # on implicit ORM cascade ordering for anything security/data-integrity
    # relevant.
    activity.tags.clear()
    delete_activity_dependents(session, activity.id)
    session.flush()

    blob_key = activity.gpx_blob_key
    activity_id_for_audit = activity.id
    activities.delete(activity)
    # Commit explicitly here rather than relying on db_session's post-return
    # commit — a Starlette BackgroundTask runs as part of sending the
    # response, which happens *before* db_session's dependency cleanup
    # (and therefore before its commit), so a background-task delete would
    # race an uncommitted transaction. Committing now, then deleting the
    # blob synchronously, guarantees the row is durable first: if the commit
    # fails, the exception propagates and the blob is correctly left in
    # place (orphan-with-no-row is safe; row-with-no-blob is not).
    session.commit()
    log_audit_event(
        "activity.deleted",
        actor_id=user.id,
        target_id=activity_id_for_audit,
        client_ip=request.client.host if request.client else "unknown",
    )
    _blob_store().delete(blob_key)


@router.get("/{activity_id}/gpx")
def download_gpx(
    activity_id: str, user: CurrentUser, session: Annotated[Session, Depends(db_session)]
) -> Response:
    activity = SqlAlchemyActivityRepository(session).get_by_id_for_user(user.id, activity_id)
    if activity is None:
        raise api_error(404, "not_found", "Activity not found")
    data = _blob_store().get(activity.gpx_blob_key)
    filename = f"{activity.started_at.date().isoformat()}.gpx"
    return Response(
        content=data,
        media_type="application/gpx+xml",
        headers={"Content-Disposition": f'attachment; filename="{filename}"'},
    )


@router.get("/{activity_id}/analysis", response_model=AnalysisOut)
def get_analysis(
    activity_id: str,
    user: CurrentUser,
    session: Annotated[Session, Depends(db_session)],
    response: Response,
    split_type: Annotated[str | None, Query(pattern="^(distance_km|distance_mi|time_min)$")] = None,
    split_value: Annotated[int | None, Query(ge=1, le=1000)] = None,
) -> AnalysisOut:
    activity = SqlAlchemyActivityRepository(session).get_by_id_for_user(user.id, activity_id)
    if activity is None:
        raise api_error(404, "not_found", "Activity not found")

    if (split_type is None) != (split_value is None):
        raise api_error(400, "invalid_split", "split_type and split_value must be given together")

    if split_type is not None and split_value is not None:
        # Always recompute rather than trying to detect "same as stored" —
        # cheap enough, and avoids a bug where cached result predates this
        # feature and has no split_type/split_value to compare against.
        # Mirrors /track's max_points-mismatch precedent: recompute, never
        # write back to ActivityAnalysis.
        data = _blob_store().get(activity.gpx_blob_key)
        try:
            track = parse_gpx(data)
        except GpxParseError as exc:
            raise api_error(400, "invalid_gpx", str(exc)) from exc
        stored = SqlAlchemyActivityAnalysisRepository(session).get_by_activity_id(activity.id)
        corrected, terrain = terrain_correct(track, stored.result if stored else None)
        result = AnalyzerV1().analyze(
            corrected,
            split_type,
            split_value,
            activity_type=activity.activity_type,
            terrain=terrain,
        )
        return AnalysisOut(status="done", result=result)

    analysis = SqlAlchemyActivityAnalysisRepository(session).get_by_activity_id(activity.id)
    out = _analysis_out(analysis)
    if out.status != "done":
        response.status_code = 202
    return out


@router.get("/{activity_id}/track", response_model=TrackOut)
def get_track(
    activity_id: str,
    user: CurrentUser,
    session: Annotated[Session, Depends(db_session)],
    max_points: Annotated[int, Query(ge=1, le=20000)] = DEFAULT_MAX_POINTS,
) -> TrackOut:
    activity = SqlAlchemyActivityRepository(session).get_by_id_for_user(user.id, activity_id)
    if activity is None:
        raise api_error(404, "not_found", "Activity not found")
    return track_out(session, activity, max_points=max_points)


def track_out(
    session: Session, activity: Activity, *, max_points: int = DEFAULT_MAX_POINTS
) -> TrackOut:
    """The downsampled map track for an activity the caller has already
    authorized. Shared with the web's read-only shared-activity page (issue
    #130), which has its own visibility check."""
    if max_points == DEFAULT_MAX_POINTS:
        analysis = SqlAlchemyActivityAnalysisRepository(session).get_by_activity_id(activity.id)
        if analysis is not None and analysis.track is not None:
            return TrackOut.model_validate(analysis.track)

    data = _blob_store().get(activity.gpx_blob_key)
    try:
        track = parse_gpx(data)
    except GpxParseError:
        return TrackOut(segments=[])

    return TrackOut.model_validate(sample_track(track, max_points=max_points))


@router.post("/export")
def export_activities(
    body: ExportRequest,
    user: CurrentUser,
    session: Annotated[Session, Depends(db_session)],
) -> Response:
    try:
        archive_bytes = export_activities_archive(
            session, _blob_store(), user.id, body.activity_ids
        )
    except ActivityNotFoundError as exc:
        raise api_error(404, "not_found", str(exc)) from exc

    filename = f"simple-activity-tracker-export-{datetime.now(UTC).strftime('%Y%m%dT%H%M%SZ')}.zip"
    return Response(
        content=archive_bytes,
        media_type="application/zip",
        headers={"Content-Disposition": f'attachment; filename="{filename}"'},
    )


@router.post("/import", response_model=ImportResult)
def import_activities(
    request: Request,
    user: CurrentUser,
    session: Annotated[Session, Depends(db_session)],
    archive: Annotated[UploadFile, File()],
) -> ImportResult:
    settings = get_settings()
    data = archive.file.read(settings.max_import_bytes + 1)
    if len(data) > settings.max_import_bytes:
        raise api_error(
            413, "archive_too_large", f"Archive exceeds the {settings.max_import_bytes}-byte limit"
        )

    try:
        manifest, zip_archive = read_import_archive(data, settings.max_import_bytes)
    except ImportArchiveError as exc:
        raise api_error(400, "invalid_archive", str(exc)) from exc

    with zip_archive:
        summary = run_import(
            session,
            user.id,
            manifest,
            zip_archive,
            settings.max_gpx_bytes,
            _insert_from_manifest_entry,
        )

    if summary.imported:
        log_audit_event(
            "activity.imported",
            actor_id=user.id,
            client_ip=request.client.host if request.client else "unknown",
            count=str(summary.imported),
        )

    return ImportResult(
        imported=summary.imported,
        skipped=summary.skipped,
        failed=summary.failed,
        items=summary.items,
    )


@router.post("/import/strava", response_model=StravaImportJobCreated, status_code=202)
def import_strava(
    request: Request,
    user: CurrentUser,
    background_tasks: BackgroundTasks,
    archive: Annotated[UploadFile, File()],
    update_existing: Annotated[bool, Form()] = False,
) -> StravaImportJobCreated:
    """API equivalent of app/web/activities.py's import_strava — see
    app/activity_import_strava.py for the CSV-matching/format-conversion
    logic shared by both. The upfront validation (size check,
    read_strava_export_archive, parse_activities_csv) is fast/cheap and
    stays synchronous so a malformed upload still 400/413s immediately.
    Once validated, the actual per-row import is handed to a BackgroundTask
    (app/activity_import_jobs.py) the same way the web route already does,
    rather than running inline on this request — a real export runs to
    hundreds of activities and would otherwise blow past nginx's
    proxy_read_timeout (see deploy/standalone-tls/nginx.conf) for API
    clients exactly as it used to for the browser. No db_session dependency
    here — the import doesn't touch the DB until the background task runs,
    well after this request's session would already be closed. Poll
    GET .../import/strava/{job_id}/status for progress and the final
    ImportResult.

    update_existing (API level 5, issue #244): also refresh activities
    already imported from this export when the file now carries data the
    stored one lacks, such as heart rate; see _update_from_strava_row."""
    settings = get_settings()
    data = archive.file.read(settings.max_strava_import_bytes + 1)
    if len(data) > settings.max_strava_import_bytes:
        raise api_error(
            413,
            "archive_too_large",
            f"Archive exceeds the {settings.max_strava_import_bytes}-byte limit. "
            "Your Strava export only needs to keep activities.csv and the "
            "activities/ folder for this import.",
        )

    try:
        zip_archive = read_strava_export_archive(data, settings.max_strava_import_bytes)
    except StravaImportError as exc:
        raise api_error(400, "invalid_archive", str(exc)) from exc

    try:
        csv_rows = parse_activities_csv(zip_archive.read("activities.csv"))
    except StravaImportError as exc:
        zip_archive.close()
        raise api_error(400, "invalid_archive", str(exc)) from exc

    job = create_job(user.id, total=len(csv_rows))
    background_tasks.add_task(
        run_strava_import_job,
        job.id,
        user.id,
        request.client.host if request.client else "unknown",
        csv_rows,
        zip_archive,
        update_existing,
    )

    return StravaImportJobCreated(job_id=job.id, total=job.total)


@router.get("/import/strava/{job_id}/status", response_model=StravaImportJobStatus)
def import_strava_status(job_id: str, user: CurrentUser) -> StravaImportJobStatus:
    """API equivalent of app/web/activities.py's import_strava_status —
    polled by clients while a background import (see import_strava above) is
    running."""
    job = get_job(job_id)
    if job is None or job.user_id != user.id:
        # Same "unknown/expired job" treatment as the web route: not the
        # requesting user's own job (or a since-evicted/restarted-process
        # one) is indistinguishable from "never existed" to this caller.
        raise api_error(404, "job_not_found", "This import job could not be found.")

    if job.status in ("pending", "running"):
        return StravaImportJobStatus(status=job.status, processed=job.processed, total=job.total)

    if job.status == "error":
        return StravaImportJobStatus(
            status="error", processed=job.processed, total=job.total, error=job.error
        )

    summary = job.summary
    if summary is None:  # pragma: no cover - defensive, mark_done always sets both together
        raise api_error(500, "inconsistent_job_state", "This import job finished unexpectedly.")
    return StravaImportJobStatus(
        status="done",
        processed=job.processed,
        total=job.total,
        result=ImportResult(
            imported=summary.imported,
            updated=summary.updated,
            skipped=summary.skipped,
            failed=summary.failed,
            items=summary.items,
        ),
    )


@router.post("/{activity_id}/tags", response_model=ActivityOut, status_code=201)
def add_tag(
    activity_id: str,
    user: CurrentUser,
    session: Annotated[Session, Depends(db_session)],
    body: AddTagRequest,
) -> ActivityOut:
    activity = SqlAlchemyActivityRepository(session).get_by_id_for_user(user.id, activity_id)
    if activity is None:
        raise api_error(404, "not_found", "Activity not found")
    try:
        name = validate_tag_name(body.name)
    except ValidationFailedError as exc:
        raise api_error(400, "invalid_tag_name", str(exc)) from exc

    tag = SqlAlchemyTagRepository(session).get_or_create(user.id, name)
    if tag not in activity.tags:
        activity.tags.append(tag)
    activity.updated_at = datetime.now(UTC)
    analysis = SqlAlchemyActivityAnalysisRepository(session).get_by_activity_id(activity.id)
    return _activity_out(activity, analysis)


@router.delete("/{activity_id}/tags/{tag_id}", response_model=ActivityOut)
def remove_tag(
    activity_id: str,
    tag_id: str,
    user: CurrentUser,
    session: Annotated[Session, Depends(db_session)],
) -> ActivityOut:
    activity = SqlAlchemyActivityRepository(session).get_by_id_for_user(user.id, activity_id)
    if activity is None:
        raise api_error(404, "not_found", "Activity not found")
    activity.tags = [t for t in activity.tags if t.id != tag_id]
    activity.updated_at = datetime.now(UTC)
    analysis = SqlAlchemyActivityAnalysisRepository(session).get_by_activity_id(activity.id)
    return _activity_out(activity, analysis)
