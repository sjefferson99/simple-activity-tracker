"""Heart rate zones and max HR (issue #245): the zone model, the analyzer's
peak_bpm and seconds_by_bpm, GET/PATCH /api/v1/me/settings, and the web
pages (activity zones, Settings form, Progress record)."""

import json
from datetime import UTC, datetime, timedelta

import pytest

from app.analysis.hr_zones import (
    DEFAULT_ZONE_SCHEME,
    seconds_in_zones,
    zone_floors_bpm,
    zone_for,
    zones,
)
from app.analysis.v1 import AnalyzerV1, peak_hr_from_result
from app.heart_rate_settings import zone_times
from tests.conftest import HTMX, create_user, make_summary, web_login
from tests.test_heart_rate import _hr_gpx, _no_hr_gpx

# --- zone model --------------------------------------------------------------


def _pct(max_hr: int) -> tuple[float, ...]:
    """The default zones' floors (50/60/70/80/90 % of max HR)."""
    floors = zone_floors_bpm(DEFAULT_ZONE_SCHEME, max_hr)
    assert floors is not None
    return floors


@pytest.mark.parametrize(
    ("bpm", "zone"),
    [(99, 0), (99.9, 0), (100, 1), (119, 1), (120, 2), (139.9, 2), (140, 3), (160, 4),
     (179, 4), (180, 5), (200, 5), (215, 5)],
)  # fmt: skip
def test_zone_for_uses_percent_of_max_floors(bpm: float, zone: int) -> None:
    assert zone_for(bpm, _pct(200)) == zone


def test_zones_in_whole_bpm_dont_overlap() -> None:
    rows = zones(_pct(190))  # floors 95, 114, 133, 152, 171
    assert [(z.min_bpm, z.max_bpm) for z in rows] == [
        (95, 113),
        (114, 132),
        (133, 151),
        (152, 170),
        (171, None),
    ]
    # Every whole bpm in a zone's displayed range is in that zone.
    for z in rows:
        top = z.max_bpm if z.max_bpm is not None else 200
        assert all(zone_for(bpm, _pct(190)) == z.number for bpm in range(z.min_bpm, top + 1))


def test_zones_round_a_fractional_floor_up() -> None:
    # 187 * 0.7 = 130.9: 130 bpm is still Z2, so Z3 starts at 131.
    assert zones(_pct(187))[2].min_bpm == 131
    assert zone_for(130, _pct(187)) == 2
    assert zone_for(131, _pct(187)) == 3


def test_seconds_in_zones_sums_by_zone_and_skips_malformed_entries() -> None:
    histogram = [[90, 5.0], [100, 10.0], [150, 20.0], [185, 3.0], "junk", [None, 1], [150]]
    assert seconds_in_zones(histogram, _pct(200)) == [5.0, 10.0, 0.0, 20.0, 0.0, 3.0]


def test_zone_times_lists_below_z1_only_when_used() -> None:
    result = {"heart_rate": {"seconds_by_bpm": [[150, 30.0], [190, 10.0]]}}
    rows = zone_times(result, _pct(200))
    assert rows is not None
    assert [r.label for r in rows] == ["Z1", "Z2", "Z3", "Z4", "Z5"]
    assert [r.percent for r in rows] == [0, 0, 75, 0, 25]
    with_low = zone_times({"heart_rate": {"seconds_by_bpm": [[80, 10.0]]}}, _pct(200))
    assert with_low is not None and with_low[0].label == "Below Z1"


def test_zone_times_is_none_without_max_or_histogram() -> None:
    result = {"heart_rate": {"seconds_by_bpm": [[150, 30.0]]}}
    assert zone_times(result, None) is None
    # Analysed before ANALYSIS_VERSION 16: no histogram yet.
    assert zone_times({"heart_rate": {"avg_bpm": 150, "max_bpm": 160}}, _pct(200)) is None


# --- analyzer ----------------------------------------------------------------


def _analyze(hrs: list[float | None]) -> dict:
    from app.analysis.gpx_parser import parse_gpx

    return AnalyzerV1().analyze(parse_gpx(_hr_gpx(hrs)))


def test_peak_ignores_a_brief_spike_that_max_keeps() -> None:
    hrs: list[float | None] = [150.0] * 30
    hrs[10] = hrs[11] = 215.0  # 2 s of strap noise
    heart_rate = _analyze(hrs)["heart_rate"]
    assert heart_rate["max_bpm"] == 215.0
    assert heart_rate["peak_bpm"] == 150.0


def test_peak_follows_a_sustained_effort() -> None:
    heart_rate = _analyze([150.0] * 20 + [182.0] * 15 + [160.0] * 10)["heart_rate"]
    assert heart_rate["peak_bpm"] == 182.0


def test_seconds_by_bpm_bins_time_on_the_elapsed_clock() -> None:
    heart_rate = _analyze([140.0] * 11 + [160.0] * 10)["heart_rate"]
    bins = dict((bpm, s) for bpm, s in heart_rate["seconds_by_bpm"])
    # 10 steps at 140, one step averaging the two (150), 9 at 160.
    assert bins == {140: 10.0, 150: 1.0, 160: 9.0}


def test_peak_hr_from_result_tolerates_missing_or_malformed() -> None:
    assert peak_hr_from_result(None) is None
    assert peak_hr_from_result({}) is None
    assert peak_hr_from_result({"heart_rate": {"peak_bpm": "x"}}) is None
    assert peak_hr_from_result({"heart_rate": {"peak_bpm": 181}}) == 181.0


# --- API ---------------------------------------------------------------------


def _upload(app_client, headers, gpx: bytes, client_id: str, started_at: datetime) -> str:
    summary = make_summary(client_id)
    summary["started_at"] = started_at.isoformat().replace("+00:00", "Z")
    summary["ended_at"] = (started_at + timedelta(minutes=20)).isoformat().replace("+00:00", "Z")
    response = app_client.post(
        "/api/v1/activities",
        headers=headers,
        data={"summary": json.dumps(summary)},
        files={"gpx": ("a.gpx", gpx, "application/gpx+xml")},
    )
    assert response.status_code == 201, response.text
    activity_id: str = response.json()["id"]
    return activity_id


_RECENT = datetime.now(UTC) - timedelta(days=30)
_LONG_AGO = datetime.now(UTC) - timedelta(days=400)


def test_settings_start_empty(app_client, auth_headers) -> None:
    response = app_client.get("/api/v1/me/settings", headers=auth_headers)
    assert response.status_code == 200
    assert response.json() == {
        "max_hr_bpm": None,
        "observed_max_hr_bpm": None,
        "split_targets_on_gap_default": False,
        "resting_hr_bpm": None,
        "hr_zones": None,
        # Issue #277: none set by default.
        "core_paces": {"walk": None, "slow_run": None, "fast_run": None, "sprint": None},
    }


def test_settings_need_sign_in(app_client) -> None:
    assert app_client.get("/api/v1/me/settings").status_code == 401
    assert app_client.patch("/api/v1/me/settings", json={"max_hr_bpm": 180}).status_code == 401


def test_observed_max_is_the_highest_peak_in_the_past_year(app_client, auth_headers) -> None:
    _upload(
        app_client,
        auth_headers,
        _hr_gpx([171.0] * 30),
        "a1111111-0000-0000-0000-000000000001",
        _RECENT,
    )
    _upload(
        app_client,
        auth_headers,
        _hr_gpx([176.4] * 30),
        "a1111111-0000-0000-0000-000000000002",
        _RECENT,
    )
    # Higher, but more than a year ago: max HR declines with age.
    _upload(
        app_client,
        auth_headers,
        _hr_gpx([199.0] * 30),
        "a1111111-0000-0000-0000-000000000003",
        _LONG_AGO,
    )
    _upload(
        app_client, auth_headers, _no_hr_gpx(30), "a1111111-0000-0000-0000-000000000004", _RECENT
    )
    body = app_client.get("/api/v1/me/settings", headers=auth_headers).json()
    assert body == {
        "max_hr_bpm": None,
        "observed_max_hr_bpm": 176,
        "split_targets_on_gap_default": False,
        "resting_hr_bpm": None,
        "hr_zones": None,
        # Issue #277: none set by default.
        "core_paces": {"walk": None, "slow_run": None, "fast_run": None, "sprint": None},
    }


def test_observed_max_is_per_user(app_client, auth_headers) -> None:
    from tests.conftest import OTHER_USER_PASSWORD, bearer_headers

    _upload(
        app_client,
        auth_headers,
        _hr_gpx([180.0] * 30),
        "a2222222-0000-0000-0000-000000000001",
        _RECENT,
    )
    create_user("viewer@example.com", "Viewer")
    other = bearer_headers(app_client, "viewer@example.com", OTHER_USER_PASSWORD)
    assert (
        app_client.get("/api/v1/me/settings", headers=other).json()["observed_max_hr_bpm"] is None
    )


def test_patch_sets_clears_and_leaves_absent_fields_alone(app_client, auth_headers) -> None:
    url = "/api/v1/me/settings"
    response = app_client.patch(url, headers=auth_headers, json={"max_hr_bpm": 188})
    assert response.status_code == 200
    assert response.json()["max_hr_bpm"] == 188
    # An app that doesn't know the field sends nothing for it (or something
    # unknown): the setting stays.
    response = app_client.patch(url, headers=auth_headers, json={"future_setting": 1})
    assert response.status_code == 200
    assert response.json()["max_hr_bpm"] == 188
    assert app_client.get(url, headers=auth_headers).json()["max_hr_bpm"] == 188
    response = app_client.patch(url, headers=auth_headers, json={"max_hr_bpm": None})
    assert response.json()["max_hr_bpm"] is None


@pytest.mark.parametrize("value", [99, 241, 150.5, "fast"])
def test_patch_rejects_an_implausible_max(app_client, auth_headers, value) -> None:
    response = app_client.patch(
        "/api/v1/me/settings", headers=auth_headers, json={"max_hr_bpm": value}
    )
    assert response.status_code == 422


def test_upload_fills_the_peak_column(app_client, auth_headers) -> None:
    from app.db import get_session_factory
    from app.models.activity_analysis import ActivityAnalysis

    activity_id = _upload(
        app_client,
        auth_headers,
        _hr_gpx([165.0] * 30),
        "a3333333-0000-0000-0000-000000000001",
        _RECENT,
    )
    with get_session_factory()() as session:
        row = session.get(ActivityAnalysis, activity_id)
        assert row is not None
        assert row.peak_hr_bpm == pytest.approx(165.0)


# --- web pages ---------------------------------------------------------------


def _login(app_client) -> None:
    web_login(app_client, "admin@example.com", "admin-password-123")


def test_activity_page_shows_time_in_zones_from_the_observed_max(app_client, auth_headers) -> None:
    activity_id = _upload(
        app_client,
        auth_headers,
        _hr_gpx([150.0] * 60 + [190.0] * 30),
        "a4444444-0000-0000-0000-000000000001",
        _RECENT,
    )
    _login(app_client)
    page = app_client.get(f"/activities/{activity_id}")
    assert 'data-testid="hr-zones"' in page.text
    assert 'data-testid="hr-zone-bar"' in page.text
    assert "your max heart rate, 190 bpm (max is the highest held in the past year" in page.text
    assert "171+ bpm" in page.text  # Z5 floor, 90% of 190
    assert '"from_bpm": 171.0' in page.text  # the chart's zone bands


def test_activity_page_uses_a_set_max_and_hints_when_there_is_none(
    app_client, auth_headers
) -> None:
    activity_id = _upload(
        app_client,
        auth_headers,
        _hr_gpx([150.0] * 30),
        "a5555555-0000-0000-0000-000000000001",
        _LONG_AGO,
    )
    _login(app_client)
    page = app_client.get(f"/activities/{activity_id}")
    assert 'data-testid="hr-zones"' not in page.text
    assert 'data-testid="hr-zones-hint"' in page.text
    assert "const hrZoneBands = null;" in page.text

    app_client.patch("/api/v1/me/settings", headers=auth_headers, json={"max_hr_bpm": 200})
    page = app_client.get(f"/activities/{activity_id}")
    assert 'data-testid="hr-zones"' in page.text
    assert "your max heart rate, 200 bpm." in page.text


def test_activity_without_hr_has_no_zones_or_hint(app_client, auth_headers) -> None:
    activity_id = _upload(
        app_client, auth_headers, _no_hr_gpx(30), "a6666666-0000-0000-0000-000000000001", _RECENT
    )
    app_client.patch("/api/v1/me/settings", headers=auth_headers, json={"max_hr_bpm": 200})
    _login(app_client)
    page = app_client.get(f"/activities/{activity_id}")
    assert 'data-testid="hr-zones"' not in page.text
    assert 'data-testid="hr-zones-hint"' not in page.text


def test_settings_page_form_sets_and_clears_max_hr(app_client, auth_headers) -> None:
    _upload(
        app_client,
        auth_headers,
        _hr_gpx([181.0] * 30),
        "a7777777-0000-0000-0000-000000000001",
        _RECENT,
    )
    _login(app_client)
    page = app_client.get("/settings")
    assert "Highest held in the past year: 181 bpm." in page.text
    assert 'data-testid="hr-zone-table"' in page.text

    saved = app_client.put("/settings/heart-rate", headers=HTMX, data={"max_hr_bpm": "195"})
    assert saved.status_code == 200
    assert "Saved." in saved.text
    assert 'value="195"' in saved.text
    assert app_client.get("/api/v1/me/settings", headers=auth_headers).json()["max_hr_bpm"] == 195

    cleared = app_client.put("/settings/heart-rate", headers=HTMX, data={"max_hr_bpm": ""})
    assert cleared.status_code == 200
    assert app_client.get("/api/v1/me/settings", headers=auth_headers).json()["max_hr_bpm"] is None


@pytest.mark.parametrize("value", ["99", "241", "abc", "180.5"])
def test_settings_page_form_rejects_an_implausible_max(app_client, auth_headers, value) -> None:
    _login(app_client)
    response = app_client.put("/settings/heart-rate", headers=HTMX, data={"max_hr_bpm": value})
    assert response.status_code == 400
    assert "whole number from 100 to 240" in response.text


def test_settings_page_form_needs_the_htmx_header(app_client, auth_headers) -> None:
    _login(app_client)
    response = app_client.put("/settings/heart-rate", data={"max_hr_bpm": "190"})
    assert response.status_code in (400, 403)


def test_progress_records_show_the_past_year_max(app_client, auth_headers) -> None:
    _upload(
        app_client,
        auth_headers,
        _hr_gpx([177.0] * 400),
        "a8888888-0000-0000-0000-000000000001",
        _RECENT,
    )
    _login(app_client)
    page = app_client.get("/progress", params={"tz": "UTC"})
    assert 'data-testid="record-max-hr"' in page.text
    assert "177 bpm" in page.text
