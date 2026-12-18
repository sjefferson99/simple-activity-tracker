"""Training plans on the web (issue #311, docs/TRAINING-PLANS-PLAN.md §3.3):
the list, the editor, a training plan's page (each run of each step ticked
off, assigned an activity or unchecked; start, abandon, previous attempts),
and the "Count toward a training plan" section of an activity's page.

Talks to app.training_plans.service, not to the API. Every mutation is an
htmx request (CSRF: require_htmx_header)."""

from collections.abc import Sequence
from dataclasses import dataclass, field
from typing import Annotated

from fastapi import APIRouter, BackgroundTasks, Depends, Form, Query, Request, Response, UploadFile
from sqlalchemy import select
from sqlalchemy.orm import Session

from app.api.v1.split_configs import export_filename, export_response, schedule_due_syncs
from app.audit import log_audit_event
from app.auth.rate_limit import account_action_rate_limiter
from app.deps import db_session
from app.models.activity import Activity
from app.models.activity_analysis import ActivityAnalysis
from app.models.training_plan import (
    ATTEMPT_ACTIVE,
    TrainingPlan,
    TrainingPlanAttempt,
    TrainingPlanCompletion,
    TrainingPlanStep,
)
from app.models.user import User
from app.paces import core_paces_of
from app.split_library import library
from app.split_library.files import DocumentError
from app.training_plans import files, service, tolerance
from app.training_plans import library as training_plan_library
from app.training_plans.service import STEP_REPEATS_MAX, StepInput, TrainingPlanError
from app.web.deps import WebUser, require_htmx_header
from app.web.templating import templates

router = APIRouter(tags=["web"], include_in_schema=False)

DbSession = Annotated[Session, Depends(db_session)]

# Activities offered when assigning one to a run.
RECENT_ACTIVITIES = 30
# As for a run plan import.
_MAX_IMPORT_BYTES = 2 * 1024 * 1024


def _client_ip(request: Request) -> str:
    return request.client.host if request.client else "unknown"


# --- views ---------------------------------------------------------------------


@dataclass
class TickView:
    completion: TrainingPlanCompletion
    activity: Activity | None
    counted: bool
    message: str

    @property
    def warning(self) -> bool:
        return self.counted and self.completion.tolerance == "too_short"


@dataclass
class RunView:
    number: int
    ticks: list[TickView]
    is_next: bool = False

    @property
    def done(self) -> bool:
        return bool(self.ticks)


@dataclass
class StepView:
    step: TrainingPlanStep
    number: int
    title: str
    run_plan_name: str
    run_plan_status: str
    run_plan_id: str | None
    run_plan_summary_plan: dict[str, object] | None
    runs: list[RunView] = field(default_factory=list)
    # Ticks on runs past a lowered repeat count.
    beyond: list[TickView] = field(default_factory=list)
    is_next: bool = False

    @property
    def done_count(self) -> int:
        return sum(1 for r in self.runs if r.done)

    @property
    def done(self) -> bool:
        return bool(self.runs) and all(r.done for r in self.runs)


def _activities_by_id(session: Session, ids: set[str]) -> dict[str, Activity]:
    if not ids:
        return {}
    rows = session.execute(select(Activity).where(Activity.id.in_(ids))).scalars()
    return {a.id: a for a in rows}


def _tick_views(
    session: Session, completions: Sequence[TrainingPlanCompletion], counted: set[str]
) -> list[TickView]:
    activities = _activities_by_id(session, {c.activity_id for c in completions if c.activity_id})
    return [
        TickView(
            completion=c,
            activity=activities.get(c.activity_id) if c.activity_id else None,
            counted=c.id in counted,
            message=tolerance.describe(c.tolerance, c.tolerance_detail),
        )
        for c in completions
    ]


def _step_views(
    session: Session,
    user_id: str,
    steps: list[TrainingPlanStep],
    progress: service.AttemptProgress | None,
) -> list[StepView]:
    refs = service.run_plan_refs(session, user_id, steps)
    counted = progress.counted_ids() if progress else set()
    next_step = progress.next_step if progress else None
    next_repeat = progress.next_repeat if progress else None
    views = []
    for number, step in enumerate(steps, start=1):
        ref = refs[step.id]
        config = ref.config
        step_progress = progress.step(step.id) if progress else None
        is_next = next_step is not None and next_step.id == step.id
        if step_progress is not None:
            runs = [
                RunView(
                    number=run.number,
                    ticks=_tick_views(session, run.completions, counted),
                    is_next=is_next and run.number == next_repeat,
                )
                for run in step_progress.runs
            ]
            beyond = _tick_views(session, step_progress.beyond, counted)
        else:
            runs = [RunView(number=n, ticks=[]) for n in range(1, step.repeats + 1)]
            beyond = []
        views.append(
            StepView(
                step=step,
                number=number,
                title=step.label or f"Step {number}",
                run_plan_name=config.effective_name if config else "Run plan missing",
                run_plan_status=ref.status,
                run_plan_id=config.id if config else None,
                run_plan_summary_plan=config.effective_plan if config else None,
                runs=runs,
                beyond=beyond,
                is_next=is_next,
            )
        )
    return views


@dataclass
class PlanSummary:
    plan: TrainingPlan
    steps: int
    attempt: TrainingPlanAttempt | None
    template: service.TemplateInfo | None = None
    done: int = 0
    total: int = 0
    warnings: int = 0
    next_title: str = ""


@dataclass
class TemplateGroup:
    """One library folder's template training plans (#313)."""

    folder_name: str
    source_name: str
    plans: list[PlanSummary] = field(default_factory=list)


def _list_context(session: Session, user: User) -> dict[str, object]:
    active: list[PlanSummary] = []
    others: list[PlanSummary] = []
    groups: dict[tuple[str, str], TemplateGroup] = {}
    for plan in service.list_plans(session, user.id):
        steps = service.live_steps(session, plan.id)
        attempt = service.active_attempt(session, plan.id)
        summary = PlanSummary(
            plan=plan,
            steps=len(steps),
            attempt=attempt,
            template=service.template_info(session, plan),
        )
        if attempt is not None:
            progress = service.progress_of(session, attempt, steps)
            summary.done, summary.total = progress.done, progress.total
            summary.warnings = progress.warnings
            nxt, repeat = progress.next_step, progress.next_repeat
            summary.next_title = service.run_title(nxt, steps, repeat) if nxt and repeat else ""
            active.append(summary)
        elif summary.template is not None:
            summary.total = sum(s.repeats for s in steps)
            key = (summary.template.source.name, summary.template.folder_name)
            group = groups.setdefault(key, TemplateGroup(key[1], key[0]))
            group.plans.append(summary)
        elif not plan.is_template:
            summary.total = sum(s.repeats for s in steps)
            others.append(summary)
    return {
        "user": user,
        "active": active,
        "others": others,
        "template_groups": [groups[k] for k in sorted(groups)],
        "has_own": any(not p.plan.is_template for p in active + others),
    }


def _plan_context(
    session: Session, user: User, plan: TrainingPlan, attempt_id: str | None = None
) -> dict[str, object]:
    steps = service.live_steps(session, plan.id)
    active = service.active_attempt(session, plan.id)
    attempts = service.attempts_of(session, plan.id)
    shown = next((a for a in attempts if a.id == attempt_id), None) if attempt_id else None
    if shown is None:
        shown = active
    progress = service.progress_of(session, shown, steps) if shown else None
    removed_ticks = (
        _tick_views(session, progress.removed, set()) if progress and progress.removed else []
    )
    previous = []
    for attempt in attempts:
        if attempt.status == ATTEMPT_ACTIVE:
            continue
        p = service.progress_of(session, attempt, steps)
        previous.append({"attempt": attempt, "done": p.done, "total": p.total})
    return {
        "user": user,
        "plan": plan,
        "template": service.template_info(session, plan),
        "attempt": shown,
        "active": active,
        "viewing_previous": shown is not None and shown is not active,
        "progress": progress,
        "steps": _step_views(session, user.id, steps, progress),
        "removed_ticks": removed_ticks,
        "previous": previous,
        "core_paces": core_paces_of(user),
        "attempt_count": len(attempts),
    }


def _plan_page(
    request: Request,
    session: Session,
    user: User,
    plan: TrainingPlan,
    *,
    attempt_id: str | None = None,
    error: str | None = None,
    partial: bool = True,
    status_code: int = 200,
) -> Response:
    context = _plan_context(session, user, plan, attempt_id)
    context["error"] = error
    name = "partials/training_plan_attempt.html" if partial else "training_plan.html"
    return templates.TemplateResponse(request, name, context, status_code=status_code)


# --- list ----------------------------------------------------------------------


@router.get("/training-plans")
def training_plans_page(
    request: Request, user: WebUser, session: DbSession, background_tasks: BackgroundTasks
) -> Response:
    """Own plans and the library's template plans (#313). As on the run
    plans page, the first visit syncs the default repo inline so its
    templates show straight away; stale repos re-sync in the background."""
    default = library.ensure_default_source(session, user.id)
    if default is not None and default.enabled and default.last_attempt_at is None:
        library.sync_source(session, default)
    schedule_due_syncs(session, user.id, background_tasks)
    return templates.TemplateResponse(request, "training_plans.html", _list_context(session, user))


@router.get("/training-plans/export")
def export_training_plans(
    user: WebUser,
    session: DbSession,
    plan_id: Annotated[list[str] | None, Query(alias="id", max_length=100)] = None,
) -> Response:
    """A file with the named plans (templates included), or every own plan,
    and the run plans they use (#313)."""
    if plan_id:
        plans = []
        for one in plan_id:
            plan = service.get_plan(session, user.id, one)
            if plan is None:
                return Response(status_code=404)
            plans.append(plan)
        stem = plans[0].name if len(plans) == 1 else "training-plans"
    else:
        plans = [p for p in service.list_plans(session, user.id) if not p.is_template]
        stem = "training-plans"
    document = training_plan_library.export_document(session, user.id, plans)
    return export_response(document, export_filename(stem))


@router.post("/training-plans/import", dependencies=[Depends(require_htmx_header)])
async def import_training_plans(
    request: Request, user: WebUser, session: DbSession, file: UploadFile
) -> Response:
    """Imports an exported training plan file into the user's own plans."""

    def result(context: dict[str, object], status_code: int = 200) -> Response:
        return templates.TemplateResponse(
            request,
            "partials/training_plan_import_result.html",
            {"user": user, **context},
            status_code=status_code,
        )

    if not account_action_rate_limiter.allow(f"ip:{_client_ip(request)}"):
        return result({"error": "Too many attempts, try again shortly"}, 429)
    raw = await file.read(_MAX_IMPORT_BYTES + 1)
    if len(raw) > _MAX_IMPORT_BYTES:
        return result({"error": "That file is too large to import"}, 413)
    try:
        parsed = files.parse_document(raw)
    except DocumentError as exc:
        return result({"error": f"Couldn't import {file.filename or 'that file'}: {exc}"}, 400)
    outcome = training_plan_library.import_document(session, user.id, parsed)
    return result({"outcome": outcome})


@router.delete("/training-plans/{plan_id}", dependencies=[Depends(require_htmx_header)])
def delete_training_plan(
    plan_id: str, request: Request, user: WebUser, session: DbSession
) -> Response:
    plan = service.get_plan(session, user.id, plan_id)
    if plan is None:
        return Response(status_code=404)
    if plan.is_template:
        return Response(status_code=403)
    attempts = service.attempt_count(session, plan.id)
    service.delete_plan(session, plan)
    log_audit_event(
        "training_plan.deleted",
        actor_id=user.id,
        target_id=plan_id,
        client_ip=_client_ip(request),
        attempts=str(attempts),
    )
    return Response(status_code=200, headers={"HX-Redirect": "/training-plans"})


# --- editor --------------------------------------------------------------------


@dataclass
class EditorRow:
    step_id: str
    config_id: str
    repeats: str
    label: str


@dataclass
class RunPlanOption:
    id: str
    name: str


@dataclass
class RunPlanGroup:
    title: str
    options: list[RunPlanOption]


def _run_plan_groups(
    session: Session, user_id: str, rows: Sequence[EditorRow]
) -> list[RunPlanGroup]:
    """The picker, grouped by folder as on the run plans page: own folders,
    then each template folder. A row's run plan that isn't listed (a hidden
    template) gets a "Hidden" group so it stays selected."""
    own: dict[str | None, list[RunPlanOption]] = {}
    templates_by_folder: dict[tuple[str, str], list[RunPlanOption]] = {}
    for visible in library.list_visible(session, user_id):
        option = RunPlanOption(visible.config.id, visible.config.effective_name)
        if visible.source is None:
            own.setdefault(visible.config.folder, []).append(option)
        else:
            key = (visible.source.name, visible.folder_name or "")
            templates_by_folder.setdefault(key, []).append(option)
    groups: list[RunPlanGroup] = []
    if None in own:
        groups.append(RunPlanGroup("My run plans", own.pop(None)))
    for folder in sorted(own, key=lambda f: (f or "").casefold()):
        groups.append(RunPlanGroup(str(folder), own[folder]))
    for (source_name, folder_name), options in sorted(templates_by_folder.items()):
        groups.append(RunPlanGroup(f"{folder_name} ({source_name})", options))
    listed = {o.id for g in groups for o in g.options}
    hidden: list[RunPlanOption] = []
    for row in rows:
        if row.config_id and row.config_id not in listed:
            found = library.visible_config(session, user_id, row.config_id)
            if found is not None:
                hidden.append(
                    RunPlanOption(row.config_id, f"{found.config.effective_name} (hidden)")
                )
                listed.add(row.config_id)
    if hidden:
        groups.append(RunPlanGroup("Hidden", hidden))
    return groups


def _editor_context(
    session: Session,
    user: User,
    *,
    plan_id: str,
    name: str,
    description: str,
    rows: list[EditorRow],
    error: str | None = None,
) -> dict[str, object]:
    return {
        "user": user,
        "plan_id": plan_id,
        "name": name,
        "description": description,
        "rows": rows,
        "groups": _run_plan_groups(session, user.id, rows),
        "repeats_max": STEP_REPEATS_MAX,
        "error": error,
    }


def _rows_from_form(
    step_id: list[str] | None,
    step_config: list[str] | None,
    step_repeats: list[str] | None,
    step_label: list[str] | None,
) -> list[EditorRow]:
    ids = step_id or []
    configs = step_config or []
    repeats = step_repeats or []
    labels = step_label or []
    count = max(len(ids), len(configs), len(repeats), len(labels))

    def at(values: list[str], i: int, default: str = "") -> str:
        return values[i] if i < len(values) else default

    return [
        EditorRow(at(ids, i), at(configs, i), at(repeats, i, "1"), at(labels, i))
        for i in range(count)
    ]


def _new_row(rows: Sequence[EditorRow]) -> EditorRow:
    """A new step picks up the run plan and repeats of the one before, which
    is what most plans do (Week 1 x 3, Week 2 x 3, ...)."""
    if rows:
        last = rows[-1]
        return EditorRow("", last.config_id, last.repeats, "")
    return EditorRow("", "", "1", "")


@router.get("/training-plans/new")
def new_training_plan_page(request: Request, user: WebUser, session: DbSession) -> Response:
    context = _editor_context(
        session, user, plan_id="", name="", description="", rows=[_new_row([])]
    )
    return templates.TemplateResponse(request, "training_plan_form.html", context)


@router.get("/training-plans/{plan_id}/edit")
def edit_training_plan_page(
    plan_id: str, request: Request, user: WebUser, session: DbSession
) -> Response:
    plan = service.get_plan(session, user.id, plan_id)
    if plan is None or plan.is_template:
        # Templates are read-only: their page offers Copy instead.
        return templates.TemplateResponse(
            request, "not_found.html", {"user": user}, status_code=404
        )
    rows = [
        EditorRow(s.id, s.split_config_id or "", str(s.repeats), s.label or "")
        for s in service.live_steps(session, plan.id)
    ]
    context = _editor_context(
        session,
        user,
        plan_id=plan.id,
        name=plan.name,
        description=plan.description or "",
        rows=rows,
    )
    context["has_active"] = service.active_attempt(session, plan.id) is not None
    return templates.TemplateResponse(request, "training_plan_form.html", context)


@router.post("/training-plans/editor/steps", dependencies=[Depends(require_htmx_header)])
def editor_steps(
    request: Request,
    user: WebUser,
    session: DbSession,
    op: Annotated[str, Form()] = "",
    step_id: Annotated[list[str] | None, Form()] = None,
    step_config: Annotated[list[str] | None, Form()] = None,
    step_repeats: Annotated[list[str] | None, Form()] = None,
    step_label: Annotated[list[str] | None, Form()] = None,
) -> Response:
    """Add, remove or move a step: re-renders the step list with every typed
    value kept (nothing is saved until Save)."""
    rows = _rows_from_form(step_id, step_config, step_repeats, step_label)
    action, _, raw_index = op.partition("-")
    index = int(raw_index) if raw_index.isdigit() else -1
    if action == "add":
        rows.append(_new_row(rows))
    elif 0 <= index < len(rows):
        if action == "remove":
            rows.pop(index)
        elif action == "up" and index > 0:
            rows[index - 1], rows[index] = rows[index], rows[index - 1]
        elif action == "down" and index < len(rows) - 1:
            rows[index + 1], rows[index] = rows[index], rows[index + 1]
    context = {
        "rows": rows,
        "groups": _run_plan_groups(session, user.id, rows),
        "repeats_max": STEP_REPEATS_MAX,
    }
    return templates.TemplateResponse(request, "partials/training_plan_steps.html", context)


@router.post("/training-plans", dependencies=[Depends(require_htmx_header)])
def save_training_plan(
    request: Request,
    user: WebUser,
    session: DbSession,
    plan_id: Annotated[str, Form()] = "",
    name: Annotated[str, Form()] = "",
    description: Annotated[str, Form()] = "",
    step_id: Annotated[list[str] | None, Form()] = None,
    step_config: Annotated[list[str] | None, Form()] = None,
    step_repeats: Annotated[list[str] | None, Form()] = None,
    step_label: Annotated[list[str] | None, Form()] = None,
) -> Response:
    """Creates a training plan, or saves one (plan_id set). Errors re-render
    the form with what was typed."""
    rows = _rows_from_form(step_id, step_config, step_repeats, step_label)

    def rerender(error: str, status_code: int) -> Response:
        context = _editor_context(
            session,
            user,
            plan_id=plan_id,
            name=name,
            description=description,
            rows=rows,
            error=error,
        )
        return templates.TemplateResponse(
            request, "partials/training_plan_form_fields.html", context, status_code=status_code
        )

    steps: list[StepInput] = []
    for number, row in enumerate(rows, start=1):
        repeats = row.repeats.strip()
        if not (repeats.isascii() and repeats.isdigit()):
            return rerender(
                f"Step {number}: repeat it between 1 and {STEP_REPEATS_MAX} times.", 400
            )
        steps.append(
            StepInput(
                id=row.step_id or None,
                split_config_id=row.config_id or None,
                repeats=int(repeats),
                label=row.label,
            )
        )
    try:
        if plan_id:
            plan = service.get_plan(session, user.id, plan_id)
            if plan is None:
                return Response(status_code=404)
            if plan.is_template:
                return Response(status_code=403)
            service.update_plan(
                session,
                plan,
                name=name,
                description=description,
                description_given=True,
                steps=steps,
            )
        else:
            plan = service.create_plan(
                session, user.id, name=name, description=description, steps=steps
            )
            log_audit_event(
                "training_plan.created",
                actor_id=user.id,
                target_id=plan.id,
                client_ip=_client_ip(request),
            )
    except TrainingPlanError as exc:
        return rerender(exc.message, 409 if exc.status == 409 else 400)
    return Response(status_code=200, headers={"HX-Redirect": f"/training-plans/{plan.id}"})


# --- a training plan's page ----------------------------------------------------


@router.get("/training-plans/{plan_id}")
def training_plan_page(
    plan_id: str,
    request: Request,
    user: WebUser,
    session: DbSession,
    attempt: str | None = None,
) -> Response:
    plan = service.get_plan(session, user.id, plan_id)
    if plan is None:
        return templates.TemplateResponse(
            request, "not_found.html", {"user": user}, status_code=404
        )
    return _plan_page(request, session, user, plan, attempt_id=attempt, partial=False)


@router.post("/training-plans/{plan_id}/copy", dependencies=[Depends(require_htmx_header)])
def copy_training_plan(
    plan_id: str, request: Request, user: WebUser, session: DbSession
) -> Response:
    """A new own plan with the same steps, opened in the editor (#313)."""
    plan = service.get_plan(session, user.id, plan_id)
    if plan is None:
        return Response(status_code=404)
    copy = service.copy_plan(session, plan)
    log_audit_event(
        "training_plan.created",
        actor_id=user.id,
        target_id=copy.id,
        client_ip=_client_ip(request),
    )
    return Response(status_code=200, headers={"HX-Redirect": f"/training-plans/{copy.id}/edit"})


@router.post("/training-plans/{plan_id}/start", dependencies=[Depends(require_htmx_header)])
def start_training_plan(
    plan_id: str, request: Request, user: WebUser, session: DbSession
) -> Response:
    plan = service.get_plan(session, user.id, plan_id)
    if plan is None:
        return Response(status_code=404)
    try:
        service.start_attempt(session, plan)
    except TrainingPlanError as exc:
        return _plan_page(request, session, user, plan, error=exc.message, status_code=exc.status)
    return _plan_page(request, session, user, plan)


def _attempt_and_plan(
    session: Session, user_id: str, attempt_id: str
) -> tuple[TrainingPlanAttempt, TrainingPlan] | None:
    attempt = service.get_attempt(session, user_id, attempt_id)
    if attempt is None:
        return None
    plan = service.get_plan(session, user_id, attempt.training_plan_id)
    if plan is None:
        return None
    return attempt, plan


@router.post(
    "/training-plans/attempts/{attempt_id}/abandon",
    dependencies=[Depends(require_htmx_header)],
)
def abandon_training_plan(
    attempt_id: str, request: Request, user: WebUser, session: DbSession
) -> Response:
    found = _attempt_and_plan(session, user.id, attempt_id)
    if found is None:
        return Response(status_code=404)
    attempt, plan = found
    try:
        service.abandon_attempt(session, attempt)
    except TrainingPlanError as exc:
        return _plan_page(request, session, user, plan, error=exc.message, status_code=exc.status)
    return _plan_page(request, session, user, plan)


_RUN_PATH = "/training-plans/attempts/{attempt_id}/steps/{step_id}/runs/{repeat}"


@router.post(f"{_RUN_PATH}/done", dependencies=[Depends(require_htmx_header)])
def mark_run_done(
    attempt_id: str,
    step_id: str,
    repeat: int,
    request: Request,
    user: WebUser,
    session: DbSession,
) -> Response:
    """A run not tracked in this app (T6), or done again (an extra run)."""
    found = _attempt_and_plan(session, user.id, attempt_id)
    if found is None:
        return Response(status_code=404)
    attempt, plan = found
    try:
        service.add_completion(session, attempt, step_id=step_id, activity_id=None, repeat=repeat)
    except TrainingPlanError as exc:
        return _plan_page(
            request,
            session,
            user,
            plan,
            attempt_id=attempt.id,
            error=exc.message,
            status_code=exc.status,
        )
    return _plan_page(request, session, user, plan, attempt_id=attempt.id)


@dataclass
class ActivityChoice:
    activity: Activity
    distance_meters: float | None
    seconds: float | None


def _recent_activities(
    session: Session, user_id: str, attempt: TrainingPlanAttempt
) -> list[ActivityChoice]:
    """Newest first with their distance and time, leaving out ones already
    counted in this attempt."""
    counted = select(TrainingPlanCompletion.activity_id).where(
        TrainingPlanCompletion.attempt_id == attempt.id,
        TrainingPlanCompletion.activity_id.is_not(None),
    )
    stmt = (
        select(Activity, ActivityAnalysis)
        .outerjoin(ActivityAnalysis, ActivityAnalysis.activity_id == Activity.id)
        .where(Activity.user_id == user_id, Activity.id.not_in(counted))
        .order_by(Activity.started_at.desc())
        .limit(RECENT_ACTIVITIES)
    )
    choices = []
    for activity, analysis in session.execute(stmt):
        distance = analysis.distance_meters if analysis and analysis.distance_meters else None
        seconds = None
        if analysis is not None:
            seconds = analysis.elapsed_seconds or analysis.moving_seconds or None
        choices.append(ActivityChoice(activity, distance, seconds))
    return choices


def _run_or_404(
    session: Session, attempt: TrainingPlanAttempt, step_id: str, repeat: int
) -> TrainingPlanStep | None:
    try:
        step = service.step_of(session, attempt, step_id)
        service.check_repeat(step, repeat)
    except TrainingPlanError:
        return None
    return step


@router.get(f"{_RUN_PATH}/assign")
def assign_activity_panel(
    attempt_id: str,
    step_id: str,
    repeat: int,
    request: Request,
    user: WebUser,
    session: DbSession,
) -> Response:
    """The activity picker for a run (loaded under the run by htmx): a
    scrolling list in the page rather than a select, which macOS draws as a
    system menu that's awkward to scroll through."""
    found = _attempt_and_plan(session, user.id, attempt_id)
    if found is None:
        return Response(status_code=404)
    attempt, _plan = found
    step = _run_or_404(session, attempt, step_id, repeat)
    if step is None:
        return Response(status_code=404)
    return templates.TemplateResponse(
        request,
        "partials/training_plan_assign.html",
        {
            "attempt": attempt,
            "step": step,
            "repeat": repeat,
            "choices": _recent_activities(session, user.id, attempt),
        },
    )


@dataclass
class Confirmation:
    """The tolerance message shown before an activity is counted (T9)."""

    verdict: str
    message: str
    activity: Activity
    attempt: TrainingPlanAttempt
    step: TrainingPlanStep
    repeat: int
    run_title: str
    plan: TrainingPlan

    @property
    def warning(self) -> bool:
        return self.verdict == "too_short"


def _confirmation(
    session: Session,
    user_id: str,
    attempt: TrainingPlanAttempt,
    step_id: str,
    activity_id: str,
    repeat: int | None,
) -> Confirmation:
    plan = service.get_plan(session, user_id, attempt.training_plan_id)
    if plan is None:
        raise TrainingPlanError(404, "not_found", "Training plan not found.")
    step = service.step_of(session, attempt, step_id)
    if repeat is None:
        repeat = service.default_repeat(session, attempt, step)
    service.check_repeat(step, repeat)
    activity = service.own_activity(session, user_id, activity_id)
    result = service.check_activity(session, user_id, step, activity)
    return Confirmation(
        verdict=result.verdict,
        message=tolerance.describe(result.verdict, result.detail()),
        activity=activity,
        attempt=attempt,
        step=step,
        repeat=repeat,
        run_title=service.run_title(step, service.live_steps(session, plan.id), repeat),
        plan=plan,
    )


def _confirm_error(request: Request, message: str) -> Response:
    return templates.TemplateResponse(
        request, "partials/training_plan_confirm.html", {"error": message}, status_code=400
    )


@router.post(f"{_RUN_PATH}/check", dependencies=[Depends(require_htmx_header)])
def check_assign(
    attempt_id: str,
    step_id: str,
    repeat: int,
    request: Request,
    user: WebUser,
    session: DbSession,
    activity_id: Annotated[str, Form()] = "",
) -> Response:
    found = _attempt_and_plan(session, user.id, attempt_id)
    if found is None:
        return Response(status_code=404)
    attempt, _plan = found
    if not activity_id:
        return _confirm_error(request, "Choose an activity.")
    try:
        confirmation = _confirmation(session, user.id, attempt, step_id, activity_id, repeat)
    except TrainingPlanError as exc:
        return _confirm_error(request, exc.message)
    return templates.TemplateResponse(
        request,
        "partials/training_plan_confirm.html",
        {"confirm": confirmation, "from_activity": False},
    )


@router.post(f"{_RUN_PATH}/assign", dependencies=[Depends(require_htmx_header)])
def assign_activity(
    attempt_id: str,
    step_id: str,
    repeat: int,
    request: Request,
    user: WebUser,
    session: DbSession,
    activity_id: Annotated[str, Form()] = "",
) -> Response:
    found = _attempt_and_plan(session, user.id, attempt_id)
    if found is None:
        return Response(status_code=404)
    attempt, plan = found
    if not activity_id:
        # Marking a run done without an activity is the Done button's job.
        return _plan_page(
            request,
            session,
            user,
            plan,
            attempt_id=attempt.id,
            error="Choose an activity.",
            status_code=422,
        )
    try:
        service.add_completion(
            session, attempt, step_id=step_id, activity_id=activity_id, repeat=repeat
        )
    except TrainingPlanError as exc:
        return _plan_page(
            request,
            session,
            user,
            plan,
            attempt_id=attempt.id,
            error=exc.message,
            status_code=exc.status,
        )
    return _plan_page(request, session, user, plan, attempt_id=attempt.id)


def _own_completion(
    session: Session, user_id: str, completion_id: str
) -> tuple[TrainingPlanCompletion, TrainingPlanAttempt] | None:
    row = session.execute(
        select(TrainingPlanCompletion, TrainingPlanAttempt)
        .join(TrainingPlanAttempt, TrainingPlanAttempt.id == TrainingPlanCompletion.attempt_id)
        .where(TrainingPlanCompletion.id == completion_id, TrainingPlanAttempt.user_id == user_id)
    ).first()
    return (row[0], row[1]) if row else None


@router.delete(
    "/training-plans/completions/{completion_id}", dependencies=[Depends(require_htmx_header)]
)
def uncheck(completion_id: str, request: Request, user: WebUser, session: DbSession) -> Response:
    """Unchecks a marked-done run, or unlinks an activity from its run."""
    found = _own_completion(session, user.id, completion_id)
    if found is None:
        return Response(status_code=404)
    completion, attempt = found
    service.remove_completion(session, completion)
    plan = service.get_plan(session, user.id, attempt.training_plan_id)
    if plan is None:
        return Response(status_code=404)
    return _plan_page(request, session, user, plan, attempt_id=attempt.id)


# --- the activity page's section ------------------------------------------------


@dataclass
class TargetOption:
    value: str  # "<attempt id>:<step id>"
    label: str
    selected: bool


@dataclass
class TargetGroup:
    title: str
    options: list[TargetOption]


def activity_section_context(session: Session, user: User, activity: Activity) -> dict[str, object]:
    """ "Count toward a training plan": where the activity already counts, and
    a picker of each active attempt's steps (defaulting to the first
    attempt's next step) where it doesn't yet. The activity goes on the
    step's first run not done; a particular run is picked on the training
    plan's own page."""
    ticks = service.ticks_for_activity(session, user.id, activity.id)
    tick_views = []
    for tick in ticks:
        steps = service.live_steps(session, tick.plan.id)
        tick_views.append(
            {
                "tick": tick,
                "run_title": service.run_title(tick.step, steps, tick.completion.repeat),
                "message": tolerance.describe(
                    tick.completion.tolerance, tick.completion.tolerance_detail
                ),
            }
        )
    counted_attempts = {t.attempt.id for t in ticks}
    groups: list[TargetGroup] = []
    any_selected = False
    for plan, attempt in service.active_attempts(session, user.id):
        if attempt.id in counted_attempts:
            continue
        steps = service.live_steps(session, plan.id)
        progress = service.progress_of(session, attempt, steps)
        nxt = progress.next_step
        options = []
        for step_progress in progress.steps:
            step = step_progress.step
            selected = not any_selected and nxt is not None and nxt.id == step.id
            any_selected = any_selected or selected
            done = sum(1 for run in step_progress.runs if run.done)
            options.append(
                TargetOption(
                    value=f"{attempt.id}:{step.id}",
                    label=f"{service.step_title(step, steps)} ({done} of {step.repeats} done)",
                    selected=selected,
                )
            )
        if options:
            groups.append(TargetGroup(plan.name, options))
    return {"tp_ticks": tick_views, "tp_groups": groups}


def _activity_section(
    request: Request,
    session: Session,
    user: User,
    activity: Activity,
    *,
    error: str | None = None,
    status_code: int = 200,
) -> Response:
    context = activity_section_context(session, user, activity)
    context["activity"] = activity
    context["tp_error"] = error
    return templates.TemplateResponse(
        request, "partials/activity_training_plans.html", context, status_code=status_code
    )


def _own_activity(session: Session, user_id: str, activity_id: str) -> Activity | None:
    return session.execute(
        select(Activity).where(Activity.id == activity_id, Activity.user_id == user_id)
    ).scalar_one_or_none()


def _parse_target(target: str) -> tuple[str, str] | None:
    attempt_id, sep, step_id = target.partition(":")
    return (attempt_id, step_id) if sep and attempt_id and step_id else None


@router.post(
    "/activities/{activity_id}/training-plans/check", dependencies=[Depends(require_htmx_header)]
)
def check_activity_target(
    activity_id: str,
    request: Request,
    user: WebUser,
    session: DbSession,
    target: Annotated[str, Form()] = "",
) -> Response:
    activity = _own_activity(session, user.id, activity_id)
    if activity is None:
        return Response(status_code=404)
    parsed = _parse_target(target)
    attempt = service.get_attempt(session, user.id, parsed[0]) if parsed else None
    if parsed is None or attempt is None:
        return _confirm_error(request, "Choose a training plan step.")
    try:
        confirmation = _confirmation(session, user.id, attempt, parsed[1], activity.id, None)
    except TrainingPlanError as exc:
        return _confirm_error(request, exc.message)
    return templates.TemplateResponse(
        request,
        "partials/training_plan_confirm.html",
        {"confirm": confirmation, "from_activity": True},
    )


@router.post(
    "/activities/{activity_id}/training-plans", dependencies=[Depends(require_htmx_header)]
)
def count_activity(
    activity_id: str,
    request: Request,
    user: WebUser,
    session: DbSession,
    attempt_id: Annotated[str, Form()] = "",
    step_id: Annotated[str, Form()] = "",
    repeat: Annotated[int | None, Form()] = None,
) -> Response:
    activity = _own_activity(session, user.id, activity_id)
    if activity is None:
        return Response(status_code=404)
    attempt = service.get_attempt(session, user.id, attempt_id)
    if attempt is None:
        return _activity_section(
            request, session, user, activity, error="Training plan not found.", status_code=404
        )
    try:
        service.add_completion(
            session, attempt, step_id=step_id, activity_id=activity.id, repeat=repeat
        )
    except TrainingPlanError as exc:
        return _activity_section(
            request, session, user, activity, error=exc.message, status_code=exc.status
        )
    return _activity_section(request, session, user, activity)


@router.delete(
    "/activities/{activity_id}/training-plans/{completion_id}",
    dependencies=[Depends(require_htmx_header)],
)
def uncount_activity(
    activity_id: str, completion_id: str, request: Request, user: WebUser, session: DbSession
) -> Response:
    activity = _own_activity(session, user.id, activity_id)
    found = _own_completion(session, user.id, completion_id)
    if activity is None or found is None or found[0].activity_id != activity.id:
        return Response(status_code=404)
    service.remove_completion(session, found[0])
    return _activity_section(request, session, user, activity)
