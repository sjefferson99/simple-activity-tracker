"""Training plans API and rules (issue #311, docs/TRAINING-PLANS-PLAN.md §2,
§3.2): the next step, an attempt's status, idempotent completions, the
one-active-attempt and one-activity-per-attempt rules, editing with an
attempt in progress, tolerance, and deletes."""

import uuid

from tests.conftest import (
    OTHER_USER_PASSWORD,
    bearer_headers,
    create_user,
    upload_sample_activity,
)

# The sample activity analyses to about 3018 m in 899 s.
_SIZES = {
    "3k": ("distance_km", [[1000, None]] * 3),  # in tolerance (+1%)
    "5k": ("distance_km", [[1000, None]] * 5),  # 40% short
    "15 min": ("time_min", [[900, None]]),  # in tolerance (899 s)
}


def _run_plan(client, headers, name: str) -> str:
    if name == "rolling":
        plan = {"split_type": "distance_km", "split_value": 1, "custom_splits": []}
    else:
        split_type, splits = _SIZES[name]
        plan = {"split_type": split_type, "split_value": 1, "custom_splits": splits}
    response = client.post(
        "/api/v1/split-configs", headers=headers, json={"name": name, "plan": plan}
    )
    assert response.status_code == 200, response.text
    return str(response.json()["id"])


def _create(client, headers, steps, name: str = "C25K") -> dict:
    response = client.post(
        "/api/v1/training-plans",
        headers=headers,
        json={"name": name, "description": "Nine weeks", "steps": steps},
    )
    assert response.status_code == 201, response.text
    return dict(response.json())


def _start(client, headers, plan_id: str, uid: str | None = None):
    body = {"uid": uid} if uid else {}
    return client.post(f"/api/v1/training-plans/{plan_id}/attempts", headers=headers, json=body)


def _tick(client, headers, attempt_id: str, step_id: str, activity_id=None, uid=None, repeat=None):
    body = {"step_id": step_id, "activity_id": activity_id}
    if repeat is not None:
        body["repeat"] = repeat
    return client.put(
        f"/api/v1/training-plan-attempts/{attempt_id}/completions/{uid or uuid.uuid4()}",
        headers=headers,
        json=body,
    )


def _two_step_plan(client, headers) -> tuple[dict, str, str]:
    """Week 1 (3k) x 2, Week 2 (5k) x 1, started."""
    w1 = _run_plan(client, headers, "3k")
    w2 = _run_plan(client, headers, "5k")
    plan = _create(
        client,
        headers,
        [
            {"split_config_id": w1, "repeats": 2, "label": "Week 1"},
            {"split_config_id": w2, "repeats": 1, "label": "Week 2"},
        ],
    )
    started = _start(client, headers, plan["id"])
    assert started.status_code == 201, started.text
    return plan, started.json()["id"], w1


class TestDefinition:
    def test_create_lists_steps_with_their_run_plans(self, app_client, auth_headers):
        _plan, _attempt, w1 = _two_step_plan(app_client, auth_headers)
        listed = app_client.get("/api/v1/training-plans", headers=auth_headers).json()
        [got] = listed["training_plans"]
        assert got["name"] == "C25K"
        assert got["description"] == "Nine weeks"
        assert [s["label"] for s in got["steps"]] == ["Week 1", "Week 2"]
        first = got["steps"][0]
        assert first["split_config_id"] == w1
        assert first["split_config_status"] == "ok"
        # The run plan's content, for the phone's offline cache.
        assert first["split_config"]["plan"]["custom_splits"] == [[1000, None]] * 3
        assert got["active_attempt"]["status"] == "active"
        assert got["next_step_id"] == first["id"]
        assert got["active_attempt"]["total"] == 3

    def test_next_step_without_an_attempt_is_the_first(self, app_client, auth_headers):
        w1 = _run_plan(app_client, auth_headers, "3k")
        plan = _create(app_client, auth_headers, [{"split_config_id": w1, "repeats": 3}])
        assert plan["active_attempt"] is None
        assert plan["next_step_id"] == plan["steps"][0]["id"]

    def test_name_is_unique(self, app_client, auth_headers):
        _create(app_client, auth_headers, [])
        response = app_client.post(
            "/api/v1/training-plans", headers=auth_headers, json={"name": "C25K"}
        )
        assert response.status_code == 409
        assert response.json()["error"]["code"] == "name_conflict"

    def test_a_new_step_needs_a_run_plan_it_can_see(self, app_client, auth_headers):
        for split_config_id in (None, "no-such-run-plan"):
            response = app_client.post(
                "/api/v1/training-plans",
                headers=auth_headers,
                json={"name": "x", "steps": [{"split_config_id": split_config_id, "repeats": 1}]},
            )
            assert response.status_code == 422, split_config_id

    def test_repeats_are_bounded(self, app_client, auth_headers):
        w1 = _run_plan(app_client, auth_headers, "3k")
        for repeats in (0, 51):
            response = app_client.post(
                "/api/v1/training-plans",
                headers=auth_headers,
                json={"name": "x", "steps": [{"split_config_id": w1, "repeats": repeats}]},
            )
            assert response.status_code == 422

    def test_unknown_fields_are_ignored(self, app_client, auth_headers):
        response = app_client.post(
            "/api/v1/training-plans",
            headers=auth_headers,
            json={"name": "x", "colour": "red", "steps": []},
        )
        assert response.status_code == 201

    def test_another_users_plans_are_not_found(self, app_client, auth_headers):
        plan, attempt_id, _ = _two_step_plan(app_client, auth_headers)
        create_user("other@example.com", "Other")
        other = bearer_headers(app_client, "other@example.com", OTHER_USER_PASSWORD)
        assert app_client.get("/api/v1/training-plans", headers=other).json() == {
            "training_plans": []
        }
        assert (
            app_client.get(f"/api/v1/training-plans/{plan['id']}", headers=other).status_code == 404
        )
        assert (
            app_client.delete(f"/api/v1/training-plans/{plan['id']}", headers=other).status_code
            == 404
        )
        step_id = plan["steps"][0]["id"]
        assert _tick(app_client, other, attempt_id, step_id).status_code == 404

    def test_a_template_can_be_a_step(self, app_client, auth_headers):
        from tests.split_library_helpers import make_template

        template_id = make_template("Couch to 5K week 1")
        plan = _create(app_client, auth_headers, [{"split_config_id": template_id, "repeats": 3}])
        assert plan["steps"][0]["split_config_status"] == "ok"
        assert plan["steps"][0]["split_config"]["read_only"] is True


class TestAttempts:
    def test_one_active_attempt_per_plan(self, app_client, auth_headers):
        plan, _attempt, _ = _two_step_plan(app_client, auth_headers)
        again = _start(app_client, auth_headers, plan["id"])
        assert again.status_code == 409
        assert again.json()["error"]["code"] == "attempt_active"

    def test_start_is_idempotent_by_uid(self, app_client, auth_headers):
        w1 = _run_plan(app_client, auth_headers, "3k")
        plan = _create(app_client, auth_headers, [{"split_config_id": w1, "repeats": 1}])
        uid = str(uuid.uuid4())
        first = _start(app_client, auth_headers, plan["id"], uid)
        second = _start(app_client, auth_headers, plan["id"], uid)
        assert (first.status_code, second.status_code) == (201, 200)
        assert first.json()["id"] == second.json()["id"]
        assert first.json()["uid"] == uid

    def test_a_plan_with_no_steps_cant_start(self, app_client, auth_headers):
        plan = _create(app_client, auth_headers, [])
        assert _start(app_client, auth_headers, plan["id"]).status_code == 422

    def test_several_plans_can_be_active(self, app_client, auth_headers):
        w1 = _run_plan(app_client, auth_headers, "3k")
        for name in ("A", "B"):
            plan = _create(app_client, auth_headers, [{"split_config_id": w1, "repeats": 1}], name)
            assert _start(app_client, auth_headers, plan["id"]).status_code == 201

    def test_abandon_keeps_history_and_allows_a_restart(self, app_client, auth_headers):
        plan, attempt_id, _ = _two_step_plan(app_client, auth_headers)
        step_id = plan["steps"][0]["id"]
        assert _tick(app_client, auth_headers, attempt_id, step_id).status_code == 201
        abandoned = app_client.patch(
            f"/api/v1/training-plan-attempts/{attempt_id}",
            headers=auth_headers,
            json={"status": "abandoned"},
        )
        assert abandoned.status_code == 200
        assert abandoned.json()["status"] == "abandoned"
        assert abandoned.json()["ended_at"] is not None
        # A queued tick against it is refused (the phone drops it).
        late = _tick(app_client, auth_headers, attempt_id, step_id)
        assert late.status_code == 409
        assert late.json()["error"]["code"] == "attempt_abandoned"
        assert _start(app_client, auth_headers, plan["id"]).status_code == 201
        history = app_client.get(
            f"/api/v1/training-plans/{plan['id']}/attempts", headers=auth_headers
        ).json()["attempts"]
        assert [a["status"] for a in history] == ["active", "abandoned"]
        assert history[1]["done"] == 1


class TestCompletions:
    def test_same_uid_twice_is_one_tick(self, app_client, auth_headers):
        plan, attempt_id, _ = _two_step_plan(app_client, auth_headers)
        step_id = plan["steps"][0]["id"]
        uid = str(uuid.uuid4())
        first = _tick(app_client, auth_headers, attempt_id, step_id, uid=uid)
        second = _tick(app_client, auth_headers, attempt_id, step_id, uid=uid)
        assert (first.status_code, second.status_code) == (201, 200)
        assert len(second.json()["completions"]) == 1
        assert second.json()["done"] == 1

    def test_marked_done_has_no_verdict(self, app_client, auth_headers):
        plan, attempt_id, _ = _two_step_plan(app_client, auth_headers)
        attempt = _tick(app_client, auth_headers, attempt_id, plan["steps"][0]["id"]).json()
        [tick] = attempt["completions"]
        assert tick["activity_id"] is None
        assert tick["tolerance"] is None
        assert tick["counted"] is True

    def test_next_step_advances_and_the_attempt_completes(self, app_client, auth_headers):
        plan, attempt_id, _ = _two_step_plan(app_client, auth_headers)
        week1, week2 = (s["id"] for s in plan["steps"])
        attempt = _tick(app_client, auth_headers, attempt_id, week1).json()
        assert (attempt["next_step_id"], attempt["next_repeat"]) == (week1, 2)
        attempt = _tick(app_client, auth_headers, attempt_id, week1).json()
        assert (attempt["next_step_id"], attempt["next_repeat"]) == (week2, 1)
        attempt = _tick(app_client, auth_headers, attempt_id, week2).json()
        assert attempt["next_step_id"] is None
        assert attempt["next_repeat"] is None
        assert attempt["status"] == "completed"
        assert attempt["ended_at"] is not None
        assert (attempt["done"], attempt["total"]) == (3, 3)

    def test_any_step_can_be_ticked_out_of_order(self, app_client, auth_headers):
        plan, attempt_id, _ = _two_step_plan(app_client, auth_headers)
        week1, week2 = (s["id"] for s in plan["steps"])
        attempt = _tick(app_client, auth_headers, attempt_id, week2).json()
        assert attempt["next_step_id"] == week1
        assert attempt["status"] == "active"

    def test_a_run_done_again_is_an_extra_run(self, app_client, auth_headers):
        plan, attempt_id, _ = _two_step_plan(app_client, auth_headers)
        week2 = plan["steps"][1]["id"]
        _tick(app_client, auth_headers, attempt_id, week2)
        attempt = _tick(app_client, auth_headers, attempt_id, week2).json()
        assert [(c["repeat"], c["counted"]) for c in attempt["completions"]] == [
            (1, True),
            (1, False),
        ]
        assert attempt["done"] == 1

    def test_a_particular_run_can_be_ticked(self, app_client, auth_headers):
        plan, attempt_id, _ = _two_step_plan(app_client, auth_headers)
        week1 = plan["steps"][0]["id"]
        attempt = _tick(app_client, auth_headers, attempt_id, week1, repeat=2).json()
        [tick] = attempt["completions"]
        assert (tick["repeat"], tick["counted"]) == (2, True)
        # Run 1 is still the next one.
        assert (attempt["next_step_id"], attempt["next_repeat"]) == (week1, 1)
        # With no run given, the tick goes on the first run not done.
        attempt = _tick(app_client, auth_headers, attempt_id, week1).json()
        assert sorted(c["repeat"] for c in attempt["completions"]) == [1, 2]
        assert attempt["next_step_id"] == plan["steps"][1]["id"]
        assert attempt["next_repeat"] == 1
        # A step with every run done takes an extra run on its last run.
        attempt = _tick(app_client, auth_headers, attempt_id, week1).json()
        extra = [c for c in attempt["completions"] if not c["counted"]]
        assert [c["repeat"] for c in extra] == [2]

    def test_a_run_outside_the_step_is_refused(self, app_client, auth_headers):
        plan, attempt_id, _ = _two_step_plan(app_client, auth_headers)
        response = _tick(app_client, auth_headers, attempt_id, plan["steps"][0]["id"], repeat=3)
        assert response.status_code == 422
        assert response.json()["error"]["code"] == "invalid_repeat"

    def test_uncheck_reopens_a_completed_attempt(self, app_client, auth_headers):
        w1 = _run_plan(app_client, auth_headers, "3k")
        plan = _create(app_client, auth_headers, [{"split_config_id": w1, "repeats": 1}])
        attempt_id = _start(app_client, auth_headers, plan["id"]).json()["id"]
        uid = str(uuid.uuid4())
        done = _tick(app_client, auth_headers, attempt_id, plan["steps"][0]["id"], uid=uid)
        assert done.json()["status"] == "completed"
        url = f"/api/v1/training-plan-attempts/{attempt_id}/completions/{uid}"
        reopened = app_client.delete(url, headers=auth_headers)
        assert reopened.status_code == 200
        assert reopened.json()["status"] == "active"
        assert reopened.json()["ended_at"] is None
        # Unchecking again (a replayed request) is fine.
        assert app_client.delete(url, headers=auth_headers).status_code == 200

    def test_uncheck_stays_completed_when_another_attempt_is_active(self, app_client, auth_headers):
        w1 = _run_plan(app_client, auth_headers, "3k")
        plan = _create(app_client, auth_headers, [{"split_config_id": w1, "repeats": 1}])
        first_id = _start(app_client, auth_headers, plan["id"]).json()["id"]
        uid = str(uuid.uuid4())
        _tick(app_client, auth_headers, first_id, plan["steps"][0]["id"], uid=uid)
        assert _start(app_client, auth_headers, plan["id"]).status_code == 201
        unchecked = app_client.delete(
            f"/api/v1/training-plan-attempts/{first_id}/completions/{uid}", headers=auth_headers
        )
        assert unchecked.json()["status"] == "completed"
        assert unchecked.json()["completions"] == []

    def test_uid_of_another_attempt_is_a_conflict(self, app_client, auth_headers):
        w1 = _run_plan(app_client, auth_headers, "3k")
        uid = str(uuid.uuid4())
        attempts = []
        for name in ("A", "B"):
            plan = _create(app_client, auth_headers, [{"split_config_id": w1, "repeats": 2}], name)
            attempt_id = _start(app_client, auth_headers, plan["id"]).json()["id"]
            attempts.append((attempt_id, plan["steps"][0]["id"]))
        assert _tick(app_client, auth_headers, *attempts[0], uid=uid).status_code == 201
        assert _tick(app_client, auth_headers, *attempts[1], uid=uid).status_code == 409

    def test_invalid_uid_is_refused(self, app_client, auth_headers):
        plan, attempt_id, _ = _two_step_plan(app_client, auth_headers)
        response = _tick(app_client, auth_headers, attempt_id, plan["steps"][0]["id"], uid="a b")
        assert response.status_code == 422


class TestTolerance:
    def _setup(self, app_client, auth_headers, sample_gpx_bytes, size: str):
        run_plan = _run_plan(app_client, auth_headers, size)
        plan = _create(app_client, auth_headers, [{"split_config_id": run_plan, "repeats": 3}])
        attempt_id = _start(app_client, auth_headers, plan["id"]).json()["id"]
        activity = upload_sample_activity(app_client, auth_headers, sample_gpx_bytes)
        return attempt_id, plan["steps"][0]["id"], activity.json()["id"]

    def test_in_tolerance_by_distance(self, app_client, auth_headers, sample_gpx_bytes):
        attempt_id, step_id, activity_id = self._setup(
            app_client, auth_headers, sample_gpx_bytes, "3k"
        )
        attempt = _tick(app_client, auth_headers, attempt_id, step_id, activity_id).json()
        [tick] = attempt["completions"]
        assert tick["tolerance"] == "in_tolerance"
        assert tick["tolerance_detail"]["unit"] == "meters"
        assert tick["tolerance_detail"]["planned"] == 3000
        assert tick["tolerance_detail"]["ratio"] > 1

    def test_in_tolerance_by_timer(self, app_client, auth_headers, sample_gpx_bytes):
        attempt_id, step_id, activity_id = self._setup(
            app_client, auth_headers, sample_gpx_bytes, "15 min"
        )
        attempt = _tick(app_client, auth_headers, attempt_id, step_id, activity_id).json()
        [tick] = attempt["completions"]
        assert tick["tolerance"] == "in_tolerance"
        assert tick["tolerance_detail"]["unit"] == "seconds"
        assert tick["tolerance_detail"]["actual"] == 899

    def test_too_short_still_counts(self, app_client, auth_headers, sample_gpx_bytes):
        attempt_id, step_id, activity_id = self._setup(
            app_client, auth_headers, sample_gpx_bytes, "5k"
        )
        check = app_client.post(
            f"/api/v1/training-plan-attempts/{attempt_id}/tolerance-check",
            headers=auth_headers,
            json={"step_id": step_id, "activity_id": activity_id},
        )
        assert check.status_code == 200
        assert check.json()["verdict"] == "too_short"
        assert check.json()["message"] == "didn't match the plan (40% short)"
        attempt = _tick(app_client, auth_headers, attempt_id, step_id, activity_id).json()
        [tick] = attempt["completions"]
        assert tick["tolerance"] == "too_short"
        assert tick["counted"] is True
        assert tick["completed_at"].startswith("2026-01-01")

    def test_rolling_plan_is_no_check(self, app_client, auth_headers, sample_gpx_bytes):
        attempt_id, step_id, activity_id = self._setup(
            app_client, auth_headers, sample_gpx_bytes, "rolling"
        )
        attempt = _tick(app_client, auth_headers, attempt_id, step_id, activity_id).json()
        assert attempt["completions"][0]["tolerance"] == "no_check"

    def test_one_activity_counts_once_per_attempt(self, app_client, auth_headers, sample_gpx_bytes):
        attempt_id, step_id, activity_id = self._setup(
            app_client, auth_headers, sample_gpx_bytes, "3k"
        )
        assert _tick(app_client, auth_headers, attempt_id, step_id, activity_id).status_code == 201
        again = _tick(app_client, auth_headers, attempt_id, step_id, activity_id)
        assert again.status_code == 409
        assert again.json()["error"]["code"] == "already_counted"

    def test_one_activity_can_count_in_different_plans(
        self, app_client, auth_headers, sample_gpx_bytes
    ):
        attempt_id, step_id, activity_id = self._setup(
            app_client, auth_headers, sample_gpx_bytes, "3k"
        )
        assert _tick(app_client, auth_headers, attempt_id, step_id, activity_id).status_code == 201
        run_plan = _run_plan(app_client, auth_headers, "5k")
        other = _create(
            app_client, auth_headers, [{"split_config_id": run_plan, "repeats": 1}], "B"
        )
        other_attempt = _start(app_client, auth_headers, other["id"]).json()["id"]
        response = _tick(
            app_client, auth_headers, other_attempt, other["steps"][0]["id"], activity_id
        )
        assert response.status_code == 201

    def test_another_users_activity_is_not_found(self, app_client, auth_headers, sample_gpx_bytes):
        plan, attempt_id, _ = _two_step_plan(app_client, auth_headers)
        create_user("other@example.com", "Other")
        other = bearer_headers(app_client, "other@example.com", OTHER_USER_PASSWORD)
        activity_id = upload_sample_activity(app_client, other, sample_gpx_bytes).json()["id"]
        response = _tick(app_client, auth_headers, attempt_id, plan["steps"][0]["id"], activity_id)
        assert response.status_code == 404


class TestEditingInProgress:
    def test_reorder_and_repeats_change_the_next_step(self, app_client, auth_headers):
        plan, attempt_id, _ = _two_step_plan(app_client, auth_headers)
        week1, week2 = plan["steps"]
        _tick(app_client, auth_headers, attempt_id, week1["id"])
        patched = app_client.patch(
            f"/api/v1/training-plans/{plan['id']}",
            headers=auth_headers,
            json={
                "steps": [
                    {"id": week2["id"], "split_config_id": week2["split_config_id"], "repeats": 1},
                    {"id": week1["id"], "split_config_id": week1["split_config_id"], "repeats": 1},
                ]
            },
        )
        assert patched.status_code == 200, patched.text
        body = patched.json()
        assert [s["id"] for s in body["steps"]] == [week2["id"], week1["id"]]
        assert body["active_attempt"]["next_step_id"] == week2["id"]
        assert body["active_attempt"]["done"] == 1

    def test_lowering_repeats_can_complete_the_attempt(self, app_client, auth_headers):
        plan, attempt_id, _ = _two_step_plan(app_client, auth_headers)
        week1, _week2 = plan["steps"]
        _tick(app_client, auth_headers, attempt_id, week1["id"])
        patched = app_client.patch(
            f"/api/v1/training-plans/{plan['id']}",
            headers=auth_headers,
            json={
                "steps": [
                    {"id": week1["id"], "split_config_id": week1["split_config_id"], "repeats": 1}
                ]
            },
        )
        assert patched.json()["active_attempt"] is None
        history = app_client.get(
            f"/api/v1/training-plan-attempts/{attempt_id}", headers=auth_headers
        ).json()
        assert history["status"] == "completed"

    def test_a_run_past_lowered_repeats_is_kept_but_not_counted(self, app_client, auth_headers):
        plan, attempt_id, _ = _two_step_plan(app_client, auth_headers)
        week1, week2 = plan["steps"]
        _tick(app_client, auth_headers, attempt_id, week1["id"], repeat=2)
        patched = app_client.patch(
            f"/api/v1/training-plans/{plan['id']}",
            headers=auth_headers,
            json={
                "steps": [
                    {"id": week1["id"], "split_config_id": week1["split_config_id"], "repeats": 1},
                    {"id": week2["id"], "split_config_id": week2["split_config_id"], "repeats": 1},
                ]
            },
        )
        attempt = patched.json()["active_attempt"]
        [tick] = attempt["completions"]
        assert (tick["repeat"], tick["counted"]) == (2, False)
        assert (attempt["done"], attempt["next_step_id"]) == (0, week1["id"])

    def test_a_removed_step_keeps_its_ticks_as_history(self, app_client, auth_headers):
        plan, attempt_id, _ = _two_step_plan(app_client, auth_headers)
        week1, week2 = plan["steps"]
        _tick(app_client, auth_headers, attempt_id, week2["id"])
        patched = app_client.patch(
            f"/api/v1/training-plans/{plan['id']}",
            headers=auth_headers,
            json={
                "name": "C25K v2",
                "steps": [
                    {
                        "id": week1["id"],
                        "split_config_id": week1["split_config_id"],
                        "repeats": 2,
                        "label": "Week 1",
                    },
                    {"split_config_id": week1["split_config_id"], "repeats": 1, "label": "New"},
                ],
            },
        )
        body = patched.json()
        assert body["name"] == "C25K v2"
        assert [s["label"] for s in body["steps"]] == ["Week 1", "New"]
        attempt = body["active_attempt"]
        [tick] = attempt["completions"]
        assert tick["step_id"] == week2["id"]
        assert tick["counted"] is False
        assert (attempt["done"], attempt["total"]) == (0, 3)
        # A removed step takes no new ticks.
        assert _tick(app_client, auth_headers, attempt_id, week2["id"]).status_code == 422

    def test_a_step_from_another_plan_is_refused(self, app_client, auth_headers):
        plan, _attempt, w1 = _two_step_plan(app_client, auth_headers)
        other = _create(app_client, auth_headers, [{"split_config_id": w1, "repeats": 1}], "B")
        response = app_client.patch(
            f"/api/v1/training-plans/{plan['id']}",
            headers=auth_headers,
            json={"steps": [{"id": other["steps"][0]["id"], "split_config_id": w1, "repeats": 1}]},
        )
        assert response.status_code == 422


class TestDeletes:
    def test_deleting_a_run_plan_leaves_the_step_missing(self, app_client, auth_headers):
        plan, _attempt, w1 = _two_step_plan(app_client, auth_headers)
        assert (
            app_client.delete(f"/api/v1/split-configs/{w1}", headers=auth_headers).status_code
            == 204
        )
        got = app_client.get(f"/api/v1/training-plans/{plan['id']}", headers=auth_headers).json()
        step = got["steps"][0]
        assert step["split_config_id"] is None
        assert step["split_config_status"] == "missing"
        assert step["split_config"] is None
        # Saving the list back keeps the step without a run plan.
        week2 = got["steps"][1]
        patched = app_client.patch(
            f"/api/v1/training-plans/{plan['id']}",
            headers=auth_headers,
            json={
                "steps": [
                    {"id": step["id"], "split_config_id": None, "repeats": 2},
                    {"id": week2["id"], "split_config_id": week2["split_config_id"], "repeats": 1},
                ]
            },
        )
        assert patched.status_code == 200, patched.text

    def test_deleting_an_activity_keeps_the_tick_as_marked_done(
        self, app_client, auth_headers, sample_gpx_bytes
    ):
        plan, attempt_id, _ = _two_step_plan(app_client, auth_headers)
        activity_id = upload_sample_activity(app_client, auth_headers, sample_gpx_bytes).json()[
            "id"
        ]
        _tick(app_client, auth_headers, attempt_id, plan["steps"][0]["id"], activity_id)
        deleted = app_client.delete(f"/api/v1/activities/{activity_id}", headers=auth_headers)
        assert deleted.status_code == 204
        attempt = app_client.get(
            f"/api/v1/training-plan-attempts/{attempt_id}", headers=auth_headers
        ).json()
        [tick] = attempt["completions"]
        assert tick["activity_id"] is None
        assert tick["tolerance"] is None
        assert tick["counted"] is True

    def test_deleting_a_plan_deletes_its_history(self, app_client, auth_headers):
        from sqlalchemy import func, select

        from app.db import get_session_factory
        from app.models import TrainingPlanAttempt, TrainingPlanCompletion, TrainingPlanStep

        plan, attempt_id, _ = _two_step_plan(app_client, auth_headers)
        _tick(app_client, auth_headers, attempt_id, plan["steps"][0]["id"])
        url = f"/api/v1/training-plans/{plan['id']}"
        assert app_client.delete(url, headers=auth_headers).status_code == 204
        assert app_client.get(url, headers=auth_headers).status_code == 404
        with get_session_factory()() as session:
            for model in (TrainingPlanStep, TrainingPlanAttempt, TrainingPlanCompletion):
                count = session.execute(select(func.count()).select_from(model)).scalar_one()
                assert count == 0, model

    def test_deleting_a_user_deletes_their_training_plans(
        self, app_client, auth_headers, sample_gpx_bytes
    ):
        from sqlalchemy import func, select

        from app.db import get_session_factory
        from app.models import TrainingPlan

        user_id = create_user("other@example.com", "Other")
        other = bearer_headers(app_client, "other@example.com", OTHER_USER_PASSWORD)
        plan, attempt_id, _ = _two_step_plan(app_client, other)
        activity_id = upload_sample_activity(app_client, other, sample_gpx_bytes).json()["id"]
        _tick(app_client, other, attempt_id, plan["steps"][0]["id"], activity_id)
        response = app_client.delete(f"/api/v1/admin/users/{user_id}", headers=auth_headers)
        assert response.status_code == 204, response.text
        with get_session_factory()() as session:
            assert session.execute(select(func.count()).select_from(TrainingPlan)).scalar_one() == 0

    def test_a_template_leaving_its_repo_leaves_the_step_missing(self, app_client, auth_headers):
        from app.db import get_session_factory
        from app.models import SplitSource
        from app.split_library import library
        from tests.split_library_helpers import make_template

        template_id = make_template("Week 1")
        plan = _create(app_client, auth_headers, [{"split_config_id": template_id, "repeats": 1}])
        with get_session_factory()() as session:
            source = session.query(SplitSource).one()
            library.delete_source(session, source)
            session.commit()
        got = app_client.get(f"/api/v1/training-plans/{plan['id']}", headers=auth_headers).json()
        assert got["steps"][0]["split_config_status"] == "missing"

    def test_a_template_in_a_hidden_folder_is_hidden(self, app_client, auth_headers):
        from app.db import get_session_factory
        from app.models import SplitSourceFolder
        from tests.split_library_helpers import make_template

        template_id = make_template("Week 1")
        plan = _create(app_client, auth_headers, [{"split_config_id": template_id, "repeats": 1}])
        with get_session_factory()() as session:
            folder = session.query(SplitSourceFolder).one()
            folder.enabled = False
            session.commit()
        got = app_client.get(f"/api/v1/training-plans/{plan['id']}", headers=auth_headers).json()
        assert got["steps"][0]["split_config_status"] == "hidden"
        assert got["steps"][0]["split_config"]["name"] == "Week 1"


def test_server_info_reports_the_training_plans_level(app_client, auth_headers) -> None:
    info = app_client.get("/api/v1/server-info", headers=auth_headers).json()
    assert info["api_level"] >= 15
