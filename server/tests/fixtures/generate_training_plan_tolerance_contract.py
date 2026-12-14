"""Generates contract/training-plan-tolerance/vectors.json: whether an
activity matched a training plan step's run plan (issue #311,
docs/TRAINING-PLANS-PLAN.md §2.3), for a spread of run plans and activity
totals. The server (tests/test_training_plan_tolerance.py) and the app
(part 2, #312: pure Dart under domain/) both check it, so the phone's finish
screen and the web agree on "didn't match the plan".
Run from server/ after a deliberate rule change:

    uv run python -m tests.fixtures.generate_training_plan_tolerance_contract
"""

import json
from pathlib import Path
from typing import Any

from app.training_plans.tolerance import TRAINING_PLAN_TOLERANCE, VERDICTS, check

_OUT = Path(__file__).resolve().parents[3] / "contract" / "training-plan-tolerance" / "vectors.json"

# Couch to 5K week 1: 5 min walk, 8 x (60 s run, 90 s walk), 5 min walk = 30 min.
_C25K_W1: dict[str, Any] = {
    "split_type": "time_min",
    "split_value": 1,
    "rolling_target_mps": None,
    "custom_splits": [[300, None]] + [[60, 2.6], [90, 1.5]] * 8 + [[300, None]],
}
_THREE_KM: dict[str, Any] = {
    "split_type": "distance_km",
    "split_value": 1,
    "rolling_target_mps": None,
    "custom_splits": [[1000, 3.0], [1000, 3.1], [1000, None]],
}
_TWO_MILES: dict[str, Any] = {
    "split_type": "distance_mi",
    "split_value": 1,
    "rolling_target_mps": None,
    "custom_splits": [[1609.344, None], [1609.344, None]],
}
_ROLLING: dict[str, Any] = {
    "split_type": "distance_km",
    "split_value": 1,
    "rolling_target_mps": 3.2,
    "custom_splits": [],
}
_FRACTIONAL: dict[str, Any] = {
    "split_type": "time_min",
    "split_value": 1,
    "rolling_target_mps": None,
    "custom_splits": [[0.1, None], [0.2, None], [0.3, None]],
}

# (name, run plan or None, timer seconds, distance metres)
CASES: tuple[tuple[str, dict[str, Any] | None, float | None, float | None], ...] = (
    ("time: exactly as planned", _C25K_W1, 1800.0, 4000.0),
    ("time: exactly 5% short", _C25K_W1, 1710.0, 4000.0),
    ("time: just over 5% short", _C25K_W1, 1709.9, 4000.0),
    ("time: 12% short", _C25K_W1, 1584.0, 4000.0),
    ("time: longer is always fine", _C25K_W1, 2400.0, 4000.0),
    ("time: distance is ignored", _C25K_W1, 1800.0, 0.0),
    ("time: no timer", _C25K_W1, None, 4000.0),
    ("time: zero", _C25K_W1, 0.0, 0.0),
    ("time: sizes add left to right, so 0.57 is just short", _FRACTIONAL, 0.57, None),
    ("km: exactly as planned", _THREE_KM, 1500.0, 3000.0),
    ("km: exactly 5% short", _THREE_KM, 1500.0, 2850.0),
    ("km: just over 5% short", _THREE_KM, 1500.0, 2849.9),
    ("km: longer", _THREE_KM, 1500.0, 3500.0),
    ("km: timer is ignored", _THREE_KM, 0.0, 3000.0),
    ("km: no distance", _THREE_KM, 1500.0, None),
    ("mi: sizes are metres", _TWO_MILES, 1500.0, 3218.688),
    ("mi: short", _TWO_MILES, 1500.0, 3000.0),
    ("rolling plan: no check", _ROLLING, 1500.0, 100.0),
    ("no run plan: no check", None, 1500.0, 100.0),
)


def build() -> dict[str, object]:
    cases = []
    for name, plan, timer, distance in CASES:
        result = check(plan, timer_seconds=timer, distance_meters=distance)
        cases.append(
            {
                "name": name,
                "plan": plan,
                "timer_seconds": timer,
                "distance_meters": distance,
                "verdict": result.verdict,
                **result.detail(),
            }
        )
    return {
        "_about": (
            "Did an activity match a training plan step's run plan (issue #311, "
            "docs/TRAINING-PLANS-PLAN.md section 2.3): in tolerance when actual >= "
            "planned * (1 - tolerance). planned/actual are seconds for time_min, "
            "metres otherwise; ratio = actual / planned. App and server must give "
            "these. See contract/README.md."
        ),
        "tolerance": TRAINING_PLAN_TOLERANCE,
        "verdicts": list(VERDICTS),
        "cases": cases,
    }


def main() -> None:
    _OUT.parent.mkdir(parents=True, exist_ok=True)
    _OUT.write_text(json.dumps(build(), indent=2) + "\n", encoding="utf-8")


if __name__ == "__main__":
    main()
