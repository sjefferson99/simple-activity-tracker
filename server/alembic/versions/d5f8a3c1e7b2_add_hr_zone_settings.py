"""add users.resting_hr_bpm and users.hr_zones (issue #248)

Revision ID: d5f8a3c1e7b2
Revises: a7c3e9f1b5d2
Create Date: 2026-12-08 18:00:00.000000

"""

from collections.abc import Sequence

import sqlalchemy as sa

from alembic import op

# revision identifiers, used by Alembic.
revision: str = "d5f8a3c1e7b2"
down_revision: str | Sequence[str] | None = "a7c3e9f1b5d2"
branch_labels: str | Sequence[str] | None = None
depends_on: str | Sequence[str] | None = None


def upgrade() -> None:
    """Upgrade schema."""
    # Both nullable with no backfill: null means no resting HR and the
    # default zones, which is what every existing user has.
    with op.batch_alter_table("users") as batch_op:
        batch_op.add_column(sa.Column("resting_hr_bpm", sa.Integer(), nullable=True))
        batch_op.add_column(sa.Column("hr_zones", sa.JSON(), nullable=True))


def downgrade() -> None:
    """Downgrade schema."""
    with op.batch_alter_table("users") as batch_op:
        batch_op.drop_column("hr_zones")
        batch_op.drop_column("resting_hr_bpm")
