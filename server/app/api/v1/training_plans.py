"""Training plans (issue #311, API level 15): docs/TRAINING-PLANS-PLAN.md §3.2.

A training plan is a definition (ordered steps, each a run plan and a repeat
count); Start makes an attempt that holds the progress. Completions are PUT
by a client uid, so the phone can queue them offline and replay them safely.

Every list response carries what the phone's offline cache needs in one
call: the steps' run plans and each plan's active attempt with its ticks."""

from collections.abc import Mapping
from typing import Annotated, Any

from fastapi import APIRouter, Depends, Request, Response
from sqlalchemy.orm import Session

from app.api.v1.errors import api_error
from app.api.v1.schemas import (
    TrainingPlanAttemptListResponse,
    TrainingPlanAttemptOut,
    TrainingPlanAttemptPatchRequest,
    TrainingPlanAttemptStartRequest,
    TrainingPlanCompletionOut,
    TrainingPlanCompletionPutRequest,
    TrainingPlanCreateRequest,
    TrainingPlanListResponse,
    TrainingPlanOut,
    TrainingPlanPatchRequest,
    TrainingPlanStepIn,
    TrainingPlanStepOut,
    TrainingPlanToleranceCheckOut,
    TrainingPlanToleranceCheckRequest,
    TrainingPlanToleranceDetail,
)
from app.api.v1.split_configs import config_out
from app.audit import log_audit_event
from app.auth.current_user import CurrentUser
from app.deps import db_session
from app.models.training_plan import (
    TrainingPlan,
    TrainingPlanAttempt,
    TrainingPlanCompletion,
)
from app.paces import core_paces_of
from app.training_plans import service, tolerance
from app.training_plans.service import TrainingPlanError

router = APIRouter(prefix="/api/v1/training-plans", tags=["training-plans"])
attempts_router = APIRouter(prefix="/api/v1/training-plan-attempts", tags=["training-plans"])

DbSession = Annotated[Session, Depends(db_session)]


def _client_ip(request: Request) -> str:
    return request.client.host if request.client else "unknown"


def _raise(exc: TrainingPlanError) -> Exception:
    return api_error(exc.status, exc.code, exc.message)


def _detail(raw: Mapping[str, Any] | None) -> TrainingPlanToleranceDetail | None:
    if raw is None:
        return None
    return TrainingPlanToleranceDetail(
        planned=raw.get("planned"),
        actual=raw.get("actual"),
        unit=raw.get("unit"),
        ratio=raw.get("ratio"),
    )


def _completion_out(c: TrainingPlanCompletion, counted: set[str]) -> TrainingPlanCompletionOut:
    return TrainingPlanCompletionOut(
        id=c.id,
        uid=c.uid,
        step_id=c.step_id,
        repeat=c.repeat,
        activity_id=c.activity_id,
        completed_at=c.completed_at,
        tolerance=c.tolerance,
        tolerance_detail=_detail(c.tolerance_detail),
        counted=c.id in counted,
    )


def attempt_out(session: Session, attempt: TrainingPlanAttempt) -> TrainingPlanAttemptOut:
    progress = service.progress_of(session, attempt)
    counted = progress.counted_ids()
    completions = [c for s in progress.steps for c in s.completions] + progress.removed
    completions.sort(key=lambda c: (c.completed_at, c.created_at))
    next_step = progress.next_step
    return TrainingPlanAttemptOut(
        id=attempt.id,
        uid=attempt.uid,
        training_plan_id=attempt.training_plan_id,
        status=attempt.status,
        started_at=attempt.started_at,
        ended_at=attempt.ended_at,
        next_step_id=next_step.id if next_step else None,
        next_repeat=progress.next_repeat,
        done=progress.done,
        total=progress.total,
        completions=[_completion_out(c, counted) for c in completions],
    )


def plan_out(session: Session, user: object, plan: TrainingPlan) -> TrainingPlanOut:
    user_id = str(getattr(user, "id", ""))
    steps = service.live_steps(session, plan.id)
    refs = service.run_plan_refs(session, user_id, steps)
    core = core_paces_of(user)
    active = service.active_attempt(session, plan.id)
    active_out = attempt_out(session, active) if active is not None else None
    if active_out is not None:
        next_step_id = active_out.next_step_id
    else:
        next_step_id = steps[0].id if steps else None
    return TrainingPlanOut(
        id=plan.id,
        uid=plan.uid,
        name=plan.name,
        description=plan.description,
        created_at=plan.created_at,
        updated_at=plan.updated_at,
        steps=[
            TrainingPlanStepOut(
                id=s.id,
                uid=s.uid,
                position=s.position,
                label=s.label,
                repeats=s.repeats,
                split_config_id=s.split_config_id,
                split_config_status=refs[s.id].status,
                split_config=(
                    config_out(visible, core)
                    if (visible := refs[s.id].visible) is not None
                    else None
                ),
            )
            for s in steps
        ],
        active_attempt=active_out,
        next_step_id=next_step_id,
    )


def _steps_in(steps: list[TrainingPlanStepIn]) -> list[service.StepInput]:
    return [
        service.StepInput(
            id=s.id, split_config_id=s.split_config_id, repeats=s.repeats, label=s.label
        )
        for s in steps
    ]


def _plan_for(session: Session, user_id: str, plan_id: str) -> TrainingPlan:
    plan = service.get_plan(session, user_id, plan_id)
    if plan is None:
        raise api_error(404, "not_found", "Training plan not found")
    return plan


def _attempt_for(session: Session, user_id: str, attempt_id: str) -> TrainingPlanAttempt:
    attempt = service.get_attempt(session, user_id, attempt_id)
    if attempt is None:
        raise api_error(404, "not_found", "Training plan attempt not found")
    return attempt


@router.get("", response_model=TrainingPlanListResponse)
def list_training_plans(user: CurrentUser, session: DbSession) -> TrainingPlanListResponse:
    """Every training plan with its steps (and their run plans), its active
    attempt with its ticks, and its next step. No pagination: a small,
    hand-built list."""
    return TrainingPlanListResponse(
        training_plans=[plan_out(session, user, p) for p in service.list_plans(session, user.id)]
    )


@router.post("", response_model=TrainingPlanOut, status_code=201)
def create_training_plan(
    body: TrainingPlanCreateRequest, request: Request, user: CurrentUser, session: DbSession
) -> TrainingPlanOut:
    try:
        plan = service.create_plan(
            session,
            user.id,
            name=body.name,
            description=body.description,
            steps=_steps_in(body.steps),
        )
    except TrainingPlanError as exc:
        raise _raise(exc) from exc
    log_audit_event(
        "training_plan.created",
        actor_id=user.id,
        target_id=plan.id,
        client_ip=_client_ip(request),
    )
    return plan_out(session, user, plan)


@router.get("/{plan_id}", response_model=TrainingPlanOut)
def get_training_plan(plan_id: str, user: CurrentUser, session: DbSession) -> TrainingPlanOut:
    return plan_out(session, user, _plan_for(session, user.id, plan_id))


@router.patch("/{plan_id}", response_model=TrainingPlanOut)
def patch_training_plan(
    plan_id: str, body: TrainingPlanPatchRequest, user: CurrentUser, session: DbSession
) -> TrainingPlanOut:
    """Allowed with an attempt in progress (§2.2): ticks stay with their
    step, a removed step keeps its ticks as history, and the next step and
    the attempt's status are worked out again."""
    plan = _plan_for(session, user.id, plan_id)
    try:
        service.update_plan(
            session,
            plan,
            name=body.name,
            description=body.description,
            description_given="description" in body.model_fields_set,
            steps=_steps_in(body.steps) if body.steps is not None else None,
        )
    except TrainingPlanError as exc:
        raise _raise(exc) from exc
    return plan_out(session, user, plan)


@router.delete("/{plan_id}", status_code=204)
def delete_training_plan(
    plan_id: str, request: Request, user: CurrentUser, session: DbSession
) -> None:
    """With its steps, attempts and ticks."""
    plan = _plan_for(session, user.id, plan_id)
    attempts = service.attempt_count(session, plan.id)
    service.delete_plan(session, plan)
    log_audit_event(
        "training_plan.deleted",
        actor_id=user.id,
        target_id=plan_id,
        client_ip=_client_ip(request),
        attempts=str(attempts),
    )


@router.get("/{plan_id}/attempts", response_model=TrainingPlanAttemptListResponse)
def list_attempts(
    plan_id: str, user: CurrentUser, session: DbSession
) -> TrainingPlanAttemptListResponse:
    plan = _plan_for(session, user.id, plan_id)
    return TrainingPlanAttemptListResponse(
        attempts=[attempt_out(session, a) for a in service.attempts_of(session, plan.id)]
    )


@router.post(
    "/{plan_id}/attempts",
    response_model=TrainingPlanAttemptOut,
    status_code=201,
    responses={200: {"model": TrainingPlanAttemptOut, "description": "Already started"}},
)
def start_attempt(
    plan_id: str,
    response: Response,
    user: CurrentUser,
    session: DbSession,
    body: TrainingPlanAttemptStartRequest | None = None,
) -> TrainingPlanAttemptOut:
    """Starts the plan. With a `uid` it already has, returns that attempt
    (200) instead. 409 `attempt_active` when another attempt is active."""
    plan = _plan_for(session, user.id, plan_id)
    try:
        attempt, created = service.start_attempt(
            session, plan, uid=body.uid if body is not None else None
        )
    except TrainingPlanError as exc:
        raise _raise(exc) from exc
    if not created:
        response.status_code = 200
    return attempt_out(session, attempt)


@attempts_router.get("/{attempt_id}", response_model=TrainingPlanAttemptOut)
def get_attempt(attempt_id: str, user: CurrentUser, session: DbSession) -> TrainingPlanAttemptOut:
    return attempt_out(session, _attempt_for(session, user.id, attempt_id))


@attempts_router.patch("/{attempt_id}", response_model=TrainingPlanAttemptOut)
def patch_attempt(
    attempt_id: str,
    body: TrainingPlanAttemptPatchRequest,
    user: CurrentUser,
    session: DbSession,
) -> TrainingPlanAttemptOut:
    """Abandons an active attempt (its ticks are kept as history)."""
    attempt = _attempt_for(session, user.id, attempt_id)
    try:
        service.abandon_attempt(session, attempt)
    except TrainingPlanError as exc:
        raise _raise(exc) from exc
    return attempt_out(session, attempt)


@attempts_router.put(
    "/{attempt_id}/completions/{uid}",
    response_model=TrainingPlanAttemptOut,
    status_code=201,
    responses={200: {"model": TrainingPlanAttemptOut, "description": "Already recorded"}},
)
def put_completion(
    attempt_id: str,
    uid: str,
    body: TrainingPlanCompletionPutRequest,
    response: Response,
    user: CurrentUser,
    session: DbSession,
) -> TrainingPlanAttemptOut:
    """Ticks a run of a step: from an activity, or marked done (`activity_id`
    null). A run already done takes extra runs, kept but counted once.
    Idempotent by `uid`: the same uid again changes nothing (200). The
    server works out the tolerance verdict; an out-of-tolerance activity
    still counts. Returns the attempt, whose status may now be completed."""
    attempt = _attempt_for(session, user.id, attempt_id)
    try:
        _completion, created = service.add_completion(
            session,
            attempt,
            step_id=body.step_id,
            activity_id=body.activity_id,
            repeat=body.repeat,
            completed_at=body.completed_at,
            uid=uid,
        )
    except TrainingPlanError as exc:
        raise _raise(exc) from exc
    if not created:
        response.status_code = 200
    return attempt_out(session, attempt)


@attempts_router.delete("/{attempt_id}/completions/{uid}", response_model=TrainingPlanAttemptOut)
def delete_completion(
    attempt_id: str, uid: str, user: CurrentUser, session: DbSession
) -> TrainingPlanAttemptOut:
    """Unchecks a tick. One already gone is fine (a replayed request). A
    completed attempt reopens unless another attempt is active by now."""
    attempt = _attempt_for(session, user.id, attempt_id)
    completion = service.completion_by_uid(session, uid)
    if completion is not None:
        if completion.attempt_id != attempt.id:
            raise api_error(404, "not_found", "Tick not found")
        service.remove_completion(session, completion)
    return attempt_out(session, attempt)


@attempts_router.post("/{attempt_id}/tolerance-check", response_model=TrainingPlanToleranceCheckOut)
def tolerance_check(
    attempt_id: str,
    body: TrainingPlanToleranceCheckRequest,
    user: CurrentUser,
    session: DbSession,
) -> TrainingPlanToleranceCheckOut:
    """Whether an activity matches a step's run plan, without saving: for
    the confirmation before assigning one (T9)."""
    attempt = _attempt_for(session, user.id, attempt_id)
    try:
        step = service.step_of(session, attempt, body.step_id)
        activity = service.own_activity(session, user.id, body.activity_id)
    except TrainingPlanError as exc:
        raise _raise(exc) from exc
    result = service.check_activity(session, user.id, step, activity)
    detail = result.detail()
    return TrainingPlanToleranceCheckOut(
        verdict=result.verdict,
        detail=TrainingPlanToleranceDetail(**detail),
        message=tolerance.describe(result.verdict, detail),
    )
