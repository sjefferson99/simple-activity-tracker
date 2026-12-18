"""Migration a7c3e9d1b5f4 (issue #313): template training plans. Own plans
stay unique by name and uid per user; templates are unique by uid per
source and don't clash with own names. Downgrade drops templates and puts
the old indexes back."""

import sqlite3
from datetime import UTC, datetime
from pathlib import Path

import pytest

from tests.conftest import run_migrations

_PRIOR_REVISION = "e5b1c8d3a7f2"


def test_indexes_and_downgrade(tmp_path, monkeypatch) -> None:
    from alembic.config import Config

    from alembic import command
    from app.config import get_settings

    db_path = tmp_path / "migration_test.db"
    monkeypatch.setenv("SR_DATABASE_URL", f"sqlite:///{db_path}")
    monkeypatch.setenv("SR_SECRET_KEY", "test-secret-key-not-a-real-one-32chars")
    get_settings.cache_clear()
    run_migrations()

    now = datetime.now(UTC).isoformat()
    plan = (
        "INSERT INTO training_plans (id, uid, user_id, name, source_id, folder, "
        "created_at, updated_at) VALUES (?, ?, 'u1', ?, ?, ?, ?, ?)"
    )
    with sqlite3.connect(db_path) as conn:
        conn.execute(
            "INSERT INTO users (id, email, password_hash, display_name, is_admin, "
            "sessions_invalidated_at, created_at) "
            "VALUES ('u1', 'u1@example.com', 'x', 'U1', 0, ?, ?)",
            (now, now),
        )
        conn.execute(
            "INSERT INTO split_sources (id, user_id, name, url, host_kind, ref, path, "
            "enabled, is_default, warnings, created_at) "
            "VALUES ('src', 'u1', 'Repo', 'https://github.com/o/r', 'github', 'main', "
            "'splits', 1, 1, '[]', ?)",
            (now,),
        )
        conn.execute(plan, ("p1", "uid-1", "C25K", None, None, now, now))
        # A template may share an own plan's name and uid.
        conn.execute(plan, ("t1", "uid-1", "C25K", "src", "couch-to-5k", now, now))
        with pytest.raises(sqlite3.IntegrityError):
            conn.execute(plan, ("p2", "uid-2", "C25K", None, None, now, now))
        with pytest.raises(sqlite3.IntegrityError):
            conn.execute(plan, ("p3", "uid-1", "Other", None, None, now, now))
        with pytest.raises(sqlite3.IntegrityError):
            conn.execute(plan, ("t2", "uid-1", "Other", "src", "couch-to-5k", now, now))
        conn.execute(
            "INSERT INTO training_plan_steps (id, uid, training_plan_id, position, repeats, "
            "created_at, updated_at) VALUES ('s1', 's1', 't1', 0, 3, ?, ?)",
            (now, now),
        )
        conn.execute(
            "INSERT INTO training_plan_attempts (id, uid, training_plan_id, user_id, status, "
            "started_at) VALUES ('a1', 'a1', 't1', 'u1', 'active', ?)",
            (now,),
        )
        conn.execute(
            "INSERT INTO training_plan_completions (id, uid, attempt_id, step_id, repeat, "
            "completed_at, created_at) VALUES ('c1', 'c1', 'a1', 's1', 1, ?, ?)",
            (now, now),
        )

    server_dir = Path(__file__).parent.parent
    cfg = Config(str(server_dir / "alembic.ini"))
    cfg.set_main_option("script_location", str(server_dir / "alembic"))
    command.downgrade(cfg, _PRIOR_REVISION)
    with sqlite3.connect(db_path) as conn:
        assert [r[0] for r in conn.execute("SELECT id FROM training_plans")] == ["p1"]
        for table in ("training_plan_steps", "training_plan_attempts", "training_plan_completions"):
            assert conn.execute(f"SELECT COUNT(*) FROM {table}").fetchone()[0] == 0  # noqa: S608
        columns = {r[1] for r in conn.execute("PRAGMA table_info(training_plans)")}
        assert "source_id" not in columns
        with pytest.raises(sqlite3.IntegrityError):
            conn.execute(
                "INSERT INTO training_plans (id, uid, user_id, name, created_at, updated_at) "
                "VALUES ('p4', 'uid-4', 'u1', 'C25K', ?, ?)",
                (now, now),
            )
    get_settings.cache_clear()
