"""Route-level tests for app/web/split_configs.py (issue #126) — see
docs/SPLIT-CONFIGS-PLAN.md §6 item 3. Manually verified end-to-end against a
real running dev server before writing these (curl session: create/edit/
delete, name-collision + overwrite, invalid-plan rendering, CSRF, signed-out
redirect — all behaved as intended); this file locks that behaviour in.
"""

import re
from typing import ClassVar

HTMX_HEADERS = {"X-Requested-With": "htmx"}

_EDIT_LINK_RE = re.compile(r"/split-configs/([0-9a-f-]{36})/edit")


def _edit_ids(list_html: str) -> list[str]:
    return _EDIT_LINK_RE.findall(list_html)


def _admin_user_id(email: str = "admin@example.com") -> str:
    from app.db import get_session_factory
    from app.repositories.users import SqlAlchemyUserRepository

    with get_session_factory()() as session:
        user = SqlAlchemyUserRepository(session).get_by_email(email)
        assert user is not None
        return user.id


def _login_cookie_client(
    app_client, email: str = "admin@example.com", password: str = "admin-password-123"
):
    response = app_client.post(
        "/login", headers=HTMX_HEADERS, data={"email": email, "password": password}
    )
    assert response.status_code == 200
    return app_client


def _create(client, **fields):
    payload = {
        "config_id": "",
        "name": "5k tempo",
        "split_type": "distance_km",
        "split_value": "1",
        "targets_as": "pace",
        "plan_kind": "rolling",
        "rolling_target": "5:00",
    }
    payload.update(fields)
    return client.post("/split-configs", headers=HTMX_HEADERS, data=payload)


class TestSignedOut:
    def test_list_redirects_to_login(self, app_client):
        response = app_client.get("/split-configs", follow_redirects=False)
        assert response.status_code == 303
        assert response.headers["location"] == "/login"

    def test_new_form_redirects_to_login(self, app_client):
        response = app_client.get("/split-configs/new", follow_redirects=False)
        assert response.status_code == 303


class TestCsrf:
    def test_create_without_htmx_header_is_rejected(self, app_client, auth_headers):
        client = _login_cookie_client(app_client)
        response = client.post(
            "/split-configs",
            data={
                "config_id": "",
                "name": "x",
                "split_type": "distance_km",
                "split_value": "1",
                "targets_as": "pace",
                "plan_kind": "rolling",
                "rolling_target": "",
            },
        )
        assert response.status_code == 403

    def test_delete_without_htmx_header_is_rejected(self, app_client, auth_headers):
        client = _login_cookie_client(app_client)
        response = client.delete("/split-configs/some-id")
        assert response.status_code == 403


class TestListAndRender:
    def test_empty_list_renders(self, app_client, auth_headers):
        client = _login_cookie_client(app_client)
        response = client.get("/split-configs")
        assert response.status_code == 200
        assert "No run plans yet" in response.text

    def test_new_form_renders(self, app_client, auth_headers):
        client = _login_cookie_client(app_client)
        response = client.get("/split-configs/new")
        assert response.status_code == 200
        assert 'id="split-config-form"' in response.text


class TestCreateRollingPlan:
    def test_create_with_target_shows_summary_in_list(self, app_client, auth_headers):
        client = _login_cookie_client(app_client)
        response = _create(client)
        assert response.status_code == 200
        assert response.headers["hx-redirect"] == "/split-configs"

        listed = client.get("/split-configs")
        assert "5k tempo" in listed.text
        assert "Rolling, every 1 km @ 5:00 /km" in listed.text

    def test_create_without_target(self, app_client, auth_headers):
        client = _login_cookie_client(app_client)
        response = _create(client, name="Easy run", rolling_target="")
        assert response.status_code == 200
        listed = client.get("/split-configs")
        assert "Rolling, every 1 km" in listed.text

    def test_create_speed_target(self, app_client, auth_headers):
        client = _login_cookie_client(app_client)
        response = _create(client, name="Speed target", targets_as="speed", rolling_target="12.0")
        assert response.status_code == 200
        listed = client.get("/split-configs")
        assert "12.0 km/h" in listed.text


class TestValidationErrors:
    def test_invalid_split_value_shows_error(self, app_client, auth_headers):
        client = _login_cookie_client(app_client)
        response = _create(client, split_value="0")
        assert response.status_code == 400
        assert "error-banner" in response.text

    def test_invalid_pace_format_shows_error(self, app_client, auth_headers):
        client = _login_cookie_client(app_client)
        response = _create(client, rolling_target="not-a-pace")
        assert response.status_code == 400
        assert "Enter a pace as mm:ss" in response.text

    def test_blank_name_shows_error(self, app_client, auth_headers):
        client = _login_cookie_client(app_client)
        response = _create(client, name="   ")
        assert response.status_code == 400

    def test_empty_custom_plan_shows_error(self, app_client, auth_headers):
        client = _login_cookie_client(app_client)
        response = _create(
            client,
            name="Empty custom",
            plan_kind="custom",
            rolling_target="",
        )
        assert response.status_code == 400
        assert "Add at least one custom split" in response.text


class TestCustomPlan:
    def test_create_custom_plan_round_trips_through_edit(self, app_client, auth_headers):
        client = _login_cookie_client(app_client)
        response = client.post(
            "/split-configs",
            headers=HTMX_HEADERS,
            data={
                "config_id": "",
                "name": "Intervals",
                "split_type": "time_min",
                "split_value": "1",
                "targets_as": "speed",
                "plan_kind": "custom",
                "rolling_target": "",
                "split_size": ["1:30", "1:00", "1:30"],
                "split_target": ["8.0", "6.0", ""],
            },
        )
        assert response.status_code == 200

        listed = client.get("/split-configs")
        assert "Custom, 3 splits" in listed.text

        config_id = _edit_ids(listed.text)[0]
        edit_page = client.get(f"/split-configs/{config_id}/edit")
        assert edit_page.status_code == 200
        assert 'value="1:30"' in edit_page.text
        assert 'value="8"' in edit_page.text
        assert 'value="1:00"' in edit_page.text
        assert 'value="6"' in edit_page.text
        assert 'name="plan_kind" value="custom" checked' in edit_page.text

    def test_add_custom_row_endpoint_appends_a_blank_row(self, app_client, auth_headers):
        client = _login_cookie_client(app_client)
        response = client.post(
            "/split-configs/custom-rows",
            headers=HTMX_HEADERS,
            data={
                "config_id": "",
                "name": "x",
                "split_type": "time_min",
                "split_value": "1",
                "targets_as": "pace",
                "plan_kind": "custom",
                "rolling_target": "",
                "split_size": ["1:30"],
                "split_target": ["5:00"],
                "row_action": "add",
            },
        )
        assert response.status_code == 200
        assert response.text.count('name="split_size"') == 2

    def test_remove_custom_row_endpoint_removes_the_named_row(self, app_client, auth_headers):
        client = _login_cookie_client(app_client)
        response = client.post(
            "/split-configs/custom-rows",
            headers=HTMX_HEADERS,
            data={
                "config_id": "",
                "name": "x",
                "split_type": "time_min",
                "split_value": "1",
                "targets_as": "pace",
                "plan_kind": "custom",
                "rolling_target": "",
                "split_size": ["1:30", "1:00"],
                "split_target": ["5:00", "4:00"],
                "remove_row": "0",
            },
        )
        assert response.status_code == 200
        assert response.text.count('name="split_size"') == 1
        assert 'value="1:00"' in response.text


class TestNameCollision:
    def test_create_duplicate_name_is_409_with_replace_button(self, app_client, auth_headers):
        client = _login_cookie_client(app_client)
        _create(client)
        response = _create(client, split_value="2")
        assert response.status_code == 409
        assert "already exists" in response.text
        assert "Replace it" in response.text

    def test_overwrite_replaces_existing_config(self, app_client, auth_headers):
        client = _login_cookie_client(app_client)
        _create(client)
        response = _create(client, split_value="3", rolling_target="", overwrite="true")
        assert response.status_code == 200

        listed = client.get("/split-configs")
        # "5k tempo" legitimately appears twice per row (the visible cell and
        # the delete button's hx-confirm text) — one *row* is what matters.
        assert listed.text.count("<td>5k tempo</td>") == 1
        assert "every 3 km" in listed.text

    def test_rename_into_collision_is_409(self, app_client, auth_headers):
        client = _login_cookie_client(app_client)
        _create(client, name="First")
        _create(client, name="Second")

        listed = client.get("/split-configs")
        ids = _edit_ids(listed.text)
        # Find Second's id by loading each edit page.
        second_id = None
        for config_id in ids:
            edit_page = client.get(f"/split-configs/{config_id}/edit")
            if 'value="Second"' in edit_page.text:
                second_id = config_id
                break
        assert second_id is not None

        response = client.post(
            "/split-configs",
            headers=HTMX_HEADERS,
            data={
                "config_id": second_id,
                "name": "First",
                "split_type": "distance_km",
                "split_value": "1",
                "targets_as": "pace",
                "plan_kind": "rolling",
                "rolling_target": "",
            },
        )
        assert response.status_code == 409


class TestDelete:
    def test_delete_removes_config_from_list(self, app_client, auth_headers):
        client = _login_cookie_client(app_client)
        _create(client)
        listed = client.get("/split-configs")
        config_id = _edit_ids(listed.text)[0]

        response = client.delete(f"/split-configs/{config_id}", headers=HTMX_HEADERS)
        assert response.status_code == 200
        assert "5k tempo" not in response.text

    def test_delete_missing_config_is_a_noop_200(self, app_client, auth_headers):
        client = _login_cookie_client(app_client)
        response = client.delete(
            "/split-configs/00000000-0000-0000-0000-000000000000", headers=HTMX_HEADERS
        )
        assert response.status_code == 200


class TestPerUserIsolation:
    def test_other_user_does_not_see_configs_in_list(self, app_client, auth_headers):
        client = _login_cookie_client(app_client)
        _create(client)

        from datetime import UTC, datetime

        from app.auth.passwords import hash_password
        from app.db import get_session_factory
        from app.models.user import User
        from app.repositories.users import SqlAlchemyUserRepository

        with get_session_factory()() as session:
            now = datetime.now(UTC)
            other = User(
                email="other-web@example.com",
                password_hash=hash_password("other-password-123"),
                display_name="Other",
                is_admin=False,
                sessions_invalidated_at=now,
                created_at=now,
            )
            SqlAlchemyUserRepository(session).add(other)
            session.commit()

        other_client = _login_cookie_client(
            app_client, "other-web@example.com", "other-password-123"
        )
        listed = other_client.get("/split-configs")
        assert "5k tempo" not in listed.text
        assert "No run plans yet" in listed.text

    def test_other_user_cannot_duplicate_a_config(self, app_client, auth_headers):
        client = _login_cookie_client(app_client)
        _create(client)
        config_id = _edit_ids(client.get("/split-configs").text)[0]

        from datetime import UTC, datetime

        from app.auth.passwords import hash_password
        from app.db import get_session_factory
        from app.models.user import User
        from app.repositories.users import SqlAlchemyUserRepository

        with get_session_factory()() as session:
            now = datetime.now(UTC)
            SqlAlchemyUserRepository(session).add(
                User(
                    email="other-dup@example.com",
                    password_hash=hash_password("other-password-123"),
                    display_name="Other",
                    is_admin=False,
                    sessions_invalidated_at=now,
                    created_at=now,
                )
            )
            session.commit()

        other_client = _login_cookie_client(
            app_client, "other-dup@example.com", "other-password-123"
        )
        response = other_client.get(f"/split-configs/{config_id}/duplicate")
        assert response.status_code == 404
        assert "5k tempo" not in response.text


class TestDuplicate:
    """Issue #231: Duplicate opens the editor pre-filled as a new config."""

    def _custom(self, client, name="Intervals"):
        return client.post(
            "/split-configs",
            headers=HTMX_HEADERS,
            data={
                "config_id": "",
                "name": name,
                "split_type": "time_min",
                "split_value": "1",
                "targets_as": "speed",
                "plan_kind": "custom",
                "rolling_target": "",
                "split_size": ["5:00", "33:00", "5:00"],
                "split_target": ["6.0", "8.0", "6.0"],
            },
        )

    def test_list_has_duplicate_link(self, app_client, auth_headers):
        client = _login_cookie_client(app_client)
        _create(client)
        listed = client.get("/split-configs")
        config_id = _edit_ids(listed.text)[0]
        assert f'href="/split-configs/{config_id}/duplicate"' in listed.text

    def test_duplicate_prefills_plan_as_a_new_config(self, app_client, auth_headers):
        client = _login_cookie_client(app_client)
        self._custom(client)
        config_id = _edit_ids(client.get("/split-configs").text)[0]

        page = client.get(f"/split-configs/{config_id}/duplicate")
        assert page.status_code == 200
        assert "New run plan" in page.text
        assert 'name="config_id" value=""' in page.text
        assert 'value="Intervals (copy)"' in page.text
        assert 'value="33:00"' in page.text
        assert 'value="8"' in page.text
        assert 'name="plan_kind" value="custom" checked' in page.text

    def test_viewing_duplicate_saves_nothing(self, app_client, auth_headers):
        client = _login_cookie_client(app_client)
        _create(client)
        config_id = _edit_ids(client.get("/split-configs").text)[0]
        client.get(f"/split-configs/{config_id}/duplicate")
        assert len(_edit_ids(client.get("/split-configs").text)) == 1

    def test_saving_the_copy_keeps_the_original(self, app_client, auth_headers):
        client = _login_cookie_client(app_client)
        _create(client)
        response = _create(client, name="5k tempo (copy)", rolling_target="4:45")
        assert response.status_code == 200
        listed = client.get("/split-configs").text
        assert "<td>5k tempo</td>" in listed
        assert "<td>5k tempo (copy)</td>" in listed

    def test_copy_name_skips_taken_names(self, app_client, auth_headers):
        client = _login_cookie_client(app_client)
        _create(client)
        _create(client, name="5k tempo (copy)")
        listed = client.get("/split-configs").text
        original_id = next(
            i
            for i in _edit_ids(listed)
            if 'value="5k tempo"' in client.get(f"/split-configs/{i}/edit").text
        )
        page = client.get(f"/split-configs/{original_id}/duplicate")
        assert 'value="5k tempo (copy 2)"' in page.text

    def test_copy_name_fits_the_length_limit(self):
        from app.split_library.library import copy_name
        from app.validation import SPLIT_CONFIG_NAME_MAX_LENGTH

        name = "x" * SPLIT_CONFIG_NAME_MAX_LENGTH
        assert copy_name(name, set()) == name
        copy = copy_name(name, {name})
        assert len(copy) == SPLIT_CONFIG_NAME_MAX_LENGTH
        assert copy.endswith(" (copy)")
        assert copy_name(name, {name, copy}).endswith(" (copy 2)")

    def test_unknown_config_is_404(self, app_client, auth_headers):
        client = _login_cookie_client(app_client)
        response = client.get("/split-configs/00000000-0000-0000-0000-000000000000/duplicate")
        assert response.status_code == 404

    def test_signed_out_redirects_to_login(self, app_client):
        response = app_client.get(
            "/split-configs/00000000-0000-0000-0000-000000000000/duplicate",
            follow_redirects=False,
        )
        assert response.status_code == 303


class TestRateLimiting:
    """A code-review finding (2026-09-22): the whole web split_configs.py
    module had no rate limiting on any mutating route at all, despite
    docs/SPLIT-CONFIGS-PLAN.md §3 saying POST/PATCH/DELETE should all be
    covered (mirrored from the API router, which did have it on create/
    patch). Fixed — these lock the fix in for both create and delete.

    Issue #330: that limit was the 5/min per-IP register/password budget, so
    deleting ~6 plans in a row blanked the list (an empty 429 swapped in).
    Run plan actions now have their own per-user 60/min budget, and a
    rate-limited list action keeps the list on screen with a notice."""

    @staticmethod
    def _exhaust_run_plan_limit() -> None:
        from app.auth.rate_limit import run_plan_rate_limiter

        user_id = _admin_user_id()
        while run_plan_rate_limiter.allow(f"user:{user_id}"):
            pass

    @staticmethod
    def _add_configs(count: int) -> list[str]:
        from datetime import UTC, datetime

        from app.db import get_session_factory
        from app.models.split_config import SplitConfig
        from app.repositories.split_configs import SqlAlchemySplitConfigRepository

        with get_session_factory()() as session:
            repo = SqlAlchemySplitConfigRepository(session)
            now = datetime.now(UTC)
            config_ids = []
            for i in range(count):
                config = SplitConfig(
                    user_id=_admin_user_id(),
                    name=f"Config {i}",
                    plan={
                        "split_type": "distance_km",
                        "split_value": 1,
                        "rolling_target_mps": None,
                        "custom_splits": [],
                        "targets_as": "pace",
                    },
                    created_at=now,
                    updated_at=now,
                )
                repo.add(config)
                session.flush()
                config_ids.append(config.id)
            session.commit()
        return config_ids

    def test_create_rate_limited_after_repeated_attempts(self, app_client, auth_headers):
        client = _login_cookie_client(app_client)
        for i in range(5):
            response = _create(client, name=f"Config {i}")
            assert response.status_code == 200

        self._exhaust_run_plan_limit()
        response = _create(client, name="One more")
        assert response.status_code == 429
        assert "Too many changes" in response.text

    def test_deleting_many_in_a_row_is_not_rate_limited(self, app_client, auth_headers):
        """Issue #330: tidying a list must stay well inside the budget, and
        isn't affected by the per-IP register/password limit."""
        from app.auth.rate_limit import account_action_rate_limiter

        client = _login_cookie_client(app_client)
        config_ids = self._add_configs(12)
        while account_action_rate_limiter.allow("ip:testclient"):
            pass

        for i, config_id in enumerate(config_ids):
            response = client.delete(f"/split-configs/{config_id}", headers=HTMX_HEADERS)
            assert response.status_code == 200
            assert f"Config {i}<" not in response.text
            if i + 1 < len(config_ids):
                assert f"Config {i + 1}" in response.text

    def test_rate_limited_delete_keeps_the_list_with_a_notice(self, app_client, auth_headers):
        client = _login_cookie_client(app_client)
        config_ids = self._add_configs(2)
        self._exhaust_run_plan_limit()

        response = client.delete(f"/split-configs/{config_ids[0]}", headers=HTMX_HEADERS)
        assert response.status_code == 429
        assert 'data-testid="list-notice"' in response.text
        assert "Config 0" in response.text and "Config 1" in response.text

    def test_rate_limit_is_per_user(self, app_client, auth_headers):
        client = _login_cookie_client(app_client)
        config_ids = self._add_configs(1)
        from app.auth.rate_limit import run_plan_rate_limiter

        while run_plan_rate_limiter.allow("user:someone-else"):
            pass
        response = client.delete(f"/split-configs/{config_ids[0]}", headers=HTMX_HEADERS)
        assert response.status_code == 200


class TestPreview:
    """Issue #134: per-split estimates and plan totals on the editor."""

    def _preview(self, client, **fields):
        payload = {
            "split_type": "distance_km",
            "split_value": "1",
            "targets_as": "pace",
            "plan_kind": "custom",
            "rolling_target": "",
        }
        payload.update(fields)
        return client.post("/split-configs/preview", headers=HTMX_HEADERS, data=payload)

    def test_requires_htmx_header(self, app_client, auth_headers):
        client = _login_cookie_client(app_client)
        response = client.post("/split-configs/preview", data={"plan_kind": "rolling"})
        assert response.status_code == 403

    def test_rolling_distance_shows_time_per_split(self, app_client, auth_headers):
        client = _login_cookie_client(app_client)
        response = self._preview(client, plan_kind="rolling", rolling_target="5:00")
        assert response.status_code == 200
        assert "At target: 5:00 per split" in response.text

    def test_rolling_without_target_shows_nothing(self, app_client, auth_headers):
        client = _login_cookie_client(app_client)
        response = self._preview(client, plan_kind="rolling")
        assert "At target" not in response.text

    def test_rolling_time_shows_distance_per_split(self, app_client, auth_headers):
        client = _login_cookie_client(app_client)
        # 5 min at 12 km/h = 1 km.
        response = self._preview(
            client,
            plan_kind="rolling",
            split_type="time_min",
            split_value="5",
            targets_as="speed",
            rolling_target="12",
        )
        assert "At target: 1 km per split" in response.text

    def test_custom_distance_sums_time_and_distance(self, app_client, auth_headers):
        client = _login_cookie_client(app_client)
        response = self._preview(client, split_size=["1", "2"], split_target=["5:00", "5:30"])
        assert "<td>5:00</td>" in response.text
        assert "<td>11:00</td>" in response.text
        assert "Distance: 3 km" in response.text
        assert "Time: 16:00" in response.text

    def test_custom_missing_target_blanks_derived_total(self, app_client, auth_headers):
        client = _login_cookie_client(app_client)
        response = self._preview(client, split_size=["1", "0.4"], split_target=["5:00", ""])
        assert "Distance: 1.4 km" in response.text
        assert "Time: —" in response.text
        assert "1 split without a target" in response.text

    def test_custom_time_plan_sums_distance(self, app_client, auth_headers):
        client = _login_cookie_client(app_client)
        # 1:30 and 0:30 at 12 km/h (200 m/min) = 300 m + 100 m.
        response = self._preview(
            client,
            split_type="time_min",
            targets_as="speed",
            split_size=["1:30", "0:30"],
            split_target=["12", "12"],
        )
        assert "<td>300 m</td>" in response.text
        assert "Distance: 400 m" in response.text
        assert "Time: 2:00" in response.text

    def test_invalid_value_suppresses_totals(self, app_client, auth_headers):
        client = _login_cookie_client(app_client)
        response = self._preview(client, split_size=["1", "abc"], split_target=["5:00", ""])
        assert response.status_code == 200
        assert "Totals appear once every size and target is valid" in response.text

    def test_edit_page_renders_preview_for_saved_custom_plan(self, app_client, auth_headers):
        client = _login_cookie_client(app_client)
        _create(
            client,
            plan_kind="custom",
            rolling_target="",
            split_size=["1", "1"],
            split_target=["5:00", "4:30"],
        )
        config_id = _edit_ids(client.get("/split-configs").text)[0]
        page = client.get(f"/split-configs/{config_id}/edit").text
        assert 'id="split-config-preview"' in page
        assert "Distance: 2 km" in page
        assert "Time: 9:30" in page


class TestFormRefresh:
    """Issue #134 follow-ups found on the live form: a Unit/Targets-as/
    plan-kind change must not add a row, and must convert typed targets."""

    def _refresh(self, client, **fields):
        payload = {
            "config_id": "",
            "name": "x",
            "split_type": "distance_km",
            "split_value": "1",
            "targets_as": "pace",
            "plan_kind": "custom",
            "rolling_target": "",
            "prev_targets_as": "pace",
            "prev_split_type": "distance_km",
            "split_size": ["1"],
            "split_target": ["5:00"],
        }
        payload.update(fields)
        return client.post("/split-configs/custom-rows", headers=HTMX_HEADERS, data=payload)

    def test_settings_change_does_not_add_a_row(self, app_client, auth_headers):
        client = _login_cookie_client(app_client)
        response = self._refresh(client, split_type="distance_mi")
        assert response.text.count('name="split_size"') == 1

    def test_pace_to_speed_converts_targets_and_keeps_totals(self, app_client, auth_headers):
        client = _login_cookie_client(app_client)
        response = self._refresh(client, targets_as="speed")
        assert 'name="split_target" value="12"' in response.text
        assert "Time: 5:00" in response.text

    def test_speed_to_pace_converts_rolling_target(self, app_client, auth_headers):
        client = _login_cookie_client(app_client)
        response = self._refresh(
            client, plan_kind="rolling", prev_targets_as="speed", rolling_target="12"
        )
        assert 'name="rolling_target" value="5:00"' in response.text

    def test_km_to_mi_pace_keeps_the_same_speed(self, app_client, auth_headers):
        client = _login_cookie_client(app_client)
        # 5:00 /km = 3.333 m/s = 8:03 /mi.
        response = self._refresh(client, split_type="distance_mi")
        assert 'name="split_target" value="8:03"' in response.text

    def test_unparseable_target_is_left_as_typed(self, app_client, auth_headers):
        client = _login_cookie_client(app_client)
        response = self._refresh(client, targets_as="speed", split_target=["abc"])
        assert 'name="split_target" value="abc"' in response.text

    def test_bare_number_pace_means_whole_minutes(self, app_client, auth_headers):
        client = _login_cookie_client(app_client)
        response = client.post(
            "/split-configs/preview",
            headers=HTMX_HEADERS,
            data={
                "split_type": "distance_km",
                "targets_as": "pace",
                "plan_kind": "custom",
                "split_size": ["2"],
                "split_target": ["5"],
            },
        )
        assert "Time: 10:00" in response.text

    def test_minutes_to_km_converts_sizes_through_targets(self, app_client, auth_headers):
        client = _login_cookie_client(app_client)
        # The screenshot case: 5:00 @ 6 km/h = 0.5 km; 1:30 @ 8 km/h = 0.2 km.
        response = self._refresh(
            client,
            prev_split_type="time_min",
            prev_targets_as="speed",
            targets_as="speed",
            split_size=["5:00", "1:30"],
            split_target=["6", "8"],
        )
        assert 'name="split_size" value="0.5"' in response.text
        assert 'name="split_size" value="0.2"' in response.text
        assert "Distance: 700 m" in response.text

    def test_km_to_minutes_converts_sizes_through_targets(self, app_client, auth_headers):
        client = _login_cookie_client(app_client)
        # 1 km @ 5:00 /km = 5:00.
        response = self._refresh(client, split_type="time_min")
        assert 'name="split_size" value="5:00"' in response.text
        assert "Time: 5:00" in response.text

    def test_time_distance_switch_blanks_untargeted_sizes(self, app_client, auth_headers):
        client = _login_cookie_client(app_client)
        response = self._refresh(
            client,
            split_type="time_min",
            split_size=["1", "2"],
            split_target=["5:00", ""],
        )
        assert 'name="split_size" value="5:00"' in response.text
        assert 'name="split_size" value=""' in response.text

    def test_km_to_mi_keeps_the_typed_size(self, app_client, auth_headers):
        client = _login_cookie_client(app_client)
        response = self._refresh(client, split_type="distance_mi", split_size=["1.5"])
        assert 'name="split_size" value="1.5"' in response.text

    def test_minutes_to_km_keeps_metre_precision_for_a_round_trip(self, app_client, auth_headers):
        client = _login_cookie_client(app_client)
        # 1:30 @ 7 km/h = 0.175 km; 2-decimal rounding would give 0.18 and
        # convert back as 1:33.
        to_km = self._refresh(
            client,
            prev_split_type="time_min",
            prev_targets_as="speed",
            targets_as="speed",
            split_size=["1:30"],
            split_target=["7"],
        )
        assert 'name="split_size" value="0.175"' in to_km.text
        back = self._refresh(
            client,
            prev_split_type="distance_km",
            split_type="time_min",
            prev_targets_as="speed",
            targets_as="speed",
            split_size=["0.175"],
            split_target=["7"],
        )
        assert 'name="split_size" value="1:30"' in back.text


class TestRepeatBlocks:
    """Issue #233: repeat blocks in the web editor, saved as a layout."""

    # Warm-up, 3 x [3:00 @ 10 km/h, 2:00 @ 7 km/h], cool-down.
    _FORM: ClassVar[dict[str, object]] = {
        "config_id": "",
        "name": "Reps",
        "split_type": "time_min",
        "split_value": "1",
        "targets_as": "speed",
        "plan_kind": "custom",
        "rolling_target": "",
        "prev_targets_as": "speed",
        "prev_split_type": "time_min",
        "split_size": ["10:00", "3:00", "2:00", "5:00"],
        "split_target": ["", "10", "7", ""],
        "entry_kind": ["split", "repeat", "split"],
        "entry_repeat": ["", "3", ""],
        "entry_rows": ["1", "2", "1"],
    }

    def _post(self, client, path, **fields):
        payload = {**self._FORM, **fields}
        return client.post(path, headers=HTMX_HEADERS, data=payload)

    def _stored_plan(self):
        from app.db import get_session_factory
        from app.models.split_config import SplitConfig

        with get_session_factory()() as session:
            return session.query(SplitConfig).one().plan

    def test_add_repeat_appends_a_two_row_block(self, app_client, auth_headers):
        client = _login_cookie_client(app_client)
        response = self._post(
            client,
            "/split-configs/custom-rows",
            split_size=["1:00"],
            split_target=[""],
            entry_kind=["split"],
            entry_repeat=[""],
            entry_rows=["1"],
            row_action="add_repeat",
        )
        assert response.status_code == 200
        assert response.text.count('name="split_size"') == 3
        assert 'name="entry_kind" value="repeat"' in response.text
        assert 'name="entry_repeat"' in response.text
        assert "(splits #2–#5)" in response.text  # noqa: RUF001
        assert "5 of 50 splits after repeats" in response.text

    def test_save_stores_layout_and_expanded_splits(self, app_client, auth_headers):
        client = _login_cookie_client(app_client)
        response = self._post(client, "/split-configs")
        assert response.status_code == 200
        plan = self._stored_plan()
        assert len(plan["custom_splits"]) == 8
        assert plan["custom_splits"][1:3] == [[180.0, 10 / 3.6], [120.0, 7 / 3.6]] * 1
        assert plan["layout"][1]["repeat"] == 3
        assert plan["layout"][0] == {"split": [600.0, None]}

        listed = client.get("/split-configs")
        assert "Custom, 8 splits" in listed.text
        config_id = _edit_ids(listed.text)[0]
        page = client.get(f"/split-configs/{config_id}/edit").text
        assert 'name="entry_repeat"' in page
        assert 'value="3"' in page
        assert "(splits #2–#7)" in page  # noqa: RUF001
        # Cool-down is numbered after the expanded block.
        assert "#8" in page
        assert page.count('name="split_size"') == 4

    def test_duplicate_keeps_the_blocks(self, app_client, auth_headers):
        client = _login_cookie_client(app_client)
        self._post(client, "/split-configs")
        config_id = _edit_ids(client.get("/split-configs").text)[0]
        page = client.get(f"/split-configs/{config_id}/duplicate").text
        assert 'name="entry_kind" value="repeat"' in page

    def test_plan_of_single_splits_stores_no_layout(self, app_client, auth_headers):
        client = _login_cookie_client(app_client)
        self._post(
            client,
            "/split-configs",
            entry_kind=["split", "split", "split", "split"],
            entry_repeat=["", "", "", ""],
            entry_rows=["1", "1", "1", "1"],
        )
        assert "layout" not in self._stored_plan()

    def test_add_to_block_and_remove_rows(self, app_client, auth_headers):
        client = _login_cookie_client(app_client)
        added = self._post(client, "/split-configs/custom-rows", add_to_block="1")
        assert added.text.count('name="split_size"') == 5
        assert 'name="entry_rows" value="3"' in added.text

        # Flat row 1 is the block's first row.
        removed = self._post(client, "/split-configs/custom-rows", remove_row="1")
        assert removed.text.count('name="split_size"') == 3
        assert 'value="3:00"' not in removed.text
        assert 'name="entry_kind" value="repeat"' in removed.text

    def test_delete_repeat_removes_the_whole_block(self, app_client, auth_headers):
        client = _login_cookie_client(app_client)
        response = self._post(client, "/split-configs/custom-rows", remove_entry="1")
        assert response.text.count('name="split_size"') == 2
        assert 'name="entry_kind" value="repeat"' not in response.text

    def test_expanded_plan_over_the_cap_is_rejected(self, app_client, auth_headers):
        client = _login_cookie_client(app_client)
        response = self._post(client, "/split-configs", entry_repeat=["", "25", ""])
        assert response.status_code == 400
        assert "at most 50 splits after repeats" in response.text

    def test_add_buttons_disabled_at_the_cap(self, app_client, auth_headers):
        client = _login_cookie_client(app_client)
        # 1 + 24*2 + 1 = 50 expanded splits.
        response = self._post(client, "/split-configs/custom-rows", entry_repeat=["", "24", ""])
        assert "50 of 50 splits after repeats" in response.text
        assert re.search(r'value="add"[^>]*disabled', response.text)
        assert re.search(r'value="add_repeat"[^>]*disabled', response.text)
        assert re.search(r'name="add_to_block"[^>]*disabled', response.text)

    def test_invalid_repeat_count_is_reported(self, app_client, auth_headers):
        client = _login_cookie_client(app_client)
        response = self._post(client, "/split-configs", entry_repeat=["", "0", ""])
        assert response.status_code == 400
        assert "Repeat counts must be whole numbers of at least 1" in response.text
        assert 'value="0"' in response.text

    def test_preview_multiplies_block_totals(self, app_client, auth_headers):
        client = _login_cookie_client(app_client)
        response = self._post(
            client, "/split-configs/preview", split_target=["12", "10", "7", "12"]
        )
        # 10:00 + 3 x (3:00 + 2:00) + 5:00 = 30:00.
        assert "Time: 30:00" in response.text
        # Listed in full, as if typed out: #1, then 3 x (#a, #b), then #8.
        labels = re.findall(r"<td>(#\d+)</td>", response.text)
        assert labels == [f"#{n}" for n in range(1, 9)]
        # 3:00 @ 10 km/h = 500 m, 2:00 @ 7 km/h = 233 m, repeating.
        assert response.text.count("<td>500 m</td>") == 3
        assert response.text.count("<td>233 m</td>") == 3

    def test_preview_does_not_expand_past_the_cap(self, app_client, auth_headers):
        client = _login_cookie_client(app_client)
        response = self._post(client, "/split-configs/preview", entry_repeat=["", "1000000", ""])
        assert response.status_code == 200
        assert "Over the 50-split limit" in response.text
        assert len(re.findall(r"<td>#\d+</td>", response.text)) == 4

    def test_unit_change_keeps_the_blocks(self, app_client, auth_headers):
        client = _login_cookie_client(app_client)
        response = self._post(client, "/split-configs/custom-rows", split_type="distance_km")
        assert 'name="entry_kind" value="repeat"' in response.text
        # 3:00 @ 10 km/h = 0.5 km.
        assert 'name="split_size" value="0.5"' in response.text

    def test_inconsistent_entry_fields_fall_back_to_single_splits(self, app_client, auth_headers):
        client = _login_cookie_client(app_client)
        response = self._post(client, "/split-configs/custom-rows", entry_rows=["1", "5", "1"])
        assert response.status_code == 200
        assert 'name="entry_kind" value="repeat"' not in response.text
        assert response.text.count('name="split_size"') == 4


def test_stylesheet_turns_off_scroll_anchoring(app_client):
    # Issue #315: every editor change swaps the whole form, and htmx inserts
    # the new copy above the old one. With scroll anchoring on, Chrome
    # followed the old copy down and left the page at its bottom.
    css = app_client.get("/static/app.css").text
    body_rule = re.search(r"(?m)^body \{([^}]*)\}", css)
    assert body_rule is not None
    assert "overflow-anchor: none;" in body_rule.group(1)
