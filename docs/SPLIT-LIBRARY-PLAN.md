# Split library plan: folders, template repos, import/export (issue #143)

Status: implemented (#143). Editable templates (§6): implemented on branch `server-298-editable-templates`, awaiting sign-off.

Builds on saved split configs ([SPLIT-CONFIGS-PLAN.md](SPLIT-CONFIGS-PLAN.md),
#126), repeat groups (#233) and Duplicate (#231). Lays the ground for
programmes (#230).

## 0. Decisions (owner, 2026-11-24)

| # | Decision | Choice |
|---|----------|--------|
| L1 | Splits page | Shows the user's configs and subscribed templates **grouped by folder**. A "Library" link opens the management page. |
| L2 | Library page (web **and** phone) | Lists split repos ("sources"), turns each source's folders on and off, adds/edits/removes repos, syncs, and imports/exports the user's own configs. |
| L3 | Who adds repos | **Each user** manages their own sources. The project's own repo (`splits/` on `main`) is subscribed for everyone by default (`SR_SPLIT_LIBRARY_DEFAULT_REPO`; empty turns it off). The default source can be switched off, not removed. |
| L4 | Fetching | **HTTPS archive download** (tarball) from GitHub, GitLab or Gitea/Forgejo. No git binary, no new server dependency. An optional access token covers private repos. |
| L5 | ~~Templates are read-only~~ Templates are editable in place (#298, §6) | Superseded: a template's name and plan can be changed; the change is saved on top of the repo's original, which can be restored with **Reset to original**. Templates still can't be deleted (hide the folder) or moved out of their folder (copy them). **Copy original** / **Copy current** put a copy in the default folder. |
| L6 | Identity | Every config has a `uid` (existing rows are backfilled with their id). Repo files and export files carry it. Sync matches templates by `uid`, so a renamed or moved file updates in place; import matches the user's own configs by `uid`. |
| L7 | Hiding | Per **folder** (and per source). A hidden folder's templates disappear from the web list and from `GET /split-configs`, so every app, old or new, stops offering them on its next refresh. |
| L8 | Own configs in folders | A config has an optional `folder` (free text). Names stay unique per user across folders (O6 unchanged). Templates don't take part in name uniqueness, so an old app's "save as" can never overwrite one. |
| L9 | Couch to 5K | Built from the NHS 9-week plan: 5 min walk warm-up and cool-down, walks at the `walk` core pace, runs at `slow_run`, one file per distinct run plan (#299). |

## 1. File formats

**One config** (a repo file, or "Export" of a single config):

```json
{
  "format": "sat-split-config",
  "version": 1,
  "uid": "8d0c…",
  "name": "Week 1, run 1",
  "plan": { "split_type": "time_min", "split_value": 1, "custom_splits": [[300, 1.667]], "targets_as": "pace", "layout": [...] }
}
```

`plan` is exactly `SplitPlanIn`, validated the same way as an API write. A repo
file's folder comes from its path, so a `folder` key there is ignored.

**Bundle** (export of many configs, import accepts either form):

```json
{ "format": "sat-split-configs", "version": 1,
  "configs": [ { "uid": "…", "name": "…", "folder": "Intervals", "plan": {…} } ] }
```

**Repo layout:** `<path>/<folder>/<file>.json`, `path` defaulting to `splits`.
Files straight under `<path>` have no folder. An optional
`<path>/<folder>/_folder.json` (`{"name": "Couch to 5K", "description": "…"}`)
gives the folder its display name; otherwise the directory name is used. A
`uid` is optional in a repo file; without one, it's derived from the source and
file path (uuid5), which is stable until the file moves.

## 2. Server

### 2.1 Data model (one migration)

- `split_configs` gains `uid` (String 36, backfilled = `id`), `folder`
  (String 200, nullable), `source_id` (FK → `split_sources`, nullable; set =
  template). The `(user_id, name)` unique constraint becomes a partial unique
  index on `source_id IS NULL`; templates get a partial unique index on
  `(source_id, uid)`. Own configs get a unique `(user_id, uid)` partial index.
- `split_sources`: id, user_id, name, url, host_kind (`github`/`gitlab`/`gitea`),
  ref, path, token (nullable, never returned by any API or page), enabled,
  is_default, last_synced_at, last_commit, last_error, warnings (JSON list),
  created_at.
- `split_source_folders`: id, source_id, folder (path), display_name,
  description, enabled (new folders default on).
- User deletion removes all three (cascades.py). This also fixes deleting a
  user who has split configs, which used to fail on the FK.

### 2.2 Fetch and sync (`app/split_library/`)

- Archive URLs: GitHub `api.github.com/repos/o/r/tarball/<ref>`
  (`Authorization: Bearer`), GitLab `/api/v4/projects/<o%2Fr>/repository/archive.tar.gz?sha=<ref>`
  (`PRIVATE-TOKEN`), Gitea/Forgejo `/api/v1/repos/o/r/archive/<ref>.tar.gz`
  (`Authorization: token`). Host kind is auto-detected for github.com and
  gitlab.com, otherwise chosen by the user.
- **SSRF guards:** https only, no proxy. On every redirect hop, every address
  the host resolves to must be public, checked *before* connecting (so a
  closed internal port and an open one give the same answer: no port-scan
  oracle), and the connected peer is checked again before the TLS handshake
  (DNS rebinding). The token is dropped when a redirect changes host.
  `SR_SPLIT_SOURCES_ALLOW_PRIVATE_HOSTS=true` opts in to a LAN Gitea.
  `SR_SPLIT_SOURCES_ALLOW_USER_REPOS=false` limits users to the default repo.
- **Limits:** 20 s timeout, 10 MB download, 64 MB scanned (decompressed) from the archive, 60 s for the whole download,
  500 config files, 64 KB per file. The tarball is read in memory with
  `tarfile` in streaming mode; only regular `.json` files under `path` are
  read, nothing is written to disk.
- **Sync:** parse every file (an invalid one is skipped and listed in
  `warnings`, it never fails the sync), upsert templates by `uid`, delete
  templates whose file is gone, add/update/remove folder rows. One sync per
  source at a time (in-process lock). An archive fetched in the last 10 min is
  reused, so every user's default source costs one download.
- **When:** "Sync now" (web/phone); automatically in the background when a
  source is older than `SR_SPLIT_SOURCES_SYNC_HOURS` (24) and the user lists
  configs; inline the first time the web splits page creates the default
  source, so a new user sees templates straight away.

### 2.3 API (level 4, additive)

- `SplitConfigOut` gains `uid`, `folder`, `read_only`, `source` (`{id, name}` or
  null), `folder_name` (display). Create/patch take an optional `folder`.
- `GET /split-configs` returns own configs plus templates from enabled
  folders of enabled sources. PATCH/DELETE of a template → **403
  `read_only`**. POST with `overwrite` only ever matches own configs.
- `GET /split-configs/export[?folder=…][&id=…]` → bundle of own configs (an
  `id` may name a template too, for sharing one).
- `POST /split-configs/import` (bundle or single) → `{created, updated, renamed, errors}`.
  Same uid → replaces that config. New uid with a taken name → "Name (2)".
- `/split-sources`: `GET` (sources with folders, counts, sync status,
  `has_token`), `POST` (url, host_kind?, ref?, path?, name?, token?), `PATCH
  /{id}` (name, ref, path, token, clear_token, enabled), `DELETE /{id}` (not the
  default; removes its templates), `POST /{id}/sync`, `PATCH
  /{id}/folders/{folder_id}` (`enabled`).

### 2.4 Web

- `/split-configs`: one card per folder (own folders first, then each source's
  enabled folders), templates marked with their source and offering
  View/Copy/Export. Own configs keep Edit/Duplicate/Delete and gain Export.
- `/split-configs/library`: sources with folder switches, sync status and
  warnings, Sync now, add/edit/remove repo, import (file upload) and export
  (all or one folder).
- Editor: a Folder field with a datalist of existing folders.

## 3. Mobile (gated on server API level ≥ 4)

- Saved-config picker groups by folder; templates show a "template" badge and
  only offer Load. Older servers: flat list, unchanged.
- **Library screen** from the Splits screen: the same sources/folders/sync/add
  repo controls as the web, plus import (file picker) and export (saved to
  Downloads). Hidden for older servers with "needs a newer server".
- Save-as gets an optional folder on level 4+.

## 4. Couch to 5K content (`splits/couch-to-5k/`)

13 files, one per distinct run plan, following the
[NHS running plan](https://www.nhs.uk/better-health/get-active/get-running-with-couch-to-5k/couch-to-5k-running-plan)
step for step: `week-N.json` for weeks 1–4 and 7–9 (the same run three times
a week) and `week-N-run-M.json` for weeks 5 and 6 (three different runs).
Time-based custom splits, warm-up and cool-down walks of 5 min, repeats as
layout blocks. Walks target the user's `walk` core pace and runs their
`slow_run` pace. Weeks 1–3 end with a final run straight into the cool-down,
with no walk between them (#299).

## 5. Verification

Server suite + openapi diff + Snyk; fetch tests against a stub fetcher (no
network in tests) plus real-container checks that the default repo syncs from
GitHub once the branch is pushed (until then, a local source via
`SR_SPLIT_SOURCES_ALLOW_PRIVATE_HOSTS`). Mobile: analyze, tests, on-device
picker grouping and the Library screen against level 3 and level 4 servers.

## 6. Editable templates (issue #298, API level 12)

A template from a subscribed repo is edited where it is, so there's one
entry per template instead of a template plus a copy of it. Decisions T1–T9
are in the issue; in short: the name and plan can change, the folder can't
(T1); sync keeps updating the original and the customisation stays, with an
"original updated" hint (T2); a modified template whose file is deleted
upstream becomes a standard own config in the default folder, with a note
(T3); older apps see the customised plan but still can't edit (T4); the
phone matches the web (T5); exporting it is the same as exporting an own
config (T6); it's marked "Template, modified" in the list and the editor
(T7); copies go in the default folder (T8); a modified template's name is
unique among the user's configs, an unmodified one's isn't counted (T9).

### 6.1 Storage

Template rows are already per user (each user's sources sync their own
rows) and sync matches them by `uid`, so the customisation lives on the
template row itself rather than in a separate override table:

- `name`, `plan`: the repo's original, which sync keeps updating.
- `custom_name`, `custom_plan`: the customisation. `custom_plan` set means
  modified; `custom_name` is then always set too (the original's name when
  only the plan was changed). Everything a user sees (API, list, export)
  uses `effective_name` / `effective_plan`.
- `customised_at` (last save) and `original_updated_at` (the last sync that
  changed the original's name or plan): the hint shows while the second is
  later than the first. Saving the customisation again clears it.
- `template_note` (own configs only): set when a modified template becomes
  an own config.

Because it's the same row, a customisation survives a re-sync, a file being
renamed or moved upstream (same `uid`), and a folder or source being hidden
and shown again. Saving exactly the original name and plan drops the
customisation, so the template follows its repo again.

**When the original goes away** (its file deleted upstream, or, beyond the
issue, its repo removed by the user), a modified template is turned into an
own config: the customised name and plan, no folder, `source_id` cleared,
and a `template_note` saying why. Its `uid` is kept unless an own config
already has it (an imported export). An unmodified template is deleted as
before.

### 6.2 API

- `PATCH /split-configs/{id}/customisation` (`name?`, `plan?`; omitted keeps
  the current value; no folder): saves the customisation. 409
  `name_conflict` when another own config or modified template has the
  name, 409 `not_template` for an own config.
- `DELETE /split-configs/{id}/customisation`: reset to the original.
- `POST /split-configs/{id}/copy` (`{"version": "original" | "current"}`,
  default current): a new own config in the default folder, named after
  the version copied, with " (copy)" added when that name is taken.
- `SplitConfigOut` gains `customisable` (true for templates), `modified`,
  `original_updated`, `original_name` and `template_note`.
- Unchanged for older apps: `read_only` stays true for every template and
  plain PATCH/DELETE of one is still 403. `POST /split-configs` with a name a
  modified template has is a 422 `name_taken` (not a 409: overwrite only
  ever replaces own configs, so offering it couldn't help).
- Export: a single modified template exports its customisation; "export
  everything" also includes modified templates, under their folder's name.

### 6.3 Web

- List: template rows offer **Edit**, **Copy** (the original) and
  **Export**; once modified, also **Reset to original** (confirm dialog) and
  **Copy current**, and the original's button reads **Copy original**. A
  modified row has a "Template, modified" badge and, when it applies, the
  "original updated" hint. An own config with a `template_note` shows it.
- Editor: a template opens in the normal editor with a banner (source,
  Reset/Copy actions, the hint), and the Folder field replaced by the repo
  folder's name. Save stores the customisation; a name clash is shown
  inline, without "Replace it".
- Copy original / Copy current open the editor as a new config in the
  default folder (nothing is saved until Save, like Duplicate).

### 6.4 Mobile

Keyed off `customisable` (only a level 12 server sends it), so nothing else
needs the server's level:

- Loading a customisable template remembers it like an own config; **Save**
  sends the plan to `/customisation` (name and folder kept). The "Loaded
  from template …" line shows the "Template, modified" badge.
- A template tile has a menu: Load, Copy (Copy original once modified),
  and once modified Reset to original (confirm dialog) and Copy current.
  Copies are made straight away, in the default folder.
- Tiles show the "Template, modified" badge, the "original updated" hint and
  an own config's `template_note`.
- An older server: templates stay load-only, exactly as before.

*Not done (T7 stretch):* marking an activity's splits as coming from a
modified template.
