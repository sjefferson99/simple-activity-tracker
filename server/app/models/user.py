import uuid
from datetime import datetime
from typing import Any

from sqlalchemy import JSON, Boolean, Integer, String
from sqlalchemy.orm import Mapped, mapped_column

from app.models.base import Base
from app.models.types import TZDateTime


def _new_uuid() -> str:
    return str(uuid.uuid4())


class User(Base):
    __tablename__ = "users"

    id: Mapped[str] = mapped_column(String(36), primary_key=True, default=_new_uuid)
    email: Mapped[str] = mapped_column(String(320), unique=True, nullable=False)
    password_hash: Mapped[str] = mapped_column(String, nullable=False)
    display_name: Mapped[str] = mapped_column(String(200), nullable=False)
    is_admin: Mapped[bool] = mapped_column(Boolean, nullable=False, default=False)
    disabled_at: Mapped[datetime | None] = mapped_column(TZDateTime, nullable=True)
    # Bumped on password change / disable. A session cookie or device token
    # issued before this timestamp is treated as invalid — see app/auth/.
    sessions_invalidated_at: Mapped[datetime] = mapped_column(TZDateTime, nullable=False)
    created_at: Mapped[datetime] = mapped_column(TZDateTime, nullable=False)
    # "Don't live share" (issue #130 D4): hides every live session from every
    # viewer while set, without forgetting who has a Live grant.
    live_sharing_paused: Mapped[bool] = mapped_column(Boolean, nullable=False, default=False)
    # Max heart rate the user set (issue #245), for heart rate zones. Null
    # means "use the highest recorded": see app.heart_rate_settings.
    max_hr_bpm: Mapped[int | None] = mapped_column(Integer, nullable=True)
    # Issue #248: resting heart rate, for zones on % of heart rate reserve
    # (Karvonen). Null means not set.
    resting_hr_bpm: Mapped[int | None] = mapped_column(Integer, nullable=True)
    # Issue #248: the user's own zones, {"basis": ..., "floors": [5 ints]}
    # (app.analysis.hr_zones.ZoneScheme). Null means the default 50/60/70/
    # 80/90 % of max HR. Read via app.heart_rate_settings.zone_scheme().
    hr_zones: Mapped[dict[str, Any] | None] = mapped_column(JSON, nullable=True)
    # Issue #254: whether new split plans judge their targets on grade
    # adjusted pace. Only a default for the editors; each plan keeps its own.
    split_targets_on_gap_default: Mapped[bool] = mapped_column(
        Boolean, nullable=False, default=False
    )
    # Issue #277: the user's core paces, {"walk": m/s, ...} for the keys in
    # app.paces.CORE_PACES. A missing key means not set; null means none set.
    # Read via app.paces.core_paces_of().
    core_paces: Mapped[dict[str, Any] | None] = mapped_column(JSON, nullable=True)
    # Whether the web Settings card shows core paces as "pace" or "speed".
    # Display only; null means pace.
    core_paces_as: Mapped[str | None] = mapped_column(String(8), nullable=True)
