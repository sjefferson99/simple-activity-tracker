"""Generates contract/gap/cost-factor.json: the grade adjusted pace cost
factor at a spread of gradients, and the constants behind it. The server
(tests/test_gap.py) and the app's live GAP tile
(mobile/test/domain/tracking/grade_adjusted_pace_test.dart) both check it, so
live and analysed GAP use the same model (issue #271). Run from server/ after
a deliberate model change:

    uv run python -m tests.fixtures.generate_gap_contract
"""

import json
from pathlib import Path

from app.analysis.gap import (
    GAP_GRADIENT_WINDOW_M,
    GAP_MAX_GRADIENT,
    GAP_MIN_COST_FACTOR,
    GAP_MIN_GRADIENT_SPAN_M,
    cost_factor,
)

_OUT = Path(__file__).resolve().parents[3] / "contract" / "gap" / "cost-factor.json"

# Steeper than the clamp on both sides, the floor's crossover, and the
# gentle gradients most runs are made of.
GRADIENTS = (
    -0.5,
    -0.3,
    -0.1,
    -0.05,
    -0.03,
    -0.02,
    -0.01,
    -0.005,
    0.0,
    0.005,
    0.01,
    0.02,
    0.03,
    0.05,
    0.1,
    0.2,
    0.3,
    0.5,
)


def build() -> dict[str, object]:
    return {
        "_about": (
            "Grade adjusted pace cost factor (issues #254, #271): app and server "
            "must give these factors. See contract/README.md."
        ),
        "gradient_window_m": GAP_GRADIENT_WINDOW_M,
        "min_gradient_span_m": GAP_MIN_GRADIENT_SPAN_M,
        "max_gradient": GAP_MAX_GRADIENT,
        "min_cost_factor": GAP_MIN_COST_FACTOR,
        "factors": [[g, cost_factor(g)] for g in GRADIENTS],
    }


def main() -> None:
    _OUT.parent.mkdir(parents=True, exist_ok=True)
    _OUT.write_text(json.dumps(build(), indent=2) + "\n", encoding="utf-8")


if __name__ == "__main__":
    main()
