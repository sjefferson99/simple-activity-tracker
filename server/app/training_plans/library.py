"""Training plans in the split library and as files (issue #313,
docs/TRAINING-PLANS-PLAN.md §5): template training plans synced from a
repo, and export/import of a user's own.

Templates are per-user rows, like run plan templates: each user's sync of a
source writes their own copy, so a template's steps reference that user's
template run plans (resolved by `uid` within the same source). Templates are
read-only and started directly; progress lives in attempts, never in the
template (T4).

Callers own the transaction: nothing here commits."""

import uuid
from dataclasses import dataclass, field
from datetime import UTC, datetime

from sqlalchemy import select
from sqlalchemy.orm import Session

from app.models.split_config import SplitConfig
from app.models.split_source import SplitSource
from app.models.training_plan import TrainingPlan, TrainingPlanAttempt
from app.split_library import files as run_plan_files
from app.split_library import library as split_library
from app.training_plans import files, service
from app.validation import SPLIT_CONFIG_NAME_MAX_LENGTH

# --- templates -----------------------------------------------------------------


@dataclass
class TemplateSyncResult:
    added: int = 0
    updated: int = 0
    removed: int = 0
    warnings: list[str] = field(default_factory=list)


def _step_uid(plan_uid: str, index: int, uid: str | None) -> str:
    """A step's uid from its file, or derived from its plan and place,
    which is stable while the steps aren't reordered."""
    if uid:
        return uid
    return str(uuid.uuid5(uuid.NAMESPACE_URL, f"training-plan:{plan_uid}#step-{index}"))


def _step_inputs(
    plan: TrainingPlan | None,
    session: Session,
    parsed: files.ParsedTrainingPlan,
    plan_uid: str,
    run_plan_ids: dict[str, str],
) -> tuple[list[service.StepInput], list[int]]:
    """The parsed steps as the editor's step list, matching the plan's
    existing steps by uid so their ticks stay with them. Also the numbers
    of steps whose run plan wasn't found (kept as "run plan missing")."""
    existing = (
        {s.uid: s.id for s in service.live_steps(session, plan.id)} if plan is not None else {}
    )
    inputs: list[service.StepInput] = []
    unresolved: list[int] = []
    used: set[str] = set()
    for index, step in enumerate(parsed.steps):
        uid = _step_uid(plan_uid, index, step.uid)
        if uid in used:
            # Two steps with the same uid: the later one gets a uid from its
            # place instead, the same on every sync so its ticks stay.
            uid = _step_uid(plan_uid, index, None)
        used.add(uid)
        config_id = run_plan_ids.get(step.run_plan_uid) if step.run_plan_uid else None
        if config_id is None:
            unresolved.append(index + 1)
        inputs.append(
            service.StepInput(
                id=existing.get(uid),
                split_config_id=config_id,
                repeats=step.repeats,
                label=step.label,
                uid=uid,
            )
        )
    return inputs, unresolved


def _steps_signature(
    session: Session, plan: TrainingPlan
) -> list[tuple[str, str | None, int, str | None]]:
    return [
        (s.uid, s.split_config_id, s.repeats, s.label) for s in service.live_steps(session, plan.id)
    ]


def _has_attempts(session: Session, plan: TrainingPlan) -> bool:
    return (
        session.execute(
            select(TrainingPlanAttempt.id).where(TrainingPlanAttempt.training_plan_id == plan.id)
        ).first()
        is not None
    )


def _free_name(name: str, taken: set[str]) -> str:
    if name not in taken:
        return name
    n = 2
    while True:
        suffix = f" ({n})"
        candidate = name[: SPLIT_CONFIG_NAME_MAX_LENGTH - len(suffix)].rstrip() + suffix
        if candidate not in taken:
            return candidate
        n += 1


def detach_template(session: Session, plan: TrainingPlan) -> None:
    """A template whose file or repo is going away but which has attempts
    becomes an own plan, so its history isn't lost. Its steps keep their
    run plans while those exist; they show "run plan missing" once the
    repo's run plans go too."""
    own_uids = {
        uid
        for (uid,) in session.execute(
            select(TrainingPlan.uid).where(
                TrainingPlan.user_id == plan.user_id, TrainingPlan.source_id.is_(None)
            )
        )
    }
    if plan.uid in own_uids:
        plan.uid = service.new_uid()
    plan.name = _free_name(plan.name, service.own_names(session, plan.user_id))
    plan.source_id = None
    plan.folder = None
    plan.source_path = None
    plan.updated_at = datetime.now(UTC)
    session.flush()


def _remove_template(session: Session, plan: TrainingPlan) -> None:
    if _has_attempts(session, plan):
        detach_template(session, plan)
    else:
        service.delete_plan(session, plan)


def remove_source_templates(session: Session, source: SplitSource) -> None:
    """Before a repo is removed: its training plans go, except those with
    attempts, which become own plans."""
    rows = session.execute(select(TrainingPlan).where(TrainingPlan.source_id == source.id))
    for plan in list(rows.scalars()):
        _remove_template(session, plan)


def sync_templates(
    session: Session,
    source: SplitSource,
    parsed: dict[str, tuple[str, files.ParsedTrainingPlan]],
    now: datetime,
) -> TemplateSyncResult:
    """Makes the source's template training plans match its repo: `parsed`
    is uid → (path in the repo, plan). Call after the source's run plan
    templates are synced, since steps resolve against them."""
    result = TemplateSyncResult()
    run_plan_ids = {
        uid: config_id
        for uid, config_id in session.execute(
            select(SplitConfig.uid, SplitConfig.id).where(SplitConfig.source_id == source.id)
        )
    }
    existing = {
        p.uid: p
        for p in session.execute(
            select(TrainingPlan).where(TrainingPlan.source_id == source.id)
        ).scalars()
    }
    for uid, (relative, item) in parsed.items():
        folder = relative.rsplit("/", 1)[0] if "/" in relative else ""
        plan = existing.pop(uid, None)
        steps, unresolved = _step_inputs(plan, session, item, uid, run_plan_ids)
        for number in unresolved:
            result.warnings.append(f"{relative}: step {number}'s run plan isn't in this repo")
        if plan is None:
            plan = TrainingPlan(
                user_id=source.user_id,
                source_id=source.id,
                uid=uid,
                name=item.name,
                description=item.description,
                folder=folder,
                source_path=relative[:500],
                created_at=now,
                updated_at=now,
            )
            session.add(plan)
            session.flush()
            service.write_steps(session, plan, steps, now=now)
            result.added += 1
            continue
        before = (
            plan.name,
            plan.description,
            plan.folder,
            plan.source_path,
            _steps_signature(session, plan),
        )
        plan.name, plan.description = item.name, item.description
        plan.folder, plan.source_path = folder, relative[:500]
        service.write_steps(session, plan, steps, now=now)
        after = (
            plan.name,
            plan.description,
            plan.folder,
            plan.source_path,
            _steps_signature(session, plan),
        )
        if before != after:
            plan.updated_at = now
            result.updated += 1
    for plan in existing.values():
        _remove_template(session, plan)
        result.removed += 1
    session.flush()
    return result


def template_counts(session: Session, source_ids: list[str]) -> dict[tuple[str, str], int]:
    """Template training plans per (source id, folder), for the library page."""
    counts: dict[tuple[str, str], int] = {}
    if not source_ids:
        return counts
    rows = session.execute(
        select(TrainingPlan.source_id, TrainingPlan.folder).where(
            TrainingPlan.source_id.in_(source_ids)
        )
    )
    for source_id, folder in rows:
        key = (str(source_id), folder or "")
        counts[key] = counts.get(key, 0) + 1
    return counts


# --- export --------------------------------------------------------------------


def _for_file(
    session: Session, plan: TrainingPlan, config_uids: dict[str, str]
) -> files.PlanForFile:
    return files.PlanForFile(
        uid=plan.uid,
        name=plan.name,
        description=plan.description,
        steps=[
            files.StepForFile(
                uid=s.uid,
                label=s.label,
                run_plan_uid=config_uids.get(s.split_config_id) if s.split_config_id else None,
                repeats=s.repeats,
            )
            for s in service.live_steps(session, plan.id)
        ],
    )


def export_document(session: Session, user_id: str, plans: list[TrainingPlan]) -> dict[str, object]:
    """A bundle of `plans` with every run plan their steps use (templates
    included, under their folder's name), so it imports complete anywhere."""
    used: list[split_library.VisibleConfig] = []
    seen: set[str] = set()
    for plan in plans:
        for step in service.live_steps(session, plan.id):
            if step.split_config_id is None or step.split_config_id in seen:
                continue
            visible = split_library.visible_config(session, user_id, step.split_config_id)
            if visible is not None:
                seen.add(step.split_config_id)
                used.append(visible)
    config_uids = {v.config.id: v.config.uid for v in used}
    return files.bundle_document(
        [_for_file(session, p, config_uids) for p in plans],
        run_plan_files.bundle_entries([(v.config, v.folder_name) for v in used]),
    )


# --- import --------------------------------------------------------------------


@dataclass
class ImportResult:
    created: int = 0
    updated: int = 0
    renamed: list[str] = field(default_factory=list)
    # Run plans the file carried that this server didn't have yet.
    run_plans_created: int = 0
    errors: list[str] = field(default_factory=list)


def _run_plan_ids_by_uid(session: Session, user_id: str) -> dict[str, str]:
    """uid → id of the user's run plans: own ones win over templates."""
    rows = session.execute(
        select(SplitConfig.uid, SplitConfig.id, SplitConfig.source_id).where(
            SplitConfig.user_id == user_id
        )
    ).all()
    result = {uid: config_id for uid, config_id, source_id in rows if source_id is not None}
    result.update({uid: config_id for uid, config_id, source_id in rows if source_id is None})
    return result


def import_document(session: Session, user_id: str, document: files.ParsedDocument) -> ImportResult:
    """Adds the file's training plans to the user's own. A training plan
    whose uid is already one of theirs is replaced (its steps matched by
    uid, so ticks stay); a new one whose name is taken is renamed
    "Name (2)". A run plan the file carries is used from this server when
    it's already here (own or template, same uid), and otherwise added to
    the user's run plans; existing run plans are never changed."""
    result = ImportResult(errors=[f"Skipped {message}" for message in document.errors])
    run_plan_ids = _run_plan_ids_by_uid(session, user_id)
    missing = [c for c in document.run_plans if c.uid and c.uid not in run_plan_ids]
    if missing:
        added = split_library.import_configs(session, user_id, missing)
        result.run_plans_created = added.created
        result.renamed.extend(f"Run plan {line}" for line in added.renamed)
        run_plan_ids = _run_plan_ids_by_uid(session, user_id)

    own = {
        p.uid: p
        for p in session.execute(
            select(TrainingPlan).where(
                TrainingPlan.user_id == user_id, TrainingPlan.source_id.is_(None)
            )
        ).scalars()
    }
    taken = service.own_names(session, user_id)
    now = datetime.now(UTC)
    for item in document.training_plans:
        plan = own.get(item.uid) if item.uid else None
        plan_uid = item.uid or service.new_uid()
        steps, unresolved = _step_inputs(plan, session, item, plan_uid, run_plan_ids)
        if unresolved:
            numbers = ", ".join(str(n) for n in unresolved)
            result.errors.append(
                f"{item.name}: the run plan for step {numbers} wasn't in the file or on "
                "this server, so it shows as missing"
            )
        if plan is not None:
            taken.discard(plan.name)
            name = _free_name(item.name, taken)
            plan.name = name
            plan.description = item.description
            plan.updated_at = now
            service.write_steps(session, plan, steps, now=now)
            result.updated += 1
        else:
            name = _free_name(item.name, taken)
            plan = TrainingPlan(
                user_id=user_id,
                uid=plan_uid,
                name=name,
                description=item.description,
                created_at=now,
                updated_at=now,
            )
            session.add(plan)
            session.flush()
            service.write_steps(session, plan, steps, now=now)
            own[plan_uid] = plan
            result.created += 1
        if name != item.name:
            result.renamed.append(f"{item.name} → {name}")
        taken.add(name)
    session.flush()
    return result
