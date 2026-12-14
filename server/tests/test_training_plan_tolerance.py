"""The training plan tolerance rule (issue #311, docs/TRAINING-PLANS-PLAN.md
§2.3) and its shared vectors in contract/training-plan-tolerance/, which the
app checks too (part 2, #312)."""

import json

import pytest

from app.training_plans.tolerance import TRAINING_PLAN_TOLERANCE, check, describe, planned_total


def test_contract_fixture_matches_the_rule() -> None:
    from tests.fixtures.generate_training_plan_tolerance_contract import _OUT, build

    assert json.loads(_OUT.read_text(encoding="utf-8")) == build()


def test_every_contract_case_holds() -> None:
    from tests.fixtures.generate_training_plan_tolerance_contract import _OUT

    vectors = json.loads(_OUT.read_text(encoding="utf-8"))
    assert vectors["tolerance"] == TRAINING_PLAN_TOLERANCE
    assert {c["verdict"] for c in vectors["cases"]} == set(vectors["verdicts"])
    for case in vectors["cases"]:
        result = check(
            case["plan"],
            timer_seconds=case["timer_seconds"],
            distance_meters=case["distance_meters"],
        )
        assert result.verdict == case["verdict"], case["name"]
        assert result.detail() == {k: case[k] for k in ("planned", "actual", "unit", "ratio")}, (
            case["name"]
        )


def test_planned_total_ignores_targets_and_bad_sizes() -> None:
    plan = {"split_type": "distance_km", "custom_splits": [[400, 4.0], [0, None], ["x"], [600]]}
    assert planned_total(plan) == (1000.0, "meters")


@pytest.mark.parametrize(
    ("verdict", "detail", "text"),
    [
        ("too_short", {"ratio": 0.88}, "didn't match the plan (12% short)"),
        ("too_short", None, "didn't match the plan"),
        ("in_tolerance", {"ratio": 1.15}, "matched the plan (+15%)"),
        ("in_tolerance", {"ratio": 0.97}, "matched the plan"),
        ("no_check", {}, "no size to check"),
        (None, None, ""),
    ],
)
def test_describe(verdict, detail, text) -> None:
    assert describe(verdict, detail) == text
