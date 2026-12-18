"""Training plans in the split library and as files (issue #313,
docs/TRAINING-PLANS-PLAN.md §5): template training plans synced from a repo
(read-only, started directly, hidden with their folder, kept as own plans
when they go away with history), Copy, and export/import with the run plans
they use. Repos are served by a stub fetcher."""

import json

from sqlalchemy import select

from tests.conftest import HTMX, OTHER_USER_PASSWORD, bearer_headers, create_user, web_login
from tests.split_library_helpers import (
    C25K_W1,
    C25K_W2,
    config_file,
    default_repo_files,
    install_stub,
)

PLAN_UID = "33333333-0000-4000-8000-000000000001"
STEP_1 = "33333333-0000-4000-8000-000000000101"
STEP_2 = "33333333-0000-4000-8000-000000000201"
STEP_3 = "33333333-0000-4000-8000-000000000301"
UNKNOWN_RUN_PLAN = "99999999-0000-4000-8000-000000000001"


def plan_file(steps: list[dict] | None = None, **overrides: object) -> bytes:
    document: dict[str, object] = {
        "format": "sat-training-plan",
        "version": 1,
        "uid": PLAN_UID,
        "name": "Couch to 5K",
        "description": "Nine weeks",
        "steps": steps
        if steps is not None
        else [
            {"uid": STEP_1, "label": "Week 1", "run_plan_uid": C25K_W1, "repeats": 3},
            {"uid": STEP_2, "label": "Week 2", "run_plan_uid": C25K_W2, "repeats": 3},
        ],
    }
    document.update(overrides)
    return json.dumps(document).encode()


def _repo(**extra: bytes) -> dict[str, bytes]:
    files = default_repo_files()
    files["splits/couch-to-5k/training-plan.json"] = plan_file()
    files.update(extra)
    return files


def _default_source(client, headers) -> dict:
    sources = client.get("/api/v1/split-sources", headers=headers).json()["sources"]
    return next(s for s in sources if s["is_default"])


def _sync(client, headers, source_id: str) -> dict:
    response = client.post(f"/api/v1/split-sources/{source_id}/sync", headers=headers)
    assert response.status_code == 200, response.text
    return dict(response.json())


def _synced(app_client, auth_headers, monkeypatch, files: dict[str, bytes] | None = None):
    stub = install_stub(monkeypatch)
    stub.serve("example/split-templates", files if files is not None else _repo())
    source = _default_source(app_client, auth_headers)
    result = _sync(app_client, auth_headers, source["id"])
    return stub, source, result


def _plans(client, headers) -> list[dict]:
    response = client.get("/api/v1/training-plans", headers=headers)
    assert response.status_code == 200, response.text
    return list(response.json()["training_plans"])


def _template(client, headers) -> dict:
    return next(p for p in _plans(client, headers) if p["read_only"])


def _start(client, headers, plan_id: str) -> dict:
    response = client.post(f"/api/v1/training-plans/{plan_id}/attempts", headers=headers, json={})
    assert response.status_code == 201, response.text
    return dict(response.json())


def _mark_done(client, headers, attempt_id: str, step_id: str, uid: str) -> dict:
    response = client.put(
        f"/api/v1/training-plan-attempts/{attempt_id}/completions/{uid}",
        headers=headers,
        json={"step_id": step_id},
    )
    assert response.status_code in (200, 201), response.text
    return dict(response.json())


class TestTemplateSync:
    def test_sync_adds_a_read_only_template(self, app_client, auth_headers, monkeypatch):
        _stub, source, result = _synced(app_client, auth_headers, monkeypatch)
        assert result["ok"] is True
        assert result["source"]["warnings"] == []
        plan = _template(app_client, auth_headers)
        assert plan["uid"] == PLAN_UID
        assert plan["name"] == "Couch to 5K"
        assert plan["description"] == "Nine weeks"
        assert plan["source"] == {"id": source["id"], "name": source["name"]}
        assert plan["folder"] == "couch-to-5k"
        assert plan["folder_name"] == "Couch to 5K"
        assert [(s["label"], s["repeats"], s["uid"]) for s in plan["steps"]] == [
            ("Week 1", 3, STEP_1),
            ("Week 2", 3, STEP_2),
        ]
        # Steps resolve against the same repo's run plan templates.
        assert [s["split_config"]["uid"] for s in plan["steps"]] == [C25K_W1, C25K_W2]
        assert {s["split_config_status"] for s in plan["steps"]} == {"ok"}
        assert plan["next_step_id"] == plan["steps"][0]["id"]

    def test_own_plans_are_not_read_only(self, app_client, auth_headers, monkeypatch):
        _synced(app_client, auth_headers, monkeypatch)
        config_id = _template(app_client, auth_headers)["steps"][0]["split_config_id"]
        response = app_client.post(
            "/api/v1/training-plans",
            headers=auth_headers,
            # Templates don't take part in name uniqueness.
            json={"name": "Couch to 5K", "steps": [{"split_config_id": config_id, "repeats": 1}]},
        )
        assert response.status_code == 201, response.text
        own = response.json()
        assert own["read_only"] is False
        assert own["source"] is None
        assert own["folder"] is None

    def test_template_is_started_and_ticked_directly(self, app_client, auth_headers, monkeypatch):
        _synced(app_client, auth_headers, monkeypatch)
        plan = _template(app_client, auth_headers)
        attempt = _start(app_client, auth_headers, plan["id"])
        ticked = _mark_done(
            app_client, auth_headers, attempt["id"], plan["steps"][0]["id"], "tick-1"
        )
        assert ticked["done"] == 1
        assert ticked["total"] == 6

    def test_template_attempt_dates_can_be_edited(self, app_client, auth_headers, monkeypatch):
        # The dates are the attempt's, not the read-only plan's (issue #335).
        _synced(app_client, auth_headers, monkeypatch)
        plan = _template(app_client, auth_headers)
        attempt = _start(app_client, auth_headers, plan["id"])
        web_login(app_client, "admin@example.com", "admin-password-123")
        assert 'name="started_on"' in app_client.get(f"/training-plans/{plan['id']}").text
        saved = app_client.post(
            f"/training-plans/attempts/{attempt['id']}/dates",
            headers=HTMX,
            data={"started_on": "2026-01-05"},
        )
        assert saved.status_code == 200
        got = app_client.get(
            f"/api/v1/training-plan-attempts/{attempt['id']}", headers=auth_headers
        ).json()
        assert got["started_at"].startswith("2026-01-05")

    def test_template_cant_be_edited_or_deleted(self, app_client, auth_headers, monkeypatch):
        _synced(app_client, auth_headers, monkeypatch)
        plan = _template(app_client, auth_headers)
        patched = app_client.patch(
            f"/api/v1/training-plans/{plan['id']}", headers=auth_headers, json={"name": "Mine"}
        )
        assert patched.status_code == 403
        assert patched.json()["error"]["code"] == "read_only"
        deleted = app_client.delete(f"/api/v1/training-plans/{plan['id']}", headers=auth_headers)
        assert deleted.status_code == 403
        assert _template(app_client, auth_headers)["name"] == "Couch to 5K"

    def test_resync_updates_in_place_and_ticks_follow_step_uids(
        self, app_client, auth_headers, monkeypatch
    ):
        stub, source, _ = _synced(app_client, auth_headers, monkeypatch)
        plan = _template(app_client, auth_headers)
        attempt = _start(app_client, auth_headers, plan["id"])
        week_2 = plan["steps"][1]["id"]
        _mark_done(app_client, auth_headers, attempt["id"], week_2, "tick-w2")

        # Week 2 moves first and is relabelled; week 1 goes; a new step joins.
        stub.serve(
            "example/split-templates",
            _repo(
                **{
                    "splits/couch-to-5k/training-plan.json": plan_file(
                        [
                            {
                                "uid": STEP_2,
                                "label": "Week two",
                                "run_plan_uid": C25K_W2,
                                "repeats": 3,
                            },
                            {
                                "uid": STEP_3,
                                "label": "Week 3",
                                "run_plan_uid": C25K_W1,
                                "repeats": 1,
                            },
                        ],
                        name="C25K",
                    )
                }
            ),
        )
        result = _sync(app_client, auth_headers, source["id"])
        assert result["ok"] is True
        updated = _template(app_client, auth_headers)
        assert updated["id"] == plan["id"]
        assert updated["name"] == "C25K"
        assert [(s["uid"], s["label"]) for s in updated["steps"]] == [
            (STEP_2, "Week two"),
            (STEP_3, "Week 3"),
        ]
        assert updated["steps"][0]["id"] == week_2
        active = updated["active_attempt"]
        assert active["done"] == 1
        assert active["total"] == 4

    def test_a_repeated_step_uid_is_stable_across_syncs(
        self, app_client, auth_headers, monkeypatch
    ):
        steps = [
            {"uid": STEP_1, "label": "A", "run_plan_uid": C25K_W1, "repeats": 1},
            {"uid": STEP_1, "label": "B", "run_plan_uid": C25K_W2, "repeats": 1},
        ]
        files = _repo(**{"splits/couch-to-5k/training-plan.json": plan_file(steps)})
        _stub, source, _ = _synced(app_client, auth_headers, monkeypatch, files)
        first = _template(app_client, auth_headers)
        assert len({s["uid"] for s in first["steps"]}) == 2
        result = _sync(app_client, auth_headers, source["id"])
        assert result["ok"] is True
        again = _template(app_client, auth_headers)
        assert [s["id"] for s in again["steps"]] == [s["id"] for s in first["steps"]]

    def test_unknown_run_plan_is_missing_with_a_warning(
        self, app_client, auth_headers, monkeypatch
    ):
        files = _repo(
            **{
                "splits/couch-to-5k/training-plan.json": plan_file(
                    [{"label": "Week 1", "run_plan_uid": UNKNOWN_RUN_PLAN, "repeats": 2}]
                )
            }
        )
        _stub, _source, result = _synced(app_client, auth_headers, monkeypatch, files)
        assert result["source"]["warnings"] == [
            "couch-to-5k/training-plan.json: step 1's run plan isn't in this repo"
        ]
        [step] = _template(app_client, auth_headers)["steps"]
        assert step["split_config_status"] == "missing"
        assert step["split_config"] is None

    def test_a_run_plan_in_another_repo_doesnt_resolve(self, app_client, auth_headers, monkeypatch):
        """Steps only look in their own repo: another source's template with
        the same uid isn't used."""
        stub = install_stub(monkeypatch)
        stub.serve("example/split-templates", _repo())
        stub.serve(
            "git.example.org", {"plans/a/w1.json": config_file("Other W1", UNKNOWN_RUN_PLAN)}
        )
        added = app_client.post(
            "/api/v1/split-sources",
            headers=auth_headers,
            json={"url": "https://git.example.org/me/plans", "path": "plans"},
        )
        assert added.status_code == 201, added.text
        files = _repo(
            **{
                "splits/couch-to-5k/training-plan.json": plan_file(
                    [{"label": "W", "run_plan_uid": UNKNOWN_RUN_PLAN, "repeats": 1}]
                )
            }
        )
        stub.serve("example/split-templates", files)
        _sync(app_client, auth_headers, _default_source(app_client, auth_headers)["id"])
        [step] = _template(app_client, auth_headers)["steps"]
        assert step["split_config_status"] == "missing"

    def test_invalid_file_is_skipped_with_a_warning(self, app_client, auth_headers, monkeypatch):
        files = _repo(
            **{
                "splits/couch-to-5k/training-plan.json": plan_file(
                    [{"label": "W", "run_plan_uid": C25K_W1, "repeats": 0}]
                )
            }
        )
        _stub, _source, result = _synced(app_client, auth_headers, monkeypatch, files)
        assert result["ok"] is True
        [warning] = result["source"]["warnings"]
        assert warning.startswith("couch-to-5k/training-plan.json: steps.0.repeats")
        assert not [p for p in _plans(app_client, auth_headers) if p["read_only"]]

    def test_a_folder_with_only_training_plans_can_be_hidden(
        self, app_client, auth_headers, monkeypatch
    ):
        files = _repo(**{"splits/programmes/plan.json": plan_file(uid=None, name="Elsewhere")})
        _stub, _source, result = _synced(app_client, auth_headers, monkeypatch, files)
        folders = {f["folder"] for f in result["source"]["folders"]}
        assert "programmes" in folders
        names = {p["name"] for p in _plans(app_client, auth_headers) if p["read_only"]}
        assert names == {"Couch to 5K", "Elsewhere"}


class TestHidingAndRemoval:
    def _folder_id(self, client, headers, folder: str) -> str:
        source = _default_source(client, headers)
        return next(f["id"] for f in source["folders"] if f["folder"] == folder)

    def _toggle(self, client, headers, folder: str, enabled: bool) -> None:
        source = _default_source(client, headers)
        folder_id = self._folder_id(client, headers, folder)
        response = client.patch(
            f"/api/v1/split-sources/{source['id']}/folders/{folder_id}",
            headers=headers,
            json={"enabled": enabled},
        )
        assert response.status_code == 200, response.text

    def test_hidden_folder_hides_its_templates(self, app_client, auth_headers, monkeypatch):
        _synced(app_client, auth_headers, monkeypatch)
        self._toggle(app_client, auth_headers, "couch-to-5k", False)
        assert not [p for p in _plans(app_client, auth_headers) if p["read_only"]]
        self._toggle(app_client, auth_headers, "couch-to-5k", True)
        assert _template(app_client, auth_headers)["name"] == "Couch to 5K"

    def test_a_template_in_progress_stays_listed_when_hidden(
        self, app_client, auth_headers, monkeypatch
    ):
        _synced(app_client, auth_headers, monkeypatch)
        plan = _template(app_client, auth_headers)
        _start(app_client, auth_headers, plan["id"])
        self._toggle(app_client, auth_headers, "couch-to-5k", False)
        listed = _template(app_client, auth_headers)
        assert listed["id"] == plan["id"]
        assert {s["split_config_status"] for s in listed["steps"]} == {"hidden"}

    def test_file_removed_upstream_deletes_an_unused_template(
        self, app_client, auth_headers, monkeypatch
    ):
        stub, source, _ = _synced(app_client, auth_headers, monkeypatch)
        stub.serve("example/split-templates", default_repo_files())
        _sync(app_client, auth_headers, source["id"])
        assert _plans(app_client, auth_headers) == []

    def test_file_removed_upstream_keeps_history_as_an_own_plan(
        self, app_client, auth_headers, monkeypatch
    ):
        stub, source, _ = _synced(app_client, auth_headers, monkeypatch)
        plan = _template(app_client, auth_headers)
        attempt = _start(app_client, auth_headers, plan["id"])
        _mark_done(app_client, auth_headers, attempt["id"], plan["steps"][0]["id"], "t1")
        # An own plan already has the name: the kept one is renamed.
        own = app_client.post(
            "/api/v1/training-plans", headers=auth_headers, json={"name": "Couch to 5K"}
        )
        assert own.status_code == 201
        stub.serve("example/split-templates", default_repo_files())
        _sync(app_client, auth_headers, source["id"])
        kept = next(p for p in _plans(app_client, auth_headers) if p["id"] == plan["id"])
        assert kept["read_only"] is False
        assert kept["source"] is None
        assert kept["name"] == "Couch to 5K (2)"
        assert kept["active_attempt"]["done"] == 1
        # Its run plans are still in the repo, so its steps still work.
        assert {s["split_config_status"] for s in kept["steps"]} == {"ok"}

    def test_removing_a_repo_keeps_templates_with_history(
        self, app_client, auth_headers, monkeypatch
    ):
        stub = install_stub(monkeypatch, default_repo=None)
        stub.serve(
            "git.example.org",
            {
                "plans/c25k/w1.json": config_file("W1", C25K_W1),
                "plans/c25k/plan.json": plan_file(
                    [{"label": "Week 1", "run_plan_uid": C25K_W1, "repeats": 2}]
                ),
                "plans/c25k/other.json": plan_file(uid=None, name="Unused", steps=[]),
            },
        )
        added = app_client.post(
            "/api/v1/split-sources",
            headers=auth_headers,
            json={"url": "https://git.example.org/me/plans", "path": "plans"},
        )
        assert added.status_code == 201, added.text
        source_id = added.json()["source"]["id"]
        plan = next(p for p in _plans(app_client, auth_headers) if p["name"] == "Couch to 5K")
        _start(app_client, auth_headers, plan["id"])
        removed = app_client.delete(f"/api/v1/split-sources/{source_id}", headers=auth_headers)
        assert removed.status_code == 204, removed.text
        [kept] = _plans(app_client, auth_headers)
        assert kept["id"] == plan["id"]
        assert kept["read_only"] is False
        # Its run plan went with the repo.
        assert kept["steps"][0]["split_config_status"] == "missing"

    def test_deleting_a_user_with_templates(self, app_client, auth_headers, monkeypatch):
        stub = install_stub(monkeypatch)
        stub.serve("example/split-templates", _repo())
        user_id = create_user("runner@example.com", "Runner")
        headers = bearer_headers(app_client, "runner@example.com", OTHER_USER_PASSWORD)
        _sync(app_client, headers, _default_source(app_client, headers)["id"])
        plan = _template(app_client, headers)
        attempt = _start(app_client, headers, plan["id"])
        _mark_done(app_client, headers, attempt["id"], plan["steps"][0]["id"], "t1")
        response = app_client.delete(f"/api/v1/admin/users/{user_id}", headers=auth_headers)
        assert response.status_code == 204, response.text


class TestCopy:
    def test_copy_makes_an_editable_own_plan(self, app_client, auth_headers, monkeypatch):
        _synced(app_client, auth_headers, monkeypatch)
        plan = _template(app_client, auth_headers)
        response = app_client.post(
            f"/api/v1/training-plans/{plan['id']}/copy", headers=auth_headers
        )
        assert response.status_code == 201, response.text
        copy = response.json()
        assert copy["id"] != plan["id"]
        assert copy["uid"] != plan["uid"]
        assert copy["read_only"] is False
        assert copy["name"] == "Couch to 5K"
        assert copy["description"] == "Nine weeks"
        assert [(s["split_config_id"], s["repeats"], s["label"]) for s in copy["steps"]] == [
            (s["split_config_id"], s["repeats"], s["label"]) for s in plan["steps"]
        ]
        assert copy["active_attempt"] is None
        again = app_client.post(f"/api/v1/training-plans/{plan['id']}/copy", headers=auth_headers)
        assert again.json()["name"] == "Couch to 5K (copy)"
        edited = app_client.patch(
            f"/api/v1/training-plans/{copy['id']}", headers=auth_headers, json={"name": "Mine"}
        )
        assert edited.status_code == 200, edited.text

    def test_copy_of_someone_elses_plan_is_not_found(self, app_client, auth_headers, monkeypatch):
        _synced(app_client, auth_headers, monkeypatch)
        plan = _template(app_client, auth_headers)
        create_user("other@example.com", "Other")
        other = bearer_headers(app_client, "other@example.com", OTHER_USER_PASSWORD)
        response = app_client.post(f"/api/v1/training-plans/{plan['id']}/copy", headers=other)
        assert response.status_code == 404


def _own_plan(client, headers, name: str = "Base building") -> dict:
    config = client.post(
        "/api/v1/split-configs",
        headers=headers,
        json={
            "name": "Easy 3k",
            "folder": "Base",
            "plan": {
                "split_type": "distance_km",
                "split_value": 1,
                "custom_splits": [[3000, None]],
            },
        },
    )
    assert config.status_code == 200, config.text
    response = client.post(
        "/api/v1/training-plans",
        headers=headers,
        json={
            "name": name,
            "description": "Build up",
            "steps": [
                {"split_config_id": config.json()["id"], "repeats": 4, "label": "Block 1"},
            ],
        },
    )
    assert response.status_code == 201, response.text
    return dict(response.json())


def _export(client, headers, *ids: str) -> dict:
    query = "&".join(f"id={i}" for i in ids)
    response = client.get(f"/api/v1/training-plans/export?{query}", headers=headers)
    assert response.status_code == 200, response.text
    assert response.headers["content-disposition"].startswith("attachment;")
    return dict(response.json())


def _import(client, headers, document: object) -> dict:
    response = client.post("/api/v1/training-plans/import", headers=headers, json=document)
    assert response.status_code == 200, response.text
    return dict(response.json())


class TestExportImport:
    def test_export_carries_the_run_plans(self, app_client, auth_headers):
        plan = _own_plan(app_client, auth_headers)
        document = _export(app_client, auth_headers)
        assert document["format"] == "sat-training-plans"
        assert document["version"] == 1
        [exported] = document["training_plans"]
        assert exported["uid"] == plan["uid"]
        assert exported["name"] == "Base building"
        assert exported["description"] == "Build up"
        [step] = exported["steps"]
        assert step["uid"] == plan["steps"][0]["uid"]
        assert step["label"] == "Block 1"
        assert step["repeats"] == 4
        [run_plan] = document["run_plans"]
        assert step["run_plan_uid"] == run_plan["uid"]
        assert run_plan["name"] == "Easy 3k"
        assert run_plan["folder"] == "Base"
        assert run_plan["plan"]["custom_splits"] == [[3000.0, None]]

    def test_import_on_another_account_is_complete(self, app_client, auth_headers):
        _own_plan(app_client, auth_headers)
        document = _export(app_client, auth_headers)
        create_user("other@example.com", "Other")
        other = bearer_headers(app_client, "other@example.com", OTHER_USER_PASSWORD)
        result = _import(app_client, other, document)
        assert result == {
            "created": 1,
            "updated": 0,
            "renamed": [],
            "run_plans_created": 1,
            "errors": [],
        }
        [plan] = _plans(app_client, other)
        assert plan["name"] == "Base building"
        [step] = plan["steps"]
        assert step["split_config_status"] == "ok"
        assert step["split_config"]["name"] == "Easy 3k"
        assert step["split_config"]["folder"] == "Base"
        # Importing again replaces it, and reuses the run plan.
        again = _import(app_client, other, document)
        assert (again["created"], again["updated"], again["run_plans_created"]) == (0, 1, 0)
        assert len(_plans(app_client, other)) == 1
        configs = app_client.get("/api/v1/split-configs", headers=other).json()["configs"]
        assert [c["name"] for c in configs] == ["Easy 3k"]

    def test_reimport_keeps_ticks_and_never_changes_run_plans(self, app_client, auth_headers):
        plan = _own_plan(app_client, auth_headers)
        document = _export(app_client, auth_headers)
        attempt = _start(app_client, auth_headers, plan["id"])
        _mark_done(app_client, auth_headers, attempt["id"], plan["steps"][0]["id"], "t1")
        document["training_plans"][0]["steps"][0]["label"] = "First block"
        document["run_plans"][0]["name"] = "Renamed in the file"
        result = _import(app_client, auth_headers, document)
        assert (result["created"], result["updated"], result["run_plans_created"]) == (0, 1, 0)
        [got] = _plans(app_client, auth_headers)
        assert got["steps"][0]["id"] == plan["steps"][0]["id"]
        assert got["steps"][0]["label"] == "First block"
        assert got["active_attempt"]["done"] == 1
        assert got["steps"][0]["split_config"]["name"] == "Easy 3k"

    def test_new_plan_with_a_taken_name_is_renamed(self, app_client, auth_headers):
        _own_plan(app_client, auth_headers)
        document = _export(app_client, auth_headers)
        document["training_plans"][0]["uid"] = "44444444-0000-4000-8000-000000000001"
        result = _import(app_client, auth_headers, document)
        assert result["created"] == 1
        assert result["renamed"] == ["Base building → Base building (2)"]

    def test_a_carried_run_plan_with_a_taken_name_is_reported(self, app_client, auth_headers):
        _own_plan(app_client, auth_headers)
        document = _export(app_client, auth_headers)
        create_user("other@example.com", "Other")
        other = bearer_headers(app_client, "other@example.com", OTHER_USER_PASSWORD)
        taken = app_client.post(
            "/api/v1/split-configs",
            headers=other,
            json={
                "name": "Easy 3k",
                "plan": {"split_type": "distance_km", "split_value": 1, "custom_splits": []},
            },
        )
        assert taken.status_code == 200, taken.text
        result = _import(app_client, other, document)
        assert result["run_plans_created"] == 1
        assert result["renamed"] == ["Run plan Easy 3k → Easy 3k (2)"]

    def test_template_export_resolves_to_templates_on_import(
        self, app_client, auth_headers, monkeypatch
    ):
        _stub, _source, _ = _synced(app_client, auth_headers, monkeypatch)
        plan = _template(app_client, auth_headers)
        document = _export(app_client, auth_headers, plan["id"])
        assert [r["uid"] for r in document["run_plans"]] == [C25K_W1, C25K_W2]
        assert {r["folder"] for r in document["run_plans"]} == {"Couch to 5K"}
        create_user("other@example.com", "Other")
        other = bearer_headers(app_client, "other@example.com", OTHER_USER_PASSWORD)
        _sync(app_client, other, _default_source(app_client, other)["id"])
        result = _import(app_client, other, document)
        assert (result["created"], result["run_plans_created"]) == (1, 0)
        imported = next(p for p in _plans(app_client, other) if not p["read_only"])
        template = _template(app_client, other)
        assert [s["split_config_id"] for s in imported["steps"]] == [
            s["split_config_id"] for s in template["steps"]
        ]
        assert imported["name"] == "Couch to 5K"

    def test_export_all_leaves_out_templates(self, app_client, auth_headers, monkeypatch):
        _synced(app_client, auth_headers, monkeypatch)
        _own_plan(app_client, auth_headers)
        document = _export(app_client, auth_headers)
        assert [p["name"] for p in document["training_plans"]] == ["Base building"]

    def test_single_file_with_an_unknown_run_plan(self, app_client, auth_headers):
        document = json.loads(
            plan_file([{"label": "W1", "run_plan_uid": UNKNOWN_RUN_PLAN, "repeats": 2}])
        )
        result = _import(app_client, auth_headers, document)
        assert result["created"] == 1
        assert result["errors"] == [
            "Couch to 5K: the run plan for step 1 wasn't in the file or on this server, "
            "so it shows as missing"
        ]
        [plan] = _plans(app_client, auth_headers)
        assert plan["steps"][0]["split_config_status"] == "missing"

    def test_bad_entries_are_skipped(self, app_client, auth_headers):
        document = {
            "format": "sat-training-plans",
            "version": 1,
            "training_plans": [{"name": "Good", "steps": []}, {"name": "", "steps": []}],
            "run_plans": [{"name": "Broken", "plan": {}}],
        }
        result = _import(app_client, auth_headers, document)
        assert result["created"] == 1
        assert len(result["errors"]) == 2
        assert all(e.startswith("Skipped ") for e in result["errors"])

    def test_not_a_training_plan_file(self, app_client, auth_headers):
        response = app_client.post(
            "/api/v1/training-plans/import",
            headers=auth_headers,
            json={"format": "sat-split-configs", "version": 1, "configs": []},
        )
        assert response.status_code == 422
        assert response.json()["error"]["code"] == "invalid_file"

    def test_export_of_an_unknown_plan(self, app_client, auth_headers):
        response = app_client.get("/api/v1/training-plans/export?id=nope", headers=auth_headers)
        assert response.status_code == 404


def test_templates_are_per_user(app_client, auth_headers, monkeypatch) -> None:
    """Each user's sync writes their own template rows."""
    from app.db import get_session_factory
    from app.models.training_plan import TrainingPlan

    stub = install_stub(monkeypatch)
    stub.serve("example/split-templates", _repo())
    create_user("other@example.com", "Other")
    other = bearer_headers(app_client, "other@example.com", OTHER_USER_PASSWORD)
    for headers in (auth_headers, other):
        _sync(app_client, headers, _default_source(app_client, headers)["id"])
    mine, theirs = _template(app_client, auth_headers), _template(app_client, other)
    assert mine["id"] != theirs["id"]
    assert mine["uid"] == theirs["uid"] == PLAN_UID
    with get_session_factory()() as session:
        rows = session.execute(select(TrainingPlan).where(TrainingPlan.uid == PLAN_UID)).scalars()
        assert len(list(rows)) == 2


class TestWeb:
    """The web pages (issue #313): templates listed by folder with Copy,
    their page without Edit/Delete, and import/export."""

    def _login(self, client) -> None:
        from tests.conftest import web_login

        web_login(client, "admin@example.com", "admin-password-123")

    def test_first_visit_syncs_and_lists_templates(self, app_client, auth_headers, monkeypatch):
        stub = install_stub(monkeypatch)
        stub.serve("example/split-templates", _repo())
        self._login(app_client)
        page = app_client.get("/training-plans")
        assert page.status_code == 200
        assert 'data-testid="template-training-plans"' in page.text
        assert "Couch to 5K" in page.text
        assert "/copy" in page.text
        # The Plans tabs: run plans, training plans (this one) and the library.
        assert 'href="/training-plans" class="list-tab active" aria-current="page"' in page.text
        assert 'href="/split-configs/library" class="list-tab">Library</a>' in page.text
        assert 'href="/split-configs" class="list-tab">Run plans</a>' in page.text
        library = app_client.get("/split-configs/library").text
        assert "1 training plan" in library

    def test_template_page_offers_copy_not_edit(self, app_client, auth_headers, monkeypatch):
        from tests.conftest import HTMX

        _synced(app_client, auth_headers, monkeypatch)
        plan = _template(app_client, auth_headers)
        self._login(app_client)
        page = app_client.get(f"/training-plans/{plan['id']}").text
        assert 'data-testid="template-note"' in page
        assert f"/training-plans/{plan['id']}/edit" not in page
        assert f'hx-delete="/training-plans/{plan["id"]}"' not in page
        assert app_client.get(f"/training-plans/{plan['id']}/edit").status_code == 404
        assert app_client.delete(f"/training-plans/{plan['id']}", headers=HTMX).status_code == 403
        saved = app_client.post(
            "/training-plans",
            headers=HTMX,
            data={"plan_id": plan["id"], "name": "Mine", "description": ""},
        )
        assert saved.status_code == 403
        copied = app_client.post(f"/training-plans/{plan['id']}/copy", headers=HTMX)
        assert copied.status_code == 200
        target = copied.headers["HX-Redirect"]
        assert target.endswith("/edit")
        assert app_client.get(target).status_code == 200

    def test_copy_needs_the_htmx_header(self, app_client, auth_headers):
        self._login(app_client)
        assert app_client.post("/training-plans/x/copy").status_code == 403
        assert app_client.post("/training-plans/import").status_code == 403

    def test_export_and_import(self, app_client, auth_headers):
        from tests.conftest import HTMX

        plan = _own_plan(app_client, auth_headers)
        self._login(app_client)
        assert "Export all my training plans" in app_client.get("/training-plans").text
        exported = app_client.get(f"/training-plans/export?id={plan['id']}")
        assert exported.status_code == 200
        assert 'filename="Base-building.json"' in exported.headers["content-disposition"]
        document = exported.json()
        document["training_plans"][0]["uid"] = "44444444-0000-4000-8000-000000000002"
        imported = app_client.post(
            "/training-plans/import",
            headers=HTMX,
            files={"file": ("plans.json", json.dumps(document).encode(), "application/json")},
        )
        assert imported.status_code == 200
        assert 'data-testid="training-plan-import-result"' in imported.text
        assert "1 new, 0 replaced" in imported.text
        assert "Base building → Base building (2)" in imported.text

    def test_import_of_a_bad_file(self, app_client, auth_headers):
        from tests.conftest import HTMX

        self._login(app_client)
        response = app_client.post(
            "/training-plans/import",
            headers=HTMX,
            files={"file": ("x.json", b"not json", "application/json")},
        )
        assert response.status_code == 400
        assert "Couldn&#39;t import x.json: not valid JSON" in response.text


def test_plans_tabs_on_run_plans_and_library(app_client, auth_headers) -> None:
    """One "Plans" entry in the nav; each Plans page marks its own tab."""
    from tests.conftest import web_login

    web_login(app_client, "admin@example.com", "admin-password-123")
    run_plans = app_client.get("/split-configs").text
    assert '<a href="/split-configs">Plans</a>' in run_plans
    assert 'href="/split-configs" class="list-tab active" aria-current="page"' in run_plans
    library = app_client.get("/split-configs/library").text
    assert 'href="/split-configs/library" class="list-tab active" aria-current="page"' in library
    assert "Back to run plans" not in library
