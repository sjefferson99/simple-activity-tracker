"""add users.core_paces (issue #277)

Revision ID: b8d4f2a6c9e1
Revises: e9b4c2d7f1a3
Create Date: 2026-12-09 12:00:00.000000

"""

from collections.abc import Sequence

import sqlalchemy as sa

from alembic import op

# revision identifiers, used by Alembic.
revision: str = "b8d4f2a6c9e1"
down_revision: str | Sequence[str] | None = "e9b4c2d7f1a3"
branch_labels: str | Sequence[str] | None = None
depends_on: str | Sequence[str] | None = None


def upgrade() -> None:
    """Upgrade schema."""
    # No backfill: core paces start unset (docs/RUN-PACES-PLAN.md P1).
    with op.batch_alter_table("users") as batch_op:
        batch_op.add_column(sa.Column("core_paces", sa.JSON(), nullable=True))


def downgrade() -> None:
    """Downgrade schema."""
    with op.batch_alter_table("users") as batch_op:
        batch_op.drop_column("core_paces")
