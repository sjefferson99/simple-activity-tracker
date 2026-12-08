"""Issue #254 step 2: split targets judged on grade adjusted pace. Carried in
the GPX as sat:split_targets_on_gap, in split plans as targets_on_gap (API
level 8), and as a per-user default for new plans in /me/settings."""

import json
from datetime import UTC, datetime, timedelta
from types import SimpleNamespace

from app.analysis.gap import cost_factor
from app.analysis.gpx_parser import parse_split_plan
from app.analysis.track import Point, Segment, Track
from app.analysis.v1 import AnalyzerV1
from app.live_convert import _split_extensions
from app.reanalysis import _split_plan_backfill
from app.web.formatting import format_split_plan_summary
from tests.conftest import make_summary
from tests.test_split_configs_web import HTMX_HEADERS, _create, _login_cookie_client

_NS = "https://simple-activity-tracker.local/gpx-extensions"
_T0 = datetime(2026, 1, 1, 9, tzinfo=UTC)
_LON_PER_METER = 1 / 111195
_SPEED = 3.0
_GRADE = 0.05
# The flat-equivalent speed of _SPEED up a _GRADE climb.
_GAP_SPEED = _SPEED * cost_factor(_GRADE)


def _extensions(inner: str) -> bytes:
    return (
        f'<?xml version="1.0"?><gpx version="1.1" xmlns:sat="{_NS}">'
        f"<extensions><sat:split_type>distance_km</sat:split_type>"
        f"<sat:split_value>1</sat:split_value>{inner}</extensions>"
        '<trk><trkseg><trkpt lat="0" lon="0"><time>2026-01-01T00:00:00Z</time></trkpt>'
        "</trkseg></trk></gpx>"
    ).encode()


def _climb_gpx(inner: str, *, ele: bool = True) -> bytes:
    """~1.2 km at a steady 3 m/s up a steady 5% climb, one fix a second,
    with the given plan extensions."""
    points = []
    for s in range(400):
        d = s * _SPEED
        time = (_T0 + timedelta(seconds=s)).strftime("%Y-%m-%dT%H:%M:%SZ")
        ele_xml = f"<ele>{100 + d * _GRADE:.3f}</ele>" if ele else ""
        points.append(
            f'<trkpt lat="0" lon="{d * _LON_PER_METER:.8f}">{ele_xml}<time>{time}</time></trkpt>'
        )
    return (
        f'<?xml version="1.0"?><gpx version="1.1" xmlns:sat="{_NS}">'
        "<extensions><sat:split_type>distance_km</sat:split_type>"
        f"<sat:split_value>1</sat:split_value>{inner}</extensions>"
        f"<trk><trkseg>{''.join(points)}</trkseg></trk></gpx>"
    ).encode()


def _gap_target_plan(on_gap: bool) -> str:
    inner = f"<sat:split_target>{_GAP_SPEED:.4f}</sat:split_target>"
    if on_gap:
        inner += "<sat:split_targets_on_gap>true</sat:split_targets_on_gap>"
    return inner


class TestParsing:
    def test_true_judges_on_gap(self) -> None:
        plan = parse_split_plan(
            _extensions("<sat:split_targets_on_gap>true</sat:split_targets_on_gap>")
        )
        assert plan is not None and plan.targets_on_gap

    def test_absent_or_anything_else_does_not(self) -> None:
        for inner in ("", "<sat:split_targets_on_gap>false</sat:split_targets_on_gap>"):
            plan = parse_split_plan(_extensions(inner))
            assert plan is not None and not plan.targets_on_gap


class TestAnalysis:
    def _analyze(self, inner: str, *, activity_type: str = "running", ele: bool = True) -> dict:
        from app.analysis.gpx_parser import parse_gpx

        gpx = _climb_gpx(inner, ele=ele)
        return AnalyzerV1().analyze(
            parse_gpx(gpx), activity_type=activity_type, split_plan=parse_split_plan(gpx)
        )

    def test_a_climb_at_its_gap_target_is_on_target_when_judged_on_gap(self) -> None:
        result = self._analyze(_gap_target_plan(on_gap=True))
        assert result["splits"][0]["verdict"] == "on_target"
        assert result["split_targets_on_gap"] is True

    def test_the_same_climb_judged_on_actual_pace_is_too_slow(self) -> None:
        result = self._analyze(_gap_target_plan(on_gap=False))
        assert result["splits"][0]["verdict"] == "too_slow"
        assert "split_targets_on_gap" not in result

    def test_without_gap_the_plan_is_judged_on_actual_pace(self) -> None:
        for kwargs in ({"activity_type": "cycling"}, {"ele": False}):
            result = self._analyze(_gap_target_plan(on_gap=True), **kwargs)  # type: ignore[arg-type]
            assert result["splits"][0]["verdict"] == "too_slow"
            assert "split_targets_on_gap" not in result

    def test_time_splits_are_judged_on_gap_too(self) -> None:
        points = [
            Point(
                lat=0.0,
                lon=s * _SPEED * _LON_PER_METER,
                ele=100 + s * _SPEED * _GRADE,
                time=_T0 + timedelta(seconds=s),
                speed_mps=_SPEED,
            )
            for s in range(400)
        ]
        plan = parse_split_plan(
            _extensions(
                f"<sat:split_target>{_GAP_SPEED:.4f}</sat:split_target>"
                "<sat:split_targets_on_gap>true</sat:split_targets_on_gap>"
            ).replace(b"distance_km", b"time_min")
        )
        result = AnalyzerV1().analyze(
            Track(segments=[Segment(points=points)]), "time_min", 1, split_plan=plan
        )
        assert [s["verdict"] for s in result["splits"][1:5]] == ["on_target"] * 4


class TestUpload:
    def _upload(self, app_client, auth_headers, gpx: bytes) -> dict:
        response = app_client.post(
            "/api/v1/activities",
            headers=auth_headers,
            data={"summary": json.dumps(make_summary())},
            files={"gpx": ("activity.gpx", gpx, "application/gpx+xml")},
        )
        assert response.status_code == 201, response.text
        return response.json()

    def test_the_choice_is_stored_returned_and_judged(self, app_client, auth_headers) -> None:
        body = self._upload(app_client, auth_headers, _climb_gpx(_gap_target_plan(on_gap=True)))
        assert body["split_plan"]["targets_on_gap"] is True
        result = body["analysis"]["result"]
        assert result["split_targets_on_gap"] is True
        assert result["splits"][0]["verdict"] == "on_target"

    def test_a_plan_without_it_returns_false(self, app_client, auth_headers) -> None:
        body = self._upload(app_client, auth_headers, _climb_gpx(_gap_target_plan(on_gap=False)))
        assert body["split_plan"]["targets_on_gap"] is False


_HILLS_PLAN = {"split_type": "distance_km", "split_value": 1, "rolling_target_mps": 3.0}


class TestSplitConfigApi:
    def _save(self, app_client, auth_headers, **extra: object):
        response = app_client.post(
            "/api/v1/split-configs",
            headers=auth_headers,
            json={"name": "Hills", "plan": {**_HILLS_PLAN, **extra}},
        )
        assert response.status_code == 200, response.text
        return response.json()["plan"]

    def test_round_trips(self, app_client, auth_headers) -> None:
        assert self._save(app_client, auth_headers, targets_on_gap=True)["targets_on_gap"] is True

    def test_omitted_is_false_whatever_the_user_default(self, app_client, auth_headers) -> None:
        app_client.patch(
            "/api/v1/me/settings",
            headers=auth_headers,
            json={"split_targets_on_gap_default": True},
        )
        assert self._save(app_client, auth_headers)["targets_on_gap"] is False


class TestUserSettings:
    def test_default_is_off_and_can_be_set(self, app_client, auth_headers) -> None:
        got = app_client.get("/api/v1/me/settings", headers=auth_headers).json()
        assert got["split_targets_on_gap_default"] is False

        patched = app_client.patch(
            "/api/v1/me/settings",
            headers=auth_headers,
            json={"split_targets_on_gap_default": True},
        ).json()
        assert patched["split_targets_on_gap_default"] is True

    def test_patching_max_hr_leaves_it_alone(self, app_client, auth_headers) -> None:
        app_client.patch(
            "/api/v1/me/settings",
            headers=auth_headers,
            json={"split_targets_on_gap_default": True},
        )
        patched = app_client.patch(
            "/api/v1/me/settings", headers=auth_headers, json={"max_hr_bpm": 185}
        ).json()
        assert patched["split_targets_on_gap_default"] is True


class TestLiveConvertAndBackfill:
    def _lines(self, plan: dict[str, object]) -> list[str]:
        return _split_extensions(
            SimpleNamespace(split_plan=plan, activity_type="running")  # type: ignore[arg-type]
        )

    def test_written_only_when_set(self) -> None:
        plan = {"split_type": "distance_km", "split_value": 1, "rolling_target_mps": 2.5}
        on = self._lines({**plan, "targets_on_gap": True})
        assert "    <sat:split_targets_on_gap>true</sat:split_targets_on_gap>" in on
        assert not any("on_gap" in line for line in self._lines(plan))

    def test_reanalysis_adds_it_to_a_stored_plan(self) -> None:
        stored = {"rolling_target_mps": 2.5, "custom_splits": [], "targets_as": "pace"}
        parsed = parse_split_plan(
            _extensions(
                "<sat:split_target>2.5</sat:split_target>"
                "<sat:split_targets_on_gap>true</sat:split_targets_on_gap>"
            )
        )
        assert _split_plan_backfill(stored, parsed) == {**stored, "targets_on_gap": True}
        assert _split_plan_backfill({**stored, "targets_on_gap": True}, parsed) is None


class TestWeb:
    def test_settings_default_starts_new_plans_and_each_plan_keeps_its_own(
        self, app_client, auth_headers
    ) -> None:
        client = _login_cookie_client(app_client)
        new_form = client.get("/split-configs/new").text
        assert "checked" not in _checkbox(new_form, "targets-on-gap")

        saved = client.put(
            "/settings/split-targets", headers=HTMX_HEADERS, data={"targets_on_gap": "true"}
        )
        assert saved.status_code == 200
        assert "checked" in _checkbox(client.get("/settings").text, "targets-on-gap-default")
        assert "checked" in _checkbox(client.get("/split-configs/new").text, "targets-on-gap")

        # Saving with the box unticked keeps this plan on actual pace.
        assert _create(client, name="Flat").status_code == 200
        assert _create(client, name="Hills", targets_on_gap="true").status_code == 200
        listing = client.get("/split-configs").text
        assert listing.count("judged on GAP") == 1

    def _upload(self, app_client, auth_headers, on_gap: bool) -> str:
        response = app_client.post(
            "/api/v1/activities",
            headers=auth_headers,
            data={"summary": json.dumps(make_summary())},
            files={"gpx": ("a.gpx", _climb_gpx(_gap_target_plan(on_gap)), "application/gpx+xml")},
        )
        assert response.status_code == 201, response.text
        activity_id: str = response.json()["id"]
        return activity_id

    def test_activity_page_shows_the_target_graded_for_the_climb(
        self, app_client, auth_headers
    ) -> None:
        activity_id = self._upload(app_client, auth_headers, on_gap=True)
        page = _login_cookie_client(app_client).get(f"/activities/{activity_id}").text
        assert "checked" in _checkbox(page, "gap-toggle")
        assert "Target (graded)" in page
        # A 3.9 m/s (4:16 /km) flat target is 3.0 m/s (5:33 /km) up this
        # climb, which is exactly the pace run: on target, in the pace and
        # speed columns.
        assert _cell(page, "split-target") == "5:33 /km"
        assert _cell(page, "split-flat-target") == "flat 4:16 /km"
        assert '<td class="split-on-target">5:33 /km</td>' in page

    def test_the_toggle_rejudges_and_reset_goes_back_to_the_plan(
        self, app_client, auth_headers
    ) -> None:
        activity_id = self._upload(app_client, auth_headers, on_gap=False)
        client = _login_cookie_client(app_client)

        plan_page = client.get(f"/activities/{activity_id}").text
        assert "checked" not in _checkbox(plan_page, "gap-toggle")
        assert '<td class="split-off-target">5:33 /km</td>' in plan_page
        assert _cell(plan_page, "split-target") == "4:16 /km"

        on = client.get(f"/activities/{activity_id}/splits/judged", params={"on_gap": "true"})
        assert on.status_code == 200
        assert "checked" in _checkbox(on.text, "gap-toggle")
        assert _cell(on.text, "split-target") == "5:33 /km"
        assert '<td class="split-on-target">5:33 /km</td>' in on.text
        assert 'id="split_value"' in on.text  # size controls go back to the plan's

        off = client.get(f"/activities/{activity_id}/splits/judged")
        assert "checked" not in _checkbox(off.text, "gap-toggle")
        assert _cell(off.text, "split-target") == "4:16 /km"

        reset = client.get(f"/activities/{activity_id}/splits/reset")
        assert "checked" not in _checkbox(reset.text, "gap-toggle")

    def test_speed_targets_are_graded_in_km_h(self, app_client, auth_headers) -> None:
        response = app_client.post(
            "/api/v1/activities",
            headers=auth_headers,
            data={"summary": json.dumps(make_summary())},
            files={
                "gpx": (
                    "a.gpx",
                    _climb_gpx(
                        _gap_target_plan(on_gap=True)
                        + "<sat:split_targets_as>speed</sat:split_targets_as>"
                    ),
                    "application/gpx+xml",
                )
            },
        )
        page = _login_cookie_client(app_client).get(f"/activities/{response.json()['id']}").text
        assert _cell(page, "split-target") == "10.8 km/h"
        assert _cell(page, "split-flat-target").startswith("flat 14.")

    def test_no_toggle_without_targets_or_gap(self, app_client, auth_headers) -> None:
        activity_id = self._upload(app_client, auth_headers, on_gap=False)
        client = _login_cookie_client(app_client)
        resliced = client.get(
            f"/activities/{activity_id}/splits",
            params={"split_type": "distance_km", "split_value": 1},
        )
        assert 'data-testid="gap-toggle"' not in resliced.text


def test_plan_summary_says_when_judged_on_gap() -> None:
    plan = {"split_type": "distance_km", "split_value": 1, "rolling_target_mps": None}
    assert format_split_plan_summary(plan) == "Rolling, every 1 km"
    assert format_split_plan_summary({**plan, "targets_on_gap": True}).endswith("judged on GAP")


def _checkbox(html: str, testid: str) -> str:
    """The <input> tag carrying data-testid=`testid`, or the first one inside
    the element that does (the toggle's id is on its label)."""
    at = html.index(f'data-testid="{testid}"')
    start = html.rindex("<", 0, at)
    if not html.startswith("<input", start):
        start = html.index("<input", at)
    return html[start : html.index(">", start)]


def _cell(html: str, testid: str) -> str:
    """The text of the element carrying data-testid=`testid`."""
    import re

    match = re.search(rf'data-testid="{testid}"[^>]*>([^<]*)<', html)
    assert match, testid
    return match.group(1).strip()
