"""Migration e5b1c8d3a7f2 (issue #311): the training plan tables, the
one-active-attempt and one-activity-per-attempt indexes, and a clean
downgrade."""

import sqlite3
from datetime import UTC, datetime
from pathlib import Path

import pytest

from tests.conftest import run_migrations

_PRIOR_REVISION = "d4a9e2b7c1f3"


def test_constraints_and_downgrade(tmp_path, monkeypatch) -> None:
    from alembic.config import Config

    from alembic import command
    from app.config import get_settings

    db_path = tmp_path / "migration_test.db"
    monkeypatch.setenv("SR_DATABASE_URL", f"sqlite:///{db_path}")
    monkeypatch.setenv("SR_SECRET_KEY", "test-secret-key-not-a-real-one-32chars")
    get_settings.cache_clear()
    run_migrations()

    now = datetime.now(UTC).isoformat()
    with sqlite3.connect(db_path) as conn:
        conn.execute(
            "INSERT INTO users (id, email, password_hash, display_name, is_admin, "
            "sessions_invalidated_at, created_at) "
            "VALUES ('u1', 'u1@example.com', 'x', 'U1', 0, ?, ?)",
            (now, now),
        )
        conn.execute(
            "INSERT INTO training_plans (id, uid, user_id, name, created_at, updated_at) "
            "VALUES ('p1', 'p1', 'u1', 'C25K', ?, ?)",
            (now, now),
        )
        conn.execute(
            "INSERT INTO training_plan_steps (id, uid, training_plan_id, position, repeats, "
            "created_at, updated_at) VALUES ('s1', 's1', 'p1', 0, 3, ?, ?)",
            (now, now),
        )
        attempt = (
            "INSERT INTO training_plan_attempts (id, uid, training_plan_id, user_id, status, "
            "started_at) VALUES (?, ?, 'p1', 'u1', ?, ?)"
        )
        conn.execute(attempt, ("a1", "a1", "completed", now))
        conn.execute(attempt, ("a2", "a2", "active", now))
        with pytest.raises(sqlite3.IntegrityError):
            conn.execute(attempt, ("a3", "a3", "active", now))
        completion = (
            "INSERT INTO training_plan_completions (id, uid, attempt_id, step_id, activity_id, "
            "repeat, completed_at, created_at) VALUES (?, ?, 'a2', 's1', NULL, 1, ?, ?)"
        )
        # Marked done (no activity) can repeat; the uid can't.
        conn.execute(completion, ("c1", "c1", now, now))
        conn.execute(completion, ("c2", "c2", now, now))
        with pytest.raises(sqlite3.IntegrityError):
            conn.execute(completion, ("c3", "c1", now, now))

    server_dir = Path(__file__).parent.parent
    cfg = Config(str(server_dir / "alembic.ini"))
    cfg.set_main_option("script_location", str(server_dir / "alembic"))
    command.downgrade(cfg, _PRIOR_REVISION)
    with sqlite3.connect(db_path) as conn:
        tables = {r[0] for r in conn.execute("SELECT name FROM sqlite_master WHERE type='table'")}
    assert not {t for t in tables if t.startswith("training_plan")}
    get_settings.cache_clear()
