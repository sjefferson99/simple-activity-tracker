import json
from collections.abc import Generator
from datetime import UTC
from pathlib import Path

import pytest

_FIXTURE_DIR = Path(__file__).parent / "fixtures"
_SERVER_DIR = Path(__file__).parent.parent


def run_migrations(revision: str = "head") -> None:
    """Runs Alembic migrations against whatever SR_DATABASE_URL is currently
    set to — shared by every fixture/test that spins up its own TestClient
    against a fresh tmp DB instead of using the app_client fixture.
    `revision` defaults to "head" but can target an earlier revision, e.g. a
    migration test that needs to insert rows *before* the migration under
    test runs and then upgrade the rest of the way itself."""
    from alembic.config import Config

    from alembic import command

    alembic_cfg = Config(str(_SERVER_DIR / "alembic.ini"))
    alembic_cfg.set_main_option("script_location", str(_SERVER_DIR / "alembic"))
    command.upgrade(alembic_cfg, revision)


@pytest.fixture
def app_client(tmp_path, monkeypatch) -> Generator:
    """A TestClient wired to a fresh tmp SQLite DB (migrated to head) and a
    fresh tmp blob dir.

    get_settings()/get_engine() are lru_cache'd process-wide singletons, so
    the caches must be cleared after setting the env vars for this test and
    before anything reads them — otherwise a DB/engine created by an earlier
    test (or import) would leak into this one.
    """
    from app.auth.rate_limit import (
        account_action_rate_limiter,
        live_upload_rate_limiter,
        login_rate_limiter,
        run_plan_rate_limiter,
        split_fetch_rate_limiter,
    )
    from app.config import get_settings
    from app.db import get_engine
    from app.split_library.fetch import reset_fetcher
    from app.split_library.library import reset_sync_locks
    from app.terrain import get_tile_cache

    db_path = tmp_path / "test.db"
    data_dir = tmp_path / "data"
    data_dir.mkdir()
    monkeypatch.setenv("SR_DATABASE_URL", f"sqlite:///{db_path}")
    monkeypatch.setenv("SR_SECRET_KEY", "test-secret-key-not-a-real-one-32chars")
    monkeypatch.setenv("SR_DATA_DIR", str(data_dir))
    # TestClient talks plain http://testserver — a Secure cookie set over
    # that would be silently dropped by the client's cookie jar (per RFC,
    # respected by http.cookiejar), breaking every session-cookie-based web
    # test. Mirrors the real "plain-http LAN testing" setting from
    # docs/WEB-PLAN.md §5.5.
    monkeypatch.setenv("SR_SECURE_COOKIES", "false")
    # No default split repo unless a test asks for one (with a stub
    # fetcher, tests/split_library_helpers.py): tests never touch the network.
    monkeypatch.setenv("SR_SPLIT_LIBRARY_DEFAULT_REPO", "")
    get_settings.cache_clear()
    get_engine.cache_clear()
    get_tile_cache.cache_clear()
    # Both are module-level singletons (see app/auth/rate_limit.py) shared
    # across the whole test process — reset them so one test's attempts
    # don't count against the next test's budget.
    login_rate_limiter.reset()
    account_action_rate_limiter.reset()
    run_plan_rate_limiter.reset()
    live_upload_rate_limiter.reset()
    split_fetch_rate_limiter.reset()
    # Module-level singletons too: the archive fetcher (and its cache) and
    # the per-source sync locks.
    reset_fetcher()
    reset_sync_locks()

    from fastapi.testclient import TestClient

    from app.main import create_app

    run_migrations()

    with TestClient(create_app()) as client:
        yield client

    get_settings.cache_clear()
    get_engine.cache_clear()
    get_tile_cache.cache_clear()


@pytest.fixture
def admin_token(app_client, monkeypatch) -> str:
    """Bootstraps an admin user directly in the DB (not via the API, since
    there's no self-registration route for the first user) and returns a
    fresh device token for it."""
    from datetime import datetime

    from app.auth.passwords import hash_password
    from app.db import get_session_factory
    from app.models.user import User
    from app.repositories.users import SqlAlchemyUserRepository

    with get_session_factory()() as session:
        now = datetime.now(UTC)
        user = User(
            email="admin@example.com",
            password_hash=hash_password("admin-password-123"),
            display_name="Admin",
            is_admin=True,
            sessions_invalidated_at=now,
            created_at=now,
        )
        SqlAlchemyUserRepository(session).add(user)
        session.commit()

    response = app_client.post(
        "/api/v1/auth/login",
        json={
            "email": "admin@example.com",
            "password": "admin-password-123",
            "device_name": "test",
        },
    )
    assert response.status_code == 200
    token: str = response.json()["token"]
    return token


@pytest.fixture
def auth_headers(admin_token) -> dict[str, str]:
    return {"Authorization": f"Bearer {admin_token}"}


@pytest.fixture
def sample_gpx_bytes() -> bytes:
    return (_FIXTURE_DIR / "sample_run.gpx").read_bytes()


def make_summary(
    client_activity_id: str = "11111111-1111-1111-1111-111111111111",
    activity_type: str = "running",
) -> dict:
    return {
        "client_activity_id": client_activity_id,
        "activity_type": activity_type,
        "started_at": "2026-01-01T07:00:00Z",
        "ended_at": "2026-01-01T07:16:30Z",
        "moving_seconds": 900.0,
        "distance_meters": 3000.0,
        "avg_speed_mps": 3.33,
        "splits": [{"index": 1, "duration_seconds": 300.0, "avg_speed_mps": 3.33}],
        "source": {"platform": "android", "app_version": "1.0.0+1"},
    }


def upload_sample_activity(
    app_client,
    headers,
    sample_gpx_bytes,
    client_activity_id: str = "11111111-1111-1111-1111-111111111111",
    activity_type: str = "running",
):
    return app_client.post(
        "/api/v1/activities",
        headers=headers,
        data={"summary": json.dumps(make_summary(client_activity_id, activity_type))},
        files={"gpx": ("activity.gpx", sample_gpx_bytes, "application/gpx+xml")},
    )


# --- multi-user helpers (issue #130 sharing and live tests) -------------------

HTMX = {"X-Requested-With": "htmx"}
OTHER_USER_PASSWORD = "viewer-password-123"


def create_user(email: str, display_name: str, *, disabled: bool = False) -> str:
    """Adds a non-admin user (password OTHER_USER_PASSWORD) and returns its id."""
    from datetime import datetime

    from app.auth.passwords import hash_password
    from app.db import get_session_factory
    from app.models.user import User
    from app.repositories.users import SqlAlchemyUserRepository

    with get_session_factory()() as session:
        now = datetime.now(UTC)
        user = User(
            email=email,
            password_hash=hash_password(OTHER_USER_PASSWORD),
            display_name=display_name,
            is_admin=False,
            disabled_at=now if disabled else None,
            sessions_invalidated_at=now,
            created_at=now,
        )
        SqlAlchemyUserRepository(session).add(user)
        session.commit()
        return user.id


def web_login(client, email: str, password: str) -> None:
    """Signs the client's cookie jar in as this user, replacing any session."""
    client.cookies.clear()
    response = client.post("/login", headers=HTMX, data={"email": email, "password": password})
    assert response.status_code == 200


def bearer_headers(client, email: str, password: str) -> dict[str, str]:
    response = client.post(
        "/api/v1/auth/login", json={"email": email, "password": password, "device_name": "t"}
    )
    assert response.status_code == 200
    return {"Authorization": f"Bearer {response.json()['token']}"}
