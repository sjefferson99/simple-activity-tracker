# Named paces plan (issue #277)

Status: **server, web, wording and Couch to 5K signed off; phone (§6) implemented on `server-277-run-paces`, awaiting sign-off.**

## 0. Terminology (owner, 2026-12-09)

These words mean one thing each, in docs, the web app and the phone:

| Term | Meaning | Today's name |
|------|---------|--------------|
| **Split** | One section of a run plan: a size (time or distance) and a target speed. | split |
| **Run plan** | A configured workout: a list of splits (or a rolling split size). Run plans sit in folders. | split config / saved config / "My splits" |
| **Run** | A recorded activity, as today ("Run finished", run sync). | run / activity |
| **Folder** | A group of run plans, own or from a library repo. No paces of its own (P3). | folder |
| **Pace** | A named target speed. Core paces live in the user's settings; run plan paces live in a run plan. | (new) |

Grouping run plans into a programme (#230) is future work and gets its own
name when it's built, so it isn't confused with a run plan. Pace inheritance
(folder-style) belongs there.

The rename covers wording that users see. API paths, the database, JSON keys,
the `sat-split-config` file format and code identifiers keep their names,
because renaming them would break older apps and repo files.

### 0.1 Decisions (owner, 2026-12-09)

| # | Decision |
|---|----------|
| P1 | **Core paces**: four per user, set in Settings: Walk, Slow run, Fast run, Sprint. No defaults: each is unset until the user sets it. |
| P2 | **Run plan paces**: a run plan can define its own named paces (free-form names, so template authors can namespace them, e.g. "C25K stride"). |
| P3 | A split's target is **a number, a core pace or one of the run's own paces**. Folder paces are dropped for now; programmes (#230) may add inheritance. |
| P4 | **References must resolve.** A run that uses a pace name it doesn't define (and which isn't a core pace) can't be saved, imported or synced from a repo. The editor only offers paces that exist. A corrupted run that still gets through fails at run start with a clear error. |
| P5 | **No default pace values shipped.** Repo runs use core paces, or run paces/numbers the author chose. Users who want other values copy the template and edit it (as today). |
| P6 | **Names are resolved twice.** The server sends a number for every split so older apps keep working. Newer apps keep the names and fill the numbers in again at run start from cached core paces. |
| P7 | An older app saving a run sends plain numbers, so the pace names are lost. Accepted for now; tracked in #289. |
| P8 | Couch to 5K uses **Walk** and **Slow run**. |
| P9 | Web first, reviewed, then the phone. |
| P10 | Couch to 5K files store only the pace names (no fallback numbers): running servers will be upgraded. |
| P11 | Saving a run plan that uses an unset core pace is allowed; the editor shows "(not set)" and the phone refuses to start it. |
| P12 | Everything (wording, server, web, C25K, API level) lands on one branch, `server-277-run-paces`. |

## 1. Data

### 1.1 Core paces: `users.core_paces` (JSON, nullable)

`{"walk": 1.6667, "slow_run": null, "fast_run": 3.1, "sprint": null}`, all
in m/s; a missing or null key means not set. A JSON column (like `hr_zones`)
so adding a pace later needs no migration. Fixed keys: `walk`, `slow_run`,
`fast_run`, `sprint`. Labels for display: Walk, Slow run, Fast run, Sprint.

### 1.2 Run plan paces and references, in the run plan's JSON

All new keys are optional, so a run plan that doesn't use paces is stored exactly
as it is today.

```json
{
  "split_type": "time_min", "split_value": 1, "targets_as": "pace",
  "paces": [{"name": "C25K stride", "target_mps": 2.5}],
  "rolling_target_mps": null,
  "rolling_target_pace": null,
  "custom_splits": [[300, null], [60, 2.5], [90, null]],
  "custom_target_paces": ["walk", "C25K stride", "walk"],
  "layout": [
    {"split": [300, null], "pace": "walk"},
    {"repeat": 8, "splits": [[60, 2.5], [90, null]], "paces": ["C25K stride", "walk"]}
  ]
}
```

- `paces`: the run plan's own paces; max 20 per run plan. Names are 1–40 characters,
  trimmed, unique within the run plan ignoring case, and may not match a core key
  or label ("walk", "Slow run", …) so a reference always means one thing.
  Values: m/s, > 0, finite.
- `custom_target_paces`: one entry per custom split (`null` = a plain number),
  the same parallel-list pattern as `custom_target_modes` (#226). All-null is
  normalised away.
- `rolling_target_pace`: the rolling target's pace name, or null.
- `layout` (#233): a single entry gains an optional `pace` and a
  repeat block an optional `paces` list (one per split in the block). Sibling
  keys rather than a third tuple element, because older apps read the
  `[size, target]` pairs directly. Validation: the layout must expand to
  exactly `custom_target_paces`, as it already must to `custom_splits`.

**Numbers stored for referenced splits:** a run plan pace's number is written
into `custom_splits` at save (always consistent within the run plan). A core
pace's slot is stored as `null`: the stored run plan never holds one user's
personal pace, which matters for templates and exports.

### 1.3 Resolution on read

Every place the server hands out a run plan (`GET /split-configs`, the web
list and editor) fills `custom_splits`
and `rolling_target_mps` from the reading user's core paces. Templates are
shared rows, so this happens per request, never stored. An unset core pace
resolves to `null` (no target). That's all an older app can be given; newer
clients see the name and say it isn't set (§3, §6).

**Export** leaves core-pace slots as `null` and keeps the names, so an export
never carries the exporter's personal paces (P5). An older server importing it
keeps the splits without targets.

## 2. Validation (`SplitPlanIn`, one place for API, web, import and repo sync)

- Every name in `custom_target_paces`/`rolling_target_pace`/`layout` is a core
  key or one of `paces`; otherwise 422 (`unknown pace "X"`). Repo sync skips
  such a file with a warning (P4); import reports it per config.
- When a pace is named, the client's number for that slot is ignored: a run
  plan pace's slot takes the pace's value (in validation), a core pace's slot
  is nulled when stored. The server is authoritative, so a stale number can't
  win. (Core slots aren't nulled in validation itself, because FastAPI
  re-validates response models, which would wipe the resolved numbers.)
- Unused run plan paces are allowed (a template may define a set and use some).
- `rolling_target_pace` only for a rolling run plan, same rule as
  `rolling_target_mps`.

## 3. API (level 11, additive)

- `SplitPlanIn`/`SplitConfigOut.plan` gain `paces`, `rolling_target_pace`,
  `custom_target_paces` and the layout `pace`/`paces` keys.
- `/me/settings` gains `core_paces` (`{walk, slow_run, fast_run, sprint}`,
  each m/s or null). PATCH replaces the object when present, like `hr_zones`.
- Upload payload, GPX and `analysis.result`: **unchanged** in this phase. The
  phone uploads resolved numbers, so an activity's split plan records the
  speeds actually targeted. Recording pace names on the activity (a new
  `sat:` extension) is a later, separate change.
- VERSIONING.md §2 row for level 11; `openapi.json` regenerated;
  `kAppApiLevel` bumped with the app-side constants only (no app behaviour
  until §6).

## 4. Web

- **Settings → Paces:** four inputs (mm:ss per km, or km/h with a toggle,
  same parsers as the editor), each clearable. A line under them: "Run plans
  can use these by name. Nothing is set for you."
- **Run plan editor:** a **Paces** section (name + value rows, add/remove; values
  in the run plan's pace/speed units). Each split's target, and the rolling
  target, becomes a select: *Number* (shows today's box) · Walk · Slow run ·
  Fast run · Sprint · the run plan's own paces. Core options show the user's
  current value, or "(not set)". Renaming a run plan pace updates the splits that
  use it; removing one in use is refused with a message. The pace/speed and
  km/mi conversions (#134) apply to run pace values too.
- **Run plan list, preview and template view:** a split shows its pace name with
  the resolved value ("Walk · 10:00 /km", or "Walk · not set" with a link to
  Settings).
- Copying a template (Duplicate) keeps its paces and references, as today.

## 5. Work items (one branch, sequential commits, per CLAUDE.md)

0. **Terminology:** user-visible wording on web and phone, from "split
   config"/"My splits"/"Splits page" to run plan(s), "split" kept for the
   sections; README in `splits/` reworded. No identifiers, routes or formats
   change.
1. Server: `core_paces` column + migration, `/me/settings` field, Settings
   card. Tests.
2. Server: `SplitPlanIn` pace fields, validation, storage normalisation,
   per-request resolution, export rule, layout keys. API level 11 (level 10 went to #227),
   VERSIONING row, openapi. Tests, including an old-shape run (level 0–9
   client) round-tripping unchanged and resolution with unset core paces.
3. Web editor + views (§4).
4. Couch to 5K files: core paces Walk/Slow run (P8, P10), description text no
   longer quoting paces, README documents `paces`/references.
5. Container verification per the server workflow, then hand-off.

## 6. Phone

- **Core paces:** Settings → Paces, cached on the phone (`CorePacesController`)
  and synced with `/me/settings` from level 11 like the heart rate settings;
  phone-only against an older server or signed out. Entered in the current run
  plan's units.
- **Run plans:** `PlannedSplit.paceName`, `SplitPlan.paces` and
  `rollingTargetPace`, kept in local storage. Read from the server tolerantly
  (names ignored if missing or not lined up); sent only to a level ≥ 11
  server, alongside the numbers. Older servers get numbers only, and Save says
  so (P7). Live session metadata never carries names.
- **Editor:** a Paces section for the run plan's own paces (add, edit, rename
  follows through, remove refused while used), and a picker after each target
  (Number, the four core paces with their values or "(not set)", the run
  plan's paces). The editor shows targets with today's values.
- **Run start (P4):** waits for the stored paces, refuses with
  `LiveRunPlanNotReady` ("Set your Walk pace in Settings") if a named pace is
  unset or undefined, else fills the numbers in; the run itself (GPX, upload,
  live) only ever sees numbers.

## 7. Open questions

None. Q1–Q3 of the first draft are P10, P11 and the terminology table.
