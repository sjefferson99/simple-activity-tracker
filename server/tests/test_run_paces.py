"""Named paces (issue #277, docs/RUN-PACES-PLAN.md): core paces in settings,
run plan paces, pace names on splits, resolution per reader, and the web
editor and Settings card."""

from typing import ClassVar

import pytest

from app.paces import core_paces_of, resolve_plan, stored_core_paces
from app.split_library import files

HTMX_HEADERS = {"X-Requested-With": "htmx"}
WALK = 1000 / 600  # 10:00 /km
SLOW_RUN = 1000 / 450  # 7:30 /km


def _stored_plan(config_id: str) -> dict[str, object]:
    from app.db import get_session_factory
    from app.models.split_config import SplitConfig

    with get_session_factory()() as session:
        stored = session.get(SplitConfig, config_id)
        assert stored is not None
        return dict(stored.plan)


def _set_core(app_client, auth_headers, **paces: float | None):
    response = app_client.patch(
        "/api/v1/me/settings", headers=auth_headers, json={"core_paces": paces}
    )
    assert response.status_code == 200
    return response


def _plan(**overrides: object) -> dict[str, object]:
    plan: dict[str, object] = {
        "split_type": "time_min",
        "split_value": 1,
        "rolling_target_mps": None,
        "custom_splits": [[300.0, None], [60.0, None], [90.0, None]],
        "targets_as": "pace",
        "custom_target_paces": ["walk", "slow_run", "walk"],
    }
    plan.update(overrides)
    return plan


def _create(app_client, auth_headers, plan, name="C25K-ish"):
    return app_client.post(
        "/api/v1/split-configs", headers=auth_headers, json={"name": name, "plan": plan}
    )


class TestCorePaceSettings:
    def test_none_set_by_default(self, app_client, auth_headers):
        body = app_client.get("/api/v1/me/settings", headers=auth_headers).json()
        assert body["core_paces"] == {
            "walk": None,
            "slow_run": None,
            "fast_run": None,
            "sprint": None,
        }

    def test_patch_replaces_all_four(self, app_client, auth_headers):
        _set_core(app_client, auth_headers, walk=WALK, sprint=5.0)
        body = _set_core(app_client, auth_headers, slow_run=SLOW_RUN).json()
        assert body["core_paces"] == {
            "walk": None,
            "slow_run": pytest.approx(SLOW_RUN),
            "fast_run": None,
            "sprint": None,
        }

    def test_patch_without_core_paces_keeps_them(self, app_client, auth_headers):
        _set_core(app_client, auth_headers, walk=WALK)
        body = app_client.patch(
            "/api/v1/me/settings", headers=auth_headers, json={"max_hr_bpm": 180}
        ).json()
        assert body["core_paces"]["walk"] == pytest.approx(WALK)

    @pytest.mark.parametrize("bad", [0, -1.0])
    def test_non_positive_is_422(self, app_client, auth_headers, bad):
        response = app_client.patch(
            "/api/v1/me/settings", headers=auth_headers, json={"core_paces": {"walk": bad}}
        )
        assert response.status_code == 422


class TestCorePaceRefs:
    def test_stored_null_and_resolved_per_reader(self, app_client, auth_headers):
        _set_core(app_client, auth_headers, walk=WALK)
        # The client's own numbers for core slots never get stored.
        plan = _plan(custom_splits=[[300.0, 9.9], [60.0, 9.9], [90.0, None]])
        created = _create(app_client, auth_headers, plan)
        assert created.status_code == 200
        body = created.json()["plan"]
        assert body["custom_target_paces"] == ["walk", "slow_run", "walk"]
        # Walk is set; Slow run isn't, so that split has no target.
        assert body["custom_splits"] == [
            [300.0, pytest.approx(WALK)],
            [60.0, None],
            [90.0, pytest.approx(WALK)],
        ]
        stored = _stored_plan(created.json()["id"])
        assert stored["custom_splits"] == [[300.0, None], [60.0, None], [90.0, None]]
        assert stored["custom_target_paces"] == ["walk", "slow_run", "walk"]

        # A later change in Settings shows up on the next read.
        _set_core(app_client, auth_headers, walk=WALK, slow_run=SLOW_RUN)
        listed = app_client.get("/api/v1/split-configs", headers=auth_headers).json()
        resolved = listed["configs"][0]["plan"]["custom_splits"]
        assert resolved[1] == [60.0, pytest.approx(SLOW_RUN)]

    def test_rolling_core_pace(self, app_client, auth_headers):
        _set_core(app_client, auth_headers, fast_run=3.0)
        plan = {
            "split_type": "distance_km",
            "split_value": 1,
            "rolling_target_mps": None,
            "rolling_target_pace": "fast_run",
            "rolling_target_mode": "no_slower",
            "custom_splits": [],
            "targets_as": "pace",
        }
        created = _create(app_client, auth_headers, plan)
        assert created.status_code == 200
        assert created.json()["plan"]["rolling_target_mps"] == pytest.approx(3.0)
        stored = _stored_plan(created.json()["id"])
        assert stored["rolling_target_mps"] is None
        assert stored["rolling_target_pace"] == "fast_run"
        # The mode is kept even though the stored number is null.
        assert stored["rolling_target_mode"] == "no_slower"

    def test_rolling_pace_with_custom_splits_is_422(self, app_client, auth_headers):
        response = _create(app_client, auth_headers, _plan(rolling_target_pace="walk"))
        assert response.status_code == 422


class TestRunPlanPaces:
    def test_own_pace_fills_its_splits(self, app_client, auth_headers):
        plan = _plan(
            paces=[{"name": " C25K stride ", "target_mps": 2.5}],
            custom_target_paces=["walk", "C25K stride", None],
            custom_splits=[[300.0, None], [60.0, 1.0], [90.0, 2.0]],
        )
        created = _create(app_client, auth_headers, plan)
        assert created.status_code == 200, created.text
        stored = _stored_plan(created.json()["id"])
        assert stored["paces"] == [{"name": "C25K stride", "target_mps": 2.5}]
        assert stored["custom_splits"] == [[300.0, None], [60.0, 2.5], [90.0, 2.0]]

    @pytest.mark.parametrize(
        ("plan", "message"),
        [
            (_plan(custom_target_paces=["walk", "jog", "walk"]), "Unknown pace"),
            (_plan(paces=[{"name": "Walk", "target_mps": 1.0}]), "core pace"),
            (_plan(paces=[{"name": "slow run", "target_mps": 1.0}]), "core pace"),
            (
                _plan(
                    paces=[{"name": "Easy", "target_mps": 1.0}, {"name": "easy", "target_mps": 2.0}]
                ),
                "Two paces",
            ),
            (_plan(paces=[{"name": "  ", "target_mps": 1.0}]), "needs a name"),
            (_plan(paces=[{"name": "x" * 41, "target_mps": 1.0}]), "at most 40"),
            (_plan(custom_target_paces=["walk"]), "one entry per custom split"),
        ],
    )
    def test_invalid_is_422(self, app_client, auth_headers, plan, message):
        response = _create(app_client, auth_headers, plan)
        assert response.status_code == 422
        assert message in response.text

    def test_plan_without_paces_is_stored_as_before(self, app_client, auth_headers):
        plan = _plan()
        del plan["custom_target_paces"]
        plan["custom_splits"] = [[300.0, WALK], [60.0, None]]
        created = _create(app_client, auth_headers, plan)
        stored = _stored_plan(created.json()["id"])
        assert "paces" not in stored
        assert "custom_target_paces" not in stored
        assert "rolling_target_pace" not in stored

    def test_all_null_pace_names_are_dropped(self, app_client, auth_headers):
        created = _create(app_client, auth_headers, _plan(custom_target_paces=[None] * 3))
        assert "custom_target_paces" not in _stored_plan(created.json()["id"])


class TestLayoutPaces:
    def _plan(self, **overrides: object) -> dict[str, object]:
        plan = _plan(
            custom_splits=[[300.0, None], *([[60.0, None], [90.0, None]] * 2)],
            custom_target_paces=["walk", *(["slow_run", "walk"] * 2)],
            layout=[
                {"split": [300.0, None], "pace": "walk"},
                {
                    "repeat": 2,
                    "splits": [[60.0, None], [90.0, None]],
                    "paces": ["slow_run", "walk"],
                },
            ],
        )
        plan.update(overrides)
        return plan

    def test_round_trips_and_resolves(self, app_client, auth_headers):
        _set_core(app_client, auth_headers, walk=WALK, slow_run=SLOW_RUN)
        created = _create(app_client, auth_headers, self._plan())
        assert created.status_code == 200, created.text
        layout = created.json()["plan"]["layout"]
        assert layout[0]["pace"] == "walk"
        assert layout[0]["split"] == [300.0, pytest.approx(WALK)]
        assert layout[1]["paces"] == ["slow_run", "walk"]
        assert layout[1]["splits"][0] == [60.0, pytest.approx(SLOW_RUN)]
        stored = _stored_plan(created.json()["id"])
        assert stored["layout"][1] == {
            "repeat": 2,
            "splits": [[60.0, None], [90.0, None]],
            "paces": ["slow_run", "walk"],
        }

    def test_layout_paces_must_match(self, app_client, auth_headers):
        plan = self._plan()
        plan["layout"][1]["paces"] = ["walk", "walk"]  # type: ignore[index]
        response = _create(app_client, auth_headers, plan)
        assert response.status_code == 422
        assert "layout paces must match" in response.text

    def test_repeat_paces_length_checked(self, app_client, auth_headers):
        plan = self._plan()
        plan["layout"][1]["paces"] = ["walk"]  # type: ignore[index]
        response = _create(app_client, auth_headers, plan)
        assert response.status_code == 422


class TestFiles:
    def _document(self, plan: dict[str, object]) -> dict[str, object]:
        return {"format": "sat-split-config", "version": 1, "name": "Week 1", "plan": plan}

    def test_repo_file_with_unknown_pace_is_refused(self):
        with pytest.raises(files.DocumentError, match="Unknown pace"):
            files.parse_one(self._document(_plan(custom_target_paces=["walk", "jog", "walk"])))

    def test_repo_file_stores_core_slots_null(self):
        parsed = files.parse_one(
            self._document(_plan(custom_splits=[[300.0, 1.6], [60.0, 2.2], [90.0, 1.6]]))
        )
        assert parsed.plan["custom_splits"] == [[300.0, None], [60.0, None], [90.0, None]]

    def test_export_keeps_names_and_never_personal_paces(self, app_client, auth_headers):
        _set_core(app_client, auth_headers, walk=WALK, slow_run=SLOW_RUN)
        created = _create(app_client, auth_headers, _plan())
        exported = app_client.get(
            f"/api/v1/split-configs/export?id={created.json()['id']}", headers=auth_headers
        ).json()
        assert exported["plan"]["custom_target_paces"] == ["walk", "slow_run", "walk"]
        assert exported["plan"]["custom_splits"] == [[300.0, None], [60.0, None], [90.0, None]]


class TestPureHelpers:
    def test_core_paces_of_ignores_junk(self):
        class User:
            core_paces: ClassVar[dict[str, object]] = {
                "walk": 1.5,
                "sprint": "fast",
                "slow_run": -1,
                "other": 3,
            }

        assert core_paces_of(User()) == {
            "walk": 1.5,
            "slow_run": None,
            "fast_run": None,
            "sprint": None,
        }

    def test_stored_core_paces_keeps_only_set(self):
        assert stored_core_paces({"walk": None, "sprint": 5.0}) == {"sprint": 5.0}
        assert stored_core_paces({"walk": None}) is None

    def test_resolve_leaves_plan_without_names_alone(self):
        plan = {"custom_splits": [[60.0, 2.0]], "rolling_target_mps": None}
        assert resolve_plan(plan, {"walk": 1.0}) == plan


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
        "name": "Paced",
        "split_type": "time_min",
        "split_value": "1",
        "targets_as": "pace",
        "plan_kind": "custom",
        "rolling_target": "",
        "split_size": ["5:00", "1:00"],
        "split_target": ["", ""],
        "split_mode": ["exact", "exact"],
        "split_pace": ["walk", "C25K stride"],
        "entry_kind": ["split", "split"],
        "entry_repeat": ["", ""],
        "entry_rows": ["1", "1"],
        "pace_name": ["C25K stride"],
        "pace_value": ["6:40"],
        "pace_prev": ["C25K stride"],
    }
    form.update(fields)
    return form


class TestWebSettings:
    def test_card_shows_and_saves(self, app_client, auth_headers):
        client = _web_client(app_client)
        page = client.get("/settings")
        assert 'data-testid="core-paces-form"' in page.text
        saved = client.put(
            "/settings/paces",
            headers=HTMX_HEADERS,
            data={
                "paces_as": "pace",
                "walk": "10:00",
                "slow_run": "",
                "fast_run": "",
                "sprint": "",
            },
        )
        assert saved.status_code == 200
        assert "Saved." in saved.text
        body = client.get("/api/v1/me/settings", headers=auth_headers).json()
        assert body["core_paces"]["walk"] == pytest.approx(WALK)
        assert body["core_paces"]["slow_run"] is None

    def test_invalid_changes_nothing(self, app_client, auth_headers):
        client = _web_client(app_client)
        _set_core(app_client, auth_headers, walk=WALK)
        response = client.put(
            "/settings/paces",
            headers=HTMX_HEADERS,
            data={"paces_as": "pace", "walk": "", "slow_run": "fast", "fast_run": "", "sprint": ""},
        )
        assert response.status_code == 400
        assert "Slow run" in response.text
        body = client.get("/api/v1/me/settings", headers=auth_headers).json()
        assert body["core_paces"]["walk"] == pytest.approx(WALK)

    def test_units_switch_converts(self, app_client, auth_headers):
        client = _web_client(app_client)
        response = client.post(
            "/settings/paces/units",
            headers=HTMX_HEADERS,
            data={"paces_as": "speed", "prev_paces_as": "pace", "walk": "10:00", "sprint": "x"},
        )
        assert 'value="6"' in response.text
        assert 'value="x"' in response.text

    def test_requires_htmx_header(self, app_client, auth_headers):
        client = _web_client(app_client)
        assert client.put("/settings/paces", data={"walk": "10:00"}).status_code == 403

    def test_units_choice_is_remembered(self, app_client, auth_headers):
        client = _web_client(app_client)
        _set_core(app_client, auth_headers, walk=WALK)
        assert 'value="10:00"' in client.get("/settings").text
        client.post(
            "/settings/paces/units",
            headers=HTMX_HEADERS,
            data={"paces_as": "speed", "prev_paces_as": "pace", "walk": "10:00"},
        )
        page = client.get("/settings").text
        assert '<option value="speed" selected>' in page
        assert 'id="pace_walk" name="walk" value="6"' in page
        client.put(
            "/settings/paces",
            headers=HTMX_HEADERS,
            data={"paces_as": "pace", "walk": "10:00"},
        )
        assert '<option value="pace" selected>' in client.get("/settings").text


class TestWebEditor:
    def test_save_stores_names(self, app_client, auth_headers):
        client = _web_client(app_client)
        response = client.post("/split-configs", headers=HTMX_HEADERS, data=_web_form())
        assert response.status_code == 200, response.text
        listed = client.get("/api/v1/split-configs", headers=auth_headers).json()["configs"]
        stored = _stored_plan(listed[0]["id"])
        assert stored["custom_target_paces"] == ["walk", "C25K stride"]
        assert stored["paces"] == [{"name": "C25K stride", "target_mps": pytest.approx(2.5)}]
        assert stored["custom_splits"] == [[300.0, None], [60.0, pytest.approx(2.5)]]

    def test_edit_page_shows_paces(self, app_client, auth_headers):
        client = _web_client(app_client)
        client.post("/split-configs", headers=HTMX_HEADERS, data=_web_form())
        config_id = client.get("/api/v1/split-configs", headers=auth_headers).json()["configs"][0][
            "id"
        ]
        page = client.get(f"/split-configs/{config_id}/edit").text
        assert 'value="C25K stride"' in page
        assert 'value="6:40"' in page
        assert '<option value="walk" selected>Walk (not set)</option>' in page

    def test_unknown_pace_is_reported(self, app_client, auth_headers):
        client = _web_client(app_client)
        response = client.post(
            "/split-configs",
            headers=HTMX_HEADERS,
            data=_web_form(pace_name=[], pace_value=[], pace_prev=[]),
        )
        assert response.status_code == 400
        assert "Unknown pace" in response.text
        assert "C25K stride" in response.text

    def test_rename_follows_through_to_splits(self, app_client, auth_headers):
        client = _web_client(app_client)
        response = client.post(
            "/split-configs", headers=HTMX_HEADERS, data=_web_form(pace_name=["Stride"])
        )
        assert response.status_code == 200, response.text
        listed = client.get("/api/v1/split-configs", headers=auth_headers).json()["configs"]
        assert _stored_plan(listed[0]["id"])["custom_target_paces"] == ["walk", "Stride"]

    def test_remove_pace_in_use_is_refused(self, app_client, auth_headers):
        client = _web_client(app_client)
        response = client.post(
            "/split-configs/custom-rows", headers=HTMX_HEADERS, data=_web_form(remove_pace="0")
        )
        assert "is still used by a split" in response.text
        assert 'value="C25K stride"' in response.text

    @pytest.mark.parametrize(
        ("targets_as", "split_type", "unit"),
        [
            ("pace", "time_min", "min/km"),
            ("pace", "distance_mi", "min/mi"),
            ("speed", "time_min", "km/h"),
        ],
    )
    def test_typed_targets_show_their_unit(
        self, app_client, auth_headers, targets_as, split_type, unit
    ):
        client = _web_client(app_client)
        response = client.post(
            "/split-configs/custom-rows",
            headers=HTMX_HEADERS,
            data=_web_form(
                targets_as=targets_as,
                prev_targets_as=targets_as,
                split_type=split_type,
                prev_split_type=split_type,
                split_pace=["", "walk"],
            ),
        )
        # The run plan's own pace value and the typed split, not the paced one.
        assert response.text.count(f'<span class="muted target-unit">{unit}</span>') == 2

    def test_add_pace_adds_a_row(self, app_client, auth_headers):
        client = _web_client(app_client)
        response = client.post(
            "/split-configs/custom-rows",
            headers=HTMX_HEADERS,
            data=_web_form(row_action="add_pace"),
        )
        assert response.text.count('name="pace_name"') == 2

    def test_preview_uses_pace_values(self, app_client, auth_headers):
        _set_core(app_client, auth_headers, walk=WALK)
        client = _web_client(app_client)
        response = client.post("/split-configs/preview", headers=HTMX_HEADERS, data=_web_form())
        # 5:00 at 10:00 /km is 500 m; 1:00 at 6:40 /km is 150 m.
        assert "500 m" in response.text
        assert "150 m" in response.text

    def test_list_summary_names_paces(self, app_client, auth_headers):
        client = _web_client(app_client)
        client.post("/split-configs", headers=HTMX_HEADERS, data=_web_form())
        page = client.get("/split-configs").text
        assert "Walk (not set), C25K stride" in page
