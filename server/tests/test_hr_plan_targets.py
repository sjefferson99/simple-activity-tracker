"""Heart rate targets in run plans (issue #308, docs/HR-SPLIT-TARGETS-PLAN.md
phase 3): the API's validation and storage, export and library files, the
web editor and the run plan summaries."""

import pytest

from app.split_library import files
from app.web.formatting import format_hr_target, format_split_plan_summary

HTMX_HEADERS = {"X-Requested-With": "htmx"}
Z2 = {"zone": 2, "bound": "in"}
CAP = {"max_bpm": 162}


def _stored_plan(config_id: str) -> dict[str, object]:
    from app.db import get_session_factory
    from app.models.split_config import SplitConfig

    with get_session_factory()() as session:
        stored = session.get(SplitConfig, config_id)
        assert stored is not None
        return dict(stored.plan)


def _plan(**overrides: object) -> dict[str, object]:
    plan: dict[str, object] = {
        "split_type": "time_min",
        "split_value": 1,
        "rolling_target_mps": None,
        "custom_splits": [[300.0, None], [60.0, 3.0], [600.0, None]],
        "targets_as": "pace",
        "custom_hr_targets": [Z2, None, CAP],
    }
    plan.update(overrides)
    return plan


def _rolling(**overrides: object) -> dict[str, object]:
    plan: dict[str, object] = {
        "split_type": "distance_km",
        "split_value": 1,
        "rolling_target_mps": 2.5,
        "custom_splits": [],
        "targets_as": "pace",
        "rolling_hr_target": {"zone": 4, "bound": "at_most"},
    }
    plan.update(overrides)
    return plan


def _create(app_client, auth_headers, plan, name="HR plan"):
    return app_client.post(
        "/api/v1/split-configs", headers=auth_headers, json={"name": name, "plan": plan}
    )


def _layout_plan(**overrides: object) -> dict[str, object]:
    # 2 x [1:00 in Z2, 1:30 no target], then 10:00 at most 162 bpm.
    plan = _plan(
        custom_splits=[[60.0, None], [90.0, None], [60.0, None], [90.0, None], [600.0, None]],
        custom_hr_targets=[Z2, None, Z2, None, CAP],
        layout=[
            {"repeat": 2, "splits": [[60.0, None], [90.0, None]], "hr_targets": [Z2, None]},
            {"split": [600.0, None], "hr_target": CAP},
        ],
    )
    plan.update(overrides)
    return plan


class TestApi:
    def test_custom_targets_round_trip_and_are_stored_compactly(self, app_client, auth_headers):
        created = _create(app_client, auth_headers, _plan())
        assert created.status_code == 200, created.text
        targets = created.json()["plan"]["custom_hr_targets"]
        assert targets[0] == {"min_bpm": None, "max_bpm": None, "zone": 2, "bound": "in"}
        assert targets[1] is None
        assert targets[2] == {"min_bpm": None, "max_bpm": 162, "zone": None, "bound": None}
        assert _stored_plan(created.json()["id"])["custom_hr_targets"] == [Z2, None, CAP]

    def test_rolling_target(self, app_client, auth_headers):
        created = _create(app_client, auth_headers, _rolling())
        assert created.status_code == 200, created.text
        assert created.json()["plan"]["rolling_hr_target"]["zone"] == 4
        stored = _stored_plan(created.json()["id"])
        assert stored["rolling_hr_target"] == {"zone": 4, "bound": "at_most"}

    def test_zone_bound_defaults_to_in_and_a_zone_drops_bpm(self, app_client, auth_headers):
        created = _create(
            app_client,
            auth_headers,
            _rolling(rolling_hr_target={"zone": 3, "min_bpm": 120, "max_bpm": 140}),
        )
        assert _stored_plan(created.json()["id"])["rolling_hr_target"] == {
            "zone": 3,
            "bound": "in",
        }

    def test_plan_without_hr_targets_is_stored_as_before(self, app_client, auth_headers):
        created = _create(app_client, auth_headers, _plan(custom_hr_targets=None))
        stored = _stored_plan(created.json()["id"])
        assert "custom_hr_targets" not in stored
        assert "rolling_hr_target" not in stored

    def test_all_null_targets_are_dropped(self, app_client, auth_headers):
        created = _create(app_client, auth_headers, _plan(custom_hr_targets=[None, None, None]))
        assert created.json()["plan"]["custom_hr_targets"] is None
        assert "custom_hr_targets" not in _stored_plan(created.json()["id"])

    @pytest.mark.parametrize(
        ("plan", "message"),
        [
            (_plan(custom_hr_targets=[Z2]), "one entry per custom split"),
            (_rolling(custom_splits=[[60.0, None]], rolling_target_mps=None), "rolling_hr_target"),
            (_plan(custom_hr_targets=[{}, None, None]), "needs a zone"),
            (
                _plan(custom_hr_targets=[{"min_bpm": 150, "max_bpm": 140}, None, None]),
                "below its highest",
            ),
            (_plan(custom_hr_targets=[{"min_bpm": 140, "max_bpm": 140}, None, None]), "below"),
            (_plan(custom_hr_targets=[{"max_bpm": 241}, None, None]), "less than or equal"),
            (_plan(custom_hr_targets=[{"min_bpm": 29}, None, None]), "greater than or equal"),
            (_plan(custom_hr_targets=[{"min_bpm": 130.5}, None, None]), "integer"),
            (_plan(custom_hr_targets=[{"min_bpm": "130"}, None, None]), "integer"),
            (_plan(custom_hr_targets=[{"zone": 6}, None, None]), "less than or equal"),
            (_plan(custom_hr_targets=[{"zone": 0}, None, None]), "greater than or equal"),
            (_plan(custom_hr_targets=[{"zone": 2, "bound": "near"}, None, None]), "'in'"),
        ],
    )
    def test_invalid_is_422(self, app_client, auth_headers, plan, message):
        response = _create(app_client, auth_headers, plan)
        assert response.status_code == 422
        assert message in response.text

    def test_layout_round_trips(self, app_client, auth_headers):
        created = _create(app_client, auth_headers, _layout_plan())
        assert created.status_code == 200, created.text
        stored = _stored_plan(created.json()["id"])
        assert stored["layout"] == [
            {"repeat": 2, "splits": [[60.0, None], [90.0, None]], "hr_targets": [Z2, None]},
            {"split": [600.0, None], "hr_target": CAP},
        ]
        fetched = app_client.get(
            f"/api/v1/split-configs/{created.json()['id']}", headers=auth_headers
        ).json()
        assert fetched["plan"]["layout"][0]["hr_targets"][0]["zone"] == 2

    def test_layout_targets_must_match(self, app_client, auth_headers):
        plan = _layout_plan()
        plan["custom_hr_targets"] = [None, None, None, None, CAP]
        response = _create(app_client, auth_headers, plan)
        assert response.status_code == 422
        assert "layout hr targets must match" in response.text

    def test_repeat_hr_targets_length_checked(self, app_client, auth_headers):
        plan = _layout_plan()
        plan["layout"][0]["hr_targets"] = [Z2]  # type: ignore[index]
        response = _create(app_client, auth_headers, plan)
        assert response.status_code == 422
        assert "one entry per split" in response.text

    def test_all_null_block_targets_are_dropped(self, app_client, auth_headers):
        plan = _layout_plan(custom_hr_targets=None)
        plan["layout"] = [
            {"repeat": 2, "splits": [[60.0, None], [90.0, None]], "hr_targets": [None, None]},
            {"split": [600.0, None]},
        ]
        created = _create(app_client, auth_headers, plan)
        assert created.status_code == 200, created.text
        assert "hr_targets" not in _stored_plan(created.json()["id"])["layout"][0]

    def test_patch_keeps_targets(self, app_client, auth_headers):
        created = _create(app_client, auth_headers, _plan())
        response = app_client.patch(
            f"/api/v1/split-configs/{created.json()['id']}",
            headers=auth_headers,
            json={"plan": _plan(custom_hr_targets=[None, CAP, None])},
        )
        assert response.status_code == 200, response.text
        assert _stored_plan(created.json()["id"])["custom_hr_targets"] == [None, CAP, None]


class TestFiles:
    def _document(self, plan: dict[str, object]) -> dict[str, object]:
        return {"format": "sat-split-config", "version": 1, "name": "Z2 reps", "plan": plan}

    def test_repo_file_keeps_zones(self):
        parsed = files.parse_one(self._document(_layout_plan()))
        assert parsed.plan["custom_hr_targets"] == [Z2, None, Z2, None, CAP]
        assert parsed.plan["layout"][0]["hr_targets"] == [Z2, None]  # type: ignore[index]

    def test_repo_file_with_bad_target_is_refused(self):
        with pytest.raises(files.DocumentError):
            files.parse_one(self._document(_plan(custom_hr_targets=[{"zone": 9}, None, None])))

    def test_export_keeps_zones_as_zones(self, app_client, auth_headers):
        app_client.patch("/api/v1/me/settings", headers=auth_headers, json={"max_hr_bpm": 180})
        created = _create(app_client, auth_headers, _plan())
        exported = app_client.get(
            f"/api/v1/split-configs/export?id={created.json()['id']}", headers=auth_headers
        ).json()
        assert exported["plan"]["custom_hr_targets"] == [Z2, None, CAP]


class TestFormatting:
    @pytest.mark.parametrize(
        ("target", "text"),
        [
            ({"zone": 2, "bound": "in"}, "Z2"),
            ({"zone": 4, "bound": "at_most"}, "≤ Z4"),
            ({"zone": 2, "bound": "at_least"}, "≥ Z2"),
            ({"max_bpm": 162}, "≤ 162 bpm"),
            ({"min_bpm": 130, "max_bpm": 148}, "130\u2013148 bpm"),
            # analysis.result's shape is unchanged.
            ({"min_bpm": 108, "max_bpm": None, "zone": 2, "zone_bound": "at_least"}, "≥ Z2 (108)"),
            ({"zone": True}, "—"),
        ],
    )
    def test_plan_targets(self, target, text):
        assert format_hr_target(target) == text

    def test_custom_summary_lists_each_target_once(self):
        summary = format_split_plan_summary(_plan(custom_hr_targets=[Z2, Z2, CAP]))
        assert summary == "Custom, 3 splits · HR Z2, ≤ 162 bpm"

    def test_rolling_summary(self):
        assert format_split_plan_summary(_rolling()) == "Rolling, every 1 km @ 6:40 /km · HR ≤ Z4"
        assert (
            format_split_plan_summary(_rolling(rolling_target_mps=None))
            == "Rolling, every 1 km · HR ≤ Z4"
        )

    def test_summary_without_targets_is_unchanged(self):
        assert format_split_plan_summary(_plan(custom_hr_targets=None)) == "Custom, 3 splits"


def _web_client(app_client):
    response = app_client.post(
        "/login",
        headers=HTMX_HEADERS,
        data={"email": "admin@example.com", "password": "admin-password-123"},
    )
    assert response.status_code == 200
    return app_client


def _web_form(**fields: object) -> dict[str, object]:
    form: dict[str, object] = {
        "config_id": "",
        "name": "HR plan",
        "split_type": "time_min",
        "split_value": "1",
        "targets_as": "pace",
        "plan_kind": "custom",
        "rolling_target": "",
        "split_size": ["5:00", "1:00"],
        "split_target": ["", "6:00"],
        "split_mode": ["exact", "exact"],
        "split_pace": ["", ""],
        "split_hr": ["z2", "bpm"],
        "split_hr_min": ["", "130"],
        "split_hr_max": ["", "148"],
        "entry_kind": ["split", "split"],
        "entry_repeat": ["", ""],
        "entry_rows": ["1", "1"],
    }
    form.update(fields)
    return form


def _only_config_id(client, auth_headers) -> str:
    listed = client.get("/api/v1/split-configs", headers=auth_headers).json()["configs"]
    return str(listed[0]["id"])


class TestWebEditor:
    def test_save_stores_targets(self, app_client, auth_headers):
        client = _web_client(app_client)
        response = client.post("/split-configs", headers=HTMX_HEADERS, data=_web_form())
        assert response.status_code == 200, response.text
        stored = _stored_plan(_only_config_id(client, auth_headers))
        assert stored["custom_hr_targets"] == [Z2, {"min_bpm": 130, "max_bpm": 148}]

    def test_repeat_block_targets(self, app_client, auth_headers):
        client = _web_client(app_client)
        response = client.post(
            "/split-configs",
            headers=HTMX_HEADERS,
            data=_web_form(
                entry_kind=["repeat"],
                entry_repeat=["3"],
                entry_rows=["2"],
                split_hr=["z4-", ""],
            ),
        )
        assert response.status_code == 200, response.text
        stored = _stored_plan(_only_config_id(client, auth_headers))
        cap = {"zone": 4, "bound": "at_most"}
        assert stored["custom_hr_targets"] == [cap, None] * 3
        assert stored["layout"][0]["hr_targets"] == [cap, None]  # type: ignore[index]

    def test_rolling_target(self, app_client, auth_headers):
        client = _web_client(app_client)
        response = client.post(
            "/split-configs",
            headers=HTMX_HEADERS,
            data=_web_form(plan_kind="rolling", rolling_hr="z2+"),
        )
        assert response.status_code == 200, response.text
        stored = _stored_plan(_only_config_id(client, auth_headers))
        assert stored["rolling_hr_target"] == {"zone": 2, "bound": "at_least"}
        assert "custom_hr_targets" not in stored

    def test_rolling_bpm_range(self, app_client, auth_headers):
        client = _web_client(app_client)
        client.post(
            "/split-configs",
            headers=HTMX_HEADERS,
            data=_web_form(plan_kind="rolling", rolling_hr="bpm", rolling_hr_min="120"),
        )
        stored = _stored_plan(_only_config_id(client, auth_headers))
        assert stored["rolling_hr_target"] == {"min_bpm": 120}

    @pytest.mark.parametrize(
        ("lo", "hi", "message"),
        [
            ("", "", "Give a lowest or highest heart rate"),
            ("150", "140", "The lowest heart rate must be below the highest"),
            ("20", "", "Heart rate must be from 30 to 240 bpm"),
            ("1.5", "", "Heart rate must be a whole number of bpm"),
            ("1_30", "", "Heart rate must be a whole number of bpm"),
            ("+130", "", "Heart rate must be a whole number of bpm"),
            ("\u0661\u0663\u0660", "", "Heart rate must be a whole number of bpm"),
        ],
    )
    def test_bad_range_is_reported(self, app_client, auth_headers, lo, hi, message):
        client = _web_client(app_client)
        response = client.post(
            "/split-configs",
            headers=HTMX_HEADERS,
            data=_web_form(split_hr_min=["", lo], split_hr_max=["", hi]),
        )
        assert response.status_code == 400
        assert message in response.text

    def test_edit_page_shows_targets(self, app_client, auth_headers):
        client = _web_client(app_client)
        client.post("/split-configs", headers=HTMX_HEADERS, data=_web_form())
        page = client.get(f"/split-configs/{_only_config_id(client, auth_headers)}/edit").text
        assert '<option value="z2" selected>Z2 (no max HR)</option>' in page
        assert '<option value="bpm" selected>bpm range</option>' in page
        assert 'name="split_hr_min" value="130"' in page
        assert 'name="split_hr_max" value="148"' in page

    def test_zone_options_show_the_users_bpm(self, app_client, auth_headers):
        app_client.patch("/api/v1/me/settings", headers=auth_headers, json={"max_hr_bpm": 180})
        client = _web_client(app_client)
        page = client.get("/split-configs/new").text
        # The default zones on 180 bpm: Z2 starts at 60% (108), Z3 at 70%.
        assert "Z2 (108\u2013125)" in page
        # The bound wording is the phone's (issue #314).
        assert '<option value="z4-" >No more than Z4 (161)</option>' in page
        assert '<option value="z2+" >At least Z2 (108)</option>' in page
        assert '<optgroup label="No more than">' in page
        assert "≤ Z" not in page and "≥ Z" not in page
        assert "Z5 (162+)" in page
        assert "no max HR" not in page
        # Neither excludes anything, so neither is offered.
        assert 'value="z5-"' not in page
        assert 'value="z1+"' not in page

    def test_choosing_bpm_shows_the_bpm_boxes(self, app_client, auth_headers):
        client = _web_client(app_client)
        response = client.post(
            "/split-configs/custom-rows",
            headers=HTMX_HEADERS,
            data=_web_form(split_hr=["bpm", ""], split_hr_min=["", ""], split_hr_max=["", ""]),
        )
        assert response.text.count('type="number" name="split_hr_min"') == 1
        assert response.text.count('type="hidden" name="split_hr_min"') == 1

    def test_list_summary_names_targets(self, app_client, auth_headers):
        client = _web_client(app_client)
        client.post("/split-configs", headers=HTMX_HEADERS, data=_web_form())
        assert "HR Z2, 130\u2013148 bpm" in client.get("/split-configs").text
