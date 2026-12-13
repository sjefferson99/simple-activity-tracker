"""Editable split library templates (issue #298, docs/SPLIT-LIBRARY-PLAN.md
§6, API level 12): a customisation saved on top of a template's repo
original, reset, copy original/current, sync keeping it (and the "original
updated" hint), and a modified template whose file is deleted upstream
becoming an own config."""

import json

from tests.split_library_helpers import (
    C25K_W1,
    C25K_W2,
    INTERVAL,
    config_file,
    default_repo_files,
    install_stub,
)

ROLLING = {
    "split_type": "distance_km",
    "split_value": 1,
    "rolling_target_mps": 2.5,
    "custom_splits": [],
    "targets_as": "pace",
}


def _configs(client, headers):
    response = client.get("/api/v1/split-configs", headers=headers)
    assert response.status_code == 200, response.text
    return response.json()["configs"]


def _by_uid(client, headers, uid):
    return next(c for c in _configs(client, headers) if c["uid"] == uid)


def _setup(app_client, auth_headers, monkeypatch, files=None):
    stub = install_stub(monkeypatch)
    stub.serve("example/split-templates", files or default_repo_files())
    sources = app_client.get("/api/v1/split-sources", headers=auth_headers).json()["sources"]
    source = next(s for s in sources if s["is_default"])
    _sync(app_client, auth_headers, source["id"])
    return stub, source


def _sync(client, headers, source_id):
    response = client.post(f"/api/v1/split-sources/{source_id}/sync", headers=headers)
    assert response.status_code == 200, response.text
    return response.json()


def _customise(client, headers, config_id, **body):
    return client.patch(
        f"/api/v1/split-configs/{config_id}/customisation", headers=headers, json=body
    )


class TestCustomise:
    def test_customise_name_and_plan(self, app_client, auth_headers, monkeypatch):
        _setup(app_client, auth_headers, monkeypatch)
        template = _by_uid(app_client, auth_headers, C25K_W1)
        assert template["customisable"] is True
        assert template["modified"] is False
        assert template["read_only"] is True
        response = _customise(
            app_client, auth_headers, template["id"], name="My week 1", plan=ROLLING
        )
        assert response.status_code == 200, response.text
        body = response.json()
        assert body["id"] == template["id"]
        assert body["name"] == "My week 1"
        assert body["plan"]["rolling_target_mps"] == 2.5
        assert body["modified"] is True
        assert body["original_name"] == "C25K week 1 run 1"
        assert body["original_updated"] is False
        # Still in the repo's folder, still a template.
        assert body["folder"] == "couch-to-5k"
        assert body["folder_name"] == "Couch to 5K"
        assert body["read_only"] is True
        assert body["source"]["name"]
        # The list and GET show the customised version.
        listed = _by_uid(app_client, auth_headers, C25K_W1)
        assert listed["name"] == "My week 1"
        assert listed["plan"]["split_type"] == "distance_km"
        got = app_client.get(f"/api/v1/split-configs/{template['id']}", headers=auth_headers)
        assert got.json()["name"] == "My week 1"

    def test_omitted_fields_keep_current_values(self, app_client, auth_headers, monkeypatch):
        _setup(app_client, auth_headers, monkeypatch)
        template = _by_uid(app_client, auth_headers, C25K_W1)
        body = _customise(app_client, auth_headers, template["id"], plan=ROLLING).json()
        assert body["name"] == "C25K week 1 run 1"
        assert body["modified"] is True
        body = _customise(app_client, auth_headers, template["id"], name="Renamed").json()
        assert body["name"] == "Renamed"
        assert body["plan"]["split_type"] == "distance_km"

    def test_folder_is_ignored(self, app_client, auth_headers, monkeypatch):
        _setup(app_client, auth_headers, monkeypatch)
        template = _by_uid(app_client, auth_headers, C25K_W1)
        body = _customise(
            app_client, auth_headers, template["id"], name="Mine", folder="Elsewhere"
        ).json()
        assert body["folder"] == "couch-to-5k"

    def test_saving_the_original_drops_the_customisation(
        self, app_client, auth_headers, monkeypatch
    ):
        _setup(app_client, auth_headers, monkeypatch)
        template = _by_uid(app_client, auth_headers, C25K_W1)
        _customise(app_client, auth_headers, template["id"], name="Mine")
        body = _customise(
            app_client,
            auth_headers,
            template["id"],
            name=template["name"],
            plan=template["plan"],
        ).json()
        assert body["modified"] is False
        assert body["original_name"] is None

    def test_own_config_is_not_customisable(self, app_client, auth_headers):
        own = app_client.post(
            "/api/v1/split-configs", headers=auth_headers, json={"name": "Own", "plan": ROLLING}
        ).json()
        assert own["customisable"] is False
        response = _customise(app_client, auth_headers, own["id"], name="X")
        assert response.status_code == 409
        assert response.json()["error"]["code"] == "not_template"
        response = app_client.delete(
            f"/api/v1/split-configs/{own['id']}/customisation", headers=auth_headers
        )
        assert response.status_code == 409

    def test_unknown_config_is_404(self, app_client, auth_headers):
        missing = "00000000-0000-0000-0000-000000000000"
        assert _customise(app_client, auth_headers, missing, name="X").status_code == 404
        assert (
            app_client.post(f"/api/v1/split-configs/{missing}/copy", headers=auth_headers)
        ).status_code == 404

    def test_old_app_paths_still_refuse_templates(self, app_client, auth_headers, monkeypatch):
        """T4: an older app's PATCH/DELETE of a template, modified or not,
        is still a 403."""
        _setup(app_client, auth_headers, monkeypatch)
        template = _by_uid(app_client, auth_headers, C25K_W1)
        _customise(app_client, auth_headers, template["id"], name="Mine")
        response = app_client.patch(
            f"/api/v1/split-configs/{template['id']}", headers=auth_headers, json={"plan": ROLLING}
        )
        assert response.status_code == 403
        response = app_client.delete(
            f"/api/v1/split-configs/{template['id']}", headers=auth_headers
        )
        assert response.status_code == 403
        # What an older app reads: the customised name and plan.
        listed = _by_uid(app_client, auth_headers, C25K_W1)
        assert listed["name"] == "Mine"


class TestNameUniqueness:
    """T9: a modified template's name is unique among the user's configs;
    an unmodified template's isn't counted."""

    def test_customised_name_clashing_with_own_config(self, app_client, auth_headers, monkeypatch):
        _setup(app_client, auth_headers, monkeypatch)
        app_client.post(
            "/api/v1/split-configs", headers=auth_headers, json={"name": "Hills", "plan": ROLLING}
        )
        template = _by_uid(app_client, auth_headers, C25K_W1)
        response = _customise(app_client, auth_headers, template["id"], name="Hills")
        assert response.status_code == 409
        assert response.json()["error"]["code"] == "name_conflict"
        assert _by_uid(app_client, auth_headers, C25K_W1)["modified"] is False

    def test_customised_name_clashing_with_another_modified_template(
        self, app_client, auth_headers, monkeypatch
    ):
        _setup(app_client, auth_headers, monkeypatch)
        week1 = _by_uid(app_client, auth_headers, C25K_W1)
        week2 = _by_uid(app_client, auth_headers, C25K_W2)
        assert _customise(app_client, auth_headers, week1["id"], name="Mine").status_code == 200
        assert _customise(app_client, auth_headers, week2["id"], name="Mine").status_code == 409
        # Its own name is fine to keep.
        assert (
            _customise(app_client, auth_headers, week1["id"], name="Mine", plan=ROLLING)
        ).status_code == 200

    def test_plan_only_change_still_needs_a_free_name(self, app_client, auth_headers, monkeypatch):
        _setup(app_client, auth_headers, monkeypatch)
        app_client.post(
            "/api/v1/split-configs",
            headers=auth_headers,
            json={"name": "Fartlek", "plan": ROLLING},
        )
        template = _by_uid(app_client, auth_headers, INTERVAL)
        response = _customise(app_client, auth_headers, template["id"], plan=ROLLING)
        assert response.status_code == 409

    def test_own_create_clashing_with_modified_template(
        self, app_client, auth_headers, monkeypatch
    ):
        _setup(app_client, auth_headers, monkeypatch)
        template = _by_uid(app_client, auth_headers, C25K_W1)
        _customise(app_client, auth_headers, template["id"], name="Mine")
        for overwrite in (False, True):
            response = app_client.post(
                "/api/v1/split-configs",
                headers=auth_headers,
                json={"name": "Mine", "plan": ROLLING, "overwrite": overwrite},
            )
            assert response.status_code == 422, response.text
            assert response.json()["error"]["code"] == "name_taken"
        # The template's original name is free again for own configs.
        response = app_client.post(
            "/api/v1/split-configs",
            headers=auth_headers,
            json={"name": "C25K week 1 run 1", "plan": ROLLING},
        )
        assert response.status_code == 200

    def test_own_rename_clashing_with_modified_template(
        self, app_client, auth_headers, monkeypatch
    ):
        _setup(app_client, auth_headers, monkeypatch)
        template = _by_uid(app_client, auth_headers, C25K_W1)
        _customise(app_client, auth_headers, template["id"], name="Mine")
        own = app_client.post(
            "/api/v1/split-configs", headers=auth_headers, json={"name": "Own", "plan": ROLLING}
        ).json()
        response = app_client.patch(
            f"/api/v1/split-configs/{own['id']}", headers=auth_headers, json={"name": "Mine"}
        )
        assert response.status_code == 409

    def test_import_renames_around_modified_template(self, app_client, auth_headers, monkeypatch):
        _setup(app_client, auth_headers, monkeypatch)
        template = _by_uid(app_client, auth_headers, C25K_W1)
        _customise(app_client, auth_headers, template["id"], name="Mine")
        response = app_client.post(
            "/api/v1/split-configs/import",
            headers=auth_headers,
            json={"format": "sat-split-config", "version": 1, "name": "Mine", "plan": ROLLING},
        )
        assert response.json()["renamed"] == ["Mine → Mine (2)"]


class TestResetAndCopy:
    def test_reset_brings_back_the_original(self, app_client, auth_headers, monkeypatch):
        _setup(app_client, auth_headers, monkeypatch)
        template = _by_uid(app_client, auth_headers, C25K_W1)
        _customise(app_client, auth_headers, template["id"], name="Mine", plan=ROLLING)
        response = app_client.delete(
            f"/api/v1/split-configs/{template['id']}/customisation", headers=auth_headers
        )
        assert response.status_code == 200
        body = response.json()
        assert body["modified"] is False
        assert body["name"] == template["name"]
        assert body["plan"] == template["plan"]
        # Resetting one that isn't modified is fine.
        response = app_client.delete(
            f"/api/v1/split-configs/{template['id']}/customisation", headers=auth_headers
        )
        assert response.status_code == 200

    def test_copy_original_and_current(self, app_client, auth_headers, monkeypatch):
        _setup(app_client, auth_headers, monkeypatch)
        template = _by_uid(app_client, auth_headers, C25K_W1)
        _customise(app_client, auth_headers, template["id"], name="Mine", plan=ROLLING)
        response = app_client.post(
            f"/api/v1/split-configs/{template['id']}/copy",
            headers=auth_headers,
            json={"version": "original"},
        )
        assert response.status_code == 201, response.text
        original = response.json()
        assert original["name"] == "C25K week 1 run 1"
        assert original["plan"]["split_type"] == "time_min"
        assert original["folder"] is None
        assert original["read_only"] is False
        assert original["customisable"] is False
        assert original["uid"] != template["uid"]
        current = app_client.post(
            f"/api/v1/split-configs/{template['id']}/copy",
            headers=auth_headers,
            json={"version": "current"},
        ).json()
        assert current["name"] == "Mine (copy)"
        assert current["plan"]["split_type"] == "distance_km"
        assert current["folder"] is None
        # The default is current; names stay free.
        again = app_client.post(
            f"/api/v1/split-configs/{template['id']}/copy", headers=auth_headers
        ).json()
        assert again["name"] == "Mine (copy 2)"
        # The template itself is unchanged.
        assert _by_uid(app_client, auth_headers, C25K_W1)["name"] == "Mine"

    def test_copy_original_name_taken_by_own_config(self, app_client, auth_headers, monkeypatch):
        _setup(app_client, auth_headers, monkeypatch)
        template = _by_uid(app_client, auth_headers, C25K_W1)
        app_client.post(
            f"/api/v1/split-configs/{template['id']}/copy",
            headers=auth_headers,
            json={"version": "original"},
        )
        second = app_client.post(
            f"/api/v1/split-configs/{template['id']}/copy",
            headers=auth_headers,
            json={"version": "original"},
        ).json()
        assert second["name"] == "C25K week 1 run 1 (copy)"


class TestSync:
    def test_customisation_survives_resync_and_hints_at_updates(
        self, app_client, auth_headers, monkeypatch
    ):
        stub, source = _setup(app_client, auth_headers, monkeypatch)
        template = _by_uid(app_client, auth_headers, C25K_W1)
        _customise(app_client, auth_headers, template["id"], name="Mine", plan=ROLLING)
        # Unchanged upstream: no hint.
        _sync(app_client, auth_headers, source["id"])
        assert _by_uid(app_client, auth_headers, C25K_W1)["original_updated"] is False
        # Renamed, moved and changed upstream, same uid.
        files = default_repo_files()
        del files["splits/couch-to-5k/week-1-run-1.json"]
        files["splits/c25k-v2/w1r1.json"] = config_file(
            "C25K W1R1", C25K_W1, custom_splits=[[600, 1.667]]
        )
        stub.serve("example/split-templates", files)
        _sync(app_client, auth_headers, source["id"])
        after = _by_uid(app_client, auth_headers, C25K_W1)
        assert after["id"] == template["id"]
        assert after["name"] == "Mine"
        assert after["plan"]["split_type"] == "distance_km"
        assert after["modified"] is True
        assert after["original_updated"] is True
        assert after["original_name"] == "C25K W1R1"
        assert after["folder"] == "c25k-v2"
        # Saving the customisation again clears the hint; reset brings back
        # the new original.
        body = _customise(app_client, auth_headers, template["id"], name="Mine 2").json()
        assert body["original_updated"] is False
        body = app_client.delete(
            f"/api/v1/split-configs/{template['id']}/customisation", headers=auth_headers
        ).json()
        assert body["name"] == "C25K W1R1"
        assert body["plan"]["custom_splits"] == [[600.0, 1.667]]
        assert body["original_updated"] is False

    def test_hiding_and_showing_keeps_the_customisation(
        self, app_client, auth_headers, monkeypatch
    ):
        _, source = _setup(app_client, auth_headers, monkeypatch)
        template = _by_uid(app_client, auth_headers, C25K_W1)
        _customise(app_client, auth_headers, template["id"], name="Mine")
        sources = app_client.get("/api/v1/split-sources", headers=auth_headers).json()["sources"]
        folder = next(f for f in sources[0]["folders"] if f["folder"] == "couch-to-5k")
        url = f"/api/v1/split-sources/{source['id']}/folders/{folder['id']}"
        app_client.patch(url, headers=auth_headers, json={"enabled": False})
        assert all(c["uid"] != C25K_W1 for c in _configs(app_client, auth_headers))
        # Still counts towards name uniqueness while hidden.
        response = app_client.post(
            "/api/v1/split-configs", headers=auth_headers, json={"name": "Mine", "plan": ROLLING}
        )
        assert response.status_code == 422
        app_client.patch(url, headers=auth_headers, json={"enabled": True})
        assert _by_uid(app_client, auth_headers, C25K_W1)["name"] == "Mine"

    def test_deleted_upstream_becomes_own_config(self, app_client, auth_headers, monkeypatch):
        """T3: kept, moved to the default folder, a standard own config with
        a note; an unmodified template just goes."""
        stub, source = _setup(app_client, auth_headers, monkeypatch)
        template = _by_uid(app_client, auth_headers, C25K_W1)
        _customise(app_client, auth_headers, template["id"], name="Mine", plan=ROLLING)
        files = default_repo_files()
        del files["splits/couch-to-5k/week-1-run-1.json"]
        del files["splits/couch-to-5k/week-2-run-1.json"]
        stub.serve("example/split-templates", files)
        result = _sync(app_client, auth_headers, source["id"])
        assert result["removed"] == 2
        configs = _configs(app_client, auth_headers)
        assert all(c["uid"] != C25K_W2 for c in configs)
        kept = next(c for c in configs if c["id"] == template["id"])
        assert kept["name"] == "Mine"
        assert kept["plan"]["split_type"] == "distance_km"
        assert kept["folder"] is None
        assert kept["read_only"] is False
        assert kept["customisable"] is False
        assert kept["modified"] is False
        assert kept["source"] is None
        assert "original template was deleted from the repo" in kept["template_note"]
        # The normal own-config actions work on it.
        response = app_client.patch(
            f"/api/v1/split-configs/{kept['id']}", headers=auth_headers, json={"name": "Renamed"}
        )
        assert response.status_code == 200
        # The repo's folder is gone with its templates.
        folders = {f["folder"] for f in result["source"]["folders"]}
        assert "couch-to-5k" not in folders

    def test_deleted_upstream_with_an_own_config_on_its_uid(
        self, app_client, auth_headers, monkeypatch
    ):
        stub, source = _setup(app_client, auth_headers, monkeypatch)
        template = _by_uid(app_client, auth_headers, C25K_W1)
        # An own config carrying the template's uid (an imported export).
        app_client.post(
            "/api/v1/split-configs/import",
            headers=auth_headers,
            json={
                "format": "sat-split-config",
                "version": 1,
                "uid": C25K_W1,
                "name": "Imported",
                "plan": ROLLING,
            },
        )
        _customise(app_client, auth_headers, template["id"], name="Mine")
        files = default_repo_files()
        del files["splits/couch-to-5k/week-1-run-1.json"]
        stub.serve("example/split-templates", files)
        _sync(app_client, auth_headers, source["id"])
        configs = _configs(app_client, auth_headers)
        kept = next(c for c in configs if c["id"] == template["id"])
        assert kept["uid"] != C25K_W1
        assert {c["name"] for c in configs} >= {"Mine", "Imported"}

    def test_removing_the_repo_keeps_modified_templates(
        self, app_client, auth_headers, monkeypatch
    ):
        stub = install_stub(monkeypatch, default_repo=None)
        stub.serve("o/club", default_repo_files())
        response = app_client.post(
            "/api/v1/split-sources",
            headers=auth_headers,
            json={"url": "https://github.com/o/club"},
        )
        source_id = response.json()["source"]["id"]
        template = _by_uid(app_client, auth_headers, C25K_W1)
        _customise(app_client, auth_headers, template["id"], name="Mine")
        response = app_client.delete(f"/api/v1/split-sources/{source_id}", headers=auth_headers)
        assert response.status_code == 204
        configs = _configs(app_client, auth_headers)
        assert [c["name"] for c in configs] == ["Mine"]
        assert "template repo was removed" in configs[0]["template_note"]


class TestExport:
    def test_modified_template_exports_like_an_own_config(
        self, app_client, auth_headers, monkeypatch
    ):
        """T6."""
        _setup(app_client, auth_headers, monkeypatch)
        template = _by_uid(app_client, auth_headers, C25K_W1)
        _customise(app_client, auth_headers, template["id"], name="Mine", plan=ROLLING)
        one = json.loads(
            app_client.get(
                f"/api/v1/split-configs/export?id={template['id']}", headers=auth_headers
            ).text
        )
        assert one["name"] == "Mine"
        assert one["plan"]["rolling_target_mps"] == 2.5
        assert one["uid"] == C25K_W1
        own = app_client.post(
            "/api/v1/split-configs", headers=auth_headers, json={"name": "Own", "plan": ROLLING}
        ).json()
        own_file = json.loads(
            app_client.get(
                f"/api/v1/split-configs/export?id={own['id']}", headers=auth_headers
            ).text
        )
        assert set(own_file) == set(one)
        assert own_file["plan"] == one["plan"]
        # Export everything includes it, under its folder's name; unmodified
        # templates stay out.
        bundle = json.loads(
            app_client.get("/api/v1/split-configs/export", headers=auth_headers).text
        )
        entries = {c["name"]: c for c in bundle["configs"]}
        assert set(entries) == {"Own", "Mine"}
        assert entries["Mine"]["folder"] == "Couch to 5K"
