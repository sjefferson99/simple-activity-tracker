"""add users.core_paces_as (issue #277)

Revision ID: c3e7a1f5b9d2
Revises: b8d4f2a6c9e1
Create Date: 2026-12-09 15:00:00.000000

"""

from collections.abc import Sequence

import sqlalchemy as sa

from alembic import op

# revision identifiers, used by Alembic.
revision: str = "c3e7a1f5b9d2"
down_revision: str | Sequence[str] | None = "b8d4f2a6c9e1"
branch_labels: str | Sequence[str] | None = None
depends_on: str | Sequence[str] | None = None


def upgrade() -> None:
    """Upgrade schema."""
    # Null means the default, pace.
    with op.batch_alter_table("users") as batch_op:
        batch_op.add_column(sa.Column("core_paces_as", sa.String(length=8), nullable=True))


def downgrade() -> None:
    """Downgrade schema."""
    with op.batch_alter_table("users") as batch_op:
        batch_op.drop_column("core_paces_as")
