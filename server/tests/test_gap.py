"""Issue #254: grade adjusted pace (app/analysis/gap.py and its use in
AnalyzerV1)."""

from datetime import UTC, datetime, timedelta

import pytest

from app.analysis.gap import (
    GAP_MIN_COST_FACTOR,
    ElevationByDistance,
    cost_factor,
)
from app.analysis.track import Point, Segment, Track
from app.analysis.v1 import AnalyzerV1

_T0 = datetime(2026, 1, 1, 9, tzinfo=UTC)
_LON_PER_METER = 1 / 111195


def _track(grade_at, *, speed_mps: float = 3.0, meters: float = 2000.0, ele: bool = True) -> Track:
    """A straight run at a steady `speed_mps`, one fix a second, whose
    altitude follows `grade_at(distance)` (rise per metre run)."""
    points: list[Point] = []
    altitude = 100.0
    seconds = 0
    while seconds * speed_mps <= meters:
        d = seconds * speed_mps
        if seconds:
            altitude += grade_at(d) * speed_mps
        points.append(
            Point(
                lat=0.0,
                lon=d * _LON_PER_METER,
                ele=altitude if ele else None,
                time=_T0 + timedelta(seconds=seconds),
                accuracy_m=5.0,
                speed_mps=speed_mps,
            )
        )
        seconds += 1
    return Track(segments=[Segment(points=points)])


# --- the cost model ----------------------------------------------------------


def test_flat_ground_costs_the_same_as_flat_ground() -> None:
    assert cost_factor(0.0) == pytest.approx(1.0)


def test_climbing_costs_minetti_s_published_ratio() -> None:
    # Cr(0.1) = 5.97 J/(kg m) against 3.6 on the flat.
    assert cost_factor(0.1) == pytest.approx(5.9688 / 3.6, rel=1e-3)
    assert cost_factor(0.05) < cost_factor(0.1) < cost_factor(0.2)


def test_descents_earn_at_most_the_floor() -> None:
    assert cost_factor(-0.01) == pytest.approx(0.947, abs=0.001)  # Minetti, above the floor
    for g in (-0.05, -0.1, -0.2, -0.45):
        assert cost_factor(g) == GAP_MIN_COST_FACTOR


def test_gradients_past_the_model_s_range_are_clamped() -> None:
    assert cost_factor(0.9) == cost_factor(0.3)


def test_gradient_is_taken_over_the_window_not_fix_to_fix() -> None:
    # A 2 m altitude blip on one fix, on otherwise flat ground.
    distances = [float(d) for d in range(0, 200, 3)]
    elevations: list[float | None] = [10.0] * len(distances)
    elevations[30] = 12.0
    profile = ElevationByDistance(distances, elevations)
    # Fix-to-fix that's a 67% grade; across the 40 m window, none at all.
    assert profile.gradient_at(90.0) == pytest.approx(0.0)
    assert abs(profile.gradient_at(80.0)) < 0.06


def test_a_profile_without_two_altitudes_has_no_gradient() -> None:
    assert not ElevationByDistance([0.0, 10.0, 20.0], [None, 5.0, None])
    assert ElevationByDistance([0.0, 10.0, 20.0], [4.0, None, 5.0])


# --- in the analysis ---------------------------------------------------------


def test_a_steady_climb_has_a_faster_grade_adjusted_pace() -> None:
    result = AnalyzerV1().analyze(_track(lambda d: 0.05))

    split = result["splits"][0]
    assert split["gap_speed_mps"] == pytest.approx(
        split["avg_speed_mps"] * cost_factor(0.05), rel=0.01
    )
    assert result["avg_moving_gap_speed_mps"] == pytest.approx(
        result["avg_moving_speed_mps"] * cost_factor(0.05), rel=0.01
    )


def test_a_steep_descent_only_earns_the_floor() -> None:
    result = AnalyzerV1().analyze(_track(lambda d: -0.1))

    split = result["splits"][0]
    assert split["gap_speed_mps"] == pytest.approx(
        split["avg_speed_mps"] * GAP_MIN_COST_FACTOR, rel=0.01
    )


def test_flat_ground_gap_equals_pace() -> None:
    result = AnalyzerV1().analyze(_track(lambda d: 0.0))

    for split in result["splits"]:
        assert split["gap_speed_mps"] == pytest.approx(split["avg_speed_mps"], rel=1e-6)


def test_each_split_is_graded_on_its_own_stretch() -> None:
    # Uphill for the first km, downhill for the second.
    result = AnalyzerV1().analyze(_track(lambda d: 0.05 if d < 1000 else -0.05, meters=2100))

    up, down = result["splits"][:2]
    assert up["gap_speed_mps"] > up["avg_speed_mps"]
    assert down["gap_speed_mps"] < down["avg_speed_mps"]
    # Only the ~20 m either side of the summit is blurred by the window.
    assert up["gap_speed_mps"] == pytest.approx(up["avg_speed_mps"] * cost_factor(0.05), rel=0.01)


def test_time_splits_get_grade_adjusted_pace_too() -> None:
    result = AnalyzerV1().analyze(_track(lambda d: 0.05), split_type="time_min", split_value=1)

    for split in result["splits"][:-1]:
        assert split["gap_speed_mps"] == pytest.approx(
            split["avg_speed_mps"] * cost_factor(0.05), rel=0.01
        )


def test_split_grade_adjusted_distance_adds_up_to_the_activity_s() -> None:
    result = AnalyzerV1().analyze(_track(lambda d: 0.05 if d < 700 else -0.02, meters=2500))

    split_total = sum(s["gap_speed_mps"] * s["duration_seconds"] for s in result["splits"])
    overall = result["avg_moving_gap_speed_mps"] * result["moving_seconds"]
    # The two km splits cover all of it but the last ~500 m at -2%.
    leftover_m = result["distance_meters"] - 2000
    assert overall - split_total == pytest.approx(leftover_m * cost_factor(-0.02), rel=0.01)


def test_walking_gets_grade_adjusted_pace() -> None:
    result = AnalyzerV1().analyze(_track(lambda d: 0.05, speed_mps=1.4), activity_type="walking")

    assert "avg_moving_gap_speed_mps" in result
    assert "gap_speed_mps" in result["splits"][0]


def test_cycling_has_no_grade_adjusted_pace() -> None:
    result = AnalyzerV1().analyze(_track(lambda d: 0.05, speed_mps=8.0), activity_type="cycling")

    assert "avg_moving_gap_speed_mps" not in result
    assert all("gap_speed_mps" not in s for s in result["splits"])


def test_a_track_without_altitude_has_no_grade_adjusted_pace() -> None:
    result = AnalyzerV1().analyze(_track(lambda d: 0.0, ele=False))

    assert "avg_moving_gap_speed_mps" not in result
    assert all("gap_speed_mps" not in s for s in result["splits"])


def test_verdicts_are_still_judged_on_actual_pace() -> None:
    from app.analysis.gpx_parser import SplitPlanData

    plan = SplitPlanData(
        split_type="distance_km",
        split_value=1,
        rolling_target_mps=3.0,
        custom_splits=[],
        targets_as="pace",
    )
    result = AnalyzerV1().analyze(_track(lambda d: 0.05), split_plan=plan)

    assert result["splits"][0]["verdict"] == "on_target"


# --- the web page --------------------------------------------------------------


def test_web_page_shows_gap_for_runs_but_not_rides(
    app_client, auth_headers, sample_gpx_bytes
) -> None:
    from tests.conftest import upload_sample_activity, web_login

    run = upload_sample_activity(app_client, auth_headers, sample_gpx_bytes)
    ride = upload_sample_activity(
        app_client,
        auth_headers,
        sample_gpx_bytes,
        client_activity_id="22222222-2222-2222-2222-222222222222",
        activity_type="cycling",
    )
    web_login(app_client, "admin@example.com", "admin-password-123")

    page = app_client.get(f"/activities/{run.json()['id']}")
    assert 'data-testid="avg-gap"' in page.text
    assert 'data-testid="avg-pace"' in page.text  # to compare GAP against
    assert 'data-testid="split-gap"' in page.text
    # Re-slicing the splits keeps the column.
    resliced = app_client.get(
        f"/activities/{run.json()['id']}/splits",
        params={"split_type": "time_min", "split_value": 1},
    )
    assert 'data-testid="split-gap"' in resliced.text

    ride_page = app_client.get(f"/activities/{ride.json()['id']}")
    assert 'data-testid="avg-gap"' not in ride_page.text
    assert 'data-testid="avg-pace"' not in ride_page.text
    assert 'data-testid="split-gap"' not in ride_page.text


def test_a_height_change_while_paused_is_not_a_climb() -> None:
    # Flat ground either side of a pause during which the runner went up
    # 15 m (stairs, a lift): the next 40 m must not read as a 37% climb.
    first = _track(lambda d: 0.0, meters=1200).segments[0].points
    second = [
        Point(
            lat=p.lat,
            lon=p.lon + 1200 * _LON_PER_METER,
            ele=115.0,
            time=p.time + timedelta(seconds=600),
            accuracy_m=5.0,
            speed_mps=3.0,
        )
        for p in first
    ]
    track = Track(segments=[Segment(points=first), Segment(points=second)])

    result = AnalyzerV1().analyze(track)

    assert result["avg_moving_gap_speed_mps"] == pytest.approx(
        result["avg_moving_speed_mps"], rel=1e-6
    )
    for split in result["splits"]:
        assert split["gap_speed_mps"] == pytest.approx(split["avg_speed_mps"], rel=1e-6)


def test_contract_fixture_matches_the_model() -> None:
    # contract/gap/cost-factor.json is what the app's live GAP tile checks
    # itself against (issue #271), so it must be what this model gives.
    import json

    from tests.fixtures.generate_gap_contract import _OUT, build

    assert json.loads(_OUT.read_text(encoding="utf-8")) == build()
