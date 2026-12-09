"""add activity_analyses.avg_cadence and has_wheel_sensor (issue #250)

Revision ID: e9b4c2d7f1a3
Revises: d5f8a3c1e7b2
Create Date: 2026-12-08 20:00:00.000000

"""

from collections.abc import Sequence

import sqlalchemy as sa

from alembic import op

# revision identifiers, used by Alembic.
revision: str = "e9b4c2d7f1a3"
down_revision: str | Sequence[str] | None = "d5f8a3c1e7b2"
branch_labels: str | Sequence[str] | None = None
depends_on: str | Sequence[str] | None = None


def upgrade() -> None:
    """Upgrade schema."""
    # No backfill: the ANALYSIS_VERSION 22 re-analysis rewrites every stored
    # result (adding wheel_sensor), which also fills both columns.
    with op.batch_alter_table("activity_analyses") as batch_op:
        batch_op.add_column(sa.Column("avg_cadence", sa.Float(), nullable=True))
        batch_op.add_column(
            sa.Column("has_wheel_sensor", sa.Boolean(), nullable=False, server_default=sa.false())
        )


def downgrade() -> None:
    """Downgrade schema."""
    with op.batch_alter_table("activity_analyses") as batch_op:
        batch_op.drop_column("has_wheel_sensor")
        batch_op.drop_column("avg_cadence")
