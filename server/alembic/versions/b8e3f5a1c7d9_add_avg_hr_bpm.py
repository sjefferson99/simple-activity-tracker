"""add activity_analyses.avg_hr_bpm (issue #244)

Revision ID: b8e3f5a1c7d9
Revises: f3b7d1c9e2a4
Create Date: 2026-12-01 12:00:00.000000

"""

from collections.abc import Sequence

import sqlalchemy as sa

from alembic import op

# revision identifiers, used by Alembic.
revision: str = "b8e3f5a1c7d9"
down_revision: str | Sequence[str] | None = "f3b7d1c9e2a4"
branch_labels: str | Sequence[str] | None = None
depends_on: str | Sequence[str] | None = None


def upgrade() -> None:
    """Upgrade schema."""
    # No backfill: no stored result has heart_rate until the ANALYSIS_VERSION
    # 15 re-analysis rewrites it, which also fills this column.
    op.add_column("activity_analyses", sa.Column("avg_hr_bpm", sa.Float(), nullable=True))


def downgrade() -> None:
    """Downgrade schema."""
    op.drop_column("activity_analyses", "avg_hr_bpm")
