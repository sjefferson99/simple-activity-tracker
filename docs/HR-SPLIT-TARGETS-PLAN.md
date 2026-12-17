# Heart rate split targets (issue #249)

Split targets are pace/speed only today (#99, #226, named paces #277). This adds an optional
heart rate target to any split of a run plan, on its own or together with a pace target:
"stay in Z2", "no more than Z4", "130–148 bpm", "150 bpm ± 5", or "Slow run, but no more than
Z4".

Terms follow [RUN-PACES-PLAN.md](RUN-PACES-PLAN.md) §0: a **run plan** is the configured workout
(formerly "split config"), a **split** is one section of it, a **pace** is a named target speed.
As with #277, only wording users see says "run plan". API paths, JSON keys, the
`sat-split-config` file format and code identifiers keep their `split` names.

Decisions D1–D4 were agreed with the owner on 2026-12-09. D3 was brought into line with
#277's named paces, which the owner agreed on 2026-12-12 (a plan with zone targets won't start
until zones are available). The numbers marked *(tune)* are starting points, to be set in
phase 1 by replaying recorded runs (see Phases).

## Decisions

- **D1. One shape: a bpm range with either end optional.** A range or "bpm ± tolerance" is
  judged both ways (like pace `exact`). A ceiling only ("no more than") is like `no_faster`, and
  a floor only ("at least") is like `no_slower`. A zone, a range and a bpm ± tolerance are only
  ways of entering it in the editor. The default tolerance for a single bpm is **±5**.
- **D2. Heart rate wins a conflict, by a fixed rule.** If the heart rate target says slow down,
  the cue is slow down. If it says speed up, the cue is speed up. Otherwise the pace target
  decides. There is no precedence setting. This covers both examples in the issue (a HR cap over a
  pace target), and the one real conflict (a HR floor with a pace ceiling) goes the same way.
- **D3. Zone targets are references, resolved at run start, like core paces (#277 P4, P6,
  P11).**
  - A run plan stores the **zone** (and a template carries no one's personal bpm, #277 P5).
  - At Start, the app turns each zone into bpm from the zones in force, in the same step that
    fills in pace names (`SplitPlan.withPacesFilled`). The run itself (live verdicts, GPX,
    upload) only ever sees bpm, written to the GPX alongside the zone for display, and the
    server judges on that bpm. Changing max HR or the zone scheme later never re-judges an old
    run against cues that used other numbers.
  - Without zones (no max HR, and the scheme isn't bpm-based), a plan with zone targets **can be
    saved but won't start**. It joins `missingPaces` / `LiveRunPlanNotReady` ("Set your max heart
    rate in Settings to use zone targets"), exactly as an unset core pace does (P11).
  - A missing **strap** is different. It never blocks Start (D8): the zones are known; there's
    just no reading yet.
- **D4. Server verdict = share of time in range.** A split's heart rate verdict is `on_target`
  when at least **80%** *(tune)* of its judged time was in range. Otherwise it is `too_high` or
  `too_low`, whichever side had more time. The live verdict is about *now* (D5), so this is the
  matching measure after the run. The average is still shown, but it isn't what is judged:
  20% of a split in Z5 can average out to "Z4".
- **D5. Live: judge on the current heart rate.** Use a **10 s rolling median** *(tune)* of the strap's
  readings, the same filter the server uses for `peak_bpm`, never the split average. Hysteresis
  follows #154: once on target, a split stays on target until the heart rate leaves the range by
  more than **2 bpm** *(tune)*. Off target re-enters at the plain edge.
- **D6. HR grace period.** Heart rate takes 30–60 s to respond to a change of effort, so for up
  to **60 s** *(tune)* after the heart rate target *changes*, a verdict that the lag alone could
  cause is held back, live and on the server. A split whose HR target is the same as the one before
  (a rolling "Z2 run") carries on being judged across the boundary, so a rolling plan doesn't lose
  a minute every kilometre. Refined by #320, since a blanket grace left alternating 1-minute
  intervals never judged at all:
  - **Per bound, only where it tightened.** A lower maximum holds back "too high", a higher
    minimum "too low". A bound that loosened or didn't move is judged at once: heart rate over a
    cap that just went up is a real overshoot, not lag. At Start, or after a split with no HR
    target, both bounds have the grace.
  - **It ends early** for a bound once the 10 s median is inside it; the D5 hysteresis applies
    from then on.
  - **At most half a time split** *(tune)*, so a 1-minute recovery is judged for its second half.
    A distance split keeps the full 60 s, since its length in time isn't known until it ends.
- **D7. Cues use the existing beeps.** The combined verdict (D2) maps onto the existing patterns:
  too high plays the "too fast" beeps, too low the "too slow" beeps, back on target the long
  beep. The spoken cue gives the reason: "Heart rate 168, ease off" / "Heart rate 118, pick it
  up", or today's pace phrasing when pace decides. A change of reason in the same direction is not a
  new cue. The 30 s audio grace and the once-a-minute repeat (#201) apply to the combined verdict
  unchanged. The split-start announcement names the HR target too ("…, heart rate zone 2").
  Since #316, cues are at least 30 s apart and a pace cue to speed up is held while the heart
  rate is near its cap (and to slow down near a floor): see SPLIT-AUDIO-PLAN.md §10.
- **D8. No heart rate means no HR verdict, and no alert.** If there's no strap, or it drops, or
  the reading is older than 5 s (HEART-RATE-PLAN D8), the HR side has no verdict and pace decides
  alone. A split with only a HR target shows no verdict. No sound is made for a drop
  (HEART-RATE-PLAN D6). At Start, a plan with HR targets and no connected strap extends the
  existing "not connected" hint. On the server, a split with less than **30 s** *(tune)* of
  judged heart rate, or a third of a shorter time split (#320), has a `null` HR verdict
  ("no data"), not a failure.
- **D9. The existing `verdict` keeps meaning pace.** Released apps read the split `verdict` in
  `analysis.result`, so its meaning doesn't change. Heart rate gets its own fields (below). The
  web and the new app colour a split from both.
- **D10. Splits only.** HR targets live on run plans, so they're running/walking only, like
  every split target (`supportsSplits`). They don't depend on `targets_on_gap`.
- **D11. Older servers can't keep HR targets, so Save refuses.** #277 P7 accepts losing pace
  *names* on an older server, because the numbers still get there. An HR target has no number
  fallback, so the whole target would be lost. Saving a run plan with HR targets to a server
  below the HR level is refused with "This server needs updating to save heart rate targets".
  The plan stays local until then.

## Wire formats (additive; never change once released)

**API level: the next free one, 12 as of 2026-12-10** (10 is `/me/longest-activity` #227, 11 is
named paces #277). Re-check before phase 2 merges, as #277 had to.

- **GPX** (written from phase 1, read by the server from phase 2):
  - `sat:split_hr_targets`: one entry for a rolling plan, or one per `sat:split_plan` entry for a
    custom plan, joined by `;`. An entry is empty (no HR target) or `lo-hi` in whole bpm, either
    end optional: `130-148`, `-162`, `120-`. These are the bpm the run was judged on (D3). The
    element is absent when no split has a HR target, so existing GPX files are unchanged.
  - `sat:split_hr_target_zones`: same layout, for display only. An entry is empty, `z2` (in zone
    2), `z4-` (at most zone 4) or `z2+` (at least zone 2). It is absent when no target was entered
    as a zone.
  - Older servers ignore both and judge pace only. #277 §3 plans a later `sat:` extension for
    pace names. Keep the two parallel (one entry per split, `;`-joined, absent when unused) so
    the activity page can show "Slow run · Z2" from either.
- **Upload summary** (per split, HR level): `hr_target_min_bpm` and `hr_target_max_bpm`, sent only
  at that level or above via `buildUploadSummaryJson()`. A new
  `contract/upload-summary/api-level-N.json`.
- **`analysis.result`** per split, only when that split had a HR target:
  - `hr_target {min_bpm, max_bpm, zone, zone_bound}`;
  - `hr_verdict` (`on_target`/`too_high`/`too_low`/`null`);
  - `hr_seconds_in_range` and `hr_seconds_judged`.
  Add every field the app reads to `contract/analysis-result/app-reads.json`. Bump
  `ANALYSIS_VERSION` (23 at the time of writing). This re-judges stored history, which only
  matters for activities carrying the new extension, but it still needs the `upgrade-note` label.
- **Run plans** (`SplitPlanIn` / `SplitConfigOut.plan`, export and library files, HR level),
  following #277 §1.2's patterns:
  - `rolling_hr_target` (rolling plan only, same rule as `rolling_target_mps`).
  - `custom_hr_targets`: one entry per custom split. All-null is normalised away (the same
    parallel-list pattern as `custom_target_modes` and `custom_target_paces`).
  - Each entry is `null`, `{"min_bpm": …, "max_bpm": …}` (either end optional, whole bpm 30–240,
    min < max), or `{"zone": 2, "bound": "in" | "at_most" | "at_least"}` (zone 1–5).
  - `layout`: a single entry gains an optional `hr_target`, and a repeat block an optional
    `hr_targets` list (one per split in the block). These are sibling keys, as with #277's
    `pace`/`paces`, because older apps read the `[size, target]` pairs directly. The layout must
    expand to exactly `custom_hr_targets`.
  - Zones are stored and exported as zones: no per-reader resolution on the server, since older
    apps can't use an HR target anyway. A template should prefer zones over bpm, for the same
    reason templates use core paces (#277 P5).
  - Update `splits/README.md` ("A run plan file").
- **App model**: `PlannedSplit` and `SplitPlan` (rolling) gain an optional `HrTarget`, either a bpm
  range or a zone + bound. Persisted locally with the same JSON shape. Read from the server
  tolerantly (ignored if missing, malformed or not lined up with the splits, like pace names).

## Phases (one issue, one branch and PR per phase, each signed off before the next)

1. **App, live (`mobile-249-hr-split-targets`).**
   - Domain (pure Dart, unit tested): `HrTarget`, resolving zones at Start alongside
     `withPacesFilled` and `missingPaces` (D3), the smoothed-HR verdict with hysteresis and
     grace, and the combined verdict.
   - Audio phrasing, including the split-start target.
   - Run plan editor: an HR target control per split, in repeat blocks and on the rolling
     target. It goes beside #277's Number/pace picker; split rows already take two lines, so
     check it fits on the S10.
   - The Split tile, the run plan screen and the home screen's run plan summary show the target
     (e.g. `Slow run · ≤ Z4 (162)`).
   - Writing the GPX extensions.
   - Extend `tool/replay_split_audio.dart` to replay recorded `gpxtpx:hr` and tune every *(tune)*
     number above (cue counts, the way the pace band was tuned in #154).
   - Done means: tested on a phone with a strap on real runs.
   - Saving HR targets to the server waits for phase 3, so D11 applies to every server until
     then.
2. **Server judging and display (`server-249-hr-split-targets`).**
   - Parse the extensions, judge per D4/D6/D8, add the new `analysis.result` fields and bump
     `ANALYSIS_VERSION`.
   - Upload summary fields and the HR API level.
   - Web splits table: target (with zone and pace name where known) and HR verdict tint.
   - App: show the server's HR verdicts in activity history.
3. **Run plans and library (server + app).**
   - Run plan schema fields and validation (`SplitPlanIn`), the web run plan editor
     (`split_config_form_fields.html`, next to the Number/pace select) with zone options
     showing the user's bpm or "(no max HR)".
   - Export and library format, and the README.
   - The app's save gate (D11) and tolerant read.
   - If phase 2 has already merged and taken the level, this phase takes the next one.

## Phase 1 notes

Choices made while building phase 1, within the decisions above:

- The D6 grace is measured on the run clock (Time tile's clock), so a pause doesn't count
  towards it. A split with no heart rate target between two Z2 splits restarts it.
- The editor doesn't offer "at most Z5" or "at least Z1": neither excludes anything.
- "Apply target to all" copies the first split's heart rate target as well as its pace.
- A heart rate target on its own still colours the Split tile and makes cues (D2).
- `tool/replay_split_audio.dart` takes `--hr-target=LO-HI` to impose a target on a run
  recorded without one, prints each split's share of judged time in range (D4), and now
  simulates the once-a-minute repeat (#201), so its cue counts aren't comparable with #154's.
- First replay of 3 real runs (no HR targets while running): a 120–140 bpm range on their
  long steady splits gave 78–89% in range, so D4's 80% was kept, to revisit after real runs
  with heart rate targets.

## Phase 2 notes (issue #301, branch `server-301-hr-split-targets`)

- API level 13 (the next free one when this was built).
- Each step counts for its span on the elapsed clock, judged on the 10 s rolling median at
  its end (at least 3 readings, and a reading at that fix), like the replay tool's share. A
  step straddling a split boundary or the end of the grace is shared by time.
- A malformed or misaligned `sat:split_hr_targets` means no heart rate targets; a bad
  `sat:split_hr_target_zones` loses only the zones.
- The web shows the target and verdict in an "HR target" column and tints Avg HR; the app's
  activity history adds a line under each targeted split. Pace names aren't in the GPX yet,
  so neither shows them.

## Phase 3 notes (issue #308, branch `server-308-hr-plan-targets`)

- API level 14.
- A zone sent with bpm beside it keeps only the zone, and a zone without a `bound` is `in`. Bpm
  are whole numbers only (`130.0` and `"130"` are refused).
- Responses carry every key of a target (`min_bpm`, `max_bpm`, `zone`, `bound`), the unused ones
  null; storage, exports and library files keep only the ones in use.
- The web editor has one select per split (and on the rolling target): no target, a bpm range
  (lowest/highest boxes appear), or a zone in, at most or at least, each showing the user's bpm
  or "(no max HR)". Run plan summaries end with each different target once ("· HR Z2, ≤ 162
  bpm"), zones without bpm.
- The app saves HR targets to a level 14 server and still refuses below it (D11). It reads them
  from the server the way it reads pace names: a missing, malformed or misaligned list is
  ignored, and a malformed entry is no target.

## Not decided yet

- Showing the HR target on the HR tile as well as the Split tile.
- A zone *span* target ("Z2–Z3"). The bpm range can already express it; the zone picker doesn't.
- Named HR targets (a run plan's own "C25K easy HR" range, like run plan paces). Zones probably
  cover the need.
