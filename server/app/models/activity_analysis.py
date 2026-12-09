import enum
from datetime import datetime
from typing import Any

from sqlalchemy import Boolean, Enum, Float, ForeignKey, Integer, String, false
from sqlalchemy.orm import Mapped, mapped_column
from sqlalchemy.types import JSON

from app.models.base import Base
from app.models.types import TZDateTime


class AnalysisStatus(enum.StrEnum):
    pending = "pending"
    done = "done"
    failed = "failed"


class ActivityAnalysis(Base):
    __tablename__ = "activity_analyses"

    activity_id: Mapped[str] = mapped_column(ForeignKey("activities.id"), primary_key=True)
    analysis_version: Mapped[int] = mapped_column(Integer, nullable=False)
    status: Mapped[AnalysisStatus] = mapped_column(
        Enum(AnalysisStatus, native_enum=False), nullable=False
    )
    result: Mapped[dict[str, Any] | None] = mapped_column(JSON, nullable=True)
    error: Mapped[str | None] = mapped_column(String(2000), nullable=True)
    # Denormalized copies of result["distance_meters"]/["moving_seconds"] (see
    # issue #75) so the activity list page can sort/display them with a plain
    # column instead of a JSON extract on every request. 0 for pending/failed
    # analyses — kept in sync by app.analysis.v1.distance_and_duration_from_result()
    # at every place that sets `result` (upload/import, reanalyze CLI).
    distance_meters: Mapped[float] = mapped_column(Float, nullable=False, default=0.0)
    moving_seconds: Mapped[float] = mapped_column(Float, nullable=False, default=0.0)
    # Denormalized copies of result["start"]/result["end"] (see issue #76) so
    # the activity list page's location search can filter by proximity with
    # a plain column comparison instead of a JSON extract on every request.
    # Null (not 0/0, which is a real place) for pending/failed analyses —
    # kept in sync by app.analysis.v1.endpoints_from_result() at every place
    # that sets `result` (upload/import, reanalyze CLI).
    start_lat: Mapped[float | None] = mapped_column(Float, nullable=True)
    start_lon: Mapped[float | None] = mapped_column(Float, nullable=True)
    end_lat: Mapped[float | None] = mapped_column(Float, nullable=True)
    end_lon: Mapped[float | None] = mapped_column(Float, nullable=True)
    # Denormalized copies of result["elapsed_seconds"] and
    # result["elevation"]["gain_m"] (issue #190) so the Progress page can
    # total them per period without loading every result. Null for
    # pending/failed analyses, and gain is null for a track with no altitude.
    # Kept in sync by app.analysis.v1.elapsed_and_gain_from_result().
    elapsed_seconds: Mapped[float | None] = mapped_column(Float, nullable=True)
    elevation_gain_m: Mapped[float | None] = mapped_column(Float, nullable=True)
    # Denormalized copy of result["heart_rate"]["avg_bpm"] (issue #244) for
    # the activity list and the Progress page's HR trend. Null for an
    # activity with no heart rate, or a pending/failed analysis. Kept in sync
    # by app.analysis.v1.avg_hr_from_result().
    avg_hr_bpm: Mapped[float | None] = mapped_column(Float, nullable=True)
    # Denormalized copy of result["heart_rate"]["peak_bpm"] (issue #245), so
    # the default max HR (the highest over the past year) is one MAX() over
    # a column. Kept in sync by app.analysis.v1.peak_hr_from_result().
    peak_hr_bpm: Mapped[float | None] = mapped_column(Float, nullable=True)
    # Denormalized copies of result["cadence"]["avg_cad"] and
    # result["wheel_sensor"] (issue #250) for the activity list's sensor data
    # filter, alongside avg_hr_bpm for heart rate. Null/false for an activity
    # without that data or a pending/failed analysis. Kept in sync by
    # app.analysis.v1.avg_cadence_from_result()/wheel_sensor_from_result().
    avg_cadence: Mapped[float | None] = mapped_column(Float, nullable=True)
    has_wheel_sensor: Mapped[bool] = mapped_column(
        Boolean, nullable=False, default=False, server_default=false()
    )
    computed_at: Mapped[datetime] = mapped_column(TZDateTime, nullable=False)
    # Cached output of sample_track() at DEFAULT_MAX_POINTS, computed once at
    # upload/reanalyze time instead of re-parsing the full GPX blob on every
    # map view — see R8 in docs/SERVER-PRODUCTION-PLAN.md. Null for rows
    # analyzed before this column existed, or when analysis failed; the
    # track endpoint falls back to parsing on the fly in either case.
    track: Mapped[dict[str, Any] | None] = mapped_column(JSON, nullable=True)
