"""add users.max_hr_bpm and activity_analyses.peak_hr_bpm (issue #245)

Revision ID: c4d9e2f6a8b1
Revises: b8e3f5a1c7d9
Create Date: 2026-12-02 12:00:00.000000

"""

from collections.abc import Sequence

import sqlalchemy as sa

from alembic import op

# revision identifiers, used by Alembic.
revision: str = "c4d9e2f6a8b1"
down_revision: str | Sequence[str] | None = "b8e3f5a1c7d9"
branch_labels: str | Sequence[str] | None = None
depends_on: str | Sequence[str] | None = None


def upgrade() -> None:
    """Upgrade schema."""
    op.add_column("users", sa.Column("max_hr_bpm", sa.Integer(), nullable=True))
    # No backfill: no stored result has heart_rate.peak_bpm until the
    # ANALYSIS_VERSION 16 re-analysis rewrites it, which also fills this.
    op.add_column("activity_analyses", sa.Column("peak_hr_bpm", sa.Float(), nullable=True))


def downgrade() -> None:
    """Downgrade schema."""
    op.drop_column("activity_analyses", "peak_hr_bpm")
    op.drop_column("users", "max_hr_bpm")
