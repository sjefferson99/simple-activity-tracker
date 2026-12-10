# Longest run in the last 30 days (issue #227)

A 2025 BJSM cohort study of 5,205 runners found overuse injury rates rose when
**a single run was more than 10% longer than the longest run in the previous
30 days**. Week-to-week changes in distance showed no such link
([paper](https://pmc.ncbi.nlm.nih.gov/articles/PMC12421110),
[BJSM blog](https://blogs.bmj.com/bjsm/?p=11751)). The app and the web page
point it out. The warning is advisory only and never blocks a run.

## Decisions

- **D1. The server owns the history.** `GET /api/v1/me/longest-activity`
  (API level 10) returns the longest analysed activity of a type over the
  past `days` days (default `running`, 30). The phone only knows runs it
  recorded itself; the server also has imports and other phones.
- **D2. Server-analysed distance** (`activity_analyses.distance_meters`):
  pending and failed analyses don't count. **Virtual runs do**: treadmill
  distance is still distance run, which is what the guideline is about.
- **D3. Runs only.** The study was of runners. Walks and rides show nothing,
  though the endpoint takes any `activity_type` for later use.
- **D4. Planned distance.** A custom distance plan is the sum of its splits.
  A custom time plan is its splits at their target paces, and has no planned
  distance when any split lacks a target (the same rule as the plan totals,
  #134). A rolling plan runs until Stop, so it never warns; the Splits screen
  still shows the longest run for reference.
- **D5. "More than 10%"** is strict: exactly 10% longer doesn't warn. The
  percentage shown rounds **up** over the guideline and down within it, so
  10.4% never reads "10%" beside "more than 10%".
- **D6. No longest run in the window** (a first run, or back after a break)
  shows "No runs in the last 30 days." with no warning: there's nothing to
  compare against.
- **D7. The phone's own runs always count.** The app must work without a
  server, so the longest run is the longer of the runs recorded on the phone
  (any sync status, so one not uploaded yet counts) and, when signed in to a
  level 10+ server, the server's answer. Without the server's history the
  Splits screen says "on this phone". Worked out at startup, on sign-in
  changes, as the Splits screen opens, on its pull-to-refresh and when a run
  finishes. The server's last answer is kept in memory, so going offline
  later still counts it while its run is within the window.
- **D8. Web: the run's own page** says how it compared with the longest run in
  the 30 days *before it started*, linked, and turns into a warning banner
  when it was more than 10% longer. Owner's page only: on a shared page it
  would tell the viewer about activities they can't open.
- **D9. Web: the split plan editor** (new, edit, copy) shows the longest run
  in the last 30 days under its estimate panel, and a warning banner when a
  custom plan's total distance is more than 10% longer, the same rule as the
  app (D4, D5). It updates live as the plan is typed. Saved plans aren't tied
  to an activity type, so it's always compared with runs.

## Where it lives

- Server: `app/longest_run.py` (query and comparison),
  `app/api/v1/longest_activity.py`, the note in `activity_detail.html`, and
  the plan editor's preview (`app/web/split_configs.py`,
  `partials/split_config_preview.html`).
  Tests: `tests/test_longest_run.py`.
- App: `domain/tracking/longest_run_guideline.dart` (pure: planned distance,
  the 10% check), `core/tracking/longest_run_controller.dart` (fetch, gated
  on `ApiLevels.longestActivity`), `features/splits/longest_run_note.dart`
  (the Splits screen note and warning, and the home screen's one-line
  warning under the splits summary).

## Not done (possible follow-ups)

- A warning *during* a run as it passes 110% of the longest (an audio cue).
