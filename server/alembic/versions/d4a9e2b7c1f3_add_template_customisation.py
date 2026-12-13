"""split template customisation columns (issue #298)

Revision ID: d4a9e2b7c1f3
Revises: c3e7a1f5b9d2
Create Date: 2026-12-13 10:00:00.000000

"""

from collections.abc import Sequence

import sqlalchemy as sa

from alembic import op
from app.models.types import TZDateTime

# revision identifiers, used by Alembic.
revision: str = "d4a9e2b7c1f3"
down_revision: str | Sequence[str] | None = "c3e7a1f5b9d2"
branch_labels: str | Sequence[str] | None = None
depends_on: str | Sequence[str] | None = None


def upgrade() -> None:
    """Upgrade schema."""
    # All nullable: a template without a customisation, and every own
    # config, leaves them null (docs/SPLIT-LIBRARY-PLAN.md §6).
    with op.batch_alter_table("split_configs") as batch_op:
        batch_op.add_column(sa.Column("custom_name", sa.String(length=200), nullable=True))
        batch_op.add_column(sa.Column("custom_plan", sa.JSON(), nullable=True))
        batch_op.add_column(sa.Column("customised_at", TZDateTime(timezone=True), nullable=True))
        batch_op.add_column(
            sa.Column("original_updated_at", TZDateTime(timezone=True), nullable=True)
        )
        batch_op.add_column(sa.Column("template_note", sa.String(length=300), nullable=True))


def downgrade() -> None:
    """Downgrade schema."""
    with op.batch_alter_table("split_configs") as batch_op:
        batch_op.drop_column("template_note")
        batch_op.drop_column("original_updated_at")
        batch_op.drop_column("customised_at")
        batch_op.drop_column("custom_plan")
        batch_op.drop_column("custom_name")
