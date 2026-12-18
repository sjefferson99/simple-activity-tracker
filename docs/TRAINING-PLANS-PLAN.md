# Training plans plan: issue #230

Status: **designed 2026-12-14. Parts 1 (#311) and 2 (#312) merged. Part 3 (#313) on `server-313-training-plan-library`.**

A **training plan** is an ordered list of run plans, each repeated a number of times, worked
through until done (e.g. Couch to 5K: week 1 run plan × 3, week 2 × 3, …). Builds on run plans
(saved split configs, [SPLIT-CONFIGS-PLAN.md](SPLIT-CONFIGS-PLAN.md)), the split library
([SPLIT-LIBRARY-PLAN.md](SPLIT-LIBRARY-PLAN.md)) and the terms in
[RUN-PACES-PLAN.md](RUN-PACES-PLAN.md) §0.

Delivered as three issues, one PR each, in order:

| Part | Issue | Scope | Branch |
|---|---|---|---|
| 1 | #311 | Server and web (§3) | `server-311-training-plans` |
| 2 | #312 | Phone app (§4) | `mobile-312-training-plans` |
| 3 | #313 | Library templates and import/export (§5) | `server-313-training-plan-library` |

#230 is the umbrella: each part's PR closes its own issue, and part 3's PR also closes #230.

## 0. Decisions (owner, 2026-12-14; do not re-open)

| # | Decision | Choice |
|---|---|---|
| T1 | Name | **"Training plan" everywhere**: UI, API paths, JSON keys, code, docs. (Unlike run plans, there's no legacy internal name.) |
| T2 | Structure | An ordered list of **steps**. A step is one run plan, a **repeat count** (≥ 1) and an optional label ("Week 1"). No calendar dates, rest days or scheduling: progress is by sequence only. |
| T3 | Run plan link | Steps **reference** a run plan (own or template), so a fix to the run plan shows up in the training plan. What was actually run is the activity's own `split_plan` snapshot. A step whose run plan was deleted, or whose template folder is hidden, stays and shows "run plan missing" (or "hidden") so it can be swapped. |
| T4 | Definition vs progress | **Option B, proper relational tables.** A training plan is a definition; **Start** creates an **attempt** that holds the progress. An attempt is active, completed or abandoned. Old attempts are kept as history and a training plan can be started again. Progress never lives in the definition (which matters for templates, part 3). |
| T5 | Several at once | Any number of training plans can have an active attempt (at most **one active attempt per training plan**). You open a training plan and pick a run to start; it **defaults to the next in sequence**. |
| T6 | Order | The next step is the default, but **any step can be completed in any order**: assign an activity, or mark it done with no activity (a run not tracked in this app). Any completion can be **unchecked**. |
| T7 | Tolerance | Option **(a): the activity's overall size matches the run plan**: no more than a tolerance (one constant, default 5%) short of it. **Longer is always fine** (extra walking back is just cool down). It's a **recommendation only**, never a hard rule: an out-of-tolerance activity can always be counted. |
| T8 | Finish screen (phone) | Run started from a step: **in tolerance**, the step is completed automatically and the finish screen **says so** ("Counted toward Week 2, run 1 of 3: matched the plan"), with no action needed. **Out of tolerance**, it asks "Count this toward …?", defaulting to **Count**. If not answered (screen dismissed, app closed), it is counted, and the step shows a "didn't match the plan" warning with a one-tap uncheck, on phone and web. |
| T9 | Assigning elsewhere | Assigning an existing activity (web or phone) shows the same in/out-of-tolerance message before confirming. Always allowed. |
| T10 | Offline | As much as possible works offline and syncs later, **where it doesn't add significant complexity** (§4.3). |
| T11 | Activity types / run plan features | Training plans support exactly what run plans support today. No new run plan features. |
| T12 | Building | Training plans can be built and edited on **web and phone**; progress is administered on both. |

## 1. Terms

| Term (UI and code) | Meaning |
|---|---|
| Training plan | The definition: name, optional description, ordered steps. |
| Step | One position in a training plan: a run plan, a repeat count, an optional label. |
| Attempt | One go through a training plan: started, then completed or abandoned. UI wording: "Started 3 Mar", "Previous attempts"; the word "attempt" itself is fine in the UI. |
| Run | One of a step's repeats: run 1, 2, 3 of 3. Shown and ticked off one by one. |
| Completion | One tick against one run of a step within an attempt: from an activity, or marked done with no activity. A run is done when it has a tick; a step when all its runs are. Another tick on a run already done is an **extra run** (done again to catch up, or to get closer to the full distance): kept with it, counted once. |

## 2. Rules shared by every part

### 2.1 Next step

The **next step** of an active attempt is the first step, in order, with a run not done yet, and
its **next run** is that step's first run not done. Any run can be ticked in any order (T6). A tick
with no run given goes on the step's first run not done, or (all done) on its last run as an
extra run. None left → the attempt is **completed** automatically (`ended_at` set).
Unchecking a completion of a completed attempt **reopens** it (back to active), unless another
attempt of the same training plan is now active, in which case it stays completed and the
uncheck is just recorded.

### 2.2 Editing a training plan with an active attempt

Allowed. Completions stay attached to their step:

- Reordering steps or changing a repeat count changes the next step and the attempt's status
  (re-evaluated by §2.1). Ticks on runs past a lowered repeat count are kept but don't count.
- A removed step is **soft-deleted** (`removed_at`), so its completions stay in history but no
  longer count, and it isn't shown in the editor.
- An added step just appears.

### 2.3 Tolerance (T7)

Pure function, implemented in Python (part 1) and pure Dart under `domain/` (part 2), checked
against shared test vectors in `contract/training-plan-tolerance/` (input: run plan + activity
totals; output: verdict and numbers).

- **Planned total** = the sum of the run plan's custom split sizes (seconds for `time_min`,
  metres for the distance types), as expanded from repeat blocks.
- **Actual** = the activity's moving/timer duration (the clock the splits are timed on) for
  `time_min`, or its distance for distance types.
- **In tolerance** when `actual ≥ planned × (1 − TRAINING_PLAN_TOLERANCE)` (0.05). **Running
  longer is always fine** (owner, 2026-12-14): it's usually extra walking back, which is just cool
  down. Only finishing short warns.
- A rolling-only run plan (no custom splits) has no planned total: the verdict is **"no check"**,
  treated as in tolerance (counted automatically, no warning).
- Pace and heart rate targets are **not** part of the check (option (a)).
- Verdicts: `in_tolerance`, `too_short`, `no_check`. The UI says "didn't match the plan
  (12% short)". `tolerance_detail` still records the actual numbers, so a long run can show
  "+15%" as information, never as a warning.

### 2.4 One activity, one tick

An activity can be a completion **at most once per attempt**. It can count in attempts of
different training plans.

### 2.5 Deleting things

No `ondelete` cascades in the schema (repo convention: `app/cascades.py` handles deletes).

- Deleting an **activity**: its completions become "marked done" (keep the tick, drop the
  link). The tick was the user's decision; the activity going doesn't undo the run.
- Deleting a **run plan** used by a step: the step keeps a null run plan → "run plan missing"
  (T3). Deleting it no longer asks; the run plans page warns which training plans use it.
- Deleting a **training plan**: deletes its steps, attempts and completions (with confirmation
  that names how many attempts are lost).
- Deleting a **user**: everything above, via the existing user cascade.

## 3. Part 1: server and web (#311)

### 3.1 Data model (one migration)

| Table | Columns |
|---|---|
| `training_plans` | `id`, `uid` (stable identity, as for run plans; part 3 uses it), `user_id`, `name` (unique per user), `description` (nullable), `created_at`, `updated_at`. Part 3 adds `source_id`/`folder`. |
| `training_plan_steps` | `id`, `uid`, `training_plan_id`, `position`, `label` (nullable), `split_config_id` (nullable, T3), `repeats` (≥ 1, capped e.g. at 50), `removed_at` (nullable, §2.2), `created_at`, `updated_at`. |
| `training_plan_attempts` | `id`, `uid` (client-generated allowed, so the phone can start offline), `training_plan_id`, `user_id`, `status` (`active`/`completed`/`abandoned`), `started_at`, `ended_at`. Partial unique index: one `active` per training plan. |
| `training_plan_completions` | `id`, `uid` (client-generated; **idempotency key** for queued phone writes), `attempt_id`, `step_id`, `activity_id` (nullable = marked done), `completed_at`, `tolerance` (verdict, nullable for marked done), `tolerance_detail` (JSON: planned, actual, unit, ratio), `created_at`. Unique `(attempt_id, activity_id)` where `activity_id` is not null (§2.4). Unchecking deletes the row. |

Steps reference run plans by row id (relational FK); `uid`s are for files and cross-instance
identity (part 3). Templates are per-user rows already, so referencing one is no different.

New singletons, if any, are reset in `tests/conftest.py`.

### 3.2 API (`/api/v1/training-plans`, new API level 15)

Shapes are a suggestion; settle them in the PR. Every response carries enough for the phone's
offline cache in one call.

- `GET /training-plans`: list with steps (run plan id, uid, name, missing/hidden flags), each plan's
  active attempt (if any) with its completions, and its next step.
- `POST /training-plans`, `PATCH /training-plans/{id}` (name, description, the **whole step
  list** in order: existing steps by id, new ones without, missing ones removed per §2.2),
  `DELETE /training-plans/{id}`.
- `GET /training-plans/{id}/attempts`: history.
- `POST /training-plans/{id}/attempts` (optional client `uid`; 409 if one is active),
  `PATCH /training-plan-attempts/{id}` (`status: abandoned`).
- `PUT /training-plan-attempts/{id}/completions/{uid}` (`step_id`, `activity_id` or null,
  `completed_at`): idempotent create; the server computes and returns the tolerance verdict.
  `DELETE` the same path to uncheck.
- `POST /training-plan-attempts/{id}/tolerance-check` (`step_id`, `activity_id`): verdict without
  saving, for the "assign" confirmation (T9).
- `GET /server-info` advertises the level; the phone gates everything on
  `serverApiLevel >= ApiLevels.trainingPlans`. Upload payload unchanged (the activity is linked
  after upload, §4.3).

Usual rules: requests `extra="ignore"`, everything additive, VERSIONING.md §2 row,
`kAppApiLevel` bumped with `API_LEVEL`, openapi.json regenerated, audit log entries for
create/delete like run plans.

### 3.3 Web

- Nav entry **Training plans** (ordinary authenticated page, like run plans).
- **List page**: active attempts first (progress bar "7 of 27", next step, warnings count), then
  other training plans; New, Start, Delete.
- **Editor**: name, description, steps (run plan picker grouped by folder as on the run plans page,
  repeats, label), add/remove/reorder. htmx only (`hx-post`/`hx-patch`/`hx-delete`, never a
  bare form post).
- **Training plan page**: steps with their ticks for the active attempt; per tick the activity link
  or "marked done", tolerance warning, uncheck; per step "Mark done" and "Assign activity"
  (recent activities, with the tolerance message before confirming); Abandon; previous attempts.
- **Activity page**: "Count toward a training plan" (pick active attempt and step, defaulting to
  that attempt's next step), and the list of training plans it already counts toward.

### 3.4 Tests and checks

Server workflow as in CLAUDE.md, including the container check. Unit tests for §2.1–2.5 rules,
tolerance vectors, API idempotency (same completion `uid` twice = one row), the one-active-attempt
constraint, deletes. Screenshots: a new user-facing feature, so **ask the owner** whether the
training plan page gets its own README image (suggested: yes, one web shot of an attempt in
progress with one warning).

### 3.5 As built (part 1)

Settled while building #311; part 2 relies on these.

- **Wire names.** A step's run plan is `split_config_id` (the `/split-configs` id), with
  `split_config_status` (`ok`, `hidden`, `missing`; treat anything else as `missing`) and
  `split_config` (the full run plan as `GET /split-configs/{id}` gives it, null when missing).
- **Runs.** A completion carries `repeat` (which run, 1 to the step's repeats); `PUT` takes it
  optionally (422 `invalid_repeat` outside the step). The attempt gives `next_repeat` beside
  `next_step_id`. The phone sends the run a run was started from.
- **Responses.** Every write on an attempt (`PUT`/`DELETE` a completion, abandon) returns the
  whole attempt: `status`, `next_step_id`/`next_repeat`, `done`/`total` (runs) and every
  completion with `counted` (false for an extra run, a run past the repeats, or a removed step). `PUT` is 201 when created, 200 when the uid
  was already recorded; `DELETE` of a uid already gone is 200. `POST .../attempts` is the same
  with an optional `uid`.
- **Errors a client acts on.** 409 `attempt_active`, `attempt_abandoned` (drop the queued
  write, §4.3), `already_counted`, `uid_conflict`; 422 `step_removed`, `no_steps`.
- **Step list.** `PATCH` takes the whole list: a field left out of a step (e.g. `label`) is
  cleared. A new step must name a run plan; only an existing step that lost its run plan may
  be sent back with `split_config_id: null`.
- **Tolerance totals.** Timer = the analysis's `elapsed_seconds`, distance = its
  `distance_meters`; while analysis isn't done (or failed), the phone's `moving_seconds` and
  `distance_meters`. Planned sizes are added left to right as plain floats (Python 3.12+'s
  `sum()` compensates rounding, which Dart's `fold` wouldn't). `completed_at` defaults to the
  activity's end.
- **An empty plan** can't be started, and an attempt only completes with at least one step.
- **No rate limit** on training plan writes: ticking off a week or replaying a phone queue
  would trip the shared 5-a-minute account limiter. They're authenticated and cheap.
- **Audit log**: `training_plan.created` and `training_plan.deleted` (with the attempt count).
  Run plans themselves log nothing, despite §3.2's "like run plans".
- **Run plans page** shows "Used by training plan: …" and names them in the delete
  confirmation.
- **Web plan page**: one row per run with a done checkbox, Mark done and Assign activity
  (allowed again on a done run, with a note saying why), and a red Unlink (activity) or
  Uncheck (marked done) per tick. Assigning picks from an in-page list of recent activities
  with distance and time. The activity page counts toward a step's next run.
- **Confirmations** (every `hx-confirm` in the web app, not only training plans) open the
  app's own dialog instead of the browser's `confirm()`.

## 4. Part 2: phone app (#312)

Feature-first: `features/training_plans/`, models and tolerance in `domain/` (pure Dart), API via
`ApiClient` only, tolerant reads (§ CLAUDE.md). Hidden entirely below `ApiLevels.trainingPlans`,
with a 404 treated as unsupported.

### 4.1 Screens

- **Training plans** (from the idle home screen): active attempts with progress and next step;
  other training plans (Start); New.
- **Training plan**: steps and ticks; tap a step → **Start this run** (default highlighted: next
  step), Mark done, Assign activity, uncheck; Abandon; Edit.
- **Editor**: same capabilities as the web editor (T12), run plan picker reusing the Splits
  screen's saved-run-plan list.
- **Home screen**: when a run is about to start from a step, the run plan summary shows
  "Training plan: C25K · Week 2, run 2 of 3".

### 4.2 Starting and finishing

- Starting from a step loads the step's run plan into `SplitPlanController` exactly as picking a
  saved run plan does today (copy on select), and records the **selected step** (attempt id, step
  id) in persisted state for that run. Changing the run plan afterward clears the selection.
- On finish, the phone computes the tolerance locally from the run's own totals (works offline)
  and applies T8: in tolerance → completion queued, finish screen says it counted; out of
  tolerance → prompt, default Count; no answer → counted with a warning.
- The completion is created with a phone-generated `uid` and the **local run id**. It is sent
  after that run has uploaded (§4.3).

### 4.3 Offline (T10)

- **Cache**: the last `GET /training-plans` response (active attempts, steps, the step run plans'
  contents) is stored on the phone, so you can open a training plan and start a run offline. The
  cache is refreshed whenever the screen opens online. (This is a deliberate exception to
  SPLIT-CONFIGS-PLAN O3, limited to training plans with an active attempt.)
- **Queue**: completions, marks and unchecks are queued as `{uid, op}` and replayed in order
  by the existing sync service. Completions from a run wait for that run's upload and then use its
  server activity id. Replays are idempotent (PUT/DELETE by `uid`).
- **Kept online-only** (would add significant complexity): building/editing training plans,
  starting an attempt, abandoning, assigning an already-synced activity. They show "needs a
  connection".
- Conflicts: server wins on the next refresh; a queued completion against an attempt that has
  since been abandoned is dropped with a notice.

### 4.4 Tests

Unit tests for the tolerance (shared vectors), next-step rule, queue replay and
idempotency; widget tests for the finish-screen paths (in tolerance, out of tolerance with each
answer, no answer); FakeApiClient against a level-14 server (feature hidden) and the new level.
Screenshots: ask the owner (suggested: one phone shot of a training plan screen).

### 4.5 As built (part 2)

- **Layers.** Models, progress rules (§2.1) and tolerance are pure Dart in
  `domain/training_plans/`; wire parsing in `core/api/dto/training_plan_dto.dart`; cache,
  queue and replay in `core/training_plans/`; screens in `features/training_plans/`.
- **Queued ticks show at once.** The screens apply the queue to the cached attempt with the
  same rules as the server (`withPendingTicks`), marked "not sent yet" until replayed.
- **Replay is its own service** (`TrainingPlanService`), not part of `SyncService`, on the
  same triggers: a run uploading (`SyncService.statusChanges`), connectivity regained, app
  resume, a new tick, and a one-minute check while anything is queued. A tick from a run waits
  for that run's upload; a run deleted from the phone first is sent as marked done. Network
  and server errors keep the queue; a 4xx drops the write with a notice on the training plans
  screens (`already_counted` is dropped silently: it's already true). An uncheck of a tick
  never sent just removes it from the queue. After a pass that sent anything the list is
  fetched again, so the cache is the server's.
- **Cache** is the last `GET /training-plans` response as it came, with its owner (server URL
  and account): another account's is never shown. Stored with the queue and the selected run
  in one JSON file in the app's documents folder.
- **Selected run** (`TrainingPlanSelection`) keeps the step's run plan as loaded. It applies
  only while that is still the run plan set (any edit or other run plan stops it applying);
  a run start uses it up either way. The home screen shows "Training plan: C25K · Week 2, run
  2 of 3" with a cross to forget it. "Start this run" switches a ride to running, since rides
  don't use run plans.
- **Finish screen.** The tick is queued at stop whatever the verdict, so an unanswered
  out-of-tolerance run counts (T8). "Don't count" unchecks it, "Count it" ticks it again.
- **Tolerance** on the phone uses the run's timer (`LiveMetrics.elapsedWallClock`, not moving
  time) and distance; the
  server works out its own verdict when the tick arrives, which is what's stored.
- **Never wait on the server to show something**: the screens show the saved copy at once and
  refresh in the background ("Updating from your server…", then "Couldn't reach your server" with
  Retry). Things only the server has (run plans for the editor, activities to assign, previous
  attempts) say what they're waiting for, and their providers turn off Riverpod's automatic
  retry: its default of 10 retries, each waiting out the 30 s request timeout, spun for minutes.
- **Home entry**: a "Training plans" row (checklist icon) above the run plan row before a run,
  shown when signed in to a level 15 server or when plans are cached for this account. Not a
  top-bar icon: the left has room for only two beside the centred Run/Walk/Cycle toggle, and the
  right fills with connected devices. Once a run is picked the same row names it.

## 5. Part 3: library templates and import/export (#313)

Settle details in that PR; the direction:

- **File format** `sat-training-plan` v1: `uid`, `name`, `description`, steps of
  `{label, run_plan_uid, repeats}`. Steps reference run plans by `uid`.
- **Repo templates**: training plan files in library repos (layout to decide, e.g.
  `<folder>/_training_plans/<file>.json`, so a folder's run plans and the training plans built
  from them travel together). Synced like run plan templates (`source_id`, matched by `uid`,
  hidden with their folder). Steps resolve `run_plan_uid` against the same source's templates.
- **Couch to 5K**: a training plan file in `splits/couch-to-5k/` from the existing week files
  (NHS order, 3 runs per week).
- **Templates are started directly** (T4): no copy needed. Whether template training plans are
  editable in place like run plan templates (#298) is decided in that PR.
- **Export/import** of own training plans; an export bundles the run plans they use, so an import
  on another server is complete.

### 5.1 As built (part 3, API level 16)

- **Repo files.** A `.json` file in a library folder whose `"format"` is `sat-training-plan`
  is a training plan template for that folder (beside its run plans, e.g.
  `splits/couch-to-5k/training-plan.json`); every other file is read as a run plan, as before.
  Format: `{format, version: 1, uid, name, description?, steps: [{uid?, label?, run_plan_uid,
  repeats}]}`. `run_plan_uid` resolves against **the same repo's** run plan templates only; one
  that isn't there leaves the step "run plan missing" and adds a sync warning. A step without a
  `uid` gets one derived from the plan's uid and its place, so give steps uids in a file that
  will be reordered. Servers older than this read a training plan file as a broken run plan
  and list one warning for it; nothing else changes for them.
- **Sync** runs after the repo's run plans are synced, matching plans by `uid` and steps by
  step `uid` (`service.write_steps`, the editor's step writer without the editor's checks), so
  a changed file updates the template in place and ticks stay with their step (§2.2). A folder
  with only training plans is still a folder that can be hidden.
- **Templates are read-only** (decided here): no editing in place like run plan templates
  (#298). **Copy** makes an own plan with the same steps and run plans, named after the
  original (" (copy)" when taken); on the web it opens the copy in the editor. `PATCH`/`DELETE`
  of a template is 403 `read_only`; the web hides Edit and Delete and shows where it came from.
  Templates don't take part in name uniqueness (partial unique indexes, as for run plans).
- **Hidden** with their folder or repo, like run plan templates, except that a template with an
  attempt in progress stays listed, so hiding a folder never loses a plan in progress.
- **Going away.** A template whose file is deleted upstream, or whose repo is removed, is
  deleted if it has no attempts; with attempts it becomes an own plan (renamed "Name (2)" if
  an own plan has its name), so its history is kept. Its steps keep their run plans while
  those exist.
- **Listing.** `GET /training-plans` and the web list page subscribe a user to the default repo
  and sync stale repos, as the run plan list does (the web page's first visit syncs inline), so
  templates show up for someone who never opened the run plans page.
- **Export** (`GET /training-plans/export[?id=…]`, web: "Export all my training plans" and each
  plan's Export) is always a bundle, `{format: "sat-training-plans", version: 1,
  training_plans: [{uid, name, description, steps: [{uid, label, run_plan_uid, repeats}]}],
  run_plans: [entries as in a run plan bundle]}`. With no id it's every own plan; templates
  can be exported by id. Run plans that are templates are carried under their folder's name.
- **Import** (API and web) takes a bundle or a single `sat-training-plan` file. Each run plan
  uid is used from this server when the user already has it (own first, then a template, any
  repo); otherwise the carried run plan is added to their run plans. Existing run plans are
  never changed by a training plan import. A training plan whose uid is already one of the
  user's own replaces it (steps matched by uid, so ticks stay); a new one with a taken name is
  renamed "Name (2)". Rate limited like a run plan import.
- **Phone** (level 16): templates are listed under "From the library" until started, show
  where they came from, and offer **Copy to edit** instead of Edit and Delete. Export and
  import are web and API only. Older apps show templates as ordinary plans; editing one gets the
  server's 403 message.
- **Couch to 5K**: `splits/couch-to-5k/training-plan.json`, 13 steps (weeks 1–4 and 7–9 × 3,
  weeks 5 and 6 as three single runs), 27 runs. `test_splits_repo_content.py` checks it
  against the NHS order and that every step resolves in the folder.
