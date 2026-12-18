"""API tests for saved split configs (issue #126) — see
docs/SPLIT-CONFIGS-PLAN.md §6 item 2. Model/repository/SplitPlanIn
validation tests live in test_split_configs_model.py; this file exercises
the real /api/v1/split-configs routes end to end.
"""

from datetime import UTC, datetime


def _other_user_headers(app_client, email: str = "other-configs@example.com") -> dict[str, str]:
    """Creates a second account and returns its bearer auth headers — mirrors
    the pattern in test_tags.py::_other_user_headers."""
    from app.auth.passwords import hash_password
    from app.db import get_session_factory
    from app.models.user import User
    from app.repositories.users import SqlAlchemyUserRepository

    with get_session_factory()() as session:
        now = datetime.now(UTC)
        other = User(
            email=email,
            password_hash=hash_password("other-password-123"),
            display_name="Other",
            is_admin=False,
            sessions_invalidated_at=now,
            created_at=now,
        )
        SqlAlchemyUserRepository(session).add(other)
        session.commit()

    login = app_client.post(
        "/api/v1/auth/login",
        json={"email": email, "password": "other-password-123", "device_name": "x"},
    )
    return {"Authorization": f"Bearer {login.json()['token']}"}


def _rolling_plan(**overrides: object) -> dict[str, object]:
    plan = {
        "split_type": "distance_km",
        "split_value": 1,
        "rolling_target_mps": 2.5,
        "custom_splits": [],
        "targets_as": "pace",
    }
    plan.update(overrides)
    return plan


def _custom_plan(**overrides: object) -> dict[str, object]:
    plan = {
        "split_type": "time_min",
        "split_value": 1,
        "rolling_target_mps": None,
        "custom_splits": [[90.0, 4.0], [60.0, 6.0], [90.0, None]],
        "targets_as": "speed",
    }
    plan.update(overrides)
    return plan


class TestListAndGet:
    def test_list_is_empty_initially(self, app_client, auth_headers):
        response = app_client.get("/api/v1/split-configs", headers=auth_headers)
        assert response.status_code == 200
        assert response.json() == {"configs": []}

    def test_list_and_get_after_create(self, app_client, auth_headers):
        create = app_client.post(
            "/api/v1/split-configs",
            headers=auth_headers,
            json={"name": "5k tempo", "plan": _rolling_plan()},
        )
        assert create.status_code == 200
        config_id = create.json()["id"]

        listed = app_client.get("/api/v1/split-configs", headers=auth_headers)
        assert listed.status_code == 200
        assert [c["name"] for c in listed.json()["configs"]] == ["5k tempo"]

        got = app_client.get(f"/api/v1/split-configs/{config_id}", headers=auth_headers)
        assert got.status_code == 200
        body = got.json()
        assert body["name"] == "5k tempo"
        assert body["plan"]["rolling_target_mps"] == 2.5
        assert body["plan"]["split_type"] == "distance_km"
        assert body["plan"]["split_value"] == 1
        assert "created_at" in body and "updated_at" in body

    def test_list_sorted_by_name(self, app_client, auth_headers):
        for name in ["Zebra", "Alpha", "Mid"]:
            app_client.post(
                "/api/v1/split-configs",
                headers=auth_headers,
                json={"name": name, "plan": _rolling_plan()},
            )
        listed = app_client.get("/api/v1/split-configs", headers=auth_headers)
        assert [c["name"] for c in listed.json()["configs"]] == ["Alpha", "Mid", "Zebra"]

    def test_get_missing_config_is_404(self, app_client, auth_headers):
        response = app_client.get(
            "/api/v1/split-configs/00000000-0000-0000-0000-000000000000", headers=auth_headers
        )
        assert response.status_code == 404

    def test_custom_plan_round_trips(self, app_client, auth_headers):
        create = app_client.post(
            "/api/v1/split-configs",
            headers=auth_headers,
            json={"name": "Intervals", "plan": _custom_plan()},
        )
        assert create.status_code == 200
        plan = create.json()["plan"]
        assert plan["custom_splits"] == [[90.0, 4.0], [60.0, 6.0], [90.0, None]]
        assert plan["targets_as"] == "speed"
        assert plan["rolling_target_mps"] is None


class TestAuth:
    def test_list_requires_auth(self, app_client):
        response = app_client.get("/api/v1/split-configs")
        assert response.status_code == 401

    def test_create_requires_auth(self, app_client):
        response = app_client.post(
            "/api/v1/split-configs", json={"name": "x", "plan": _rolling_plan()}
        )
        assert response.status_code == 401


class TestPerUserIsolation:
    def test_user_cannot_see_another_users_config(self, app_client, auth_headers):
        create = app_client.post(
            "/api/v1/split-configs",
            headers=auth_headers,
            json={"name": "Mine", "plan": _rolling_plan()},
        )
        config_id = create.json()["id"]

        other_headers = _other_user_headers(app_client)
        assert app_client.get("/api/v1/split-configs", headers=other_headers).json() == {
            "configs": []
        }
        assert (
            app_client.get(f"/api/v1/split-configs/{config_id}", headers=other_headers).status_code
            == 404
        )

    def test_user_cannot_edit_or_delete_another_users_config(self, app_client, auth_headers):
        create = app_client.post(
            "/api/v1/split-configs",
            headers=auth_headers,
            json={"name": "Mine", "plan": _rolling_plan()},
        )
        config_id = create.json()["id"]
        other_headers = _other_user_headers(app_client)

        patch = app_client.patch(
            f"/api/v1/split-configs/{config_id}", headers=other_headers, json={"name": "Hijacked"}
        )
        assert patch.status_code == 404

        delete = app_client.delete(f"/api/v1/split-configs/{config_id}", headers=other_headers)
        assert delete.status_code == 404

        # Confirm it's untouched from the owner's perspective.
        got = app_client.get(f"/api/v1/split-configs/{config_id}", headers=auth_headers)
        assert got.json()["name"] == "Mine"

    def test_same_name_allowed_across_different_users(self, app_client, auth_headers):
        create = app_client.post(
            "/api/v1/split-configs",
            headers=auth_headers,
            json={"name": "Same name", "plan": _rolling_plan()},
        )
        assert create.status_code == 200

        other_headers = _other_user_headers(app_client)
        create_other = app_client.post(
            "/api/v1/split-configs",
            headers=other_headers,
            json={"name": "Same name", "plan": _rolling_plan()},
        )
        assert create_other.status_code == 200


class TestNameCollision:
    def test_create_with_duplicate_name_is_409(self, app_client, auth_headers):
        app_client.post(
            "/api/v1/split-configs",
            headers=auth_headers,
            json={"name": "Dup", "plan": _rolling_plan()},
        )
        response = app_client.post(
            "/api/v1/split-configs",
            headers=auth_headers,
            json={"name": "Dup", "plan": _rolling_plan(rolling_target_mps=3.0)},
        )
        assert response.status_code == 409
        assert response.json()["error"]["code"] == "name_conflict"

    def test_create_with_overwrite_replaces_in_place(self, app_client, auth_headers):
        first = app_client.post(
            "/api/v1/split-configs",
            headers=auth_headers,
            json={"name": "Dup", "plan": _rolling_plan()},
        )
        first_id = first.json()["id"]

        response = app_client.post(
            "/api/v1/split-configs",
            headers=auth_headers,
            json={
                "name": "Dup",
                "plan": _rolling_plan(rolling_target_mps=3.5),
                "overwrite": True,
            },
        )
        assert response.status_code == 200
        body = response.json()
        assert body["id"] == first_id
        assert body["plan"]["rolling_target_mps"] == 3.5

        listed = app_client.get("/api/v1/split-configs", headers=auth_headers)
        assert len(listed.json()["configs"]) == 1

    def test_overwrite_with_no_existing_name_just_creates(self, app_client, auth_headers):
        response = app_client.post(
            "/api/v1/split-configs",
            headers=auth_headers,
            json={"name": "New", "plan": _rolling_plan(), "overwrite": True},
        )
        assert response.status_code == 200

    def test_patch_rename_into_collision_is_409(self, app_client, auth_headers):
        app_client.post(
            "/api/v1/split-configs",
            headers=auth_headers,
            json={"name": "First", "plan": _rolling_plan()},
        )
        second = app_client.post(
            "/api/v1/split-configs",
            headers=auth_headers,
            json={"name": "Second", "plan": _rolling_plan()},
        )
        second_id = second.json()["id"]

        response = app_client.patch(
            f"/api/v1/split-configs/{second_id}", headers=auth_headers, json={"name": "First"}
        )
        assert response.status_code == 409

    def test_patch_rename_to_own_current_name_is_a_noop_success(self, app_client, auth_headers):
        create = app_client.post(
            "/api/v1/split-configs",
            headers=auth_headers,
            json={"name": "Same", "plan": _rolling_plan()},
        )
        config_id = create.json()["id"]
        response = app_client.patch(
            f"/api/v1/split-configs/{config_id}", headers=auth_headers, json={"name": "Same"}
        )
        assert response.status_code == 200


class TestPatchAndDelete:
    def test_patch_updates_plan_only(self, app_client, auth_headers):
        create = app_client.post(
            "/api/v1/split-configs",
            headers=auth_headers,
            json={"name": "Edit me", "plan": _rolling_plan()},
        )
        config_id = create.json()["id"]

        response = app_client.patch(
            f"/api/v1/split-configs/{config_id}",
            headers=auth_headers,
            json={"plan": _custom_plan()},
        )
        assert response.status_code == 200
        body = response.json()
        assert body["name"] == "Edit me"
        assert body["plan"]["custom_splits"] == [[90.0, 4.0], [60.0, 6.0], [90.0, None]]

    def test_patch_updates_name_only(self, app_client, auth_headers):
        create = app_client.post(
            "/api/v1/split-configs",
            headers=auth_headers,
            json={"name": "Old name", "plan": _rolling_plan()},
        )
        config_id = create.json()["id"]

        response = app_client.patch(
            f"/api/v1/split-configs/{config_id}", headers=auth_headers, json={"name": "New name"}
        )
        assert response.status_code == 200
        body = response.json()
        assert body["name"] == "New name"
        assert body["plan"]["rolling_target_mps"] == 2.5

    def test_patch_missing_config_is_404(self, app_client, auth_headers):
        response = app_client.patch(
            "/api/v1/split-configs/00000000-0000-0000-0000-000000000000",
            headers=auth_headers,
            json={"name": "x"},
        )
        assert response.status_code == 404

    def test_patch_rejects_invalid_plan(self, app_client, auth_headers):
        create = app_client.post(
            "/api/v1/split-configs",
            headers=auth_headers,
            json={"name": "Valid", "plan": _rolling_plan()},
        )
        config_id = create.json()["id"]

        response = app_client.patch(
            f"/api/v1/split-configs/{config_id}",
            headers=auth_headers,
            json={"plan": _rolling_plan(split_value=0)},
        )
        assert response.status_code == 422

    def test_delete_removes_config(self, app_client, auth_headers):
        create = app_client.post(
            "/api/v1/split-configs",
            headers=auth_headers,
            json={"name": "Delete me", "plan": _rolling_plan()},
        )
        config_id = create.json()["id"]

        response = app_client.delete(f"/api/v1/split-configs/{config_id}", headers=auth_headers)
        assert response.status_code == 204

        got = app_client.get(f"/api/v1/split-configs/{config_id}", headers=auth_headers)
        assert got.status_code == 404

    def test_delete_missing_config_is_404(self, app_client, auth_headers):
        response = app_client.delete(
            "/api/v1/split-configs/00000000-0000-0000-0000-000000000000", headers=auth_headers
        )
        assert response.status_code == 404


class TestValidation:
    def test_create_rejects_invalid_plan(self, app_client, auth_headers):
        response = app_client.post(
            "/api/v1/split-configs",
            headers=auth_headers,
            json={"name": "Bad", "plan": _rolling_plan(split_value=-1)},
        )
        assert response.status_code == 422

    def test_create_rejects_blank_name(self, app_client, auth_headers):
        response = app_client.post(
            "/api/v1/split-configs",
            headers=auth_headers,
            json={"name": "   ", "plan": _rolling_plan()},
        )
        assert response.status_code == 422

    def test_create_rejects_both_rolling_and_custom(self, app_client, auth_headers):
        response = app_client.post(
            "/api/v1/split-configs",
            headers=auth_headers,
            json={
                "name": "Bad",
                "plan": _rolling_plan(custom_splits=[[400.0, None]]),
            },
        )
        assert response.status_code == 422

    def test_create_rejects_too_many_custom_splits(self, app_client, auth_headers):
        too_many = [[100.0, None] for _ in range(51)]
        response = app_client.post(
            "/api/v1/split-configs",
            headers=auth_headers,
            json={
                "name": "Bad",
                "plan": _rolling_plan(rolling_target_mps=None, custom_splits=too_many),
            },
        )
        assert response.status_code == 422

    # Unknown fields are ignored, not rejected, so a newer app can't be broken
    # by this server (docs/VERSIONING.md §5) — but they must never be stored.
    def test_create_ignores_unknown_fields_in_plan(self, app_client, auth_headers):
        plan = _rolling_plan()
        plan["unexpected"] = True
        response = app_client.post(
            "/api/v1/split-configs", headers=auth_headers, json={"name": "Extra", "plan": plan}
        )
        assert response.status_code == 200
        assert "unexpected" not in response.json()["plan"]

    def test_create_ignores_unknown_top_level_fields(self, app_client, auth_headers):
        response = app_client.post(
            "/api/v1/split-configs",
            headers=auth_headers,
            json={"name": "Extra", "plan": _rolling_plan(), "unexpected": True},
        )
        assert response.status_code == 200
        assert "unexpected" not in response.json()


def _layout_plan(**overrides: object) -> dict[str, object]:
    """Warm-up, 3 x [3:00 @ 10 km/h, 2:00 @ 7 km/h], cool-down (issue #233)."""
    work, rest = [180.0, 2.78], [120.0, 1.94]
    plan = _custom_plan(
        custom_splits=[[600.0, None], *([work, rest] * 3), [300.0, None]],
        layout=[
            {"split": [600.0, None]},
            {"repeat": 3, "splits": [work, rest]},
            {"split": [300.0, None]},
        ],
    )
    plan.update(overrides)
    return plan


class TestLayout:
    """Repeat-block layouts on saved configs (issue #233)."""

    def _create(self, app_client, auth_headers, plan):
        return app_client.post(
            "/api/v1/split-configs", headers=auth_headers, json={"name": "Reps", "plan": plan}
        )

    def test_layout_round_trips_and_is_stored(self, app_client, auth_headers):
        create = self._create(app_client, auth_headers, _layout_plan())
        assert create.status_code == 200
        layout = create.json()["plan"]["layout"]
        # pace/paces (issue #277, API level 11) are null without pace names,
        # and hr_target/hr_targets (issue #308, level 14) without HR targets.
        assert layout[1] == {
            "repeat": 3,
            "splits": [[180.0, 2.78], [120.0, 1.94]],
            "paces": None,
            "hr_targets": None,
        }
        assert layout[0] == {"split": [600.0, None], "pace": None, "hr_target": None}
        config_id = create.json()["id"]
        fetched = app_client.get(f"/api/v1/split-configs/{config_id}", headers=auth_headers)
        assert fetched.json()["plan"]["layout"] == layout
        assert len(fetched.json()["plan"]["custom_splits"]) == 8

    def test_config_without_layout_returns_null(self, app_client, auth_headers):
        create = self._create(app_client, auth_headers, _custom_plan())
        assert create.json()["plan"]["layout"] is None

    def test_layout_without_repeat_is_dropped(self, app_client, auth_headers):
        plan = _custom_plan(
            layout=[{"split": [90.0, 4.0]}, {"split": [60.0, 6.0]}, {"split": [90.0, None]}]
        )
        create = self._create(app_client, auth_headers, plan)
        assert create.status_code == 200
        assert create.json()["plan"]["layout"] is None
        from app.db import get_session_factory
        from app.models.split_config import SplitConfig

        with get_session_factory()() as session:
            stored = session.get(SplitConfig, create.json()["id"])
            assert stored is not None
            assert "layout" not in stored.plan

    def test_layout_not_matching_custom_splits_is_422(self, app_client, auth_headers):
        plan = _layout_plan(
            layout=[{"split": [600.0, None]}, {"repeat": 2, "splits": [[180.0, 2.78]]}]
        )
        assert self._create(app_client, auth_headers, plan).status_code == 422

    def test_layout_with_same_length_but_different_splits_is_422(self, app_client, auth_headers):
        plan = _layout_plan()
        plan["layout"][1]["splits"][0] = [181.0, 2.78]  # type: ignore[index]
        assert self._create(app_client, auth_headers, plan).status_code == 422

    def test_huge_repeat_count_is_422(self, app_client, auth_headers):
        plan = _layout_plan(layout=[{"repeat": 10**9, "splits": [[180.0, 2.78]]}])
        assert self._create(app_client, auth_headers, plan).status_code == 422

    def test_zero_repeat_or_empty_block_is_422(self, app_client, auth_headers):
        for bad in (
            [{"repeat": 0, "splits": [[90.0, 4.0]]}],
            [{"repeat": 2, "splits": []}],
        ):
            response = self._create(app_client, auth_headers, _custom_plan(layout=bad))
            assert response.status_code == 422

    def test_layout_on_rolling_plan_is_422(self, app_client, auth_headers):
        plan = _rolling_plan(layout=[{"repeat": 2, "splits": [[1000.0, None]]}])
        assert self._create(app_client, auth_headers, plan).status_code == 422

    def test_patch_replaces_layout(self, app_client, auth_headers):
        config_id = self._create(app_client, auth_headers, _layout_plan()).json()["id"]
        patched = app_client.patch(
            f"/api/v1/split-configs/{config_id}",
            headers=auth_headers,
            json={"plan": _custom_plan()},
        )
        assert patched.status_code == 200
        assert patched.json()["plan"]["layout"] is None

    def test_old_app_payload_without_layout_still_accepted(self, app_client, auth_headers):
        # A level-0..2 app never sends layout; the flat list alone still saves.
        plan = _layout_plan()
        del plan["layout"]
        assert self._create(app_client, auth_headers, plan).status_code == 200


class TestRateLimiting:
    """Run plan changes are rate limited (code review, 2026-09-22). Issue
    #330: they used the 5/min per-IP register/password budget, so deleting
    ~6 plans in a row failed. They now have their own per-user 60/min one."""

    @staticmethod
    def _add_configs(count: int) -> list[str]:
        from app.db import get_session_factory
        from app.models.split_config import SplitConfig
        from app.repositories.split_configs import SqlAlchemySplitConfigRepository
        from app.repositories.users import SqlAlchemyUserRepository

        with get_session_factory()() as session:
            user = SqlAlchemyUserRepository(session).get_by_email("admin@example.com")
            assert user is not None
            repo = SqlAlchemySplitConfigRepository(session)
            now = datetime.now(UTC)
            config_ids = []
            for i in range(count):
                config = SplitConfig(
                    user_id=user.id,
                    name=f"Config {i}",
                    plan=_rolling_plan(),
                    created_at=now,
                    updated_at=now,
                )
                repo.add(config)
                session.flush()
                config_ids.append(config.id)
            session.commit()
            return config_ids

    def test_deleting_many_in_a_row_is_not_rate_limited(self, app_client, auth_headers):
        from app.auth.rate_limit import account_action_rate_limiter

        config_ids = self._add_configs(12)
        while account_action_rate_limiter.allow("ip:testclient"):
            pass

        for config_id in config_ids:
            response = app_client.delete(f"/api/v1/split-configs/{config_id}", headers=auth_headers)
            assert response.status_code == 204

    def test_delete_is_rate_limited_once_the_user_budget_is_spent(self, app_client, auth_headers):
        from app.auth.rate_limit import run_plan_rate_limiter

        config_ids = self._add_configs(2)
        response = app_client.delete(f"/api/v1/split-configs/{config_ids[0]}", headers=auth_headers)
        assert response.status_code == 204
        user_keys = [k for k in run_plan_rate_limiter._events if k.startswith("user:")]
        assert len(user_keys) == 1
        while run_plan_rate_limiter.allow(user_keys[0]):
            pass

        response = app_client.delete(f"/api/v1/split-configs/{config_ids[1]}", headers=auth_headers)
        assert response.status_code == 429
        assert response.json()["error"]["code"] == "rate_limited"
