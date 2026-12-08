"""Editable heart rate zones (issue #248): zone schemes (% of max HR, % of
heart rate reserve, bpm), resting heart rate, GET/PATCH /api/v1/me/settings
(API level 9), and the web pages (Settings form, activity zones, Progress)."""

import json

import pytest

from app.analysis.hr_zones import (
    DEFAULT_ZONE_SCHEME,
    ZoneBasis,
    ZoneScheme,
    zone_floors_bpm,
    zone_for,
    zone_scheme_error,
    zones,
)
from app.heart_rate_settings import zone_range_text, zone_scheme
from app.models.user import User
from tests.conftest import HTMX, web_login
from tests.test_heart_rate import _hr_gpx
from tests.test_hr_zones import _RECENT, _upload

# --- zone model --------------------------------------------------------------


def test_contract_fixture_matches_the_model() -> None:
    # contract/hr-zones/zones.json is what the app checks its own zones
    # against, so it must be what this model gives.
    from tests.fixtures.generate_hr_zones_contract import _OUT, build

    assert json.loads(_OUT.read_text(encoding="utf-8")) == build()


def test_every_contract_case_is_consistent() -> None:
    # The fixture itself: every whole bpm in a zone's range is in that zone.
    from tests.fixtures.generate_hr_zones_contract import _OUT

    for case in json.loads(_OUT.read_text(encoding="utf-8"))["cases"]:
        if case["floors_bpm"] is None:
            continue
        for number, (low, high) in enumerate(case["zones"], start=1):
            top = high if high is not None else low + 20
            for bpm in range(low, top + 1):
                assert zone_for(bpm, case["floors_bpm"]) == number, (case, bpm)


def test_reserve_floors_are_karvonen() -> None:
    scheme = ZoneScheme(basis="percent_hr_reserve", floors=(50, 60, 70, 80, 90))
    assert zone_floors_bpm(scheme, 190, 50) == (120.0, 134.0, 148.0, 162.0, 176.0)


def test_reserve_without_resting_hr_falls_back_to_percent_of_max() -> None:
    scheme = ZoneScheme(basis="percent_hr_reserve", floors=(50, 60, 70, 80, 90))
    assert zone_floors_bpm(scheme, 190, None) == zone_floors_bpm(DEFAULT_ZONE_SCHEME, 190)


def test_bpm_zones_need_no_max_hr() -> None:
    scheme = ZoneScheme(basis="bpm", floors=(110, 130, 145, 160, 172))
    assert zone_floors_bpm(scheme, None) == (110.0, 130.0, 145.0, 160.0, 172.0)
    assert zone_floors_bpm(DEFAULT_ZONE_SCHEME, None) is None


@pytest.mark.parametrize(
    ("basis", "floors", "message"),
    [
        ("percent_max_hr", [50, 60, 70, 80], "Give 5 zone floors"),
        ("percent_max_hr", [50, 60, 70, 80, True], "Give 5 zone floors"),
        ("percent_max_hr", [50, 60, 70, 80, 101], "from 0 to 100%"),
        ("bpm", [29, 60, 70, 80, 90], "from 30 to 240 bpm"),
        ("bpm", [100, 90, 110, 120, 130], "start above the one before"),
        ("zones", [50, 60, 70, 80, 90], "Zone basis must be one of"),
    ],
)
def test_zone_scheme_errors(basis: str, floors: list[object], message: str) -> None:
    error = zone_scheme_error(basis, floors)
    assert error is not None and message in error


def test_an_empty_zone_reads_none() -> None:
    # A one-bpm heart rate reserve squeezes zones 1-4 into the same bpm.
    floors = zone_floors_bpm(ZoneScheme("percent_hr_reserve", (1, 2, 3, 4, 5)), 100, 99)
    assert floors is not None
    assert [zone_range_text(z) for z in zones(floors)] == ["none"] * 4 + ["100+ bpm"]


@pytest.mark.parametrize(
    "stored",
    [
        None,
        "junk",
        {"basis": "percent_max_hr"},
        {"basis": "lactate", "floors": [1, 2, 3, 4, 5]},
        {"basis": "bpm", "floors": [100, 90, 110, 120, 130]},
    ],
)
def test_a_missing_or_invalid_stored_scheme_is_the_default(stored: object) -> None:
    user = User(hr_zones=stored)
    assert zone_scheme(user) == DEFAULT_ZONE_SCHEME


# --- API ---------------------------------------------------------------------

_BPM_ZONES = {"basis": "bpm", "floors": [110, 130, 145, 160, 172]}
_RESERVE_ZONES = {"basis": "percent_hr_reserve", "floors": [60, 70, 80, 85, 90]}


def test_patch_sets_resting_hr_and_zones(app_client, auth_headers) -> None:
    response = app_client.patch(
        "/api/v1/me/settings",
        headers=auth_headers,
        json={"resting_hr_bpm": 48, "hr_zones": _RESERVE_ZONES},
    )
    assert response.status_code == 200, response.text
    body = app_client.get("/api/v1/me/settings", headers=auth_headers).json()
    assert body["resting_hr_bpm"] == 48
    assert body["hr_zones"] == _RESERVE_ZONES


def test_patch_leaves_absent_fields_alone_and_null_resets(app_client, auth_headers) -> None:
    app_client.patch(
        "/api/v1/me/settings",
        headers=auth_headers,
        json={"resting_hr_bpm": 48, "hr_zones": _BPM_ZONES},
    )
    # An older app only knows max HR: zones and resting HR are kept.
    body = app_client.patch(
        "/api/v1/me/settings", headers=auth_headers, json={"max_hr_bpm": 190}
    ).json()
    assert body["hr_zones"] == _BPM_ZONES
    assert body["resting_hr_bpm"] == 48

    body = app_client.patch(
        "/api/v1/me/settings",
        headers=auth_headers,
        json={"resting_hr_bpm": None, "hr_zones": None},
    ).json()
    assert body["resting_hr_bpm"] is None
    assert body["hr_zones"] is None
    assert body["max_hr_bpm"] == 190


def test_patching_the_default_zones_reads_back_as_none(app_client, auth_headers) -> None:
    body = app_client.patch(
        "/api/v1/me/settings",
        headers=auth_headers,
        json={"hr_zones": {"basis": "percent_max_hr", "floors": [50, 60, 70, 80, 90]}},
    ).json()
    assert body["hr_zones"] is None


def test_zones_ignore_unknown_fields(app_client, auth_headers) -> None:
    response = app_client.patch(
        "/api/v1/me/settings",
        headers=auth_headers,
        json={"hr_zones": {**_BPM_ZONES, "colour_scheme": "rainbow"}, "theme": "dark"},
    )
    assert response.status_code == 200
    assert response.json()["hr_zones"] == _BPM_ZONES


@pytest.mark.parametrize(
    "body",
    [
        {"resting_hr_bpm": 29},
        {"resting_hr_bpm": 100},
        {"hr_zones": {"basis": "percent_max_hr", "floors": [50, 60, 70, 80]}},
        {"hr_zones": {"basis": "percent_max_hr", "floors": [50, 60, 60, 80, 90]}},
        {"hr_zones": {"basis": "percent_max_hr", "floors": [50, 60, 70, 80, 101]}},
        {"hr_zones": {"basis": "bpm", "floors": [20, 130, 145, 160, 172]}},
        {"hr_zones": {"basis": "lactate", "floors": [50, 60, 70, 80, 90]}},
        {"hr_zones": {"floors": [50, 60, 70, 80, 90]}},
    ],
)
def test_patch_rejects_invalid_resting_hr_or_zones(app_client, auth_headers, body) -> None:
    response = app_client.patch("/api/v1/me/settings", headers=auth_headers, json=body)
    assert response.status_code == 422
    unchanged = app_client.get("/api/v1/me/settings", headers=auth_headers).json()
    assert unchanged["resting_hr_bpm"] is None
    assert unchanged["hr_zones"] is None


def test_settings_changes_are_audited_by_field_name_only(
    app_client, auth_headers, monkeypatch
) -> None:
    # Recorded directly: caplog only sees app.audit until logging is
    # configured (the "app" logger doesn't propagate), so it's order-dependent.
    import app.api.v1.me_settings as me_settings

    events: list[dict[str, object]] = []
    monkeypatch.setattr(
        me_settings, "log_audit_event", lambda event, **fields: events.append(fields)
    )
    app_client.patch(
        "/api/v1/me/settings",
        headers=auth_headers,
        json={"resting_hr_bpm": 48, "hr_zones": _BPM_ZONES},
    )
    assert sorted(str(e["fields"]) for e in events) == ["hr_zones", "resting_hr_bpm"]
    # No heart rate value is logged (ids are random, so check values, not text).
    for event in events:
        assert set(event) == {"actor_id", "target_id", "client_ip", "fields"}
        assert 48 not in event.values()


# --- web pages ---------------------------------------------------------------


def _login(app_client) -> None:
    web_login(app_client, "admin@example.com", "admin-password-123")


def _settings(app_client, auth_headers) -> dict:
    body: dict = app_client.get("/api/v1/me/settings", headers=auth_headers).json()
    return body


def _form(
    basis: ZoneBasis, floors: list[int | str], max_hr: str = "", resting: str = ""
) -> dict[str, object]:
    return {
        "max_hr_bpm": max_hr,
        "resting_hr_bpm": resting,
        "zone_basis": basis,
        "zone_floor": [str(f) for f in floors],
    }


def test_settings_form_sets_resting_hr_and_zones(app_client, auth_headers) -> None:
    _login(app_client)
    saved = app_client.put(
        "/settings/heart-rate",
        headers=HTMX,
        data=_form("percent_hr_reserve", [60, 70, 80, 85, 90], max_hr="190", resting="50"),
    )
    assert saved.status_code == 200, saved.text
    assert "Saved." in saved.text
    # 50 + 140 * 0.6 = 134: Z1 starts there, and Z5 at 50 + 140 * 0.9 = 176.
    assert "134\N{EN DASH}147 bpm" in saved.text
    assert "176+ bpm" in saved.text
    assert "% of reserve" in saved.text
    body = _settings(app_client, auth_headers)
    assert body["max_hr_bpm"] == 190
    assert body["resting_hr_bpm"] == 50
    assert body["hr_zones"] == {"basis": "percent_hr_reserve", "floors": [60, 70, 80, 85, 90]}


def test_settings_form_blank_resting_hr_clears_it(app_client, auth_headers) -> None:
    app_client.patch("/api/v1/me/settings", headers=auth_headers, json={"resting_hr_bpm": 50})
    _login(app_client)
    # On reserve zones, clearing it is refused; on % of max it clears.
    refused = app_client.put(
        "/settings/heart-rate", headers=HTMX, data=_form("percent_hr_reserve", [50, 60, 70, 80, 90])
    )
    assert refused.status_code == 400
    assert "Set a resting heart rate" in refused.text
    assert _settings(app_client, auth_headers)["resting_hr_bpm"] == 50
    saved = app_client.put(
        "/settings/heart-rate", headers=HTMX, data=_form("percent_max_hr", [50, 60, 70, 80, 90])
    )
    assert saved.status_code == 200
    assert _settings(app_client, auth_headers)["resting_hr_bpm"] is None


def test_settings_form_bpm_zones_show_without_a_max(app_client, auth_headers) -> None:
    _login(app_client)
    saved = app_client.put(
        "/settings/heart-rate", headers=HTMX, data=_form("bpm", [110, 130, 145, 160, 172])
    )
    assert saved.status_code == 200, saved.text
    assert 'data-testid="hr-zone-table"' in saved.text
    assert "110\N{EN DASH}129 bpm" in saved.text
    assert _settings(app_client, auth_headers)["hr_zones"] == _BPM_ZONES


def test_settings_form_saving_the_defaults_stores_none(app_client, auth_headers) -> None:
    app_client.patch("/api/v1/me/settings", headers=auth_headers, json={"hr_zones": _BPM_ZONES})
    _login(app_client)
    app_client.put(
        "/settings/heart-rate",
        headers=HTMX,
        data=_form("percent_max_hr", [50, 60, 70, 80, 90], max_hr="190"),
    )
    assert _settings(app_client, auth_headers)["hr_zones"] is None


@pytest.mark.parametrize(
    ("data", "message"),
    [
        (_form("percent_max_hr", [50, 60, 60, 80, 90]), "start above the one before"),
        (_form("percent_max_hr", [50, 60, 70, 80, 101]), "from 0 to 100%"),
        (_form("percent_max_hr", [50, 60, "x", 80, 90]), "each a whole number"),
        (_form("bpm", [20, 130, 145, 160, 172]), "from 30 to 240 bpm"),
        (_form("percent_max_hr", [50, 60, 70, 80, 90], resting="29"), "from 30 to 99"),
        (_form("percent_hr_reserve", [50, 60, 70, 80, 90]), "Set a resting heart rate"),
    ],
)
def test_settings_form_rejects_invalid_zones_and_changes_nothing(
    app_client, auth_headers, data, message
) -> None:
    _login(app_client)
    data = {**data, "max_hr_bpm": "190"}
    response = app_client.put("/settings/heart-rate", headers=HTMX, data=data)
    assert response.status_code == 400
    assert message in response.text
    # What was typed is shown again, to correct.
    assert 'value="190"' in response.text
    body = _settings(app_client, auth_headers)
    assert body["max_hr_bpm"] is None
    assert body["hr_zones"] is None


def test_settings_form_reset_restores_the_default_zones(app_client, auth_headers) -> None:
    app_client.patch(
        "/api/v1/me/settings",
        headers=auth_headers,
        json={"max_hr_bpm": 190, "hr_zones": _BPM_ZONES},
    )
    _login(app_client)
    assert app_client.delete("/settings/heart-rate/zones").status_code in (400, 403)
    reset = app_client.delete("/settings/heart-rate/zones", headers=HTMX)
    assert reset.status_code == 200
    body = _settings(app_client, auth_headers)
    assert body["hr_zones"] is None
    assert body["max_hr_bpm"] == 190  # kept
    assert "95\N{EN DASH}113 bpm" in reset.text  # 50-60% of 190


def test_settings_page_notes_a_reserve_scheme_without_resting_hr(app_client, auth_headers) -> None:
    # Possible through the API (the phone may clear resting HR separately).
    app_client.patch(
        "/api/v1/me/settings",
        headers=auth_headers,
        json={"max_hr_bpm": 190, "hr_zones": _RESERVE_ZONES},
    )
    _login(app_client)
    page = app_client.get("/settings")
    assert 'data-testid="hr-reserve-fallback"' in page.text
    assert "114\N{EN DASH}132 bpm" in page.text  # 60-70% of max


def test_activity_page_uses_bpm_zones_without_a_max(app_client, auth_headers) -> None:
    activity_id = _upload(
        app_client,
        auth_headers,
        _hr_gpx([120.0] * 60 + [175.0] * 30),
        "a9999999-0000-0000-0000-000000000001",
        _RECENT,
    )
    app_client.patch("/api/v1/me/settings", headers=auth_headers, json={"hr_zones": _BPM_ZONES})
    _login(app_client)
    page = app_client.get(f"/activities/{activity_id}").text
    assert 'data-testid="hr-zones"' in page
    assert "Zones are set in bpm" in page
    assert '"from_bpm": 172.0' in page  # the chart's Z5 band


def test_activity_page_uses_reserve_zones(app_client, auth_headers) -> None:
    activity_id = _upload(
        app_client,
        auth_headers,
        _hr_gpx([150.0] * 90),
        "a9999999-0000-0000-0000-000000000002",
        _RECENT,
    )
    app_client.patch(
        "/api/v1/me/settings",
        headers=auth_headers,
        json={"max_hr_bpm": 190, "resting_hr_bpm": 50, "hr_zones": _RESERVE_ZONES},
    )
    _login(app_client)
    page = app_client.get(f"/activities/{activity_id}").text
    assert "heart rate reserve, between a resting 50 and max 190 bpm" in page
    assert '"from_bpm": 134.0' in page  # 50 + 140 * 0.6


def test_progress_records_say_bpm_zones_dont_use_the_max(app_client, auth_headers) -> None:
    _upload(
        app_client,
        auth_headers,
        _hr_gpx([181.0] * 30),
        "a9999999-0000-0000-0000-000000000003",
        _RECENT,
    )
    app_client.patch("/api/v1/me/settings", headers=auth_headers, json={"hr_zones": _BPM_ZONES})
    _login(app_client)
    page = app_client.get("/progress").text
    assert "Your zones are set in bpm." in page
