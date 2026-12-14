"""What has to happen to training plans before a run plan or an activity goes
(docs/TRAINING-PLANS-PLAN.md §2.5). Models only, so the split library (which
deletes templates on sync) can call it without an import cycle."""

from sqlalchemy import ColumnElement, select, update
from sqlalchemy.orm import Session

from app.models.split_config import SplitConfig
from app.models.training_plan import TrainingPlanCompletion, TrainingPlanStep


def release_run_plans(session: Session, condition: ColumnElement[bool]) -> None:
    """Steps using the run plans matching `condition` (on SplitConfig) keep
    their place with no run plan: "run plan missing" (T3). Call before
    deleting those SplitConfig rows, or the delete fails its FK check."""
    ids = select(SplitConfig.id).where(condition)
    session.execute(
        update(TrainingPlanStep)
        .where(TrainingPlanStep.split_config_id.in_(ids))
        .values(split_config_id=None)
        .execution_options(synchronize_session="fetch")
    )


def release_run_plan(session: Session, config_id: str) -> None:
    release_run_plans(session, SplitConfig.id == config_id)


def release_activity(session: Session, activity_id: str) -> None:
    """An activity's ticks become "marked done": the tick was the user's
    decision, and the activity going doesn't undo the run."""
    session.execute(
        update(TrainingPlanCompletion)
        .where(TrainingPlanCompletion.activity_id == activity_id)
        .values(activity_id=None, tolerance=None, tolerance_detail=None)
        .execution_options(synchronize_session="fetch")
    )
