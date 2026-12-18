"""Training plans (issue #311, docs/TRAINING-PLANS-PLAN.md §3.1): an ordered
list of steps, each a run plan run a number of times, worked through by an
attempt. The definition (TrainingPlan, TrainingPlanStep) never holds
progress: Start creates a TrainingPlanAttempt, and each tick against a step
is a TrainingPlanCompletion (decision T4).

No ON DELETE cascades and no relationship()s (repo convention): deletes go
through app.training_plans.service, which app.cascades and the run plan
delete paths call."""

from datetime import datetime
from typing import Any

from sqlalchemy import ForeignKey, Index, Integer, String, Text, text
from sqlalchemy.orm import Mapped, mapped_column
from sqlalchemy.types import JSON

from app.models.base import Base
from app.models.types import TZDateTime
from app.models.user import _new_uuid

ATTEMPT_ACTIVE = "active"
ATTEMPT_COMPLETED = "completed"
ATTEMPT_ABANDONED = "abandoned"
ATTEMPT_STATUSES = (ATTEMPT_ACTIVE, ATTEMPT_COMPLETED, ATTEMPT_ABANDONED)


class TrainingPlan(Base):
    """A row with `source_id` set is a read-only *template* synced from one
    of the user's split repos (issue #313, docs/TRAINING-PLANS-PLAN.md §5),
    like a run plan template: started directly, never edited, and left out
    of name uniqueness so an own plan can never clash with one."""

    __tablename__ = "training_plans"
    __table_args__ = (
        # Partial indexes, as for split_configs: own plans are unique by
        # name and by uid per user; templates by uid per source.
        Index(
            "uq_training_plans_own_name",
            "user_id",
            "name",
            unique=True,
            sqlite_where=text("source_id IS NULL"),
            postgresql_where=text("source_id IS NULL"),
        ),
        Index(
            "uq_training_plans_own_uid",
            "user_id",
            "uid",
            unique=True,
            sqlite_where=text("source_id IS NULL"),
            postgresql_where=text("source_id IS NULL"),
        ),
        Index(
            "uq_training_plans_source_uid",
            "source_id",
            "uid",
            unique=True,
            sqlite_where=text("source_id IS NOT NULL"),
            postgresql_where=text("source_id IS NOT NULL"),
        ),
    )

    id: Mapped[str] = mapped_column(String(36), primary_key=True, default=_new_uuid)
    # Stable identity across instances, as for run plans: export files and
    # library templates (part 3, #313) carry it.
    uid: Mapped[str] = mapped_column(String(36), nullable=False, default=_new_uuid)
    user_id: Mapped[str] = mapped_column(ForeignKey("users.id"), nullable=False, index=True)
    name: Mapped[str] = mapped_column(String(200), nullable=False)
    description: Mapped[str | None] = mapped_column(Text, nullable=True)
    # Templates (#313): the repo it came from, the folder's path in the repo
    # ("" for the top folder) and the file's path. All null for own plans.
    source_id: Mapped[str | None] = mapped_column(
        ForeignKey("split_sources.id"), nullable=True, index=True
    )
    folder: Mapped[str | None] = mapped_column(String(200), nullable=True)
    source_path: Mapped[str | None] = mapped_column(String(500), nullable=True)
    created_at: Mapped[datetime] = mapped_column(TZDateTime, nullable=False)
    updated_at: Mapped[datetime] = mapped_column(TZDateTime, nullable=False)

    @property
    def is_template(self) -> bool:
        return self.source_id is not None


class TrainingPlanStep(Base):
    """One position in a training plan. `split_config_id` references the run
    plan (own or template) so a fix to it shows up here (T3); null once that
    run plan is deleted ("run plan missing"). A step removed in the editor is
    soft-deleted (`removed_at`, §2.2) so its completions stay in history."""

    __tablename__ = "training_plan_steps"

    id: Mapped[str] = mapped_column(String(36), primary_key=True, default=_new_uuid)
    uid: Mapped[str] = mapped_column(String(36), nullable=False, default=_new_uuid)
    training_plan_id: Mapped[str] = mapped_column(
        ForeignKey("training_plans.id"), nullable=False, index=True
    )
    position: Mapped[int] = mapped_column(Integer, nullable=False)
    label: Mapped[str | None] = mapped_column(String(100), nullable=True)
    split_config_id: Mapped[str | None] = mapped_column(
        ForeignKey("split_configs.id"), nullable=True, index=True
    )
    repeats: Mapped[int] = mapped_column(Integer, nullable=False)
    removed_at: Mapped[datetime | None] = mapped_column(TZDateTime, nullable=True)
    created_at: Mapped[datetime] = mapped_column(TZDateTime, nullable=False)
    updated_at: Mapped[datetime] = mapped_column(TZDateTime, nullable=False)


class TrainingPlanAttempt(Base):
    """One go through a training plan: active, then completed (every step
    done, §2.1) or abandoned. At most one active attempt per training plan
    (T5), enforced by a partial unique index."""

    __tablename__ = "training_plan_attempts"
    __table_args__ = (
        Index(
            "uq_training_plan_attempts_one_active",
            "training_plan_id",
            unique=True,
            sqlite_where=text("status = 'active'"),
            postgresql_where=text("status = 'active'"),
        ),
        Index("uq_training_plan_attempts_uid", "uid", unique=True),
    )

    id: Mapped[str] = mapped_column(String(36), primary_key=True, default=_new_uuid)
    # Client-generated allowed, so the phone can name an attempt it started
    # (the start itself stays online-only, §4.3).
    uid: Mapped[str] = mapped_column(String(36), nullable=False, default=_new_uuid)
    training_plan_id: Mapped[str] = mapped_column(
        ForeignKey("training_plans.id"), nullable=False, index=True
    )
    user_id: Mapped[str] = mapped_column(ForeignKey("users.id"), nullable=False, index=True)
    status: Mapped[str] = mapped_column(String(20), nullable=False)
    started_at: Mapped[datetime] = mapped_column(TZDateTime, nullable=False)
    ended_at: Mapped[datetime | None] = mapped_column(TZDateTime, nullable=True)


class TrainingPlanCompletion(Base):
    """One tick against one run of a step within an attempt (`repeat`, 1 to
    the step's repeats): from an activity, or marked done with no activity
    (`activity_id` null). A run is done when it has a tick; more ticks on
    the same run are extra runs, kept but counted once. Unchecking deletes
    the row. `uid` is the client's idempotency key, so a queued phone write
    replayed twice is still one row."""

    __tablename__ = "training_plan_completions"
    __table_args__ = (
        Index("uq_training_plan_completions_uid", "uid", unique=True),
        # One activity, one tick per attempt (§2.4).
        Index(
            "uq_training_plan_completions_attempt_activity",
            "attempt_id",
            "activity_id",
            unique=True,
            sqlite_where=text("activity_id IS NOT NULL"),
            postgresql_where=text("activity_id IS NOT NULL"),
        ),
    )

    id: Mapped[str] = mapped_column(String(36), primary_key=True, default=_new_uuid)
    uid: Mapped[str] = mapped_column(String(36), nullable=False, default=_new_uuid)
    attempt_id: Mapped[str] = mapped_column(
        ForeignKey("training_plan_attempts.id"), nullable=False, index=True
    )
    step_id: Mapped[str] = mapped_column(
        ForeignKey("training_plan_steps.id"), nullable=False, index=True
    )
    activity_id: Mapped[str | None] = mapped_column(
        ForeignKey("activities.id"), nullable=True, index=True
    )
    # Which run of the step, 1-based. Above the step's repeats (after they
    # were lowered) it's history, not counted.
    repeat: Mapped[int] = mapped_column(Integer, nullable=False)
    completed_at: Mapped[datetime] = mapped_column(TZDateTime, nullable=False)
    # in_tolerance / too_short / no_check; null for "marked done".
    tolerance: Mapped[str | None] = mapped_column(String(20), nullable=True)
    # {planned, actual, unit, ratio}: see app.training_plans.tolerance.
    tolerance_detail: Mapped[dict[str, Any] | None] = mapped_column(JSON, nullable=True)
    created_at: Mapped[datetime] = mapped_column(TZDateTime, nullable=False)
