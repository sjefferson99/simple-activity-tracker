"""Issue #226: per-split target modes. "exact" is judged either way (the
original ±tolerance band), "no_faster" only when too fast (an easy run's
ceiling) and "no_slower" only when too slow. Carried in the GPX as the new
sat:split_target_modes extension, in split plans as rolling_target_mode /
custom_target_modes (API level 7) and in the analysis as each split's
target_mode."""

import json
from types import SimpleNamespace

import pytest

from app.analysis.gpx_parser import parse_split_plan, parse_target_mode
from app.analysis.v1 import _verdict
from app.live_convert import _split_extensions
from app.reanalysis import _split_plan_backfill
from app.web.formatting import format_speed_delta, format_split_target, target_bound_symbol
from tests.conftest import make_summary
from tests.test_split_configs_web import HTMX_HEADERS, _create, _login_cookie_client
from tests.test_split_plan_api import _gpx_with_plan

_NS = "https://simple-activity-tracker.local/gpx-extensions"


def _extensions(inner: str) -> bytes:
    return (
        f'<?xml version="1.0"?><gpx version="1.1" xmlns:sat="{_NS}">'
        f"<extensions><sat:split_type>distance_km</sat:split_type>"
        f"<sat:split_value>1</sat:split_value>{inner}</extensions>"
        '<trk><trkseg><trkpt lat="0" lon="0"><time>2026-01-01T00:00:00Z</time></trkpt>'
        "</trkseg></trk></gpx>"
    ).encode()


class TestParsing:
    def test_custom_plan_modes_line_up_with_its_splits(self) -> None:
        plan = parse_split_plan(
            _extensions(
                "<sat:split_plan>400@3.5;200;400@2.5</sat:split_plan>"
                "<sat:split_target_modes>no_slower;exact;no_faster</sat:split_target_modes>"
            )
        )
        assert plan is not None
        assert plan.custom_target_modes == ["no_slower", "exact", "no_faster"]
        assert plan.rolling_target_mode == "exact"
        assert plan.has_target_modes

    def test_rolling_target_mode(self) -> None:
        plan = parse_split_plan(
            _extensions(
                "<sat:split_target>2.5</sat:split_target>"
                "<sat:split_target_modes>no_faster</sat:split_target_modes>"
            )
        )
        assert plan is not None
        assert plan.rolling_target_mode == "no_faster"
        assert plan.custom_target_modes == []

    def test_no_extension_means_every_target_is_exact(self) -> None:
        plan = parse_split_plan(_extensions("<sat:split_plan>400@3.5;200</sat:split_plan>"))
        assert plan is not None
        assert plan.custom_target_modes == []
        assert plan.custom_target_mode(0) == "exact"
        assert not plan.has_target_modes

    def test_a_list_that_does_not_line_up_is_ignored(self) -> None:
        plan = parse_split_plan(
            _extensions(
                "<sat:split_plan>400@3.5;200</sat:split_plan>"
                "<sat:split_target_modes>no_faster</sat:split_target_modes>"
            )
        )
        assert plan is not None
        assert plan.custom_target_modes == []

    def test_a_rolling_mode_without_a_target_is_ignored(self) -> None:
        plan = parse_split_plan(
            _extensions("<sat:split_target_modes>no_faster</sat:split_target_modes>")
        )
        assert plan is not None
        assert plan.rolling_target_mode == "exact"

    def test_unknown_modes_are_exact(self) -> None:
        assert parse_target_mode("faster_please") == "exact"
        assert parse_target_mode(None) == "exact"
        plan = parse_split_plan(
            _extensions(
                "<sat:split_plan>400@3.5;400@3</sat:split_plan>"
                "<sat:split_target_modes>sideways;no_faster</sat:split_target_modes>"
            )
        )
        assert plan is not None
        assert plan.custom_target_modes == ["exact", "no_faster"]


class TestVerdict:
    @pytest.mark.parametrize(
        ("ratio", "mode", "expected"),
        [
            (1.10, "exact", "too_fast"),
            (0.90, "exact", "too_slow"),
            (1.10, "no_faster", "too_fast"),
            (0.90, "no_faster", "on_target"),
            (0.50, "no_faster", "on_target"),
            (1.10, "no_slower", "on_target"),
            (0.90, "no_slower", "too_slow"),
            (1.0, "no_faster", "on_target"),
            (1.0, "no_slower", "on_target"),
        ],
    )
    def test_bounded_modes_judge_one_side_only(self, ratio, mode, expected) -> None:
        assert _verdict(3.0 * ratio, 3.0, mode) == expected

    def test_tolerance_still_applies_at_the_bound(self) -> None:
        # Just past the bound but inside the ±1.3% band: still on target.
        assert _verdict(3.0 * 1.01, 3.0, "no_faster") == "on_target"


class TestUploadAndAnalysis:
    def _upload(self, app_client, auth_headers, extensions: str, n_points: int = 90) -> dict:
        response = app_client.post(
            "/api/v1/activities",
            headers=auth_headers,
            data={"summary": json.dumps(make_summary())},
            files={
                "gpx": (
                    "activity.gpx",
                    _gpx_with_plan(extensions, n_points),
                    "application/gpx+xml",
                )
            },
        )
        assert response.status_code == 201, response.text
        return response.json()

    def test_custom_plan_modes_are_stored_returned_and_judged(
        self, app_client, auth_headers
    ) -> None:
        # Constant 5 m/s: faster than the 4 m/s floor (fine, it's a floor),
        # slower than the 10 m/s ceiling (fine, it's a ceiling).
        body = self._upload(
            app_client,
            auth_headers,
            "<sat:split_type>distance_km</sat:split_type>"
            "<sat:split_value>1</sat:split_value>"
            "<sat:split_plan>100@4;200@10</sat:split_plan>"
            "<sat:split_targets_as>speed</sat:split_targets_as>"
            "<sat:split_target_modes>no_slower;no_faster</sat:split_target_modes>",
        )
        assert body["split_plan"]["custom_target_modes"] == ["no_slower", "no_faster"]
        assert body["split_plan"]["rolling_target_mode"] == "exact"
        splits = body["analysis"]["result"]["splits"]
        assert [s["target_mode"] for s in splits[:2]] == ["no_slower", "no_faster"]
        assert [s["verdict"] for s in splits[:2]] == ["on_target", "on_target"]

    def test_rolling_no_faster_still_flags_too_fast(self, app_client, auth_headers) -> None:
        body = self._upload(
            app_client,
            auth_headers,
            "<sat:split_type>distance_km</sat:split_type>"
            "<sat:split_value>1</sat:split_value>"
            "<sat:split_target>4</sat:split_target>"
            "<sat:split_target_modes>no_faster</sat:split_target_modes>",
            n_points=220,
        )
        assert body["split_plan"]["rolling_target_mode"] == "no_faster"
        first = body["analysis"]["result"]["splits"][0]
        assert first["target_mode"] == "no_faster"
        assert first["verdict"] == "too_fast"

    def test_splits_without_a_target_have_no_mode(self, app_client, auth_headers) -> None:
        body = self._upload(
            app_client,
            auth_headers,
            "<sat:split_type>distance_km</sat:split_type>"
            "<sat:split_value>1</sat:split_value>"
            "<sat:split_plan>100</sat:split_plan>",
        )
        assert body["analysis"]["result"]["splits"][0]["target_mode"] is None

    def test_upload_summary_accepts_target_mode(self, app_client, auth_headers) -> None:
        summary = make_summary()
        summary["splits"] = [
            {
                "index": 1,
                "duration_seconds": 300,
                "avg_speed_mps": 3.3,
                "distance_m": 1000,
                "target_speed_mps": 3.0,
                "target_mode": "no_faster",
            }
        ]
        response = app_client.post(
            "/api/v1/activities",
            headers=auth_headers,
            data={"summary": json.dumps(summary)},
            files={
                "gpx": (
                    "a.gpx",
                    _gpx_with_plan(
                        "<sat:split_type>distance_km</sat:split_type>"
                        "<sat:split_value>1</sat:split_value>"
                    ),
                    "application/gpx+xml",
                )
            },
        )
        assert response.status_code == 201, response.text


class TestSplitConfigApi:
    def _plan(self, **overrides: object) -> dict[str, object]:
        plan: dict[str, object] = {
            "split_type": "distance_km",
            "split_value": 1,
            "custom_splits": [[400, 3.5], [200, None]],
            "targets_as": "pace",
        }
        plan.update(overrides)
        return plan

    def _save(self, app_client, auth_headers, plan: dict[str, object]):
        return app_client.post(
            "/api/v1/split-configs",
            headers=auth_headers,
            json={"name": "Easy", "plan": plan},
        )

    def test_custom_modes_round_trip(self, app_client, auth_headers) -> None:
        response = self._save(
            app_client, auth_headers, self._plan(custom_target_modes=["no_faster", "exact"])
        )
        assert response.status_code == 200, response.text
        assert response.json()["plan"]["custom_target_modes"] == ["no_faster", "exact"]

    def test_rolling_mode_round_trips(self, app_client, auth_headers) -> None:
        response = self._save(
            app_client,
            auth_headers,
            self._plan(custom_splits=[], rolling_target_mps=2.5, rolling_target_mode="no_faster"),
        )
        assert response.status_code == 200, response.text
        assert response.json()["plan"]["rolling_target_mode"] == "no_faster"

    def test_all_exact_modes_are_not_stored(self, app_client, auth_headers) -> None:
        response = self._save(
            app_client, auth_headers, self._plan(custom_target_modes=["exact", "exact"])
        )
        assert response.status_code == 200, response.text
        assert response.json()["plan"]["custom_target_modes"] is None

    def test_modes_must_line_up_with_the_custom_splits(self, app_client, auth_headers) -> None:
        response = self._save(app_client, auth_headers, self._plan(custom_target_modes=["exact"]))
        assert response.status_code == 422

    def test_unknown_mode_is_rejected(self, app_client, auth_headers) -> None:
        response = self._save(
            app_client, auth_headers, self._plan(custom_target_modes=["sideways", "exact"])
        )
        assert response.status_code == 422


class TestLiveConvert:
    def _lines(self, plan: dict[str, object]) -> list[str]:
        return _split_extensions(
            SimpleNamespace(split_plan=plan, activity_type="running")  # type: ignore[arg-type]
        )

    def test_custom_modes_are_written(self) -> None:
        lines = self._lines(
            {
                "split_type": "distance_km",
                "split_value": 1,
                "custom_splits": [[400, 3.5], [200, None]],
                "custom_target_modes": ["no_slower", "exact"],
            }
        )
        assert "    <sat:split_target_modes>no_slower;exact</sat:split_target_modes>" in lines

    def test_rolling_mode_is_written(self) -> None:
        lines = self._lines(
            {
                "split_type": "distance_km",
                "split_value": 1,
                "rolling_target_mps": 2.5,
                "rolling_target_mode": "no_faster",
            }
        )
        assert "    <sat:split_target_modes>no_faster</sat:split_target_modes>" in lines

    def test_exact_plans_write_no_modes(self) -> None:
        lines = self._lines(
            {
                "split_type": "distance_km",
                "split_value": 1,
                "rolling_target_mps": 2.5,
                "rolling_target_mode": "exact",
            }
        )
        assert not any("split_target_modes" in line for line in lines)


class TestReanalysisBackfill:
    def _parsed(self, modes: str | None):
        inner = "<sat:split_plan>400@3.5;200</sat:split_plan>"
        if modes:
            inner += f"<sat:split_target_modes>{modes}</sat:split_target_modes>"
        return parse_split_plan(_extensions(inner))

    def test_adds_modes_a_stored_plan_lacks(self) -> None:
        stored = {"rolling_target_mps": None, "custom_splits": [[400, 3.5], [200, None]]}
        backfill = _split_plan_backfill(stored, self._parsed("no_faster;exact"))
        assert backfill == {**stored, "custom_target_modes": ["no_faster", "exact"]}

    def test_never_rewrites_a_plan_that_has_modes(self) -> None:
        stored = {"custom_splits": [[400, 3.5], [200, None]], "custom_target_modes": ["exact"]}
        assert _split_plan_backfill(stored, self._parsed("no_faster;exact")) is None

    def test_leaves_a_stored_plan_alone_when_the_gpx_has_no_modes(self) -> None:
        stored = {"custom_splits": [[400, 3.5], [200, None]]}
        assert _split_plan_backfill(stored, self._parsed(None)) is None

    def test_fills_a_null_plan(self) -> None:
        backfill = _split_plan_backfill(None, self._parsed("no_faster;exact"))
        assert backfill is not None
        assert backfill["custom_target_modes"] == ["no_faster", "exact"]


class TestWebFormatting:
    @pytest.mark.parametrize(
        ("mode", "targets_as", "symbol"),
        [
            ("exact", "pace", ""),
            ("no_faster", "pace", "≥ "),
            ("no_faster", "speed", "≤ "),
            ("no_slower", "pace", "≤ "),
            ("no_slower", "speed", "≥ "),
            (None, "pace", ""),
        ],
    )
    def test_bound_symbol_follows_the_number_shown(self, mode, targets_as, symbol) -> None:
        assert target_bound_symbol(mode, targets_as) == symbol

    def test_target_cell_shows_the_bound(self) -> None:
        assert format_split_target(2.5, "pace", "no_faster") == "≥ 6:40 /km"

    def test_slower_than_a_ceiling_is_on_target(self) -> None:
        assert format_speed_delta(2.0, 2.5, "pace", "no_faster") == "on target"
        assert format_speed_delta(2.0, 2.5, "pace") != "on target"

    def test_faster_than_a_ceiling_still_shows_the_correction(self) -> None:
        assert format_speed_delta(3.0, 2.5, "speed", "no_faster") == "▼ 1.8 km/h fast"


class TestWebEditor:
    def test_custom_modes_save_and_show_on_edit(self, app_client, auth_headers) -> None:
        client = _login_cookie_client(app_client)
        response = _create(
            client,
            plan_kind="custom",
            rolling_target="",
            split_size=["1", "0.5"],
            split_target=["6:00", ""],
            split_mode=["no_faster", "exact"],
        )
        assert response.status_code == 200, response.text
        listing = client.get("/api/v1/split-configs", headers=auth_headers).json()["configs"]
        config = next(c for c in listing if c["name"] == "5k tempo")
        assert config["plan"]["custom_target_modes"] == ["no_faster", "exact"]

        page = client.get(f"/split-configs/{config['id']}/edit")
        assert '<option value="no_faster" selected>' in page.text

    def test_rolling_mode_saves(self, app_client, auth_headers) -> None:
        client = _login_cookie_client(app_client)
        response = _create(client, rolling_mode="no_faster")
        assert response.status_code == 200, response.text
        listing = client.get("/api/v1/split-configs", headers=auth_headers).json()["configs"]
        config = next(c for c in listing if c["name"] == "5k tempo")
        assert config["plan"]["rolling_target_mode"] == "no_faster"

    def test_repeat_block_modes_apply_to_every_repetition(self, app_client, auth_headers) -> None:
        client = _login_cookie_client(app_client)
        response = client.post(
            "/split-configs",
            headers=HTMX_HEADERS,
            data={
                "config_id": "",
                "name": "Intervals",
                "split_type": "time_min",
                "split_value": "1",
                "targets_as": "pace",
                "plan_kind": "custom",
                "split_size": ["3:00", "2:00"],
                "split_target": ["4:30", "7:00"],
                "split_mode": ["exact", "no_faster"],
                "entry_kind": ["repeat"],
                "entry_repeat": ["3"],
                "entry_rows": ["2"],
            },
        )
        assert response.status_code == 200, response.text
        listing = client.get("/api/v1/split-configs", headers=auth_headers).json()["configs"]
        config = next(c for c in listing if c["name"] == "Intervals")
        assert config["plan"]["custom_target_modes"] == ["exact", "no_faster"] * 3
        page = client.get(f"/split-configs/{config['id']}/edit")
        assert page.text.count('<option value="no_faster" selected>') == 1
