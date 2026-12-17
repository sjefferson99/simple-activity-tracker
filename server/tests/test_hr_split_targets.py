"""Issue #249/#301: heart rate split targets, judged on the server
(docs/HR-SPLIT-TARGETS-PLAN.md D4, D6, D8). The GPX carries each split's
target as sat:split_hr_targets (the bpm it was judged on) and, for display,
sat:split_hr_target_zones; the analysis gains hr_target, hr_seconds_judged,
hr_seconds_in_range and hr_verdict on every split with a target."""

from collections.abc import Callable
from datetime import UTC, datetime, timedelta

import pytest

from app.analysis.gpx_parser import HrTargetData, SplitPlanData, parse_split_plan
from app.analysis.track import Point, Segment, Track
from app.analysis.v1 import AnalyzerV1

_NS = "https://simple-activity-tracker.local/gpx-extensions"


def _extensions(inner: str) -> bytes:
    return (
        f'<?xml version="1.0"?><gpx version="1.1" xmlns:sat="{_NS}">'
        f"<extensions><sat:split_type>distance_km</sat:split_type>"
        f"<sat:split_value>1</sat:split_value>{inner}</extensions>"
        '<trk><trkseg><trkpt lat="0" lon="0"><time>2026-01-01T00:00:00Z</time></trkpt>'
        "</trkseg></trk></gpx>"
    ).encode()


def _plan(inner: str) -> SplitPlanData:
    plan = parse_split_plan(_extensions(inner))
    assert plan is not None
    return plan


class TestParsing:
    def test_custom_plan_targets_and_zones_line_up_with_its_splits(self) -> None:
        plan = _plan(
            "<sat:split_plan>400@3.5;200;400</sat:split_plan>"
            "<sat:split_hr_targets>-161;;130-148</sat:split_hr_targets>"
            "<sat:split_hr_target_zones>z4-;;</sat:split_hr_target_zones>"
        )
        assert plan.hr_targets == [
            HrTargetData(min_bpm=None, max_bpm=161, zone=4, zone_bound="at_most"),
            None,
            HrTargetData(min_bpm=130, max_bpm=148),
        ]
        assert plan.hr_target_of(1) == plan.hr_targets[0]
        assert plan.hr_target_of(2) is None
        # Rolled on past the plan: no target, as for pace.
        assert plan.hr_target_of(4) is None

    def test_rolling_target_applies_to_every_split(self) -> None:
        plan = _plan(
            "<sat:split_hr_targets>108-125</sat:split_hr_targets>"
            "<sat:split_hr_target_zones>z2</sat:split_hr_target_zones>"
        )
        target = HrTargetData(min_bpm=108, max_bpm=125, zone=2, zone_bound="in")
        assert plan.hr_targets == [target]
        assert plan.hr_target_of(1) == target
        assert plan.hr_target_of(40) == target

    def test_at_least_zone(self) -> None:
        plan = _plan(
            "<sat:split_hr_targets>120-</sat:split_hr_targets>"
            "<sat:split_hr_target_zones>z2+</sat:split_hr_target_zones>"
        )
        assert plan.hr_targets == [
            HrTargetData(min_bpm=120, max_bpm=None, zone=2, zone_bound="at_least")
        ]

    def test_no_extension_means_no_targets(self) -> None:
        plan = _plan("<sat:split_plan>400@3.5;200</sat:split_plan>")
        assert plan.hr_targets == []
        assert plan.hr_target_of(1) is None

    @pytest.mark.parametrize(
        "inner",
        [
            # Doesn't line up with the custom plan.
            "<sat:split_plan>400;200</sat:split_plan><sat:split_hr_targets>-161</sat:split_hr_targets>",
            # A rolling plan has exactly one entry.
            "<sat:split_hr_targets>-161;-150</sat:split_hr_targets>",
            # Malformed entries: one bad entry drops the lot.
            "<sat:split_plan>400;200</sat:split_plan><sat:split_hr_targets>-161;abc</sat:split_hr_targets>",
            "<sat:split_hr_targets>-</sat:split_hr_targets>",
            "<sat:split_hr_targets>150</sat:split_hr_targets>",
            "<sat:split_hr_targets>150-140</sat:split_hr_targets>",
            "<sat:split_hr_targets>20-140</sat:split_hr_targets>",
            "<sat:split_hr_targets>-241</sat:split_hr_targets>",
            "<sat:split_hr_targets>130.5-140</sat:split_hr_targets>",
            # Non-ASCII digits are not bpm (and mustn't raise).
            "<sat:split_hr_targets>1²30-140</sat:split_hr_targets>",
            # Every entry empty.
            "<sat:split_plan>400;200</sat:split_plan><sat:split_hr_targets>;</sat:split_hr_targets>",
        ],
    )
    def test_a_list_that_is_malformed_or_does_not_line_up_is_ignored(self, inner: str) -> None:
        assert _plan(inner).hr_targets == []

    @pytest.mark.parametrize("zones", ["z2;z3", "z9", "zone2", "z2*", "2", "z²"])
    def test_bad_zones_lose_only_the_zones(self, zones: str) -> None:
        plan = _plan(
            "<sat:split_hr_targets>108-125</sat:split_hr_targets>"
            f"<sat:split_hr_target_zones>{zones}</sat:split_hr_target_zones>"
        )
        assert plan.hr_targets == [HrTargetData(min_bpm=108, max_bpm=125)]


# --- Judging ---------------------------------------------------------------

_START = datetime(2026, 1, 1, 7, 0, tzinfo=UTC)
_METERS_PER_DEG_LAT = 111_195.0


def _track(seconds: int, hr_at: Callable[[int], float | None]) -> Track:
    """A steady 3 m/s run north with a fix every second, heart rate
    `hr_at(t)` at second t."""
    points = [
        Point(
            lat=3.0 * t / _METERS_PER_DEG_LAT,
            lon=0.0,
            ele=None,
            time=_START + timedelta(seconds=t),
            accuracy_m=4.0,
            speed_mps=3.0,
            hr_bpm=hr_at(t),
        )
        for t in range(seconds + 1)
    ]
    return Track(segments=[Segment(points=points)])


def _time_plan(
    hr_targets: list[HrTargetData | None],
    custom_sizes_s: list[float] | None = None,
) -> SplitPlanData:
    """2-minute rolling time splits, or a custom plan of `custom_sizes_s`."""
    return SplitPlanData(
        split_type="time_min",
        split_value=2,
        rolling_target_mps=None,
        custom_splits=[(size, None) for size in custom_sizes_s or []],
        hr_targets=hr_targets,
    )


def _splits(track: Track, plan: SplitPlanData) -> list[dict[str, object]]:
    result = AnalyzerV1().analyze(track, plan.split_type, plan.split_value, split_plan=plan)
    splits = result["splits"]
    assert isinstance(splits, list)
    return splits


_Z2 = HrTargetData(min_bpm=130, max_bpm=150, zone=2, zone_bound="in")
_CAP = HrTargetData(min_bpm=None, max_bpm=150)


class TestJudging:
    def test_rolling_target_has_grace_only_at_start(self) -> None:
        splits = _splits(_track(360, lambda t: 165.0), _time_plan([_Z2]))
        assert [s["hr_seconds_judged"] for s in splits] == [60.0, 120.0, 120.0]
        assert [s["hr_seconds_in_range"] for s in splits] == [0.0, 0.0, 0.0]
        assert [s["hr_verdict"] for s in splits] == ["too_high"] * 3
        assert splits[0]["hr_target"] == {
            "min_bpm": 130,
            "max_bpm": 150,
            "zone": 2,
            "zone_bound": "in",
        }

    def test_too_high_and_too_low(self) -> None:
        high = _splits(_track(240, lambda t: 165.0), _time_plan([_Z2]))
        low = _splits(_track(240, lambda t: 110.0), _time_plan([_Z2]))
        assert [s["hr_verdict"] for s in high] == ["too_high", "too_high"]
        assert [s["hr_seconds_in_range"] for s in high] == [0.0, 0.0]
        assert [s["hr_verdict"] for s in low] == ["too_low", "too_low"]

    def test_a_ceiling_is_never_too_low(self) -> None:
        splits = _splits(_track(240, lambda t: 90.0), _time_plan([_CAP]))
        assert [s["hr_verdict"] for s in splits] == ["on_target", "on_target"]

    def test_on_target_needs_80_percent_of_judged_time_in_range(self) -> None:
        # Split 2 (120-240 s): 96 s in range is 80%, 95 s is not. The 10 s
        # median follows a change 5 s late, so the reading changes 5 s sooner.
        def hr(in_range_s: int) -> Callable[[int], float]:
            return lambda t: 140.0 if t <= 120 + in_range_s - 5 else 170.0

        at = _splits(_track(240, hr(96)), _time_plan([_Z2]))[1]
        below = _splits(_track(240, hr(95)), _time_plan([_Z2]))[1]
        assert at["hr_seconds_in_range"] == 96.0
        assert at["hr_verdict"] == "on_target"
        assert below["hr_verdict"] == "too_high"

    def test_off_target_side_is_whichever_had_more_time(self) -> None:
        # Split 2: 50 s high, 70 s low.
        splits = _splits(_track(240, lambda t: 170.0 if t <= 170 else 100.0), _time_plan([_Z2]))
        assert splits[1]["hr_verdict"] == "too_low"

    def test_a_brief_spike_is_filtered_out(self) -> None:
        # One wild reading in a steady split: the 10 s median ignores it.
        splits = _splits(_track(240, lambda t: 200.0 if t == 180 else 140.0), _time_plan([_Z2]))
        assert splits[1]["hr_seconds_in_range"] == 120.0

    def test_no_heart_rate_is_no_verdict(self) -> None:
        splits = _splits(_track(240, lambda t: None), _time_plan([_Z2]))
        assert [s["hr_verdict"] for s in splits] == [None, None]
        assert [s["hr_seconds_judged"] for s in splits] == [0.0, 0.0]
        assert splits[0]["hr_target"] is not None

    def test_under_30_s_judged_is_no_verdict(self) -> None:
        # The strap drops at 85 s: the grace leaves 24 s judged.
        splits = _splits(_track(240, lambda t: 165.0 if t < 85 else None), _time_plan([_Z2]))
        assert splits[0]["hr_seconds_judged"] == 24.0
        assert splits[0]["hr_verdict"] is None

    def test_a_short_time_split_has_half_the_grace_and_needs_a_third_judged(self) -> None:
        # Issue #320: a 60 s split has 30 s of grace, and 20 s judged is enough.
        splits = _splits(
            _track(120, lambda t: 165.0 if t < 51 else None),
            _time_plan([_Z2, _Z2], custom_sizes_s=[60, 60]),
        )
        assert splits[0]["hr_seconds_judged"] == 20.0
        assert splits[0]["hr_verdict"] == "too_high"

    def test_the_grace_ends_once_heart_rate_is_inside_the_target(self) -> None:
        # 165 for 30 s, then 140: the 10 s median is back in range at 35 s.
        splits = _splits(_track(120, lambda t: 165.0 if t < 30 else 140.0), _time_plan([_Z2]))
        assert splits[0]["hr_seconds_judged"] == 86.0
        assert splits[0]["hr_seconds_in_range"] == 86.0
        assert splits[0]["hr_verdict"] == "on_target"

    def test_a_cap_that_came_down_starts_the_grace_again(self) -> None:
        high_cap = HrTargetData(min_bpm=None, max_bpm=170)
        splits = _splits(
            _track(360, lambda t: 165.0),
            _time_plan([high_cap, _CAP, _CAP], custom_sizes_s=[120, 120, 120]),
        )
        # Split 1 is inside its cap from the first median (1 s in).
        assert [s["hr_seconds_judged"] for s in splits] == [119.0, 60.0, 120.0]
        assert [s["hr_verdict"] for s in splits] == ["on_target", "too_high", "too_high"]

    def test_a_bound_that_loosened_or_stayed_is_judged_at_once(self) -> None:
        # Z2 to a cap at the same 150: no grace, so the overshoot counts.
        splits = _splits(
            _track(360, lambda t: 165.0),
            _time_plan([_Z2, _CAP, _CAP], custom_sizes_s=[120, 120, 120]),
        )
        assert [s["hr_seconds_judged"] for s in splits] == [60.0, 120.0, 120.0]

    def test_a_floor_that_went_up_holds_back_only_too_low(self) -> None:
        z4 = HrTargetData(min_bpm=155, max_bpm=170)
        low = _splits(
            _track(240, lambda t: 140.0), _time_plan([_Z2, z4], custom_sizes_s=[120, 120])
        )
        high = _splits(
            _track(240, lambda t: 175.0), _time_plan([_Z2, z4], custom_sizes_s=[120, 120])
        )
        assert low[1]["hr_seconds_judged"] == 60.0
        assert high[1]["hr_seconds_judged"] == 120.0

    def test_short_intervals_that_alternate_caps_are_judged(self) -> None:
        # Issue #320: 1 min at most 155, 1 min at most 138, twice, run too
        # hard throughout. Before, every split was in its grace.
        interval = HrTargetData(min_bpm=None, max_bpm=155)
        recovery = HrTargetData(min_bpm=None, max_bpm=138)
        splits = _splits(
            _track(240, lambda t: 158.0 if (t // 60) % 2 == 0 else 142.0),
            _time_plan([interval, recovery, interval, recovery], custom_sizes_s=[60] * 4),
        )
        # Recoveries wait 30 s for heart rate to come down; an interval's cap
        # went up, so it's judged from its start (a few seconds in range
        # while the median catches up with the harder effort).
        assert [s["hr_seconds_judged"] for s in splits] == [30.0, 30.0, 60.0, 30.0]
        assert [s["hr_verdict"] for s in splits] == ["too_high"] * 4

    def test_a_split_without_a_target_in_between_restarts_the_grace(self) -> None:
        splits = _splits(
            _track(360, lambda t: 165.0),
            _time_plan([_Z2, None, _Z2], custom_sizes_s=[120, 120, 120]),
        )
        assert splits[0]["hr_seconds_judged"] == 60.0
        assert "hr_verdict" not in splits[1]
        assert "hr_target" not in splits[1]
        assert splits[2]["hr_seconds_judged"] == 60.0

    def test_splits_rolled_on_past_a_custom_plan_have_no_target(self) -> None:
        splits = _splits(_track(360, lambda t: 140.0), _time_plan([_Z2], custom_sizes_s=[120]))
        assert "hr_target" in splits[0]
        assert all("hr_target" not in s for s in splits[1:])

    def test_pace_verdict_is_unchanged(self) -> None:
        plan = SplitPlanData(
            split_type="time_min",
            split_value=2,
            rolling_target_mps=3.0,
            hr_targets=[_Z2],
        )
        track = _track(240, lambda t: 170.0)
        splits = _splits(track, plan)
        without_hr = _splits(track, SplitPlanData("time_min", 2, rolling_target_mps=3.0))
        assert [s["verdict"] for s in splits] == [s["verdict"] for s in without_hr]
        assert splits[1]["verdict"] == "on_target"
        assert [s["hr_verdict"] for s in splits] == ["too_high", "too_high"]

    def test_a_plan_without_hr_targets_adds_no_keys(self) -> None:
        splits = _splits(_track(240, lambda t: 140.0), _time_plan([]))
        assert all(not any(k.startswith("hr_") for k in s) for s in splits)

    def test_a_pause_does_not_count_towards_the_grace(self) -> None:
        # 50 s, a 5-minute pause, then on: the grace runs on the elapsed
        # clock, so 10 s of it is left after the pause.
        before = _track(50, lambda t: 165.0).segments[0].points
        after = [
            Point(
                lat=p.lat + 150.0 / _METERS_PER_DEG_LAT,
                lon=0.0,
                ele=None,
                time=p.time + timedelta(seconds=351),
                accuracy_m=4.0,
                speed_mps=3.0,
                hr_bpm=165.0,
            )
            for p in _track(200, lambda t: 165.0).segments[0].points
        ]
        track = Track(segments=[Segment(points=before), Segment(points=after)])
        splits = _splits(track, _time_plan([_Z2]))
        assert splits[0]["hr_seconds_judged"] == 60.0


def test_split_hr_fields_meet_the_app_contract() -> None:
    from tests.test_analysis_contract import check_against_contract

    plan = _time_plan([_Z2, None, _CAP], custom_sizes_s=[120, 120, 120])
    result = AnalyzerV1().analyze(
        _track(360, lambda t: 140.0), plan.split_type, plan.split_value, split_plan=plan
    )
    assert check_against_contract(dict(result)) == []
    broken = dict(result)
    broken["splits"] = [{**s, "hr_target": {"min_bpm": "130"}} for s in result["splits"]]
    assert check_against_contract(broken) != []


# --- Web ---------------------------------------------------------------------


@pytest.mark.parametrize(
    ("target", "label"),
    [
        ({"min_bpm": 130, "max_bpm": 150, "zone": 2, "zone_bound": "in"}, "Z2 (130–150)"),  # noqa: RUF001
        ({"min_bpm": 170, "max_bpm": None, "zone": 5, "zone_bound": "in"}, "Z5 (170+)"),
        ({"min_bpm": None, "max_bpm": 161, "zone": 4, "zone_bound": "at_most"}, "≤ Z4 (161)"),
        ({"min_bpm": 108, "max_bpm": None, "zone": 2, "zone_bound": "at_least"}, "≥ Z2 (108)"),
        ({"min_bpm": 130, "max_bpm": 148, "zone": None, "zone_bound": None}, "130–148 bpm"),  # noqa: RUF001
        ({"min_bpm": None, "max_bpm": 162, "zone": None, "zone_bound": None}, "≤ 162 bpm"),
        ({"min_bpm": 120, "max_bpm": None, "zone": None, "zone_bound": None}, "≥ 120 bpm"),
        ({"min_bpm": None, "max_bpm": None}, "—"),
        (None, "—"),
    ],
)
def test_hr_target_label(target: object, label: str) -> None:
    from app.web.formatting import format_hr_target

    assert format_hr_target(target) == label


def _gpx_with_hr_target(seconds: int, hr: float, extensions: str) -> bytes:
    """A phone-style GPX of 2-minute time splits, one fix a second at 3 m/s,
    with a steady heart rate and the given split extensions."""
    points = "".join(
        f'<trkpt lat="{51 + 3.0 * t / _METERS_PER_DEG_LAT:.7f}" lon="0">'
        f"<time>{(_START + timedelta(seconds=t)).strftime('%Y-%m-%dT%H:%M:%SZ')}</time>"
        "<extensions><gpxtpx:TrackPointExtension>"
        f"<gpxtpx:hr>{hr:g}</gpxtpx:hr></gpxtpx:TrackPointExtension></extensions></trkpt>"
        for t in range(seconds + 1)
    )
    return (
        '<?xml version="1.0" encoding="UTF-8"?>'
        '<gpx version="1.1" creator="test" xmlns="http://www.topografix.com/GPX/1/1" '
        f'xmlns:sat="{_NS}" '
        'xmlns:gpxtpx="http://www.garmin.com/xmlschemas/TrackPointExtension/v1">'
        "<extensions><sat:split_type>time_min</sat:split_type>"
        f"<sat:split_value>2</sat:split_value>{extensions}</extensions>"
        f"<trk><trkseg>{points}</trkseg></trk></gpx>"
    ).encode()


def test_activity_page_shows_hr_targets_and_verdicts(app_client, auth_headers) -> None:
    import json

    from tests.conftest import make_summary, web_login

    def upload(gpx: bytes, client_id: str) -> str:
        response = app_client.post(
            "/api/v1/activities",
            headers=auth_headers,
            data={"summary": json.dumps(make_summary(client_activity_id=client_id))},
            files={"gpx": ("run.gpx", gpx, "application/gpx+xml")},
        )
        assert response.status_code == 201, response.text
        return str(response.json()["id"])

    with_target = upload(
        _gpx_with_hr_target(
            240,
            140.0,
            "<sat:split_hr_targets>130-150</sat:split_hr_targets>"
            "<sat:split_hr_target_zones>z2</sat:split_hr_target_zones>",
        ),
        "55555555-5555-5555-5555-555555555555",
    )
    too_high = upload(
        _gpx_with_hr_target(240, 140.0, "<sat:split_hr_targets>-130</sat:split_hr_targets>"),
        "66666666-6666-6666-6666-666666666666",
    )
    without = upload(_gpx_with_hr_target(240, 140.0, ""), "77777777-7777-7777-7777-777777777777")

    analysis = app_client.get(f"/api/v1/activities/{with_target}/analysis", headers=auth_headers)
    splits = analysis.json()["result"]["splits"]
    assert [s["hr_verdict"] for s in splits] == ["on_target", "on_target"]

    web_login(app_client, "admin@example.com", "admin-password-123")
    page = app_client.get(f"/activities/{with_target}").text
    assert page.count('data-testid="split-hr-target"') == 2
    assert "Z2 (130–150)" in page  # noqa: RUF001
    assert "on target · 100% in range" in page

    high = app_client.get(f"/activities/{too_high}").text
    assert "≤ 130 bpm" in high
    assert "▼ too high · 0% in range" in high

    plain = app_client.get(f"/activities/{without}").text
    assert 'data-testid="split-hr-target"' not in plain
