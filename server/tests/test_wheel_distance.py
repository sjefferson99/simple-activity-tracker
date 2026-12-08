"""A ride's wheel speed sensor (issue #281): sat:wheel_distance and
sat:wheel_speed are parsed, and the analyzer credits the wheel's distance
where consecutive fixes carry it, as the phone does, and GPS elsewhere."""

from datetime import UTC, datetime, timedelta

import pytest

from app.analysis.gpx_parser import parse_gpx
from app.analysis.track import Point, Segment, Track
from app.analysis.v1 import AnalyzerV1

_T0 = datetime(2026, 9, 24, 7, 0, tzinfo=UTC)
_SAT_NS = "https://simple-activity-tracker.local/gpx-extensions"
# ~5.56 m north per fix at 1 fix a second: a 20 km/h ride on GPS.
_STEP_DEG = 0.00005
_GPS_STEP_M = 5.56
# GPS's moving gate needs 3 fixes at speed before it credits anything.
_GATE_STEPS = 3


def _point(i: int, wheel_m: float | None, *, lat: float | None = None) -> Point:
    return Point(
        lat=51.5 + i * _STEP_DEG if lat is None else lat,
        lon=-0.1,
        ele=None,
        time=_T0 + timedelta(seconds=i),
        accuracy_m=4.0,
        speed_mps=5.56,
        wheel_distance_m=wheel_m,
        wheel_speed_mps=None,
    )


def _analyze(points: list[Point]) -> dict:
    track = Track(segments=[Segment(points=points)])
    return dict(AnalyzerV1().analyze(track, activity_type="cycling"))


def test_parses_wheel_extensions() -> None:
    gpx = (
        '<?xml version="1.0" encoding="UTF-8"?>'
        f'<gpx version="1.1" creator="test" xmlns="http://www.topografix.com/GPX/1/1" '
        f'xmlns:sat="{_SAT_NS}"><trk><trkseg>'
        '<trkpt lat="51.5" lon="-0.1"><time>2026-09-24T07:00:00Z</time>'
        "<extensions><sat:wheel_distance>12.50</sat:wheel_distance>"
        "<sat:wheel_speed>3.045</sat:wheel_speed></extensions></trkpt>"
        '<trkpt lat="51.5001" lon="-0.1"><time>2026-09-24T07:00:01Z</time>'
        "<extensions><sat:wheel_distance>junk</sat:wheel_distance>"
        "<sat:wheel_speed>-1</sat:wheel_speed></extensions></trkpt>"
        '<trkpt lat="51.5002" lon="-0.1"><time>2026-09-24T07:00:02Z</time></trkpt>'
        "</trkseg></trk></gpx>"
    ).encode()
    points = parse_gpx(gpx).segments[0].points
    assert [(p.wheel_distance_m, p.wheel_speed_mps) for p in points] == [
        (12.5, 3.045),
        (None, None),
        (None, None),
    ]


def test_without_wheel_readings_distance_is_gps() -> None:
    result = _analyze([_point(i, None) for i in range(30)])
    assert result["distance_meters"] == pytest.approx((29 - _GATE_STEPS) * _GPS_STEP_M, rel=0.01)


def test_wheel_distance_replaces_gps() -> None:
    # The wheel reads 6 m a fix where GPS reads ~5.56 m.
    result = _analyze([_point(i, i * 6.0) for i in range(30)])
    assert result["distance_meters"] == pytest.approx(29 * 6.0)
    assert result["moving_seconds"] == pytest.approx(29.0)


def test_wheel_covers_a_gps_jump() -> None:
    # Fix 10 is 2 km off: without the wheel that step and the one after
    # would be dropped as implausible; the wheel's distance is still right.
    points = [_point(i, i * 6.0) for i in range(20)]
    points[10] = _point(10, 60.0, lat=51.52)
    result = _analyze(points)
    assert result["distance_meters"] == pytest.approx(19 * 6.0)
    assert result["moving_seconds"] == pytest.approx(19.0)
    # The bad fix stays out of the chart: no speed spike from its position.
    speeds = [s["speed_mps"] for s in result["series"] if s["speed_mps"] is not None]
    assert max(speeds) < 10.0


def test_gps_before_and_after_the_wheel() -> None:
    # GPS for fixes 0-9, wheel from 10 to 19 (6 m a fix), GPS again after.
    points = [_point(i, (i - 10) * 6.0 + 100.0 if 10 <= i <= 19 else None) for i in range(30)]
    result = _analyze(points)
    # Steps 9->10 and 19->20 have a reading at one end only: GPS.
    gps_steps = 9 + 1 + 1 + 9 - _GATE_STEPS
    assert result["distance_meters"] == pytest.approx(gps_steps * _GPS_STEP_M + 9 * 6.0, rel=0.01)


def test_short_flat_wheel_stretch_credits_nothing() -> None:
    # The wheel stops for 4 s (a missed notification or a brief stop): the
    # phone holds GPS for it, then the wheel covers it. Nothing from GPS.
    wheel = [i * 6.0 for i in range(10)] + [54.0] * 4 + [54.0 + i * 6.0 for i in range(1, 11)]
    result = _analyze([_point(i, w) for i, w in enumerate(wheel)])
    assert result["distance_meters"] == pytest.approx(54.0 + 60.0)


def test_long_flat_wheel_stretch_goes_to_gps() -> None:
    # The sensor stays connected but silent for 10 s while the bike moves:
    # the phone gives that stretch to GPS, and so does the analysis.
    wheel = [i * 6.0 for i in range(10)] + [54.0] * 10 + [54.0 + i * 6.0 for i in range(1, 11)]
    result = _analyze([_point(i, w) for i, w in enumerate(wheel)])
    assert result["distance_meters"] == pytest.approx(54.0 + 10 * _GPS_STEP_M + 60.0, rel=0.01)


@pytest.mark.parametrize("bad", [-10.0, 10_000.0])
def test_implausible_wheel_step_falls_back_to_gps(bad: float) -> None:
    wheel = [i * 6.0 for i in range(20)]
    wheel[10:] = [w + bad for w in wheel[10:]]
    result = _analyze([_point(i, w) for i, w in enumerate(wheel)])
    assert result["distance_meters"] == pytest.approx(18 * 6.0 + _GPS_STEP_M, rel=0.01)


def test_splits_follow_the_wheel() -> None:
    # 200 fixes at 6 m: 1.194 km on the wheel, ~1.106 km on GPS.
    result = _analyze([_point(i, i * 6.0) for i in range(200)])
    assert result["distance_meters"] == pytest.approx(199 * 6.0)
    # The first km is timed at the wheel's 6 m/s, not GPS's 5.56.
    assert result["splits"][0]["duration_seconds"] == pytest.approx(1000.0 / 6.0)
