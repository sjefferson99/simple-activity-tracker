"""Training plan rules shared by the API and the web pages
(docs/TRAINING-PLANS-PLAN.md §2): progress and the next step, an attempt's
status, completions, the step list editor, and deletes.

Callers own the transaction: nothing here commits."""

import re
import uuid
from collections.abc import Iterable, Sequence
from dataclasses import dataclass, field
from datetime import UTC, date, datetime, time, timedelta
from typing import Any

from sqlalchemy import delete, func, select
from sqlalchemy.exc import IntegrityError
from sqlalchemy.orm import Session

from app.models.activity import Activity
from app.models.activity_analysis import ActivityAnalysis, AnalysisStatus
from app.models.split_config import SplitConfig
from app.models.split_source import SplitSource, SplitSourceFolder
from app.models.training_plan import (
    ATTEMPT_ABANDONED,
    ATTEMPT_ACTIVE,
    ATTEMPT_COMPLETED,
    TrainingPlan,
    TrainingPlanAttempt,
    TrainingPlanCompletion,
    TrainingPlanStep,
)
from app.split_library import library
from app.training_plans import tolerance

TRAINING_PLAN_NAME_MAX_LENGTH = 200
TRAINING_PLAN_DESCRIPTION_MAX_LENGTH = 2000
STEP_LABEL_MAX_LENGTH = 100
STEP_REPEATS_MAX = 50
STEPS_MAX = 200

# A client-generated uid: a UUID in practice; anything this shape is fine.
_UID_RE = re.compile(r"^[A-Za-z0-9-]{1,36}$")

RUN_PLAN_OK = "ok"
RUN_PLAN_HIDDEN = "hidden"
RUN_PLAN_MISSING = "missing"


class TrainingPlanError(Exception):
    """A request the rules refuse: `status` and `code` for the API, the
    message for both the API and the web pages."""

    def __init__(self, status: int, code: str, message: str) -> None:
        super().__init__(message)
        self.status = status
        self.code = code
        self.message = message


def valid_uid(value: str) -> bool:
    return bool(_UID_RE.match(value))


def new_uid() -> str:
    return str(uuid.uuid4())


# --- loading -------------------------------------------------------------------


def get_plan(session: Session, user_id: str, plan_id: str) -> TrainingPlan | None:
    return session.execute(
        select(TrainingPlan).where(TrainingPlan.id == plan_id, TrainingPlan.user_id == user_id)
    ).scalar_one_or_none()


def list_plans(session: Session, user_id: str) -> list[TrainingPlan]:
    """Own plans, and templates (#313) from enabled folders of enabled
    repos, sorted by name. A template with an attempt in progress stays
    listed while its folder is hidden, so hiding a folder never loses a
    plan the user is working through."""
    stmt = select(TrainingPlan).where(TrainingPlan.user_id == user_id).order_by(TrainingPlan.name)
    plans = list(session.execute(stmt).scalars())
    if not any(p.is_template for p in plans):
        return plans
    shown = library.visible_folder_keys(session, user_id)
    active = set(
        session.execute(
            select(TrainingPlanAttempt.training_plan_id).where(
                TrainingPlanAttempt.user_id == user_id,
                TrainingPlanAttempt.status == ATTEMPT_ACTIVE,
            )
        ).scalars()
    )
    return [
        p
        for p in plans
        if not p.is_template or (p.source_id, p.folder or "") in shown or p.id in active
    ]


@dataclass
class TemplateInfo:
    """Where a template training plan comes from, for showing it."""

    source: SplitSource
    folder_name: str


def template_info(session: Session, plan: TrainingPlan) -> TemplateInfo | None:
    """None for an own plan (or a template whose repo the admin turned off)."""
    if plan.source_id is None:
        return None
    source = library.get_source(session, plan.user_id, plan.source_id)
    if source is None:
        return None
    folder = session.execute(
        select(SplitSourceFolder).where(
            SplitSourceFolder.source_id == source.id,
            SplitSourceFolder.folder == (plan.folder or ""),
        )
    ).scalar_one_or_none()
    return TemplateInfo(
        source=source, folder_name=folder.display_name if folder else (plan.folder or "")
    )


def require_own(plan: TrainingPlan) -> None:
    """Templates (#313) are read-only: copy one to change it."""
    if plan.is_template:
        raise TrainingPlanError(
            403,
            "read_only",
            "This training plan is a template from a library repo. Copy it to make your own.",
        )


def get_attempt(session: Session, user_id: str, attempt_id: str) -> TrainingPlanAttempt | None:
    return session.execute(
        select(TrainingPlanAttempt).where(
            TrainingPlanAttempt.id == attempt_id, TrainingPlanAttempt.user_id == user_id
        )
    ).scalar_one_or_none()


def live_steps(session: Session, plan_id: str) -> list[TrainingPlanStep]:
    """The plan's steps in order, leaving out removed ones."""
    stmt = (
        select(TrainingPlanStep)
        .where(
            TrainingPlanStep.training_plan_id == plan_id,
            TrainingPlanStep.removed_at.is_(None),
        )
        .order_by(TrainingPlanStep.position)
    )
    return list(session.execute(stmt).scalars())


def all_steps(session: Session, plan_id: str) -> list[TrainingPlanStep]:
    """Removed ones too: history still shows their ticks."""
    stmt = (
        select(TrainingPlanStep)
        .where(TrainingPlanStep.training_plan_id == plan_id)
        .order_by(TrainingPlanStep.position)
    )
    return list(session.execute(stmt).scalars())


def active_attempt(session: Session, plan_id: str) -> TrainingPlanAttempt | None:
    return session.execute(
        select(TrainingPlanAttempt).where(
            TrainingPlanAttempt.training_plan_id == plan_id,
            TrainingPlanAttempt.status == ATTEMPT_ACTIVE,
        )
    ).scalar_one_or_none()


def _moved_to(current: datetime, day: date) -> datetime:
    """`current` moved to `day`: unchanged if already on it (keeping its
    time), else noon UTC, which reads as that date in any timezone within
    12 hours of UTC."""
    if day == current.astimezone(UTC).date():
        return current
    return datetime.combine(day, time(12), UTC)


def set_attempt_dates(
    attempt: TrainingPlanAttempt, started_on: date, ended_on: date | None = None
) -> None:
    """Moves an attempt's start (to backdate a plan started in the app after
    its first runs) and, once it has ended (completed or abandoned), its
    finish. An attempt is progress, not the plan's definition, so this works
    on template plans too. The dates are only shown and used to order
    attempts, so nothing else changes. Checked before anything is set: a
    refused change leaves both. A day of slack past UTC's today allows for
    timezones ahead of it."""
    latest = datetime.now(UTC).date() + timedelta(days=1)
    if started_on > latest:
        raise TrainingPlanError(422, "start_in_future", "The start date can't be in the future.")
    if ended_on is not None:
        if attempt.ended_at is None:
            raise TrainingPlanError(
                422, "attempt_not_ended", "This attempt hasn't finished, so it has no finish date."
            )
        if ended_on > latest:
            raise TrainingPlanError(422, "end_in_future", "The finish date can't be in the future.")
        if ended_on < started_on:
            raise TrainingPlanError(
                422, "end_before_start", "The finish date can't be before the start date."
            )
    attempt.started_at = _moved_to(attempt.started_at, started_on)
    if ended_on is not None and attempt.ended_at is not None:
        ended_at = _moved_to(attempt.ended_at, ended_on)
        # Same day, but a kept time could put the finish before the start.
        attempt.ended_at = max(ended_at, attempt.started_at)


def attempts_of(session: Session, plan_id: str) -> list[TrainingPlanAttempt]:
    """Newest first."""
    stmt = (
        select(TrainingPlanAttempt)
        .where(TrainingPlanAttempt.training_plan_id == plan_id)
        .order_by(TrainingPlanAttempt.started_at.desc())
    )
    return list(session.execute(stmt).scalars())


def completions_of(session: Session, attempt_id: str) -> list[TrainingPlanCompletion]:
    """In the order they count: earliest first."""
    stmt = (
        select(TrainingPlanCompletion)
        .where(TrainingPlanCompletion.attempt_id == attempt_id)
        .order_by(TrainingPlanCompletion.completed_at, TrainingPlanCompletion.created_at)
    )
    return list(session.execute(stmt).scalars())


# --- progress (§2.1) -----------------------------------------------------------


@dataclass
class RunProgress:
    """One run of a step (run `number` of its repeats): done when it has a
    tick. Its first tick counts; any more are extra runs (done again to
    catch up, or to get closer to the full distance), kept but not counted."""

    number: int
    completions: list[TrainingPlanCompletion]

    @property
    def done(self) -> bool:
        return bool(self.completions)

    @property
    def counted(self) -> TrainingPlanCompletion | None:
        return self.completions[0] if self.completions else None


@dataclass
class StepProgress:
    step: TrainingPlanStep
    completions: list[TrainingPlanCompletion]

    @property
    def runs(self) -> list[RunProgress]:
        by_run: dict[int, list[TrainingPlanCompletion]] = {}
        for completion in self.completions:
            by_run.setdefault(completion.repeat, []).append(completion)
        return [RunProgress(n, by_run.get(n, [])) for n in range(1, self.step.repeats + 1)]

    @property
    def beyond(self) -> list[TrainingPlanCompletion]:
        """Ticks on runs past a lowered repeat count (§2.2): history."""
        return [c for c in self.completions if c.repeat > self.step.repeats]

    @property
    def counted(self) -> list[TrainingPlanCompletion]:
        return [run.counted for run in self.runs if run.counted is not None]

    @property
    def done(self) -> bool:
        return all(run.done for run in self.runs)

    @property
    def next_repeat(self) -> int | None:
        """The first run not done yet."""
        return next((run.number for run in self.runs if not run.done), None)

    @property
    def warnings(self) -> int:
        return sum(1 for c in self.counted if c.tolerance == "too_short")


@dataclass
class AttemptProgress:
    attempt: TrainingPlanAttempt
    steps: list[StepProgress]
    # Ticks on steps since removed from the plan: history, not counted.
    removed: list[TrainingPlanCompletion] = field(default_factory=list)

    @property
    def next_step(self) -> TrainingPlanStep | None:
        return next_step_of(self.steps)

    @property
    def next_repeat(self) -> int | None:
        """The next step's first run not done yet."""
        for progress in self.steps:
            if not progress.done:
                return progress.next_repeat
        return None

    def step(self, step_id: str) -> StepProgress | None:
        return next((s for s in self.steps if s.step.id == step_id), None)

    @property
    def done(self) -> int:
        return sum(len(s.counted) for s in self.steps)

    @property
    def total(self) -> int:
        return sum(s.step.repeats for s in self.steps)

    @property
    def warnings(self) -> int:
        return sum(s.warnings for s in self.steps)

    def counted_ids(self) -> set[str]:
        return {c.id for s in self.steps for c in s.counted}


def next_step_of(steps: Sequence[StepProgress]) -> TrainingPlanStep | None:
    """The first step, in order, with a run not done yet."""
    for progress in steps:
        if not progress.done:
            return progress.step
    return None


def progress_of(
    session: Session,
    attempt: TrainingPlanAttempt,
    steps: list[TrainingPlanStep] | None = None,
) -> AttemptProgress:
    if steps is None:
        steps = live_steps(session, attempt.training_plan_id)
    by_step: dict[str, list[TrainingPlanCompletion]] = {s.id: [] for s in steps}
    removed: list[TrainingPlanCompletion] = []
    for completion in completions_of(session, attempt.id):
        if completion.step_id in by_step:
            by_step[completion.step_id].append(completion)
        else:
            removed.append(completion)
    return AttemptProgress(
        attempt=attempt,
        steps=[StepProgress(step=s, completions=by_step[s.id]) for s in steps],
        removed=removed,
    )


def refresh_status(
    session: Session, attempt: TrainingPlanAttempt, now: datetime | None = None
) -> None:
    """§2.1: an active attempt with no next step is completed; a completed
    one with a next step again reopens, unless another attempt of the plan
    is active by now. A plan with no steps never completes. Abandoned
    attempts stay abandoned."""
    if attempt.status == ATTEMPT_ABANDONED:
        return
    progress = progress_of(session, attempt)
    finished = bool(progress.steps) and progress.next_step is None
    if attempt.status == ATTEMPT_ACTIVE and finished:
        attempt.status = ATTEMPT_COMPLETED
        attempt.ended_at = now or datetime.now(UTC)
    elif attempt.status == ATTEMPT_COMPLETED and not finished:
        other = active_attempt(session, attempt.training_plan_id)
        if other is None:
            attempt.status = ATTEMPT_ACTIVE
            attempt.ended_at = None
    session.flush()


# --- run plans the steps use (T3) ----------------------------------------------


@dataclass
class RunPlanRef:
    status: str  # RUN_PLAN_OK / RUN_PLAN_HIDDEN / RUN_PLAN_MISSING
    visible: library.VisibleConfig | None

    @property
    def config(self) -> SplitConfig | None:
        return self.visible.config if self.visible else None


def run_plan_refs(
    session: Session, user_id: str, steps: Iterable[TrainingPlanStep]
) -> dict[str, RunPlanRef]:
    """By step id: the step's run plan and whether the user can see it in
    their run plan list ("hidden": a template whose folder or repo is
    turned off)."""
    visible_ids = {v.config.id for v in library.list_visible(session, user_id)}
    refs: dict[str, RunPlanRef] = {}
    for step in steps:
        visible = (
            library.visible_config(session, user_id, step.split_config_id)
            if step.split_config_id
            else None
        )
        if visible is None:
            refs[step.id] = RunPlanRef(RUN_PLAN_MISSING, None)
        elif visible.config.id in visible_ids:
            refs[step.id] = RunPlanRef(RUN_PLAN_OK, visible)
        else:
            refs[step.id] = RunPlanRef(RUN_PLAN_HIDDEN, visible)
    return refs


def plans_using_run_plans(session: Session, user_id: str) -> dict[str, list[str]]:
    """Run plan id → names of the training plans with a step using it, for
    the run plans page's warning (§2.5)."""
    rows = session.execute(
        select(TrainingPlanStep.split_config_id, TrainingPlan.name)
        .join(TrainingPlan, TrainingPlan.id == TrainingPlanStep.training_plan_id)
        .where(
            TrainingPlan.user_id == user_id,
            TrainingPlanStep.removed_at.is_(None),
            TrainingPlanStep.split_config_id.is_not(None),
        )
        .distinct()
    )
    result: dict[str, list[str]] = {}
    for config_id, name in rows:
        result.setdefault(str(config_id), []).append(name)
    for names in result.values():
        names.sort(key=str.casefold)
    return result


# --- the definition ------------------------------------------------------------


@dataclass
class StepInput:
    """One step as an editor sends it: `id` of an existing step, or None
    for a new one."""

    id: str | None
    split_config_id: str | None
    repeats: int
    label: str | None = None
    # A new step's uid (files carry it, #313); generated when absent.
    uid: str | None = None


def clean_name(name: str) -> str:
    cleaned = name.strip()
    if not cleaned:
        raise TrainingPlanError(422, "invalid_name", "Give the training plan a name.")
    if len(cleaned) > TRAINING_PLAN_NAME_MAX_LENGTH:
        raise TrainingPlanError(
            422,
            "invalid_name",
            f"The name must be at most {TRAINING_PLAN_NAME_MAX_LENGTH} characters.",
        )
    return cleaned


def clean_description(description: str | None) -> str | None:
    cleaned = (description or "").strip()
    if len(cleaned) > TRAINING_PLAN_DESCRIPTION_MAX_LENGTH:
        raise TrainingPlanError(
            422,
            "invalid_description",
            f"The description must be at most {TRAINING_PLAN_DESCRIPTION_MAX_LENGTH} characters.",
        )
    return cleaned or None


def own_names(session: Session, user_id: str, *, exclude_id: str | None = None) -> set[str]:
    """Names that count towards uniqueness: own plans only. Templates
    (#313) never do, so an own plan can't clash with one."""
    rows = session.execute(
        select(TrainingPlan.id, TrainingPlan.name).where(
            TrainingPlan.user_id == user_id, TrainingPlan.source_id.is_(None)
        )
    )
    return {name for row_id, name in rows if row_id != exclude_id}


def _name_taken(session: Session, user_id: str, name: str, exclude_id: str | None) -> bool:
    return name in own_names(session, user_id, exclude_id=exclude_id)


def _name_conflict(name: str) -> TrainingPlanError:
    return TrainingPlanError(
        409, "name_conflict", f"A training plan named '{name}' already exists."
    )


def create_plan(
    session: Session,
    user_id: str,
    *,
    name: str,
    description: str | None,
    steps: Sequence[StepInput],
) -> TrainingPlan:
    name = clean_name(name)
    if _name_taken(session, user_id, name, None):
        raise _name_conflict(name)
    now = datetime.now(UTC)
    plan = TrainingPlan(
        user_id=user_id,
        name=name,
        description=clean_description(description),
        created_at=now,
        updated_at=now,
    )
    session.add(plan)
    try:
        with session.begin_nested():
            session.flush()
    except IntegrityError as exc:
        # A same-named plan created in between (see create_split_config).
        session.rollback()
        raise _name_conflict(name) from exc
    save_steps(session, plan, steps, now=now)
    return plan


def update_plan(
    session: Session,
    plan: TrainingPlan,
    *,
    name: str | None = None,
    description: str | None = None,
    description_given: bool = False,
    steps: Sequence[StepInput] | None = None,
) -> None:
    require_own(plan)
    now = datetime.now(UTC)
    if name is not None:
        cleaned = clean_name(name)
        if cleaned != plan.name and _name_taken(session, plan.user_id, cleaned, plan.id):
            raise _name_conflict(cleaned)
        plan.name = cleaned
    if description_given:
        plan.description = clean_description(description)
    if steps is not None:
        save_steps(session, plan, steps, now=now)
    plan.updated_at = now
    session.flush()


def _check_steps(session: Session, plan: TrainingPlan, steps: Sequence[StepInput]) -> None:
    if len(steps) > STEPS_MAX:
        raise TrainingPlanError(
            422, "too_many_steps", f"A training plan can have at most {STEPS_MAX} steps."
        )
    existing = {s.id: s for s in live_steps(session, plan.id)}
    seen: set[str] = set()
    for number, step in enumerate(steps, start=1):
        if not 1 <= step.repeats <= STEP_REPEATS_MAX:
            raise TrainingPlanError(
                422,
                "invalid_step",
                f"Step {number}: repeat it between 1 and {STEP_REPEATS_MAX} times.",
            )
        if step.label is not None and len(step.label.strip()) > STEP_LABEL_MAX_LENGTH:
            raise TrainingPlanError(
                422,
                "invalid_step",
                f"Step {number}: the label must be at most {STEP_LABEL_MAX_LENGTH} characters.",
            )
        if step.id is not None:
            if step.id not in existing or step.id in seen:
                raise TrainingPlanError(
                    422, "invalid_step", f"Step {number} isn't a step of this training plan."
                )
            seen.add(step.id)
        if step.split_config_id is None:
            # Only a step that already lost its run plan may stay without
            # one (T3), so it can be swapped later.
            current = existing.get(step.id) if step.id else None
            if current is None or current.split_config_id is not None:
                raise TrainingPlanError(422, "invalid_step", f"Step {number}: choose a run plan.")
        elif library.visible_config(session, plan.user_id, step.split_config_id) is None:
            raise TrainingPlanError(
                422, "invalid_step", f"Step {number}: that run plan wasn't found."
            )


def save_steps(
    session: Session,
    plan: TrainingPlan,
    steps: Sequence[StepInput],
    *,
    now: datetime | None = None,
) -> None:
    """Replaces the plan's step list (§2.2): existing steps by id keep their
    ticks, new ones are added, missing ones are soft-deleted. Then the
    active attempt's status is re-evaluated."""
    _check_steps(session, plan, steps)
    write_steps(session, plan, steps, now=now)


def write_steps(
    session: Session,
    plan: TrainingPlan,
    steps: Sequence[StepInput],
    *,
    now: datetime | None = None,
) -> None:
    """save_steps without the editor's checks, for steps the caller has
    already resolved (a synced template or an imported file, #313): their
    run plan may be missing, and existing ids must be the plan's live
    steps."""
    now = now or datetime.now(UTC)
    existing = {s.id: s for s in live_steps(session, plan.id)}
    kept: set[str] = set()
    for position, step in enumerate(steps):
        label = (step.label or "").strip() or None
        if step.id is not None:
            row = existing[step.id]
            kept.add(row.id)
            changed = (row.position, row.label, row.split_config_id, row.repeats) != (
                position,
                label,
                step.split_config_id,
                step.repeats,
            )
            if changed:
                row.position = position
                row.label = label
                row.split_config_id = step.split_config_id
                row.repeats = step.repeats
                row.updated_at = now
        else:
            session.add(
                TrainingPlanStep(
                    uid=step.uid or new_uid(),
                    training_plan_id=plan.id,
                    position=position,
                    label=label,
                    split_config_id=step.split_config_id,
                    repeats=step.repeats,
                    created_at=now,
                    updated_at=now,
                )
            )
    for step_id, row in existing.items():
        if step_id not in kept:
            row.removed_at = now
            row.updated_at = now
    session.flush()
    attempt = active_attempt(session, plan.id)
    if attempt is not None:
        refresh_status(session, attempt, now)


def copy_plan(session: Session, plan: TrainingPlan) -> TrainingPlan:
    """A new own plan with the same name (plus " (copy)" when taken),
    description and steps, using the same run plans. Progress stays with
    the original's attempts."""
    now = datetime.now(UTC)
    copy = TrainingPlan(
        user_id=plan.user_id,
        name=library.copy_name(plan.name, own_names(session, plan.user_id)),
        description=plan.description,
        created_at=now,
        updated_at=now,
    )
    session.add(copy)
    session.flush()
    write_steps(
        session,
        copy,
        [
            StepInput(id=None, split_config_id=s.split_config_id, repeats=s.repeats, label=s.label)
            for s in live_steps(session, plan.id)
        ],
        now=now,
    )
    return copy


def delete_plan(session: Session, plan: TrainingPlan) -> None:
    """The plan with its steps, attempts and completions (§2.5)."""
    attempt_ids = select(TrainingPlanAttempt.id).where(
        TrainingPlanAttempt.training_plan_id == plan.id
    )
    session.execute(
        delete(TrainingPlanCompletion).where(TrainingPlanCompletion.attempt_id.in_(attempt_ids))
    )
    session.execute(
        delete(TrainingPlanAttempt).where(TrainingPlanAttempt.training_plan_id == plan.id)
    )
    session.execute(delete(TrainingPlanStep).where(TrainingPlanStep.training_plan_id == plan.id))
    session.flush()
    session.delete(plan)
    session.flush()


def delete_user_training_plans(session: Session, user_id: str) -> None:
    """Everything training-plan related a user owns; for user deletion.
    Before their run plans go, which the steps reference."""
    plan_ids = select(TrainingPlan.id).where(TrainingPlan.user_id == user_id)
    attempt_ids = select(TrainingPlanAttempt.id).where(
        TrainingPlanAttempt.training_plan_id.in_(plan_ids)
    )
    session.execute(
        delete(TrainingPlanCompletion).where(TrainingPlanCompletion.attempt_id.in_(attempt_ids))
    )
    session.execute(
        delete(TrainingPlanAttempt).where(TrainingPlanAttempt.training_plan_id.in_(plan_ids))
    )
    session.execute(delete(TrainingPlanStep).where(TrainingPlanStep.training_plan_id.in_(plan_ids)))
    session.execute(delete(TrainingPlan).where(TrainingPlan.user_id == user_id))


def attempt_count(session: Session, plan_id: str) -> int:
    return int(
        session.execute(
            select(func.count())
            .select_from(TrainingPlanAttempt)
            .where(TrainingPlanAttempt.training_plan_id == plan_id)
        ).scalar_one()
    )


# --- attempts ------------------------------------------------------------------


def start_attempt(
    session: Session, plan: TrainingPlan, *, uid: str | None = None
) -> tuple[TrainingPlanAttempt, bool]:
    """(attempt, created). A uid the plan already has an attempt for
    returns that attempt (a retried request); a second active attempt is a
    409 (T5)."""
    if uid is not None:
        if not valid_uid(uid):
            raise TrainingPlanError(422, "invalid_uid", "That uid isn't valid.")
        existing = session.execute(
            select(TrainingPlanAttempt).where(TrainingPlanAttempt.uid == uid)
        ).scalar_one_or_none()
        if existing is not None:
            if existing.training_plan_id != plan.id:
                raise TrainingPlanError(409, "uid_conflict", "That uid is already in use.")
            return existing, False
    if not live_steps(session, plan.id):
        raise TrainingPlanError(422, "no_steps", "Add a step before starting this training plan.")
    if active_attempt(session, plan.id) is not None:
        raise TrainingPlanError(
            409, "attempt_active", "This training plan has already been started."
        )
    attempt = TrainingPlanAttempt(
        uid=uid or new_uid(),
        training_plan_id=plan.id,
        user_id=plan.user_id,
        status=ATTEMPT_ACTIVE,
        started_at=datetime.now(UTC),
    )
    session.add(attempt)
    try:
        with session.begin_nested():
            session.flush()
    except IntegrityError as exc:
        session.rollback()
        raise TrainingPlanError(
            409, "attempt_active", "This training plan has already been started."
        ) from exc
    return attempt, True


def abandon_attempt(session: Session, attempt: TrainingPlanAttempt) -> None:
    if attempt.status == ATTEMPT_ABANDONED:
        return
    if attempt.status != ATTEMPT_ACTIVE:
        raise TrainingPlanError(
            409, "not_active", "Only a training plan in progress can be abandoned."
        )
    attempt.status = ATTEMPT_ABANDONED
    attempt.ended_at = datetime.now(UTC)
    session.flush()


# --- completions ---------------------------------------------------------------


def activity_totals(session: Session, activity: Activity) -> tuple[float | None, float | None]:
    """(timer seconds, distance metres): the analysis's when it's done,
    else what the phone reported."""
    analysis = session.get(ActivityAnalysis, activity.id)
    if analysis is not None and analysis.status == AnalysisStatus.done:
        timer = analysis.elapsed_seconds
        if timer is None:
            timer = analysis.moving_seconds
        return timer, analysis.distance_meters
    summary = activity.client_summary or {}
    timer = summary.get("moving_seconds")
    distance = summary.get("distance_meters")
    return (
        float(timer) if isinstance(timer, (int, float)) else None,
        float(distance) if isinstance(distance, (int, float)) else None,
    )


def step_plan(session: Session, user_id: str, step: TrainingPlanStep) -> dict[str, Any] | None:
    """The run plan JSON a step's tolerance is judged against: its current
    (customised, for a template) plan, hidden ones included."""
    if step.split_config_id is None:
        return None
    visible = library.visible_config(session, user_id, step.split_config_id)
    return visible.config.effective_plan if visible else None


def check_activity(
    session: Session, user_id: str, step: TrainingPlanStep, activity: Activity
) -> tolerance.ToleranceResult:
    timer, distance = activity_totals(session, activity)
    return tolerance.check(
        step_plan(session, user_id, step), timer_seconds=timer, distance_meters=distance
    )


def step_of(session: Session, attempt: TrainingPlanAttempt, step_id: str) -> TrainingPlanStep:
    step = session.execute(
        select(TrainingPlanStep).where(
            TrainingPlanStep.id == step_id,
            TrainingPlanStep.training_plan_id == attempt.training_plan_id,
        )
    ).scalar_one_or_none()
    if step is None:
        raise TrainingPlanError(404, "step_not_found", "That step isn't in this training plan.")
    if step.removed_at is not None:
        raise TrainingPlanError(
            422, "step_removed", "That step has been removed from the training plan."
        )
    return step


def own_activity(session: Session, user_id: str, activity_id: str) -> Activity:
    activity = session.execute(
        select(Activity).where(Activity.id == activity_id, Activity.user_id == user_id)
    ).scalar_one_or_none()
    if activity is None:
        raise TrainingPlanError(404, "activity_not_found", "Activity not found.")
    return activity


def completion_by_uid(session: Session, uid: str) -> TrainingPlanCompletion | None:
    return session.execute(
        select(TrainingPlanCompletion).where(TrainingPlanCompletion.uid == uid)
    ).scalar_one_or_none()


def default_repeat(session: Session, attempt: TrainingPlanAttempt, step: TrainingPlanStep) -> int:
    """The run a tick goes on when the client doesn't say: the step's first
    run not done yet, or its last run (an extra run) when they all are."""
    progress = progress_of(session, attempt).step(step.id)
    nxt = progress.next_repeat if progress else None
    return nxt if nxt is not None else step.repeats


def check_repeat(step: TrainingPlanStep, repeat: int) -> None:
    if not 1 <= repeat <= step.repeats:
        raise TrainingPlanError(422, "invalid_repeat", f"This step has runs 1 to {step.repeats}.")


def add_completion(
    session: Session,
    attempt: TrainingPlanAttempt,
    *,
    step_id: str,
    activity_id: str | None,
    repeat: int | None = None,
    completed_at: datetime | None = None,
    uid: str | None = None,
) -> tuple[TrainingPlanCompletion, bool]:
    """(completion, created). Idempotent by uid: the same uid again returns
    the first one unchanged. Any run of any step can be ticked, in any order
    (T6), a run already done takes extra runs, and an out-of-tolerance
    activity still counts (T7). With no `repeat`, the tick goes on the
    step's first run not done yet. An abandoned attempt takes no new ticks
    (a queued phone write is then dropped, §4.3)."""
    uid = uid or new_uid()
    if not valid_uid(uid):
        raise TrainingPlanError(422, "invalid_uid", "That uid isn't valid.")
    existing = completion_by_uid(session, uid)
    if existing is not None:
        if existing.attempt_id != attempt.id:
            raise TrainingPlanError(409, "uid_conflict", "That uid is already in use.")
        return existing, False
    if attempt.status == ATTEMPT_ABANDONED:
        raise TrainingPlanError(
            409, "attempt_abandoned", "This training plan attempt was abandoned."
        )
    step = step_of(session, attempt, step_id)
    if repeat is None:
        repeat = default_repeat(session, attempt, step)
    check_repeat(step, repeat)
    result: tolerance.ToleranceResult | None = None
    if activity_id is not None:
        activity = own_activity(session, attempt.user_id, activity_id)
        already = session.execute(
            select(TrainingPlanCompletion.id).where(
                TrainingPlanCompletion.attempt_id == attempt.id,
                TrainingPlanCompletion.activity_id == activity.id,
            )
        ).first()
        if already is not None:
            raise TrainingPlanError(
                409, "already_counted", "That activity already counts toward this training plan."
            )
        result = check_activity(session, attempt.user_id, step, activity)
        if completed_at is None:
            completed_at = activity.ended_at
    now = datetime.now(UTC)
    completion = TrainingPlanCompletion(
        uid=uid,
        attempt_id=attempt.id,
        step_id=step.id,
        activity_id=activity_id,
        repeat=repeat,
        completed_at=completed_at or now,
        tolerance=result.verdict if result else None,
        tolerance_detail=result.detail() if result else None,
        created_at=now,
    )
    session.add(completion)
    try:
        with session.begin_nested():
            session.flush()
    except IntegrityError as exc:
        # The same uid or activity raced in from another request.
        session.rollback()
        raise TrainingPlanError(
            409, "already_counted", "That tick has already been recorded."
        ) from exc
    refresh_status(session, attempt)
    return completion, True


def remove_completion(session: Session, completion: TrainingPlanCompletion) -> None:
    """Unchecking: the row goes, and a completed attempt may reopen."""
    attempt = session.get(TrainingPlanAttempt, completion.attempt_id)
    session.delete(completion)
    session.flush()
    if attempt is not None:
        refresh_status(session, attempt)


@dataclass
class ActivityTick:
    """One place an activity counts, for the activity page."""

    completion: TrainingPlanCompletion
    attempt: TrainingPlanAttempt
    plan: TrainingPlan
    step: TrainingPlanStep


def ticks_for_activity(session: Session, user_id: str, activity_id: str) -> list[ActivityTick]:
    rows = session.execute(
        select(TrainingPlanCompletion, TrainingPlanAttempt, TrainingPlan, TrainingPlanStep)
        .join(TrainingPlanAttempt, TrainingPlanAttempt.id == TrainingPlanCompletion.attempt_id)
        .join(TrainingPlan, TrainingPlan.id == TrainingPlanAttempt.training_plan_id)
        .join(TrainingPlanStep, TrainingPlanStep.id == TrainingPlanCompletion.step_id)
        .where(
            TrainingPlanCompletion.activity_id == activity_id,
            TrainingPlanAttempt.user_id == user_id,
        )
        .order_by(TrainingPlan.name, TrainingPlanAttempt.started_at)
    )
    return [ActivityTick(c, a, p, s) for c, a, p, s in rows]


def active_attempts(
    session: Session, user_id: str
) -> list[tuple[TrainingPlan, TrainingPlanAttempt]]:
    rows = session.execute(
        select(TrainingPlan, TrainingPlanAttempt)
        .join(TrainingPlanAttempt, TrainingPlanAttempt.training_plan_id == TrainingPlan.id)
        .where(TrainingPlan.user_id == user_id, TrainingPlanAttempt.status == ATTEMPT_ACTIVE)
        .order_by(TrainingPlan.name)
    )
    return [(p, a) for p, a in rows]


def run_title(step: TrainingPlanStep, steps: Sequence[TrainingPlanStep], repeat: int) -> str:
    """ "Week 2, run 2 of 3"; just the step's title when it has one run."""
    title = step_title(step, steps)
    return title if step.repeats == 1 else f"{title}, run {repeat} of {step.repeats}"


def step_title(step: TrainingPlanStep, steps: Sequence[TrainingPlanStep]) -> str:
    """ "Week 2" or, with no label, "Step 3" by its place among the live steps."""
    if step.label:
        return step.label
    for number, other in enumerate(steps, start=1):
        if other.id == step.id:
            return f"Step {number}"
    return "Removed step"
