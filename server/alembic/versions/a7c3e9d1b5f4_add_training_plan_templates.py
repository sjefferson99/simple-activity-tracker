"""add training plan templates: source, folder, partial unique indexes (issue #313)

Revision ID: a7c3e9d1b5f4
Revises: e5b1c8d3a7f2
Create Date: 2026-12-17 12:00:00.000000

"""

from collections.abc import Sequence

import sqlalchemy as sa

from alembic import op

# revision identifiers, used by Alembic.
revision: str = "a7c3e9d1b5f4"
down_revision: str | Sequence[str] | None = "e5b1c8d3a7f2"
branch_labels: str | Sequence[str] | None = None
depends_on: str | Sequence[str] | None = None

_OWN = sa.text("source_id IS NULL")
_TEMPLATE = sa.text("source_id IS NOT NULL")


def upgrade() -> None:
    """Upgrade schema. Every existing training plan is an own plan
    (source_id null), so the partial indexes hold for existing rows."""
    op.drop_index("uq_training_plans_user_name", table_name="training_plans")
    op.drop_index("uq_training_plans_user_uid", table_name="training_plans")
    with op.batch_alter_table("training_plans") as batch_op:
        batch_op.add_column(sa.Column("source_id", sa.String(length=36), nullable=True))
        batch_op.add_column(sa.Column("folder", sa.String(length=200), nullable=True))
        batch_op.add_column(sa.Column("source_path", sa.String(length=500), nullable=True))
        batch_op.create_foreign_key(
            "fk_training_plans_source_id", "split_sources", ["source_id"], ["id"]
        )
    op.create_index(op.f("ix_training_plans_source_id"), "training_plans", ["source_id"])
    op.create_index(
        "uq_training_plans_own_name",
        "training_plans",
        ["user_id", "name"],
        unique=True,
        sqlite_where=_OWN,
        postgresql_where=_OWN,
    )
    op.create_index(
        "uq_training_plans_own_uid",
        "training_plans",
        ["user_id", "uid"],
        unique=True,
        sqlite_where=_OWN,
        postgresql_where=_OWN,
    )
    op.create_index(
        "uq_training_plans_source_uid",
        "training_plans",
        ["source_id", "uid"],
        unique=True,
        sqlite_where=_TEMPLATE,
        postgresql_where=_TEMPLATE,
    )


def downgrade() -> None:
    """Downgrade schema. Template training plans and their attempts are
    deleted (older code can't tell them apart from own plans)."""
    op.execute(
        "DELETE FROM training_plan_completions WHERE attempt_id IN ("
        "SELECT a.id FROM training_plan_attempts a JOIN training_plans p "
        "ON p.id = a.training_plan_id WHERE p.source_id IS NOT NULL)"
    )
    op.execute(
        "DELETE FROM training_plan_attempts WHERE training_plan_id IN ("
        "SELECT id FROM training_plans WHERE source_id IS NOT NULL)"
    )
    op.execute(
        "DELETE FROM training_plan_steps WHERE training_plan_id IN ("
        "SELECT id FROM training_plans WHERE source_id IS NOT NULL)"
    )
    op.execute("DELETE FROM training_plans WHERE source_id IS NOT NULL")
    op.drop_index("uq_training_plans_source_uid", table_name="training_plans")
    op.drop_index("uq_training_plans_own_uid", table_name="training_plans")
    op.drop_index("uq_training_plans_own_name", table_name="training_plans")
    op.drop_index(op.f("ix_training_plans_source_id"), table_name="training_plans")
    with op.batch_alter_table("training_plans") as batch_op:
        batch_op.drop_constraint("fk_training_plans_source_id", type_="foreignkey")
        batch_op.drop_column("source_path")
        batch_op.drop_column("folder")
        batch_op.drop_column("source_id")
    op.create_index(
        "uq_training_plans_user_name", "training_plans", ["user_id", "name"], unique=True
    )
    op.create_index("uq_training_plans_user_uid", "training_plans", ["user_id", "uid"], unique=True)
