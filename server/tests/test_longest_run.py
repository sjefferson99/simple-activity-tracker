"""The longest run in the past 30 days (issue #227): the API the phone's
warning reads, and the note on a run's web page."""

from datetime import UTC, datetime, timedelta

import pytest

from tests.conftest import (
    OTHER_USER_PASSWORD,
    bearer_headers,
    create_user,
    upload_sample_activity,
    web_login,
)

_URL = "/api/v1/me/longest-activity"


def _ids(n: int) -> list[str]:
    return [f"22722722-2722-2722-2722-{i:012d}" for i in range(n)]


def _upload(app_client, headers, gpx: bytes, client_id: str, activity_type="running") -> str:
    response = upload_sample_activity(
        app_client, headers, gpx, client_activity_id=client_id, activity_type=activity_type
    )
    assert response.status_code == 201, response.text
    return response.json()["id"]


def _set(
    activity_id: str,
    *,
    days_ago: float,
    distance_m: float,
    status: str = "done",
) -> datetime:
    """Moves an activity to `days_ago` and sets its analysed distance."""
    from app.db import get_session_factory
    from app.models.activity import Activity
    from app.models.activity_analysis import ActivityAnalysis, AnalysisStatus

    started_at = datetime.now(UTC) - timedelta(days=days_ago)
    with get_session_factory()() as session:
        activity = session.get(Activity, activity_id)
        analysis = session.get(ActivityAnalysis, activity_id)
        assert activity is not None and analysis is not None
        activity.started_at = started_at
        analysis.distance_meters = distance_m
        analysis.status = AnalysisStatus(status)
        session.commit()
    return started_at


# --- API ----------------------------------------------------------------------


def test_longest_run_in_the_last_30_days(app_client, auth_headers, sample_gpx_bytes) -> None:
    ids = [_upload(app_client, auth_headers, sample_gpx_bytes, c) for c in _ids(4)]
    _set(ids[0], days_ago=2, distance_m=5000)
    longest_at = _set(ids[1], days_ago=10, distance_m=12000)
    _set(ids[2], days_ago=31, distance_m=20000)  # outside the window
    _set(ids[3], days_ago=1, distance_m=30000, status="failed")  # not analysed

    response = app_client.get(_URL, headers=auth_headers)
    assert response.status_code == 200
    body = response.json()
    assert body["activity_type"] == "running"
    assert body["days"] == 30
    assert body["distance_meters"] == 12000
    assert body["activity_id"] == ids[1]
    assert datetime.fromisoformat(body["started_at"]) == longest_at
    since = datetime.fromisoformat(body["since"])
    assert abs((datetime.now(UTC) - since) - timedelta(days=30)) < timedelta(minutes=1)


def test_other_types_and_users_dont_count(app_client, auth_headers, sample_gpx_bytes) -> None:
    run, ride = _ids(2)
    run_id = _upload(app_client, auth_headers, sample_gpx_bytes, run)
    ride_id = _upload(app_client, auth_headers, sample_gpx_bytes, ride, activity_type="cycling")
    _set(run_id, days_ago=3, distance_m=8000)
    _set(ride_id, days_ago=3, distance_m=40000)

    assert app_client.get(_URL, headers=auth_headers).json()["distance_meters"] == 8000
    cycling = app_client.get(_URL, params={"activity_type": "cycling"}, headers=auth_headers)
    assert cycling.json()["distance_meters"] == 40000

    create_user("runner2@example.com", "Runner Two")
    other_headers = bearer_headers(app_client, "runner2@example.com", OTHER_USER_PASSWORD)
    other = app_client.get(_URL, headers=other_headers).json()
    assert other["distance_meters"] is None


def test_no_runs_reads_as_nulls(app_client, auth_headers) -> None:
    body = app_client.get(_URL, headers=auth_headers).json()
    assert body["distance_meters"] is None
    assert body["activity_id"] is None
    assert body["started_at"] is None
    # An unknown type isn't an error, it just has none.
    unknown = app_client.get(_URL, params={"activity_type": "rowing"}, headers=auth_headers)
    assert unknown.status_code == 200
    assert unknown.json()["distance_meters"] is None


def test_days_sets_the_window(app_client, auth_headers, sample_gpx_bytes) -> None:
    activity_id = _upload(app_client, auth_headers, sample_gpx_bytes, _ids(1)[0])
    _set(activity_id, days_ago=40, distance_m=9000)
    assert app_client.get(_URL, headers=auth_headers).json()["distance_meters"] is None
    wider = app_client.get(_URL, params={"days": 60}, headers=auth_headers).json()
    assert wider["days"] == 60
    assert wider["distance_meters"] == 9000


@pytest.mark.parametrize(
    "params", [{"days": 0}, {"days": 366}, {"days": "x"}, {"activity_type": ""}]
)
def test_invalid_parameters_are_rejected(app_client, auth_headers, params) -> None:
    assert app_client.get(_URL, params=params, headers=auth_headers).status_code == 422


def test_requires_sign_in(app_client) -> None:
    assert app_client.get(_URL).status_code == 401


# --- comparison ---------------------------------------------------------------


def _comparison(activity_id: str):
    from app.db import get_session_factory
    from app.longest_run import compare_with_previous_longest
    from app.models.activity import Activity
    from app.models.activity_analysis import ActivityAnalysis

    with get_session_factory()() as session:
        activity = session.get(Activity, activity_id)
        analysis = session.get(ActivityAnalysis, activity_id)
        assert activity is not None and analysis is not None
        return compare_with_previous_longest(session, activity, analysis.distance_meters)


def test_compares_with_the_30_days_before_the_run(
    app_client, auth_headers, sample_gpx_bytes
) -> None:
    run, before, long_ago, after = (
        _upload(app_client, auth_headers, sample_gpx_bytes, c) for c in _ids(4)
    )
    _set(run, days_ago=10, distance_m=11500)
    _set(before, days_ago=20, distance_m=10000)
    _set(long_ago, days_ago=45, distance_m=20000)  # more than 30 days before the run
    _set(after, days_ago=5, distance_m=30000)  # after the run

    comparison = _comparison(run)
    assert comparison.previous is not None
    assert comparison.previous.activity_id == before
    assert comparison.percent_longer == pytest.approx(15)
    assert comparison.over_guideline


@pytest.mark.parametrize(("distance_m", "over"), [(11000, False), (11001, True), (9000, False)])
def test_over_guideline_is_more_than_10_percent(
    app_client, auth_headers, sample_gpx_bytes, distance_m, over
) -> None:
    run, before = (_upload(app_client, auth_headers, sample_gpx_bytes, c) for c in _ids(2))
    _set(run, days_ago=1, distance_m=distance_m)
    _set(before, days_ago=3, distance_m=10000)
    assert _comparison(run).over_guideline is over


def test_first_run_has_nothing_to_compare(app_client, auth_headers, sample_gpx_bytes) -> None:
    run = _upload(app_client, auth_headers, sample_gpx_bytes, _ids(1)[0])
    comparison = _comparison(run)
    assert comparison.previous is None
    assert comparison.percent_longer is None
    assert not comparison.over_guideline


# --- web page -----------------------------------------------------------------


def _note(app_client, activity_id: str) -> str | None:
    html = app_client.get(f"/activities/{activity_id}").text
    marker = 'data-testid="longest-run-note"'
    if marker not in html:
        return None
    start = html.rindex("<p", 0, html.index(marker))
    return " ".join(html[start : html.index("</p>", start)].split())


def test_activity_page_warns_over_the_guideline(app_client, auth_headers, sample_gpx_bytes) -> None:
    run, before = (_upload(app_client, auth_headers, sample_gpx_bytes, c) for c in _ids(2))
    _set(run, days_ago=1, distance_m=10410)
    _set(before, days_ago=3, distance_m=9000)
    web_login(app_client, "admin@example.com", "admin-password-123")
    note = _note(app_client, run)
    assert note is not None
    assert "warning-banner" in note
    assert f'href="/activities/{before}"' in note
    assert "9.00 km" in note
    # 15.67% rounds up, so the figure is never "10%" beside "more than 10%".
    assert "This run was 16% longer" in note
    assert "overuse injuries" in note


def test_activity_page_within_the_guideline(app_client, auth_headers, sample_gpx_bytes) -> None:
    run, before = (_upload(app_client, auth_headers, sample_gpx_bytes, c) for c in _ids(2))
    _set(run, days_ago=1, distance_m=10500)
    _set(before, days_ago=3, distance_m=10000)
    web_login(app_client, "admin@example.com", "admin-password-123")
    note = _note(app_client, run)
    assert note is not None
    assert "warning-banner" not in note
    assert "This run was 5% longer, within the 10% guideline." in note


def test_activity_page_first_run(app_client, auth_headers, sample_gpx_bytes) -> None:
    run = _upload(app_client, auth_headers, sample_gpx_bytes, _ids(1)[0])
    web_login(app_client, "admin@example.com", "admin-password-123")
    note = _note(app_client, run)
    assert note is not None
    assert "No other runs in the 30 days before this one." in note


def test_activity_page_no_note_for_rides(app_client, auth_headers, sample_gpx_bytes) -> None:
    ride = _upload(app_client, auth_headers, sample_gpx_bytes, _ids(1)[0], "cycling")
    web_login(app_client, "admin@example.com", "admin-password-123")
    assert _note(app_client, ride) is None


# --- web split plan editor ----------------------------------------------------

_PREVIEW_HTMX = {"X-Requested-With": "htmx"}


def _preview(app_client, **fields) -> str:
    data = {"split_type": "time_min", "targets_as": "speed", "plan_kind": "custom", **fields}
    response = app_client.post("/split-configs/preview", headers=_PREVIEW_HTMX, data=data)
    assert response.status_code == 200
    return response.text


def _with_10k_run(app_client, auth_headers, gpx: bytes) -> None:
    run = _upload(app_client, auth_headers, gpx, _ids(1)[0])
    _set(run, days_ago=3, distance_m=10000)
    web_login(app_client, "admin@example.com", "admin-password-123")


def test_plan_editor_warns_when_the_plan_is_over_10_percent_longer(
    app_client, auth_headers, sample_gpx_bytes
) -> None:
    _with_10k_run(app_client, auth_headers, sample_gpx_bytes)
    # 60:00 at 12 km/h = 12 km, 20% over the 10 km run.
    html = _preview(app_client, split_size=["60:00"], split_target=["12"])
    assert "Longest run in the last 30 days: 10.00 km." in html
    assert 'data-testid="plan-longest-run-warning"' in html
    assert "This plan is 20% longer" in html


def test_plan_editor_no_warning_within_10_percent(
    app_client, auth_headers, sample_gpx_bytes
) -> None:
    _with_10k_run(app_client, auth_headers, sample_gpx_bytes)
    # 50:00 at 12 km/h = 10 km.
    html = _preview(app_client, split_size=["50:00"], split_target=["12"])
    assert "Longest run in the last 30 days: 10.00 km." in html
    assert "plan-longest-run-warning" not in html


def test_plan_editor_no_warning_without_a_planned_distance(
    app_client, auth_headers, sample_gpx_bytes
) -> None:
    _with_10k_run(app_client, auth_headers, sample_gpx_bytes)
    # A time plan with an untargeted split has no total distance.
    html = _preview(app_client, split_size=["60:00", "30:00"], split_target=["12", ""])
    assert "plan-longest-run-warning" not in html
    # Nor does a rolling plan.
    rolling = _preview(app_client, plan_kind="rolling", split_value="5", rolling_target="12")
    assert "Longest run in the last 30 days" in rolling
    assert "plan-longest-run-warning" not in rolling


def test_plan_editor_with_no_runs(app_client, auth_headers) -> None:
    web_login(app_client, "admin@example.com", "admin-password-123")
    html = _preview(app_client, split_size=["60:00"], split_target=["12"])
    assert "No runs in the last 30 days." in html
    assert "plan-longest-run-warning" not in html


def test_new_plan_page_shows_the_longest_run(app_client, auth_headers, sample_gpx_bytes) -> None:
    _with_10k_run(app_client, auth_headers, sample_gpx_bytes)
    html = app_client.get("/split-configs/new").text
    assert "Longest run in the last 30 days: 10.00 km." in html
