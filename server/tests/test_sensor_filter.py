"""Activity list "Sensor data" filter (issue #250): heart rate, cadence or a
wheel speed sensor, backed by ActivityAnalysis.avg_hr_bpm, avg_cadence and
has_wheel_sensor, on the web list and its filtered export."""

import json
import zipfile
from datetime import UTC, datetime, timedelta
from io import BytesIO

import pytest

from app.analysis.v1 import avg_cadence_from_result, wheel_sensor_from_result
from app.cli import reanalyze
from app.db import get_session_factory
from app.models.activity_analysis import ActivityAnalysis
from app.repositories.activities import ActivityListFilters, SqlAlchemyActivityRepository
from tests.conftest import make_summary, web_login

_T0 = datetime(2026, 1, 1, 7, 0, tzinfo=UTC)
_STEP_DEG = 0.00005
_TPX_NS = "http://www.garmin.com/xmlschemas/TrackPointExtension/v1"
_SAT_NS = "https://simple-activity-tracker.local/gpx-extensions"
_ADMIN = ("admin@example.com", "admin-password-123")


def _gpx(*, hr: bool = False, cad: bool = False, wheel: bool = False, n: int = 30) -> bytes:
    """A one-fix-a-second GPX with the chosen sensor readings on every fix."""
    parts = [
        '<?xml version="1.0" encoding="UTF-8"?>'
        '<gpx version="1.1" creator="test" xmlns="http://www.topografix.com/GPX/1/1" '
        f'xmlns:gpxtpx="{_TPX_NS}" xmlns:sat="{_SAT_NS}"><trk><trkseg>'
    ]
    for i in range(n):
        tpx = ("<gpxtpx:hr>140</gpxtpx:hr>" if hr else "") + (
            "<gpxtpx:cad>85</gpxtpx:cad>" if cad else ""
        )
        ext = f"<gpxtpx:TrackPointExtension>{tpx}</gpxtpx:TrackPointExtension>" if tpx else ""
        if wheel:
            ext += f"<sat:wheel_distance>{i * 5.5:.2f}</sat:wheel_distance>"
        time = (_T0 + timedelta(seconds=i)).strftime("%Y-%m-%dT%H:%M:%SZ")
        parts.append(
            f'<trkpt lat="{51 + i * _STEP_DEG:.6f}" lon="0"><ele>10</ele><time>{time}</time>'
            + (f"<extensions>{ext}</extensions>" if ext else "")
            + "</trkpt>"
        )
    parts.append("</trkseg></trk></gpx>")
    return "".join(parts).encode()


def _upload(app_client, headers, gpx: bytes, n: int, activity_type: str = "running") -> str:
    client_id = f"25025025-0000-0000-0000-{n:012d}"
    response = app_client.post(
        "/api/v1/activities",
        headers=headers,
        data={"summary": json.dumps(make_summary(client_id, activity_type))},
        files={"gpx": ("activity.gpx", gpx, "application/gpx+xml")},
    )
    assert response.status_code == 201, response.text
    return response.json()["id"]


@pytest.fixture
def uploads(app_client, auth_headers) -> dict[str, str]:
    """One activity per kind of sensor data, plus one with none."""
    return {
        "none": _upload(app_client, auth_headers, _gpx(), 0),
        "heart_rate": _upload(app_client, auth_headers, _gpx(hr=True), 1),
        "cadence": _upload(app_client, auth_headers, _gpx(cad=True), 2),
        "wheel": _upload(app_client, auth_headers, _gpx(wheel=True), 3, "cycling"),
    }


def _row(activity_id: str) -> ActivityAnalysis:
    with get_session_factory()() as session:
        row = session.get(ActivityAnalysis, activity_id)
        assert row is not None
        session.expunge(row)
        return row


# --- analysis and denormalized columns --------------------------------------


def test_extractors_handle_missing_and_malformed_results() -> None:
    assert avg_cadence_from_result(None) is None
    assert avg_cadence_from_result({}) is None
    assert avg_cadence_from_result({"cadence": {"avg_cad": "fast"}}) is None
    assert avg_cadence_from_result({"cadence": {"avg_cad": 85}}) == 85.0
    assert wheel_sensor_from_result(None) is False
    assert wheel_sensor_from_result({}) is False
    assert wheel_sensor_from_result({"wheel_sensor": "yes"}) is False
    assert wheel_sensor_from_result({"wheel_sensor": True}) is True


def test_upload_fills_the_sensor_columns(uploads) -> None:
    none, hr, cad, wheel = (_row(uploads[k]) for k in ("none", "heart_rate", "cadence", "wheel"))
    assert none.avg_hr_bpm is None
    assert none.avg_cadence is None
    assert none.has_wheel_sensor is False
    assert none.result is not None and "wheel_sensor" not in none.result
    assert hr.avg_hr_bpm == pytest.approx(140.0)
    assert cad.avg_cadence == pytest.approx(85.0)
    assert cad.has_wheel_sensor is False
    assert wheel.has_wheel_sensor is True
    assert wheel.result is not None and wheel.result["wheel_sensor"] is True


def test_reanalysis_fills_the_sensor_columns(uploads) -> None:
    """How stored activities get them: the ANALYSIS_VERSION bump re-analyses."""
    for key in ("cadence", "wheel"):
        with get_session_factory()() as session:
            row = session.get(ActivityAnalysis, uploads[key])
            assert row is not None
            row.analysis_version = 0
            row.avg_cadence = None
            row.has_wheel_sensor = False
            session.commit()
        reanalyze(activity_id=uploads[key], all_activities=False)

    assert _row(uploads["cadence"]).avg_cadence == pytest.approx(85.0)
    assert _row(uploads["wheel"]).has_wheel_sensor is True


# --- repository ------------------------------------------------------------


@pytest.mark.parametrize("sensor", ["heart_rate", "cadence", "wheel"])
def test_repository_sensor_filter(uploads, sensor) -> None:
    with get_session_factory()() as session:
        from app.models.user import User

        user_id = session.query(User).one().id
        result = SqlAlchemyActivityRepository(session).list_for_user_page(
            user_id,
            page=1,
            per_page=20,
            sort="date",
            direction="desc",
            filters=ActivityListFilters(sensor=sensor),
        )
    assert result.total == 1
    assert [a.id for a, _ in result.activities] == [uploads[sensor]]


def test_sensor_filter_counts_as_an_active_filter() -> None:
    assert ActivityListFilters(sensor="cadence").is_active()
    assert not ActivityListFilters().is_active()


# --- web list and export ---------------------------------------------------


def test_web_list_filters_by_sensor_and_keeps_it_in_links(app_client, uploads) -> None:
    web_login(app_client, *_ADMIN)
    response = app_client.get("/", params={"sensor": "heart_rate"})
    assert response.status_code == 200
    assert response.text.count("activity-list-item") == 1
    assert f"/activities/{uploads['heart_rate']}" in response.text
    assert '<option value="heart_rate" selected>' in response.text
    assert "sensor=heart_rate" in response.text  # sort/page/export links


def test_web_list_ignores_an_unknown_sensor(app_client, uploads) -> None:
    web_login(app_client, *_ADMIN)
    response = app_client.get("/", params={"sensor": "power"})
    assert response.status_code == 200
    assert response.text.count("activity-list-item") == 4


def test_web_export_filtered_by_sensor(app_client, uploads) -> None:
    web_login(app_client, *_ADMIN)
    response = app_client.get("/export/filtered", params={"sensor": "wheel"})
    assert response.status_code == 200
    manifest = json.loads(zipfile.ZipFile(BytesIO(response.content)).read("manifest.json"))
    assert [a["client_activity_id"] for a in manifest["activities"]] == [
        "25025025-0000-0000-0000-000000000003"
    ]
