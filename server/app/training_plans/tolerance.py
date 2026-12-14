"""Did an activity match a step's run plan? (docs/TRAINING-PLANS-PLAN.md §2.3,
decision T7.)

Pure: no database, no web. The phone has the same rule in pure Dart (part 2,
#312); both check the shared vectors in contract/training-plan-tolerance/, so
the two can't drift apart.

- Planned total: the run plan's custom split sizes summed (seconds for
  time_min, metres for the distance types). custom_splits is already the
  expanded list, repeat blocks included.
- Actual: the activity's timer duration (elapsed with pauses left out, the
  clock splits run on) for time_min, or its distance.
- In tolerance when actual >= planned * (1 - TOLERANCE). Longer is always
  fine (extra walking back is cool down); only finishing short warns.
- A rolling plan (no custom splits), or a step with no run plan, has no
  planned total: "no_check", treated as in tolerance.
- Pace and heart rate targets aren't part of it.
"""

from dataclasses import dataclass
from typing import Any, Literal

TRAINING_PLAN_TOLERANCE = 0.05

Verdict = Literal["in_tolerance", "too_short", "no_check"]
VERDICTS: tuple[Verdict, ...] = ("in_tolerance", "too_short", "no_check")
Unit = Literal["seconds", "meters"]


@dataclass(frozen=True)
class ToleranceResult:
    verdict: Verdict
    # Null for no_check, except `actual`/`unit`, kept when there's a plan
    # unit to measure in.
    planned: float | None
    actual: float | None
    unit: Unit | None
    # actual / planned (1.12 = 12% longer, 0.88 = 12% short).
    ratio: float | None

    def detail(self) -> dict[str, Any]:
        return {
            "planned": self.planned,
            "actual": self.actual,
            "unit": self.unit,
            "ratio": self.ratio,
        }

    @property
    def counts_automatically(self) -> bool:
        return self.verdict != "too_short"


def planned_total(plan: dict[str, Any] | None) -> tuple[float, Unit] | None:
    """(total, unit) of a run plan's custom splits, or None for a rolling
    plan or no plan."""
    if not plan:
        return None
    splits = plan.get("custom_splits") or []
    sizes: list[float] = []
    for split in splits:
        if isinstance(split, (list, tuple)) and split:
            size = split[0]
            if isinstance(size, (int, float)) and not isinstance(size, bool) and size > 0:
                sizes.append(float(size))
    if not sizes:
        return None
    unit: Unit = "seconds" if plan.get("split_type") == "time_min" else "meters"
    # Plain left-to-right addition, not sum(): Python 3.12+ compensates
    # sum()'s float rounding, which the app's fold wouldn't match.
    total = 0.0
    for size in sizes:
        total += size
    return total, unit


def check(
    plan: dict[str, Any] | None,
    *,
    timer_seconds: float | None,
    distance_meters: float | None,
) -> ToleranceResult:
    """The verdict for an activity with these totals against `plan` (a run
    plan's JSON, as stored on SplitConfig.plan)."""
    planned = planned_total(plan)
    if planned is None:
        return ToleranceResult("no_check", None, None, None, None)
    total, unit = planned
    actual = timer_seconds if unit == "seconds" else distance_meters
    if actual is None:
        return ToleranceResult("no_check", total, None, unit, None)
    ratio = actual / total
    verdict: Verdict = (
        "in_tolerance" if actual >= total * (1 - TRAINING_PLAN_TOLERANCE) else "too_short"
    )
    return ToleranceResult(verdict, total, actual, unit, ratio)


def describe(verdict: str | None, detail: dict[str, Any] | None) -> str:
    """What the UI says: "matched the plan", "didn't match the plan (12%
    short)", "matched the plan (+15%)". Empty for a marked-done tick."""
    if verdict is None:
        return ""
    ratio = (detail or {}).get("ratio")
    if verdict == "too_short":
        if isinstance(ratio, (int, float)):
            return f"didn't match the plan ({round((1 - ratio) * 100)}% short)"
        return "didn't match the plan"
    if verdict == "in_tolerance" and isinstance(ratio, (int, float)):
        extra = round((ratio - 1) * 100)
        if extra >= 1:
            return f"matched the plan (+{extra}%)"
        return "matched the plan"
    if verdict == "in_tolerance":
        return "matched the plan"
    return "no size to check"
