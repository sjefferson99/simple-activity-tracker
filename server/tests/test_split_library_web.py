"""Web pages for the split library (issue #143): the splits page grouped by
folder with read-only templates, the template view and Copy, the folder
field, and the library page (repos, folder switches, import/export)."""

import json
import re

from tests.split_library_helpers import (
    C25K_W1,
    HTMX,
    config_file,
    default_repo_files,
    install_stub,
)


def _login(client):
    response = client.post(
        "/login",
        headers=HTMX,
        data={"email": "admin@example.com", "password": "admin-password-123"},
    )
    assert response.status_code == 200
    return client


def _with_default_repo(app_client, monkeypatch):
    stub = install_stub(monkeypatch)
    stub.serve("example/split-templates", default_repo_files())
    return stub


def _template_id(client, auth_headers, uid=C25K_W1):
    configs = client.get("/api/v1/split-configs", headers=auth_headers).json()["configs"]
    return next(c["id"] for c in configs if c["uid"] == uid)


def _create(client, **fields):
    data = {
        "config_id": "",
        "name": "Hills",
        "folder": "",
        "split_type": "distance_km",
        "split_value": "1",
        "targets_as": "pace",
        "plan_kind": "rolling",
        "rolling_target": "5:00",
    }
    data.update(fields)
    return client.post("/split-configs", headers=HTMX, data=data)


class TestSplitsPage:
    def test_first_visit_syncs_default_repo_and_groups(self, app_client, auth_headers, monkeypatch):
        stub = _with_default_repo(app_client, monkeypatch)
        client = _login(app_client)
        assert _create(client, name="Hills", folder="Club").status_code == 200
        assert _create(client, name="Easy").status_code == 200
        page = client.get("/split-configs").text
        assert len(stub.requests) == 1
        headings = re.findall(r"<h2>(.*?)</h2>", page)
        assert headings == ["My run plans", "Club", "Couch to 5K", "intervals"]
        assert "C25K week 1 run 1" in page
        assert "Template" in page
        assert "from Simple Activity Tracker templates" in page
        # Templates offer View/Copy/Export, never Edit/Delete.
        template_id = _template_id(client, auth_headers)
        assert f"/split-configs/{template_id}/duplicate" in page
        assert f'hx-delete="/split-configs/{template_id}"' not in page
        # Natural order inside a group.
        assert page.index("C25K week 1 run 1") < page.index("C25K week 2 run 1")

    def test_hidden_folder_is_not_on_the_page(self, app_client, auth_headers, monkeypatch):
        _with_default_repo(app_client, monkeypatch)
        client = _login(app_client)
        client.get("/split-configs")
        sources = client.get("/api/v1/split-sources", headers=auth_headers).json()["sources"]
        folder = next(f for f in sources[0]["folders"] if f["folder"] == "couch-to-5k")
        response = client.patch(
            f"/split-configs/library/folders/{folder['id']}",
            headers=HTMX,
            data={"enabled": "false"},
        )
        assert response.status_code == 200
        page = client.get("/split-configs").text
        assert "C25K week 1 run 1" not in page
        assert "Fartlek" in page

    def test_empty_page_points_at_library(self, app_client, auth_headers):
        page = _login(app_client).get("/split-configs").text
        assert "/split-configs/library" in page
        assert "No run plans yet" in page


class TestTemplates:
    def test_editor_is_editable_with_the_folder_locked(self, app_client, auth_headers, monkeypatch):
        # Issue #298: a template opens in the normal editor and can be saved,
        # but its folder is the repo's (T1).
        _with_default_repo(app_client, monkeypatch)
        client = _login(app_client)
        client.get("/split-configs")
        template_id = _template_id(client, auth_headers)
        page = client.get(f"/split-configs/{template_id}/edit").text
        assert "<fieldset disabled" not in page
        assert ">Save</button>" in page
        assert 'data-testid="template-banner"' in page
        assert 'id="folder_choice"' not in page
        assert 'data-testid="template-folder">Couch to 5K' in page
        assert f'href="/split-configs/{template_id}/duplicate?version=original"' in page
        # Not modified yet: no Reset, a single Copy.
        assert "Reset to original" not in page
        assert "Copy current" not in page
        # A row re-render keeps the template's form.
        rerender = client.post(
            "/split-configs/custom-rows",
            headers=HTMX,
            data={"config_id": template_id, "plan_kind": "custom", "row_action": "add"},
        )
        assert 'id="folder_choice"' not in rerender.text
        assert 'data-testid="template-folder"' in rerender.text

    def test_copy_keeps_free_name_in_the_default_folder(
        self, app_client, auth_headers, monkeypatch
    ):
        # T8: Copy original / Copy current go in the default folder.
        _with_default_repo(app_client, monkeypatch)
        client = _login(app_client)
        client.get("/split-configs")
        template_id = _template_id(client, auth_headers)
        page = client.get(f"/split-configs/{template_id}/duplicate?version=original").text
        assert 'value="C25K week 1 run 1"' in page
        assert '<option value="" selected>Default (My run plans)</option>' in page
        assert 'name="folder_new"' not in page
        assert 'name="config_id" value=""' in page

    def test_save_customises_and_delete_is_refused(self, app_client, auth_headers, monkeypatch):
        _with_default_repo(app_client, monkeypatch)
        client = _login(app_client)
        client.get("/split-configs")
        template_id = _template_id(client, auth_headers)
        response = _create(client, config_id=template_id, name="My week 1", folder="Elsewhere")
        assert response.status_code == 200
        configs = client.get("/api/v1/split-configs", headers=auth_headers).json()["configs"]
        saved = next(c for c in configs if c["id"] == template_id)
        assert saved["name"] == "My week 1"
        assert saved["modified"] is True
        assert saved["original_name"] == "C25K week 1 run 1"
        # The folder is the repo's whatever the form says (T1).
        assert saved["folder"] == "couch-to-5k"
        assert saved["plan"]["rolling_target_mps"] is not None
        assert client.delete(f"/split-configs/{template_id}", headers=HTMX).status_code == 403

    def test_modified_template_list_and_editor(self, app_client, auth_headers, monkeypatch):
        _with_default_repo(app_client, monkeypatch)
        client = _login(app_client)
        client.get("/split-configs")
        template_id = _template_id(client, auth_headers)
        _create(client, config_id=template_id, name="My week 1")
        page = client.get("/split-configs").text
        assert "<td>My week 1" in page
        assert "C25K week 1 run 1</td>" not in page
        assert 'data-testid="template-modified"' in page
        assert f'hx-post="/split-configs/{template_id}/reset"' in page
        assert f"/split-configs/{template_id}/duplicate?version=original" in page
        assert f"/split-configs/{template_id}/duplicate?version=current" in page
        editor = client.get(f"/split-configs/{template_id}/edit").text
        assert 'data-testid="template-modified"' in editor
        assert 'value="My week 1"' in editor
        assert "Reset to original" in editor
        # Copy current starts from the customisation (its name is taken, by
        # itself), Copy original from the repo's version.
        current = client.get(f"/split-configs/{template_id}/duplicate?version=current").text
        assert 'value="My week 1 (copy)"' in current
        original = client.get(f"/split-configs/{template_id}/duplicate?version=original").text
        assert 'value="C25K week 1 run 1"' in original

    def test_reset_from_list_and_editor(self, app_client, auth_headers, monkeypatch):
        _with_default_repo(app_client, monkeypatch)
        client = _login(app_client)
        client.get("/split-configs")
        template_id = _template_id(client, auth_headers)
        _create(client, config_id=template_id, name="My week 1")
        response = client.post(f"/split-configs/{template_id}/reset", headers=HTMX)
        assert response.status_code == 200
        assert "<td>C25K week 1 run 1</td>" in response.text
        assert 'data-testid="template-modified"' not in response.text
        _create(client, config_id=template_id, name="My week 1")
        response = client.post(
            f"/split-configs/{template_id}/reset", headers=HTMX, data={"return_to": "editor"}
        )
        assert response.headers["HX-Redirect"] == f"/split-configs/{template_id}/edit"
        configs = client.get("/api/v1/split-configs", headers=auth_headers).json()["configs"]
        assert next(c for c in configs if c["id"] == template_id)["modified"] is False

    def test_delete_refuses_template_and_keeps_the_list(
        self, app_client, auth_headers, monkeypatch
    ):
        # Issue #330: the 403 is swapped into the list, so it carries it.
        _with_default_repo(app_client, monkeypatch)
        client = _login(app_client)
        client.get("/split-configs")
        template_id = _template_id(client, auth_headers)
        response = client.delete(f"/split-configs/{template_id}", headers=HTMX)
        assert response.status_code == 403
        assert "<td>C25K week 1 run 1</td>" in response.text
        assert 'data-testid="list-notice"' in response.text

    def test_reset_refuses_own_config(self, app_client, auth_headers):
        client = _login(app_client)
        _create(client, name="Hills")
        configs = client.get("/api/v1/split-configs", headers=auth_headers).json()["configs"]
        response = client.post(f"/split-configs/{configs[0]['id']}/reset", headers=HTMX)
        assert response.status_code == 404
        # Issue #330: htmx swaps the 404 into the list, so it carries the
        # list (and a notice), not an empty body that would blank it.
        assert "<td>Hills</td>" in response.text
        assert 'data-testid="list-notice"' in response.text
        response = client.post(
            f"/split-configs/{configs[0]['id']}/reset", headers=HTMX, data={"return_to": "editor"}
        )
        assert response.status_code == 404
        assert response.headers["HX-Redirect"] == "/split-configs"

    def test_template_name_taken_is_shown_inline(self, app_client, auth_headers, monkeypatch):
        # T9, both ways round.
        _with_default_repo(app_client, monkeypatch)
        client = _login(app_client)
        client.get("/split-configs")
        template_id = _template_id(client, auth_headers)
        assert _create(client, name="Hills").status_code == 200
        response = _create(client, config_id=template_id, name="Hills")
        assert response.status_code == 409
        assert "already exists" in response.text
        assert 'data-testid="template-folder"' in response.text
        # No "Replace it": only own configs can be replaced.
        assert ">Replace it</button>" not in response.text
        _create(client, config_id=template_id, name="Mine")
        response = _create(client, name="Mine", overwrite="true")
        assert response.status_code == 409
        assert "a modified template" in response.text
        assert ">Replace it</button>" not in response.text


class TestFolderField:
    def test_folder_saved_and_offered(self, app_client, auth_headers):
        client = _login(app_client)
        assert _create(client, name="Hills", folder=" Club ").status_code == 200
        configs = client.get("/api/v1/split-configs", headers=auth_headers).json()["configs"]
        assert configs[0]["folder"] == "Club"
        page = client.get("/split-configs/new").text
        assert '<option value="Club" >Club</option>' in page
        assert "<datalist" not in page
        edit = client.get(f"/split-configs/{configs[0]['id']}/edit").text
        assert '<option value="Club" selected>Club</option>' in edit
        assert 'name="folder_new"' not in edit

    def test_no_folder_is_labelled_as_the_default(self, app_client, auth_headers):
        # Issue #257: unfiled configs are listed under "My splits", so the
        # empty choice says so. The stored value is still no folder.
        client = _login(app_client)
        page = client.get("/split-configs/new").text
        assert '<option value="" selected>Default (My run plans)</option>' in page
        assert "No folder" not in page

    def test_folder_survives_row_rerender(self, app_client, auth_headers):
        client = _login(app_client)
        response = client.post(
            "/split-configs/custom-rows",
            headers=HTMX,
            data={"folder": "Club", "plan_kind": "custom", "row_action": "add"},
        )
        assert 'name="folder_new" value="Club"' in response.text

    def test_dropdown_new_folder_and_existing(self, app_client, auth_headers):
        client = _login(app_client)
        # Choosing "New folder…" re-renders with a name box.
        response = client.post(
            "/split-configs/custom-rows",
            headers=HTMX,
            data={"folder_choice": "__new__", "folder_new": "", "plan_kind": "rolling"},
        )
        assert '<option value="__new__" selected>' in response.text
        assert 'name="folder_new" value=""' in response.text
        # Saving with a new folder name, then into that existing folder.
        assert (
            _create(client, name="A", folder_choice="__new__", folder_new="Track").status_code
            == 200
        )
        assert (
            _create(client, name="B", folder_choice="Track", folder_new="ignored").status_code
            == 200
        )
        assert _create(client, name="C", folder_choice="", folder_new="ignored").status_code == 200
        configs = client.get("/api/v1/split-configs", headers=auth_headers).json()["configs"]
        assert {c["name"]: c["folder"] for c in configs} == {"A": "Track", "B": "Track", "C": None}


class TestLibraryPage:
    def test_renders_sources_and_folders(self, app_client, auth_headers, monkeypatch):
        _with_default_repo(app_client, monkeypatch)
        client = _login(app_client)
        client.get("/split-configs")
        page = client.get("/split-configs/library").text
        assert "Simple Activity Tracker templates" in page
        assert "Couch to 5K" in page
        assert "Nine weeks to 5K" in page
        assert "2 splits" in page
        assert "Add a template repo" in page
        # The default repo can't be removed or edited.
        assert "Remove" not in page.split("Add a template repo")[0]

    def test_add_sync_and_remove_a_repo(self, app_client, auth_headers, monkeypatch):
        stub = install_stub(monkeypatch, default_repo=None)
        stub.serve("o/club", {"splits/club/a.json": config_file("Club A")})
        client = _login(app_client)
        response = client.post(
            "/split-configs/library/sources",
            headers=HTMX,
            data={
                "url": "https://github.com/o/club",
                "ref": "main",
                "path": "splits",
                "token": "t0k",
            },
        )
        assert response.status_code == 200
        assert "o/club synced: 1 added." in response.text
        assert "private (token set)" in response.text
        assert "t0k" not in response.text
        source_id = re.search(r"/split-configs/library/sources/([0-9a-f-]{36})/sync", response.text)
        assert source_id
        response = client.post(
            f"/split-configs/library/sources/{source_id.group(1)}/sync", headers=HTMX
        )
        assert "no changes" in response.text
        response = client.delete(
            f"/split-configs/library/sources/{source_id.group(1)}", headers=HTMX
        )
        assert "Removed o/club." in response.text

    def test_add_error_keeps_form(self, app_client, auth_headers, monkeypatch):
        install_stub(monkeypatch, default_repo=None)
        client = _login(app_client)
        response = client.post(
            "/split-configs/library/sources",
            headers=HTMX,
            data={"url": "http://github.com/o/r", "ref": "dev", "path": "splits"},
        )
        assert response.status_code == 400
        assert "must start with https://" in response.text
        assert 'value="dev"' in response.text

    def test_mutations_need_htmx_header(self, app_client, auth_headers):
        client = _login(app_client)
        assert client.post("/split-configs/library/sources", data={"url": "x"}).status_code == 403
        assert client.patch("/split-configs/library/folders/x", data={}).status_code == 403
        assert (
            client.post("/split-configs/import", files={"file": ("a.json", b"{}")}).status_code
            == 403
        )

    def test_signed_out_redirects(self, app_client):
        response = app_client.get("/split-configs/library", follow_redirects=False)
        assert response.status_code == 303


class TestWebImportExport:
    def test_export_then_import_file(self, app_client, auth_headers):
        client = _login(app_client)
        _create(client, name="Hills", folder="Club")
        response = client.get("/split-configs/export")
        assert response.status_code == 200
        assert "attachment" in response.headers["content-disposition"]
        document = response.json()
        document["configs"][0]["uid"] = None
        response = client.post(
            "/split-configs/import",
            headers=HTMX,
            files={"file": ("splits.json", json.dumps(document).encode(), "application/json")},
        )
        assert response.status_code == 200
        assert "1 new" in response.text
        assert "Hills → Hills (2)" in response.text

    def test_import_rejects_non_split_file(self, app_client, auth_headers):
        client = _login(app_client)
        response = client.post(
            "/split-configs/import",
            headers=HTMX,
            files={"file": ("x.json", b"[1, 2]", "application/json")},
        )
        assert response.status_code == 400
        assert "not a run plan file" in response.text
