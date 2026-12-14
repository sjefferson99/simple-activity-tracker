"""add training plans: plans, steps, attempts, completions (issue #311)

Revision ID: e5b1c8d3a7f2
Revises: d4a9e2b7c1f3
Create Date: 2026-12-14 12:00:00.000000

"""

from collections.abc import Sequence

import sqlalchemy as sa

from alembic import op
from app.models.types import TZDateTime

# revision identifiers, used by Alembic.
revision: str = "e5b1c8d3a7f2"
down_revision: str | Sequence[str] | None = "d4a9e2b7c1f3"
branch_labels: str | Sequence[str] | None = None
depends_on: str | Sequence[str] | None = None

_ACTIVE = sa.text("status = 'active'")
_HAS_ACTIVITY = sa.text("activity_id IS NOT NULL")


def upgrade() -> None:
    """Upgrade schema. New tables only (docs/TRAINING-PLANS-PLAN.md §3.1)."""
    op.create_table(
        "training_plans",
        sa.Column("id", sa.String(length=36), nullable=False),
        sa.Column("uid", sa.String(length=36), nullable=False),
        sa.Column("user_id", sa.String(length=36), nullable=False),
        sa.Column("name", sa.String(length=200), nullable=False),
        sa.Column("description", sa.Text(), nullable=True),
        sa.Column("created_at", TZDateTime(timezone=True), nullable=False),
        sa.Column("updated_at", TZDateTime(timezone=True), nullable=False),
        sa.ForeignKeyConstraint(["user_id"], ["users.id"]),
        sa.PrimaryKeyConstraint("id"),
    )
    op.create_index(op.f("ix_training_plans_user_id"), "training_plans", ["user_id"])
    op.create_index(
        "uq_training_plans_user_name", "training_plans", ["user_id", "name"], unique=True
    )
    op.create_index("uq_training_plans_user_uid", "training_plans", ["user_id", "uid"], unique=True)

    op.create_table(
        "training_plan_steps",
        sa.Column("id", sa.String(length=36), nullable=False),
        sa.Column("uid", sa.String(length=36), nullable=False),
        sa.Column("training_plan_id", sa.String(length=36), nullable=False),
        sa.Column("position", sa.Integer(), nullable=False),
        sa.Column("label", sa.String(length=100), nullable=True),
        sa.Column("split_config_id", sa.String(length=36), nullable=True),
        sa.Column("repeats", sa.Integer(), nullable=False),
        sa.Column("removed_at", TZDateTime(timezone=True), nullable=True),
        sa.Column("created_at", TZDateTime(timezone=True), nullable=False),
        sa.Column("updated_at", TZDateTime(timezone=True), nullable=False),
        sa.ForeignKeyConstraint(["training_plan_id"], ["training_plans.id"]),
        sa.ForeignKeyConstraint(["split_config_id"], ["split_configs.id"]),
        sa.PrimaryKeyConstraint("id"),
    )
    op.create_index(
        op.f("ix_training_plan_steps_training_plan_id"),
        "training_plan_steps",
        ["training_plan_id"],
    )
    op.create_index(
        op.f("ix_training_plan_steps_split_config_id"),
        "training_plan_steps",
        ["split_config_id"],
    )

    op.create_table(
        "training_plan_attempts",
        sa.Column("id", sa.String(length=36), nullable=False),
        sa.Column("uid", sa.String(length=36), nullable=False),
        sa.Column("training_plan_id", sa.String(length=36), nullable=False),
        sa.Column("user_id", sa.String(length=36), nullable=False),
        sa.Column("status", sa.String(length=20), nullable=False),
        sa.Column("started_at", TZDateTime(timezone=True), nullable=False),
        sa.Column("ended_at", TZDateTime(timezone=True), nullable=True),
        sa.ForeignKeyConstraint(["training_plan_id"], ["training_plans.id"]),
        sa.ForeignKeyConstraint(["user_id"], ["users.id"]),
        sa.PrimaryKeyConstraint("id"),
    )
    op.create_index(
        op.f("ix_training_plan_attempts_training_plan_id"),
        "training_plan_attempts",
        ["training_plan_id"],
    )
    op.create_index(
        op.f("ix_training_plan_attempts_user_id"), "training_plan_attempts", ["user_id"]
    )
    op.create_index(
        "uq_training_plan_attempts_one_active",
        "training_plan_attempts",
        ["training_plan_id"],
        unique=True,
        sqlite_where=_ACTIVE,
        postgresql_where=_ACTIVE,
    )
    op.create_index("uq_training_plan_attempts_uid", "training_plan_attempts", ["uid"], unique=True)

    op.create_table(
        "training_plan_completions",
        sa.Column("id", sa.String(length=36), nullable=False),
        sa.Column("uid", sa.String(length=36), nullable=False),
        sa.Column("attempt_id", sa.String(length=36), nullable=False),
        sa.Column("step_id", sa.String(length=36), nullable=False),
        sa.Column("activity_id", sa.String(length=36), nullable=True),
        sa.Column("repeat", sa.Integer(), nullable=False),
        sa.Column("completed_at", TZDateTime(timezone=True), nullable=False),
        sa.Column("tolerance", sa.String(length=20), nullable=True),
        sa.Column("tolerance_detail", sa.JSON(), nullable=True),
        sa.Column("created_at", TZDateTime(timezone=True), nullable=False),
        sa.ForeignKeyConstraint(["attempt_id"], ["training_plan_attempts.id"]),
        sa.ForeignKeyConstraint(["step_id"], ["training_plan_steps.id"]),
        sa.ForeignKeyConstraint(["activity_id"], ["activities.id"]),
        sa.PrimaryKeyConstraint("id"),
    )
    for column in ("attempt_id", "step_id", "activity_id"):
        op.create_index(
            op.f(f"ix_training_plan_completions_{column}"),
            "training_plan_completions",
            [column],
        )
    op.create_index(
        "uq_training_plan_completions_uid", "training_plan_completions", ["uid"], unique=True
    )
    op.create_index(
        "uq_training_plan_completions_attempt_activity",
        "training_plan_completions",
        ["attempt_id", "activity_id"],
        unique=True,
        sqlite_where=_HAS_ACTIVITY,
        postgresql_where=_HAS_ACTIVITY,
    )


def downgrade() -> None:
    """Downgrade schema. Training plans and their history are lost."""
    op.drop_table("training_plan_completions")
    op.drop_table("training_plan_attempts")
    op.drop_table("training_plan_steps")
    op.drop_table("training_plans")
