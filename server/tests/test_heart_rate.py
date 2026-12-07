"""Heart rate (issue #244): read from GPX gpxtpx:hr, TCX HeartRateBpm and FIT
heart_rate; kept when TCX/FIT are converted to GPX; analysed into
heart_rate/avg_hr_bpm/hr_bpm; shown on the web pages; and recovered for
earlier Strava imports by re-importing with update_existing."""

import gzip
import io
import json
import zipfile
from datetime import UTC, datetime, timedelta
from pathlib import Path

import pytest

from app.analysis.gpx_parser import parse_gpx
from app.analysis.gpx_writer import track_to_gpx_bytes
from app.analysis.tcx_parser import parse_tcx
from app.analysis.track import Point, Segment, Track, plausible_hr
from app.analysis.v1 import AnalyzerV1, avg_hr_from_result
from tests.conftest import HTMX, make_summary, web_login

_T0 = datetime(2026, 1, 1, 7, 0, tzinfo=UTC)
# ~3.3 m/s due north: 0.00003 degrees of latitude per second.
_STEP_DEG = 0.00003


def _hr_gpx(
    hrs: list[float | None],
    *,
    ns: str = "http://www.garmin.com/xmlschemas/TrackPointExtension/v1",
    segments: list[int] | None = None,
    gap_s: int = 0,
) -> bytes:
    """A phone-style GPX, one fix a second, heart rate in gpxtpx:hr (None =
    no reading at that fix). `segments` splits the fixes into trksegs of
    these sizes, with `gap_s` seconds of pause between them."""
    sizes = segments or [len(hrs)]
    parts = [
        '<?xml version="1.0" encoding="UTF-8"?>'
        f'<gpx version="1.1" creator="test" xmlns="http://www.topografix.com/GPX/1/1" '
        f'xmlns:gpxtpx="{ns}"><trk>'
    ]
    i = 0
    t = 0
    for size in sizes:
        parts.append("<trkseg>")
        for _ in range(size):
            hr = hrs[i]
            ext = (
                ""
                if hr is None
                else "<extensions><gpxtpx:TrackPointExtension>"
                f"<gpxtpx:hr>{hr:g}</gpxtpx:hr></gpxtpx:TrackPointExtension></extensions>"
            )
            time = (_T0 + timedelta(seconds=t)).strftime("%Y-%m-%dT%H:%M:%SZ")
            parts.append(
                f'<trkpt lat="{51 + i * _STEP_DEG:.6f}" lon="0"><ele>10</ele>'
                f"<time>{time}</time>{ext}</trkpt>"
            )
            i += 1
            t += 1
        parts.append("</trkseg>")
        t += gap_s
    parts.append("</trk></gpx>")
    return "".join(parts).encode()


def _no_hr_gpx(n: int) -> bytes:
    return _hr_gpx([None] * n)


def _tcx(hrs: list[int | None]) -> bytes:
    points = []
    for i, hr in enumerate(hrs):
        time = (_T0 + timedelta(seconds=i)).strftime("%Y-%m-%dT%H:%M:%SZ")
        hr_el = f"<HeartRateBpm><Value>{hr}</Value></HeartRateBpm>" if hr is not None else ""
        points.append(
            f"<Trackpoint><Time>{time}</Time><Position>"
            f"<LatitudeDegrees>{51 + i * _STEP_DEG:.6f}</LatitudeDegrees>"
            f"<LongitudeDegrees>0</LongitudeDegrees></Position>{hr_el}</Trackpoint>"
        )
    return (
        '<?xml version="1.0" encoding="UTF-8"?>'
        '<TrainingCenterDatabase xmlns="http://www.garmin.com/xmlschemas/TrainingCenterDatabase/v2">'
        '<Activities><Activity Sport="Running"><Id>2026-01-01T07:00:00Z</Id>'
        '<Lap StartTime="2026-01-01T07:00:00Z"><Track>'
        + "".join(points)
        + "</Track></Lap></Activity></Activities></TrainingCenterDatabase>"
    ).encode()


# --- parsing ---------------------------------------------------------------


def test_gpx_reads_gpxtpx_hr_per_point() -> None:
    track = parse_gpx(_hr_gpx([120, None, 140]))
    assert [p.hr_bpm for p in track.segments[0].points] == [120.0, None, 140.0]


def test_gpx_reads_hr_in_track_point_extension_v2() -> None:
    track = parse_gpx(_hr_gpx([150], ns="http://www.garmin.com/xmlschemas/TrackPointExtension/v2"))
    assert track.segments[0].points[0].hr_bpm == 150.0


@pytest.mark.parametrize("value", [None, 0.0, 10.0, 300.0, float("nan")])
def test_implausible_hr_is_dropped(value: float | None) -> None:
    assert plausible_hr(value) is None


def test_gpx_drops_an_implausible_or_garbled_hr() -> None:
    track = parse_gpx(_hr_gpx([0, 140]).replace(b">140<", b">abc<"))
    assert [p.hr_bpm for p in track.segments[0].points] == [None, None]


def test_tcx_reads_heart_rate_bpm() -> None:
    track = parse_tcx(_tcx([130, None, 132]))
    assert [p.hr_bpm for p in track.segments[0].points] == [130.0, None, 132.0]


def test_fit_reads_heart_rate(monkeypatch: pytest.MonkeyPatch) -> None:
    """fitparse is faked: the hand-built FIT fixtures have no heart_rate
    field, and parse_fit only reads each record's name -> value pairs."""
    import app.analysis.fit_parser as fit_parser

    class _Field:
        def __init__(self, name: str, value: object) -> None:
            self.name, self.value = name, value

    def record(i: int, hr: object) -> list[_Field]:
        return [
            _Field("position_lat", int((51 + i * _STEP_DEG) * 2**31 / 180)),
            _Field("position_long", 0),
            _Field("timestamp", (_T0 + timedelta(seconds=i)).replace(tzinfo=None)),
            _Field("heart_rate", hr),
        ]

    class _FakeFitFile:
        def __init__(self, _data: bytes) -> None:
            pass

        def get_messages(self, _name: str) -> list[list[_Field]]:
            return [record(0, 141), record(1, None), record(2, 255)]

    monkeypatch.setattr(fit_parser.fitparse, "FitFile", _FakeFitFile)
    track = fit_parser.parse_fit(b"")
    assert [p.hr_bpm for p in track.segments[0].points] == [141.0, None, None]


def test_converted_gpx_keeps_hr_and_declares_the_namespace_only_when_needed() -> None:
    with_hr = track_to_gpx_bytes(parse_tcx(_tcx([130, None, 132])))
    assert b"gpxtpx:hr" in with_hr
    assert [p.hr_bpm for p in parse_gpx(with_hr).segments[0].points] == [130.0, None, 132.0]

    without_hr = track_to_gpx_bytes(parse_tcx(_tcx([None, None])))
    assert b"TrackPointExtension" not in without_hr


# --- analysis --------------------------------------------------------------


def test_analysis_without_hr_has_no_hr_keys() -> None:
    result = AnalyzerV1().analyze(parse_gpx(_no_hr_gpx(30)))
    assert "heart_rate" not in result
    assert all("avg_hr_bpm" not in split for split in result["splits"])
    assert all("hr_bpm" not in sample for sample in result["series"])
    assert avg_hr_from_result(result) is None


def test_analysis_reports_avg_and_max_hr() -> None:
    result = AnalyzerV1().analyze(parse_gpx(_hr_gpx([100.0] * 10 + [160.0] * 10)))
    hr = result["heart_rate"]
    assert hr["max_bpm"] == 160.0
    # Time-weighted: 9 s at 100, 1 s ramping 100 -> 160, 9 s at 160.
    assert hr["avg_bpm"] == pytest.approx(130.0)
    assert avg_hr_from_result(result) == pytest.approx(130.0)


def test_avg_hr_is_time_weighted_and_ignores_pauses() -> None:
    """Two segments with a long pause between: the pause adds nothing, and
    neither does a gap in readings within a segment beyond its own span."""
    gpx = _hr_gpx([100.0] * 5 + [150.0] * 5, segments=[5, 5], gap_s=600)
    result = AnalyzerV1().analyze(parse_gpx(gpx))
    assert result["heart_rate"]["avg_bpm"] == pytest.approx(125.0)


def test_splits_carry_avg_hr_and_none_where_a_split_has_none() -> None:
    # 1 minute time splits: readings only on the fixes at 0-59 s. The step
    # from 59 s to 60 s still counts its one reading, in the first split.
    hrs: list[float | None] = [120.0] * 60 + [None] * 71
    result = AnalyzerV1().analyze(parse_gpx(_hr_gpx(hrs)), "time_min", 1)
    splits = result["splits"]
    assert len(splits) == 2
    assert splits[0]["avg_hr_bpm"] == pytest.approx(120.0)
    assert splits[1]["avg_hr_bpm"] is None


def test_series_carries_hr_on_every_sample() -> None:
    hrs: list[float | None] = [None] + [130.0] * 20
    result = AnalyzerV1().analyze(parse_gpx(_hr_gpx(hrs)))
    series = result["series"]
    assert all("hr_bpm" in sample for sample in series)
    assert series[0]["hr_bpm"] is None  # the first fix had no reading
    assert series[-1]["hr_bpm"] == 130.0


def test_long_activity_series_averages_hr_over_each_downsampled_bucket() -> None:
    # 1000 fixes -> stride 4: a bucket alternating 100/200 averages to 150.
    hrs: list[float | None] = [100.0 if i % 2 else 200.0 for i in range(1000)]
    result = AnalyzerV1().analyze(parse_gpx(_hr_gpx(hrs)))
    assert len(result["series"]) <= 300
    assert result["series"][5]["hr_bpm"] == pytest.approx(150.0)


def test_a_single_point_track_still_reports_hr() -> None:
    track = Track(segments=[Segment(points=[Point(51, 0, None, _T0, hr_bpm=99.0)])])
    assert AnalyzerV1().analyze(track)["heart_rate"] == {
        "avg_bpm": 99.0,
        "max_bpm": 99.0,
        "peak_bpm": None,  # one reading is too few to call a peak (issue #245)
        "seconds_by_bpm": [],
    }


# --- upload, API and web pages ---------------------------------------------


def _upload(app_client, headers, gpx: bytes, client_id: str) -> str:
    response = app_client.post(
        "/api/v1/activities",
        headers=headers,
        data={"summary": json.dumps(make_summary(client_id))},
        files={"gpx": ("a.gpx", gpx, "application/gpx+xml")},
    )
    assert response.status_code == 201, response.text
    activity_id: str = response.json()["id"]
    return activity_id


def test_upload_stores_hr_in_analysis_and_denormalized_column(app_client, auth_headers) -> None:
    from app.db import get_session_factory
    from app.models.activity_analysis import ActivityAnalysis

    activity_id = _upload(
        app_client, auth_headers, _hr_gpx([140.0] * 30), "22222222-2222-2222-2222-222222222222"
    )
    analysis = app_client.get(f"/api/v1/activities/{activity_id}/analysis", headers=auth_headers)
    assert analysis.json()["result"]["heart_rate"]["max_bpm"] == 140.0
    with get_session_factory()() as session:
        row = session.get(ActivityAnalysis, activity_id)
        assert row is not None
        assert row.avg_hr_bpm == pytest.approx(140.0)


def test_web_pages_show_hr_only_for_activities_that_have_it(app_client, auth_headers) -> None:
    with_hr = _upload(
        app_client, auth_headers, _hr_gpx([150.0] * 1100), "33333333-3333-3333-3333-333333333333"
    )
    without_hr = _upload(
        app_client, auth_headers, _no_hr_gpx(1100), "44444444-4444-4444-4444-444444444444"
    )
    web_login(app_client, "admin@example.com", "admin-password-123")

    page = app_client.get(f"/activities/{with_hr}")
    assert 'data-testid="avg-hr"' in page.text
    assert 'data-testid="max-hr"' in page.text
    assert "150 bpm" in page.text
    assert 'data-testid="split-hr"' in page.text
    assert "Heart rate (bpm)" in page.text  # the chart's HR line

    plain = app_client.get(f"/activities/{without_hr}")
    assert 'data-testid="avg-hr"' not in plain.text
    assert 'data-testid="split-hr"' not in plain.text

    # Re-slicing the splits keeps the HR column.
    resliced = app_client.get(
        f"/activities/{with_hr}/splits", params={"split_type": "time_min", "split_value": 1}
    )
    assert 'data-testid="split-hr"' in resliced.text

    listing = app_client.get("/")
    assert listing.text.count('data-testid="list-avg-hr"') == 1


def test_progress_trend_offers_hr_once_two_activities_have_it(app_client, auth_headers) -> None:
    # ~1.3 km each, long enough for the trend (1 km minimum).
    web_login(app_client, "admin@example.com", "admin-password-123")
    _upload(
        app_client, auth_headers, _hr_gpx([140.0] * 400), "55555555-5555-5555-5555-000000000001"
    )
    _upload(app_client, auth_headers, _no_hr_gpx(400), "55555555-5555-5555-5555-000000000002")
    page = app_client.get("/progress", params={"tz": "UTC"})
    assert 'data-testid="trend-hr-option"' not in page.text  # only one has HR

    _upload(
        app_client, auth_headers, _hr_gpx([150.0] * 400), "55555555-5555-5555-5555-000000000003"
    )
    page = app_client.get("/progress", params={"tz": "UTC"})
    assert 'data-testid="trend-hr-option"' in page.text
    assert '"hr_bpm": 150.0' in page.text


# --- Strava re-import --------------------------------------------------------


def _strava_zip(files: dict[str, bytes]) -> bytes:
    csv_content = (
        "Activity ID,Activity Date,Activity Name,Activity Description,Activity Type,Filename\n"
    )
    for i, name in enumerate(files, start=1):
        csv_content += f'{i},"Sep 9, 2026, 8:58:03 PM",Run {i},,Run,{name}\n'
    buf = io.BytesIO()
    with zipfile.ZipFile(buf, "w") as archive:
        archive.writestr("activities.csv", csv_content)
        for name, data in files.items():
            archive.writestr(name, gzip.compress(data))
    return buf.getvalue()


def _strava_import(app_client, headers, archive: bytes, *, update_existing: bool) -> dict:
    started = app_client.post(
        "/api/v1/activities/import/strava",
        headers=headers,
        files={"archive": ("export.zip", archive, "application/zip")},
        data={"update_existing": "true"} if update_existing else {},
    )
    assert started.status_code == 202, started.text
    status = app_client.get(
        f"/api/v1/activities/import/strava/{started.json()['job_id']}/status", headers=headers
    ).json()
    assert status["status"] == "done", status
    result: dict = status["result"]
    return result


def _strava_activity(app_client, headers) -> dict:
    listing = app_client.get("/api/v1/activities", headers=headers).json()["activities"]
    assert len(listing) == 1
    activity: dict = app_client.get(
        f"/api/v1/activities/{listing[0]['id']}", headers=headers
    ).json()
    return activity


def _make_old_import_without_hr(app_client, headers) -> tuple[dict, Path]:
    """Imports a TCX with no HR: what an import made before this feature
    stored for a TCX that did have HR (the conversion dropped it)."""
    from app.config import get_settings
    from app.db import get_session_factory
    from app.models.activity import Activity

    result = _strava_import(
        app_client,
        headers,
        _strava_zip({"activities/1.tcx.gz": _tcx([None] * 40)}),
        update_existing=False,
    )
    assert result["imported"] == 1
    activity = _strava_activity(app_client, headers)
    with get_session_factory()() as session:
        row = session.get(Activity, activity["id"])
        assert row is not None
        blob_path = Path(get_settings().data_dir) / "gpx" / row.gpx_blob_key
    assert blob_path.exists()
    return activity, blob_path


def test_reimport_without_the_option_still_skips(app_client, auth_headers) -> None:
    _make_old_import_without_hr(app_client, auth_headers)
    result = _strava_import(
        app_client,
        auth_headers,
        _strava_zip({"activities/1.tcx.gz": _tcx([140] * 40)}),
        update_existing=False,
    )
    assert (result["imported"], result["updated"], result["skipped"]) == (0, 0, 1)


def test_reimport_with_update_existing_recovers_hr_and_keeps_user_edits(
    app_client, auth_headers
) -> None:
    activity, old_blob = _make_old_import_without_hr(app_client, auth_headers)
    patched = app_client.patch(
        f"/api/v1/activities/{activity['id']}",
        headers=auth_headers,
        json={"title": "My edited title", "notes": "kept"},
    )
    assert patched.status_code == 200, patched.text

    result = _strava_import(
        app_client,
        auth_headers,
        _strava_zip({"activities/1.tcx.gz": _tcx([140] * 40)}),
        update_existing=True,
    )
    assert (result["imported"], result["updated"], result["skipped"]) == (0, 1, 0)
    # A status released clients already know, flagged as an update.
    assert (result["items"][0]["status"], result["items"][0]["updated"]) == ("imported", True)

    after = _strava_activity(app_client, auth_headers)
    assert after["id"] == activity["id"]
    assert after["title"] == "My edited title"
    assert after["notes"] == "kept"
    assert {t["name"] for t in after["tags"]} == {t["name"] for t in activity["tags"]}
    analysis = app_client.get(
        f"/api/v1/activities/{activity['id']}/analysis", headers=auth_headers
    ).json()
    assert analysis["result"]["heart_rate"]["avg_bpm"] == pytest.approx(140.0)
    gpx = app_client.get(f"/api/v1/activities/{activity['id']}/gpx", headers=auth_headers)
    assert b"gpxtpx:hr" in gpx.content
    assert not old_blob.exists()  # the replaced file is cleaned up after commit

    # Running it again changes nothing: the stored file already has the HR.
    again = _strava_import(
        app_client,
        auth_headers,
        _strava_zip({"activities/1.tcx.gz": _tcx([140] * 40)}),
        update_existing=True,
    )
    assert (again["updated"], again["skipped"]) == (0, 1)
    assert again["items"][0]["reason"] == "Already up to date"


def test_reimport_never_replaces_a_file_with_one_that_adds_nothing(
    app_client, auth_headers
) -> None:
    _activity, old_blob = _make_old_import_without_hr(app_client, auth_headers)
    # Same points, still no HR, but different bytes (one fewer point).
    result = _strava_import(
        app_client,
        auth_headers,
        _strava_zip({"activities/1.tcx.gz": _tcx([None] * 39)}),
        update_existing=True,
    )
    assert (result["updated"], result["skipped"]) == (0, 1)
    assert result["items"][0]["reason"] == "No new data"
    assert old_blob.exists()


def test_reimport_with_update_existing_still_imports_new_activities(
    app_client, auth_headers
) -> None:
    result = _strava_import(
        app_client,
        auth_headers,
        _strava_zip({"activities/1.tcx.gz": _tcx([140] * 40)}),
        update_existing=True,
    )
    assert (result["imported"], result["updated"]) == (1, 0)


def test_web_strava_form_offers_and_passes_the_update_option(app_client, auth_headers) -> None:
    _make_old_import_without_hr(app_client, auth_headers)
    web_login(app_client, "admin@example.com", "admin-password-123")
    assert 'data-testid="strava-update-existing"' in app_client.get("/").text

    started = app_client.post(
        "/import/strava",
        headers=HTMX,
        files={
            "archive": (
                "export.zip",
                _strava_zip({"activities/1.tcx.gz": _tcx([140] * 40)}),
                "application/zip",
            )
        },
        data={"update_existing": "on"},
    )
    assert started.status_code == 200
    job_id = started.text.split("/import/strava/")[1].split("/status")[0]
    status = app_client.get(f"/import/strava/{job_id}/status")
    assert "updated 1" in status.text


# --- sparse readings (a watch that records HR/altitude every ~10 s) ---------


def _sparse_track(every: int, n: int = 61) -> Track:
    """A fix a second; ele and HR only on every `every`-th fix."""
    points = [
        Point(
            51 + i * _STEP_DEG,
            0,
            float(i) if i % every == 0 else None,
            _T0 + timedelta(seconds=i),
            hr_bpm=100.0 + i if i % every == 0 else None,
        )
        for i in range(n)
    ]
    return Track(segments=[Segment(points=points)])


def test_sparse_hr_and_altitude_are_interpolated_for_the_chart_and_splits() -> None:
    result = AnalyzerV1().analyze(_sparse_track(10), "time_min", 1)
    series = result["series"]
    assert all(s["hr_bpm"] is not None for s in series)
    assert all(s["ele_m"] is not None for s in series)
    # Readings 0..60 rising 1/s: the minute's split climbs the whole way.
    assert result["splits"][0]["elevation_delta_m"] == pytest.approx(60.0, abs=1.5)
    assert result["heart_rate"]["max_bpm"] == 160.0  # never beyond a real reading


def test_a_gap_longer_than_30_s_is_left_unfilled() -> None:
    result = AnalyzerV1().analyze(_sparse_track(40, n=81))
    hrs = [s["hr_bpm"] for s in result["series"]]
    assert None in hrs  # 0 -> 40 -> 80: each gap is 40 s
    assert all(s["ele_m"] is None or s["ele_m"] in (0.0, 40.0, 80.0) for s in result["series"])
