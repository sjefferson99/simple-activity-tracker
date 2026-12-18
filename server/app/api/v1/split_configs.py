"""Saved split configs (issue #126): named, reusable split plans a user can
build on the web editor or on the phone, list/select on the phone, and edit
from either side. See docs/SPLIT-CONFIGS-PLAN.md §3.

Issue #143 (docs/SPLIT-LIBRARY-PLAN.md, API level 4) adds folders, read-only
templates synced from split repos (listed alongside own configs, refused by
PATCH/DELETE), and import/export.

Issue #298 (API level 12) makes templates editable in place: a
customisation saved on top of the repo's original through
/{id}/customisation, plus /{id}/copy. PATCH/DELETE still refuse a template,
so older apps keep seeing them as load-only.

Unlike Activity.split_plan (a per-activity snapshot taken at upload time,
never referencing a SplitConfig row — see app/models/activity.py), rows here
are the user's own curated, editable library. No pagination (§1 of the plan
doc — a small, manually curated list, same reasoning as /api/v1/me/devices).
"""

import json
import re
from collections.abc import Mapping
from datetime import UTC, datetime
from typing import Annotated, Any

from fastapi import APIRouter, BackgroundTasks, Body, Depends, Query, Request, Response
from sqlalchemy.exc import IntegrityError
from sqlalchemy.orm import Session

from app.api.v1.errors import api_error
from app.api.v1.schemas import (
    SplitConfigCopyRequest,
    SplitConfigCreateRequest,
    SplitConfigCustomiseRequest,
    SplitConfigImportResponse,
    SplitConfigListResponse,
    SplitConfigOut,
    SplitConfigPatchRequest,
    SplitConfigSourceRef,
    SplitPlanIn,
    split_plan_in_to_json,
)
from app.auth.current_user import CurrentUser
from app.auth.rate_limit import account_action_rate_limiter, run_plan_rate_limiter
from app.deps import db_session
from app.models.split_config import SplitConfig
from app.paces import core_paces_of, resolve_plan
from app.repositories.split_configs import SqlAlchemySplitConfigRepository
from app.split_library import files, library
from app.training_plans.refs import release_run_plan

router = APIRouter(prefix="/api/v1/split-configs", tags=["split-configs"])

# Plenty for 500 configs; keeps a single request from being a memory hog.
MAX_IMPORT_BYTES = 2 * 1024 * 1024


def _client_ip(request: Request) -> str:
    return request.client.host if request.client else "unknown"


def _plan_to_json(plan: SplitPlanIn) -> dict[str, object]:
    return split_plan_in_to_json(plan)


def config_out(visible: library.VisibleConfig, core: Mapping[str, float | None]) -> SplitConfigOut:
    """`core` is the reading user's core paces (issue #277): every pace name
    in the plan gets its number filled in for them, so an app that only
    reads numbers still gets the targets."""
    config = visible.config
    return SplitConfigOut(
        id=config.id,
        name=config.effective_name,
        plan=SplitPlanIn.model_validate(resolve_plan(config.effective_plan, core)),
        created_at=config.created_at,
        updated_at=config.updated_at,
        uid=config.uid,
        folder=config.folder,
        folder_name=visible.folder_name,
        read_only=config.read_only,
        source=(
            SplitConfigSourceRef(id=visible.source.id, name=visible.source.name)
            if visible.source is not None
            else None
        ),
        customisable=config.is_template,
        modified=config.modified,
        original_updated=config.original_updated,
        original_name=config.name if config.modified else None,
        template_note=config.template_note,
    )


def _own_out(config: SplitConfig, user: object) -> SplitConfigOut:
    return config_out(
        library.VisibleConfig(config=config, folder_name=config.folder, source=None),
        core_paces_of(user),
    )


def _require_import_rate_limit(request: Request) -> None:
    if not account_action_rate_limiter.allow(f"ip:{_client_ip(request)}"):
        raise api_error(429, "rate_limited", "Too many attempts. Try again shortly.")


def _require_run_plan_rate_limit(user_id: str) -> None:
    """Issue #330: saving, deleting and resetting run plans has its own
    per-user budget, not the tight per-IP one for register/password."""
    if not run_plan_rate_limiter.allow(f"user:{user_id}"):
        raise api_error(429, "rate_limited", "Too many changes. Try again shortly.")


def _read_only_error() -> Exception:
    return api_error(
        403,
        "read_only",
        "This run plan is a template from a repo and can't be changed. Copy it to make your own.",
    )


def _template_name_error(name: str) -> Exception:
    """A create whose name a modified template already has (issue #298, T9).
    Not a 409: overwrite only ever replaces own configs, so retrying with
    overwrite=true couldn't help."""
    return api_error(
        422,
        "name_taken",
        f"A run plan named '{name}' already exists (a modified template). Choose another name.",
    )


def schedule_due_syncs(session: Session, user_id: str, background_tasks: BackgroundTasks) -> None:
    """Subscribes the user to the default repo on first use, and re-syncs any
    stale source after the response. Commits first: a BackgroundTask runs
    before the db_session dependency's own commit (CLAUDE.md gotcha)."""
    library.ensure_default_source(session, user_id)
    due = library.due_source_ids(session, user_id)
    session.commit()
    if due:
        background_tasks.add_task(library.sync_in_background, due)


@router.get("", response_model=SplitConfigListResponse)
def list_split_configs(
    user: CurrentUser,
    session: Annotated[Session, Depends(db_session)],
    background_tasks: BackgroundTasks,
) -> SplitConfigListResponse:
    """Own configs plus templates from enabled folders of enabled sources,
    sorted by name. Older apps see templates as ordinary configs they can
    load, which is what hiding a folder controls (docs/SPLIT-LIBRARY-PLAN.md L7)."""
    schedule_due_syncs(session, user.id, background_tasks)
    core = core_paces_of(user)
    return SplitConfigListResponse(
        configs=[config_out(v, core) for v in library.list_visible(session, user.id)]
    )


_SAFE_FILENAME_RE = re.compile(r"[^A-Za-z0-9._-]+")


def export_filename(stem: str) -> str:
    cleaned = _SAFE_FILENAME_RE.sub("-", stem).strip("-.")[:80]
    return f"{cleaned or 'split-configs'}.json"


def build_export(
    session: Session, user_id: str, *, folder: str | None, ids: list[str]
) -> tuple[dict[str, object], str] | None:
    """(document, filename) for an export, or None if an id isn't found.
    One id → a single-config file (the format a template repo uses).
    Otherwise a bundle of the named configs, or of every own config (in
    `folder` when given)."""
    if ids:
        chosen = []
        for config_id in ids:
            visible = library.visible_config(session, user_id, config_id)
            if visible is None:
                return None
            chosen.append(visible)
        if len(chosen) == 1:
            return files.one_document(chosen[0].config), export_filename(chosen[0].config.name)
        return (
            files.bundle_document([(v.config, v.folder_name) for v in chosen]),
            export_filename("split-configs"),
        )
    own = SqlAlchemySplitConfigRepository(session).list_for_user(user_id)
    if folder is not None:
        own = [c for c in own if (c.folder or "") == folder]
        stem = f"split-configs-{folder}" if folder else "split-configs"
        return files.bundle_document([(c, c.folder) for c in own]), export_filename(stem)
    # Everything: modified templates count as custom configs too (issue
    # #298, T6), filed under their folder's name.
    entries: list[tuple[SplitConfig, str | None]] = [(c, c.folder) for c in own]
    for config in library.modified_templates(session, user_id):
        visible = library.visible_config(session, user_id, config.id)
        entries.append((config, visible.folder_name if visible else None))
    return files.bundle_document(entries), export_filename("split-configs")


def export_response(document: dict[str, object], filename: str) -> Response:
    return Response(
        content=json.dumps(document, indent=2, ensure_ascii=False),
        media_type="application/json",
        headers={"Content-Disposition": f'attachment; filename="{filename}"'},
    )


@router.get(
    "/export",
    responses={200: {"content": {"application/json": {}}, "description": "Run plan file"}},
)
def export_split_configs(
    user: CurrentUser,
    session: Annotated[Session, Depends(db_session)],
    folder: Annotated[str | None, Query(max_length=200)] = None,
    config_id: Annotated[list[str] | None, Query(alias="id", max_length=500)] = None,
) -> Response:
    """Issue #143: a file to back up, move to another server or share. With
    one `id`, a single-config file (templates included); with several, a
    bundle of those; otherwise every own config, or those in `folder`."""
    built = build_export(session, user.id, folder=folder, ids=config_id or [])
    if built is None:
        raise api_error(404, "not_found", "Run plan not found")
    return export_response(*built)


def run_import(session: Session, user_id: str, raw: bytes | object) -> SplitConfigImportResponse:
    try:
        parsed, errors = files.parse_document(raw)
    except files.DocumentError as exc:
        raise api_error(422, "invalid_file", f"Couldn't import: {exc}") from exc
    result = library.import_configs(session, user_id, parsed)
    return SplitConfigImportResponse(
        created=result.created,
        updated=result.updated,
        renamed=result.renamed,
        errors=errors,
    )


@router.post("/import", response_model=SplitConfigImportResponse)
def import_split_configs(
    request: Request,
    user: CurrentUser,
    session: Annotated[Session, Depends(db_session)],
    document: Annotated[dict[str, Any], Body()],
) -> SplitConfigImportResponse:
    """Issue #143: imports an exported file (a bundle or a single config)
    into the caller's own configs. A config whose uid is already there is
    replaced; a new one whose name is taken is renamed "Name (2)"."""
    _require_import_rate_limit(request)
    content_length = request.headers.get("content-length")
    if content_length and content_length.isdigit() and int(content_length) > MAX_IMPORT_BYTES:
        raise api_error(413, "too_large", "That file is too large to import")
    return run_import(session, user.id, document)


@router.get("/{config_id}", response_model=SplitConfigOut)
def get_split_config(
    config_id: str, user: CurrentUser, session: Annotated[Session, Depends(db_session)]
) -> SplitConfigOut:
    visible = library.visible_config(session, user.id, config_id)
    if visible is None:
        raise api_error(404, "not_found", "Run plan not found")
    return config_out(visible, core_paces_of(user))


@router.post("", response_model=SplitConfigOut)
def create_split_config(
    body: SplitConfigCreateRequest,
    request: Request,
    user: CurrentUser,
    session: Annotated[Session, Depends(db_session)],
) -> SplitConfigOut:
    """Creates a new config, or — with overwrite=true — replaces an existing
    same-named one in place (same id, bumped updated_at). Without
    overwrite=true, a name collision is a 409 so the caller can ask the user
    to confirm and retry (see docs/SPLIT-CONFIGS-PLAN.md §3/§5.4). Only own
    configs are ever matched: a template's name is free to reuse."""
    _require_run_plan_rate_limit(user.id)
    repo = SqlAlchemySplitConfigRepository(session)
    folder_given = "folder" in body.model_fields_set

    if (
        repo.get_by_name_for_user(user.id, body.name) is None
        and library.modified_template_named(session, user.id, body.name) is not None
    ):
        raise _template_name_error(body.name)

    if body.overwrite:
        existing = repo.get_by_name_for_user(user.id, body.name)
        if existing is not None:
            existing.plan = _plan_to_json(body.plan)
            if folder_given:
                existing.folder = body.folder
            existing.updated_at = datetime.now(UTC)
            session.flush()
            return _own_out(existing, user)

    now = datetime.now(UTC)
    config = SplitConfig(
        user_id=user.id,
        name=body.name,
        plan=_plan_to_json(body.plan),
        folder=body.folder,
        created_at=now,
        updated_at=now,
    )
    repo.add(config)
    try:
        with session.begin_nested():
            session.flush()
    except IntegrityError as exc:
        # Same begin_nested()/IntegrityError dance as the activity upload
        # race in app/api/v1/activities.py — the Session is left in a
        # "rollback required" state after a caught IntegrityError until this
        # runs, or the very next statement raises PendingRollbackError
        # instead of the error we actually want to report.
        session.rollback()
        raise api_error(
            409,
            "name_conflict",
            f"A run plan named '{body.name}' already exists. Retry with overwrite=true "
            "to replace it.",
        ) from exc
    return _own_out(config, user)


@router.patch("/{config_id}", response_model=SplitConfigOut)
def patch_split_config(
    config_id: str,
    body: SplitConfigPatchRequest,
    request: Request,
    user: CurrentUser,
    session: Annotated[Session, Depends(db_session)],
) -> SplitConfigOut:
    _require_run_plan_rate_limit(user.id)
    repo = SqlAlchemySplitConfigRepository(session)
    config = repo.get_for_user(user.id, config_id)
    if config is None:
        raise api_error(404, "not_found", "Run plan not found")
    if config.read_only:
        raise _read_only_error()

    if body.name is not None and body.name != config.name:
        if body.name in library.taken_names(session, user.id, exclude_id=config.id):
            raise api_error(409, "name_conflict", f"A run plan named '{body.name}' already exists.")
        config.name = body.name
    if body.plan is not None:
        config.plan = _plan_to_json(body.plan)
    if "folder" in body.model_fields_set:
        config.folder = files.clean_folder(body.folder)
    config.updated_at = datetime.now(UTC)
    session.flush()
    return _own_out(config, user)


@router.delete("/{config_id}", status_code=204)
def delete_split_config(
    config_id: str,
    request: Request,
    user: CurrentUser,
    session: Annotated[Session, Depends(db_session)],
) -> None:
    _require_run_plan_rate_limit(user.id)
    repo = SqlAlchemySplitConfigRepository(session)
    config = repo.get_for_user(user.id, config_id)
    if config is None:
        raise api_error(404, "not_found", "Run plan not found")
    if config.read_only:
        raise _read_only_error()
    # Training plan steps using it show "run plan missing" (issue #311, T3).
    release_run_plan(session, config.id)
    repo.delete(config)


def _template_for(session: Session, user_id: str, config_id: str) -> library.VisibleConfig:
    visible = library.visible_config(session, user_id, config_id)
    if visible is None:
        raise api_error(404, "not_found", "Run plan not found")
    if not visible.config.is_template:
        raise api_error(
            409, "not_template", "Only a template has a customisation. Use PATCH to change it."
        )
    return visible


@router.patch("/{config_id}/customisation", response_model=SplitConfigOut)
def customise_split_config(
    config_id: str,
    body: SplitConfigCustomiseRequest,
    request: Request,
    user: CurrentUser,
    session: Annotated[Session, Depends(db_session)],
) -> SplitConfigOut:
    """Issue #298: saves the caller's name and plan on top of a template,
    which keeps its repo original (sync goes on updating it). Omitted fields
    keep their current values. Saving exactly the original drops the
    customisation. A name another of the caller's configs has is a 409."""
    _require_run_plan_rate_limit(user.id)
    visible = _template_for(session, user.id, config_id)
    config = visible.config
    name = body.name if body.name is not None else config.effective_name
    plan = _plan_to_json(body.plan) if body.plan is not None else config.effective_plan
    try:
        library.customise_template(session, config, name=name, plan=plan)
    except library.NameTakenError as exc:
        raise api_error(409, "name_conflict", str(exc)) from exc
    session.flush()
    return config_out(visible, core_paces_of(user))


@router.delete("/{config_id}/customisation", response_model=SplitConfigOut)
def reset_split_config(
    config_id: str,
    request: Request,
    user: CurrentUser,
    session: Annotated[Session, Depends(db_session)],
) -> SplitConfigOut:
    """Issue #298: drops a template's customisation, back to the repo's
    original. Fine on one that isn't modified."""
    _require_run_plan_rate_limit(user.id)
    visible = _template_for(session, user.id, config_id)
    library.reset_template(visible.config)
    session.flush()
    return config_out(visible, core_paces_of(user))


@router.post("/{config_id}/copy", response_model=SplitConfigOut, status_code=201)
def copy_split_config(
    config_id: str,
    request: Request,
    user: CurrentUser,
    session: Annotated[Session, Depends(db_session)],
    body: Annotated[SplitConfigCopyRequest | None, Body()] = None,
) -> SplitConfigOut:
    """Issue #298: a new own config in the default folder from a config's
    `current` version (the default) or, for a template, its repo
    `original`. Named after it, with " (copy)" added when that's taken."""
    _require_run_plan_rate_limit(user.id)
    visible = library.visible_config(session, user.id, config_id)
    if visible is None:
        raise api_error(404, "not_found", "Run plan not found")
    version = body.version if body is not None else "current"
    copy = library.copy_config(session, visible.config, original=version == "original")
    return _own_out(copy, user)
