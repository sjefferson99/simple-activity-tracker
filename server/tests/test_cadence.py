"""Cadence (issue #253): read from GPX gpxtpx:cad, TCX Cadence/RunCadence and
FIT cadence; kept when TCX/FIT are converted to GPX; analysed into
cadence/cad; shown on the activity page; and recovered for earlier Strava
imports by re-importing with update_existing."""

import json
from datetime import UTC, datetime, timedelta

import pytest

from app.analysis.gpx_parser import parse_gpx
from app.analysis.gpx_writer import track_to_gpx_bytes
from app.analysis.tcx_parser import parse_tcx
from app.analysis.track import Point, Segment, Track, plausible_cadence
from app.analysis.v1 import AnalyzerV1
from app.web.formatting import format_cadence
from tests.conftest import make_summary, web_login
from tests.test_heart_rate import (
    _make_old_import_without_hr,
    _strava_activity,
    _strava_import,
    _strava_zip,
)

_T0 = datetime(2026, 1, 1, 7, 0, tzinfo=UTC)
_STEP_DEG = 0.00003
_TPX_V1 = "http://www.garmin.com/xmlschemas/TrackPointExtension/v1"


def _cad_gpx(
    cads: list[float | None],
    *,
    hrs: list[float | None] | None = None,
    ns: str = _TPX_V1,
) -> bytes:
    """A phone-style GPX, one fix a second, cadence in gpxtpx:cad (None = no
    reading at that fix), heart rate in gpxtpx:hr when `hrs` is given."""
    parts = [
        '<?xml version="1.0" encoding="UTF-8"?>'
        f'<gpx version="1.1" creator="test" xmlns="http://www.topografix.com/GPX/1/1" '
        f'xmlns:gpxtpx="{ns}"><trk><trkseg>'
    ]
    for i, cad in enumerate(cads):
        hr = hrs[i] if hrs else None
        inner = (f"<gpxtpx:hr>{hr:g}</gpxtpx:hr>" if hr is not None else "") + (
            f"<gpxtpx:cad>{cad:g}</gpxtpx:cad>" if cad is not None else ""
        )
        ext = (
            f"<extensions><gpxtpx:TrackPointExtension>{inner}</gpxtpx:TrackPointExtension>"
            "</extensions>"
            if inner
            else ""
        )
        time = (_T0 + timedelta(seconds=i)).strftime("%Y-%m-%dT%H:%M:%SZ")
        parts.append(
            f'<trkpt lat="{51 + i * _STEP_DEG:.6f}" lon="0"><ele>10</ele>'
            f"<time>{time}</time>{ext}</trkpt>"
        )
    parts.append("</trkseg></trk></gpx>")
    return "".join(parts).encode()


def _tcx(cads: list[int | None], *, run: bool = False) -> bytes:
    """Cycling TCX puts cadence in <Cadence>; running in the ActivityExtension
    <TPX><RunCadence>, as Garmin and Strava export them."""
    points = []
    for i, cad in enumerate(cads):
        time = (_T0 + timedelta(seconds=i)).strftime("%Y-%m-%dT%H:%M:%SZ")
        if cad is None:
            cad_el = ""
        elif run:
            cad_el = (
                '<Extensions><TPX xmlns="http://www.garmin.com/xmlschemas/ActivityExtension/v2">'
                f"<RunCadence>{cad}</RunCadence></TPX></Extensions>"
            )
        else:
            cad_el = f"<Cadence>{cad}</Cadence>"
        points.append(
            f"<Trackpoint><Time>{time}</Time><Position>"
            f"<LatitudeDegrees>{51 + i * _STEP_DEG:.6f}</LatitudeDegrees>"
            f"<LongitudeDegrees>0</LongitudeDegrees></Position>{cad_el}</Trackpoint>"
        )
    sport = "Running" if run else "Biking"
    return (
        '<?xml version="1.0" encoding="UTF-8"?>'
        '<TrainingCenterDatabase xmlns="http://www.garmin.com/xmlschemas/TrainingCenterDatabase/v2">'
        f'<Activities><Activity Sport="{sport}"><Id>2026-01-01T07:00:00Z</Id>'
        '<Lap StartTime="2026-01-01T07:00:00Z"><Track>'
        + "".join(points)
        + "</Track></Lap></Activity></Activities></TrainingCenterDatabase>"
    ).encode()


def _cadences(track: Track) -> list[float | None]:
    return [p.cadence for segment in track.segments for p in segment.points]


# --- parsing ---------------------------------------------------------------


def test_gpx_reads_gpxtpx_cad_per_point() -> None:
    assert _cadences(parse_gpx(_cad_gpx([85, None, 0, 90]))) == [85.0, None, 0.0, 90.0]


def test_gpx_reads_cad_next_to_hr_and_in_v2() -> None:
    track = parse_gpx(_cad_gpx([85], hrs=[140]))
    assert (track.segments[0].points[0].hr_bpm, track.segments[0].points[0].cadence) == (
        140.0,
        85.0,
    )
    v2 = parse_gpx(_cad_gpx([88], ns="http://www.garmin.com/xmlschemas/TrackPointExtension/v2"))
    assert _cadences(v2) == [88.0]


@pytest.mark.parametrize("value", [None, -1.0, 251.0, float("nan")])
def test_implausible_cadence_is_dropped(value: float | None) -> None:
    assert plausible_cadence(value) is None


def test_zero_cadence_is_kept() -> None:
    assert plausible_cadence(0.0) == 0.0


def test_gpx_drops_a_garbled_cadence() -> None:
    assert _cadences(parse_gpx(_cad_gpx([85]).replace(b">85<", b">abc<"))) == [None]


def test_tcx_reads_cycling_cadence_and_run_cadence() -> None:
    assert _cadences(parse_tcx(_tcx([80, None, 82]))) == [80.0, None, 82.0]
    assert _cadences(parse_tcx(_tcx([86, 87], run=True))) == [86.0, 87.0]


def test_fit_reads_cadence_with_its_fraction(monkeypatch: pytest.MonkeyPatch) -> None:
    """fitparse is faked, as in test_heart_rate.test_fit_reads_heart_rate."""
    import app.analysis.fit_parser as fit_parser

    class _Field:
        def __init__(self, name: str, value: object) -> None:
            self.name, self.value = name, value

    def record(i: int, cad: object, fraction: object = None) -> list[_Field]:
        return [
            _Field("position_lat", int((51 + i * _STEP_DEG) * 2**31 / 180)),
            _Field("position_long", 0),
            _Field("timestamp", (_T0 + timedelta(seconds=i)).replace(tzinfo=None)),
            _Field("cadence", cad),
            _Field("fractional_cadence", fraction),
        ]

    class _FakeFitFile:
        def __init__(self, _data: bytes) -> None:
            pass

        def get_messages(self, _name: str) -> list[list[_Field]]:
            return [record(0, 86, 0.5), record(1, None), record(2, 255), record(3, 90)]

    monkeypatch.setattr(fit_parser.fitparse, "FitFile", _FakeFitFile)
    assert _cadences(fit_parser.parse_fit(b"")) == [86.5, None, None, 90.0]


def test_converted_gpx_keeps_cadence_after_hr() -> None:
    track = Track(
        segments=[
            Segment(
                points=[
                    Point(lat=51, lon=0, ele=None, time=_T0, hr_bpm=140.0, cadence=85.4),
                    Point(lat=51, lon=0, ele=None, time=_T0 + timedelta(seconds=1), cadence=86),
                    Point(lat=51, lon=0, ele=None, time=_T0 + timedelta(seconds=2)),
                ]
            )
        ]
    )
    gpx = track_to_gpx_bytes(track)
    # Whole numbers, hr before cad as the v1 schema's sequence requires.
    assert b"<gpxtpx:hr>140</gpxtpx:hr><gpxtpx:cad>85</gpxtpx:cad>" in gpx.replace(
        b"\n", b""
    ).replace(b" ", b"")
    assert _cadences(parse_gpx(gpx)) == [85.0, 86.0, None]
    assert [p.hr_bpm for p in parse_gpx(gpx).segments[0].points] == [140.0, None, None]

    from_tcx = track_to_gpx_bytes(parse_tcx(_tcx([80, 81])))
    assert _cadences(parse_gpx(from_tcx)) == [80.0, 81.0]


# --- analysis --------------------------------------------------------------


def _analyse(gpx: bytes, activity_type: str = "running") -> dict:
    return AnalyzerV1().analyze(parse_gpx(gpx), activity_type=activity_type)


def test_analysis_without_cadence_has_no_cadence_keys() -> None:
    result = _analyse(_cad_gpx([None] * 30))
    assert "cadence" not in result
    assert all("cad" not in s for s in result["series"])


def test_analysis_reports_avg_and_max_cadence() -> None:
    result = _analyse(_cad_gpx([80.0] * 15 + [90.0] * 15))
    assert result["cadence"]["avg_cad"] == pytest.approx(85.0, abs=0.5)
    assert result["cadence"]["max_cad"] == 90.0


def test_max_cadence_ignores_a_single_misread_fix() -> None:
    """A phone fix whose step count was doubled (8 Dec 2026: a GPS speed blip
    read a walk's steps as strides) doesn't become the activity's max."""
    result = _analyse(_cad_gpx([80.0] * 20 + [160.0] + [80.0] * 9))
    assert result["cadence"]["max_cad"] == 80.0


def test_avg_cadence_leaves_out_zeros() -> None:
    """Coasting on a ride (cad 0) isn't pedalling at a lower cadence."""
    result = _analyse(_cad_gpx([90.0] * 15 + [0.0] * 15), activity_type="cycling")
    assert result["cadence"]["avg_cad"] == pytest.approx(90.0)
    assert result["cadence"]["max_cad"] == 90.0


def test_only_zero_cadence_is_no_cadence() -> None:
    assert "cadence" not in _analyse(_cad_gpx([0.0] * 30))


def test_series_carries_cad_on_every_sample() -> None:
    result = _analyse(_cad_gpx([None] * 5 + [85.0] * 25))
    series = result["series"]
    assert all("cad" in s for s in series)
    assert series[0]["cad"] is None
    assert series[-1]["cad"] == 85.0


def test_a_single_point_track_still_reports_cadence() -> None:
    result = _analyse(_cad_gpx([84.0]))
    assert result["cadence"] == {"avg_cad": 84.0, "max_cad": 84.0}


# --- web -------------------------------------------------------------------


def test_format_cadence_doubles_on_foot_only() -> None:
    assert format_cadence(86.0, "running") == "172 spm"
    assert format_cadence(86.0, "walking") == "172 spm"
    assert format_cadence(86.0, "cycling") == "86 rpm"
    assert format_cadence(None, "running") == "—"


def _upload(app_client, headers, gpx: bytes, client_id: str, activity_type: str) -> str:
    response = app_client.post(
        "/api/v1/activities",
        headers=headers,
        data={"summary": json.dumps(make_summary(client_id, activity_type))},
        files={"gpx": ("a.gpx", gpx, "application/gpx+xml")},
    )
    assert response.status_code == 201, response.text
    activity_id: str = response.json()["id"]
    return activity_id


def test_activity_page_shows_cadence_only_when_it_has_some(app_client, auth_headers) -> None:
    run = _upload(
        app_client,
        auth_headers,
        _cad_gpx([86.0] * 60),
        "55555555-5555-5555-5555-555555555555",
        "running",
    )
    ride = _upload(
        app_client,
        auth_headers,
        _cad_gpx([88.0] * 60),
        "66666666-6666-6666-6666-666666666666",
        "cycling",
    )
    plain = _upload(
        app_client,
        auth_headers,
        _cad_gpx([None] * 60),
        "77777777-7777-7777-7777-777777777777",
        "running",
    )
    web_login(app_client, "admin@example.com", "admin-password-123")

    run_page = app_client.get(f"/activities/{run}").text
    assert 'data-testid="avg-cadence"' in run_page
    assert "172 spm" in run_page
    assert 'data-testid="cadence-chart"' in run_page
    assert "Cadence (spm)" in run_page

    ride_page = app_client.get(f"/activities/{ride}").text
    assert "88 rpm" in ride_page
    assert "Cadence (rpm)" in ride_page

    plain_page = app_client.get(f"/activities/{plain}").text
    assert 'data-testid="avg-cadence"' not in plain_page
    assert 'data-testid="cadence-chart"' not in plain_page


# --- Strava re-import --------------------------------------------------------


def test_reimport_with_update_existing_recovers_cadence(app_client, auth_headers) -> None:
    activity, old_blob = _make_old_import_without_hr(app_client, auth_headers)
    result = _strava_import(
        app_client,
        auth_headers,
        _strava_zip({"activities/1.tcx.gz": _tcx([85] * 40, run=True)}),
        update_existing=True,
    )
    assert (result["imported"], result["updated"], result["skipped"]) == (0, 1, 0)
    after = _strava_activity(app_client, auth_headers)
    analysis = app_client.get(
        f"/api/v1/activities/{after['id']}/analysis", headers=auth_headers
    ).json()
    assert analysis["result"]["cadence"]["avg_cad"] == pytest.approx(85.0)
    gpx = app_client.get(f"/api/v1/activities/{after['id']}/gpx", headers=auth_headers)
    assert b"gpxtpx:cad" in gpx.content
    assert not old_blob.exists()
    assert activity["id"] == after["id"]
