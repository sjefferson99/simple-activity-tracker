# Grade adjusted pace (GAP): plan

Issue #254. GAP is the flat-ground pace that would take the same effort as the actual pace on the actual gradient, so a slow climb isn't read as a missed target.

## Model (server: `server/app/analysis/gap.py`)

- **Cost:** Minetti et al. (2002), energy cost of running against gradient: `Cr(g) = 155.4g⁵ − 30.4g⁴ − 43.3g³ + 46.3g² + 19.5g + 3.6` J/(kg·m). Cost factor = `Cr(g) / Cr(0)`, gradient clamped to ±0.3. GAP speed = actual speed × factor.
- **Downhill cap:** the factor never goes below `GAP_MIN_COST_FACTOR` = 0.9. Uncapped, Minetti credits −10% with a factor of 0.6. Downhill gives only a little extra speed and is hard to control.
- **Gradient:** rise over run across a 40 m window of distance centred on each step, on the elevation profile the splits already use (the zero-lag smoothed profile on phone tracks, terrain-corrected where applied). A window cut short by the track's ends still counts down to 20 m; shorter than that is treated as flat.
- **Per split:** grade-adjusted distance (each step's credited distance × its factor, shared exactly at boundaries) divided by the split's duration. **Overall:** grade-adjusted moving distance over moving time.
- Running and walking only. Cycling would need power.

## Tuning evidence (dev server history, Dec 2026)

A replay of the 21 runs on the dev stack with enough flat ground: non-overlapping 40 m windows, speed normalised to each run's own flat median. "Effort" is flat speed-per-beat over speed-per-beat at that gradient, which approximates the cost factor the runner's own HR implies.

| Gradient | Minetti | Pace (v_flat / v) | HR effort |
|---|---|---|---|
| −3% | 0.85 | 0.97 | 1.00 |
| −2% | 0.90 | 0.97 | 0.98 |
| 0% | 1.00 | 1.00 | 1.00 |
| +2% | 1.11 | 1.02 | 1.05 |
| +3% | 1.17 | 1.04 | 1.10 |

- The history is almost all within ±3%, with too few windows beyond that to read anything.
- Pace is biased towards 1: a runner pacing to a target holds pace on hills, which is the very thing GAP corrects.
- HR lags by tens of seconds, which also pulls both directions towards 1.
- Uphill effort is in the right direction and plausibly near Minetti once lag is allowed for. Downhill shows hardly any benefit, which supports the cap. If anything it points to a higher floor (~0.95). Revisit once there are hillier runs (and barometric altitude, #184) to tune against.

With the 0.9 floor, the stored runs come out with GAP 0.5–4% faster than actual pace on rolling loops (7–17 m of climb per km), rising to 9% at 22 m/km and 16% on a 31 m/km hike. A loop never gets back on descents what its climbs cost, so a hillier loop always reads faster. That is intended, and Strava's GAP behaves the same way. None of the flat runs showed a jump from altitude noise.

## Steps

1. **Server analysis and web page** (this branch). `analysis.result` gains `avg_moving_gap_speed_mps` and, per split, `gap_speed_mps`, only for running/walking with altitude. `ANALYSIS_VERSION` 18. The activity page shows a "Grade adjusted pace" tile and a GAP column. Verdicts are unchanged. Additive only; nothing in `contract/analysis-result/app-reads.json` changes.
2. **Judge targets on GAP, server side** (API level 8, `ANALYSIS_VERSION` 19).
   - Plans (saved configs, live sessions, an activity's `split_plan`) take `targets_on_gap`, stored only when true.
   - The GPX carries it as `sat:split_targets_on_gap` (`true`); the live conversion writes it and reanalysis backfills it.
   - The analyzer judges verdicts on `gap_speed_mps` when the plan asks and the activity has GAP, and adds `split_targets_on_gap: true`. Otherwise (a ride, no altitude) it judges on actual pace.
   - `/me/settings` and the web Settings page hold `split_targets_on_gap_default`. The web editor starts a new plan from it. The API never applies it itself: an older app saving a plan back without the field gets actual pace, not a silent switch.
   - The activity page colours the GAP column instead of pace and works out the target difference from GAP; the split configs list says "judged on GAP".
   - The GPX golden for the new extension comes with step 3, when the app starts writing it.
3. **Mobile** (#271).
   - `mobile/lib/domain/tracking/grade_adjusted_pace.dart` mirrors `gap.py`'s cost factor and constants. Both test suites check `contract/gap/cost-factor.json` (regenerate from `server/` with `uv run python -m tests.fixtures.generate_gap_contract`).
   - **Live gradient from the barometer only**: a least-squares slope of barometric height against credited distance over the last 40 m (live can't centre the window), needing at least 20 m of it. Standing still updates the latest height rather than adding points; a resume starts the window again. With no barometer there's no GAP: the tile is hidden and a GAP plan is judged on actual pace.
   - A **GAP tile** (runs and walks, barometer only): the current pace graded at the current slope, with the slope and the activity's average GAP beneath.
   - **Per-plan "Judge targets on grade adjusted pace"** switch on the Splits screen. Judged on GAP, the Split and Last split tiles show and colour GAP (marked "GAP"), and the correction cue says "Grade adjusted pace is …". The GPX carries `sat:split_targets_on_gap` (golden `contract/gpx/targets-on-gap.gpx`); saved configs and live sessions send `targets_on_gap` only to a level-8 server. The activity screen's splits take the delta from `gap_speed_mps` when the analysis has `split_targets_on_gap`.

## Live replay (Dec 2026)

`mobile/tool/replay_gap.dart` runs a GPX with `sat:pressure_hpa` through the live path. Over the 10 runs in the barometer captures (5–6 km loops, pocket and hand):

- Live GAP comes out 0.4–4.9% faster than pace overall; the server's GPS-based GAP for the same files 0.5–2.5%. The difference is mostly the server's GPS profile under-reading these routes (34–43 m of climb against the watches' 41–61 m, the #184 finding), not barometer noise: smoothing the barometric height in time (τ up to 10 s) or widening the window to 80 m lowers the live gradient's RMS only from ~3.9% to ~3.1%.
- Two phone models carried on the same run agree split by split (e.g. +2.5/+2.4%, +7.9/+8.4%, +16.6/+17.2%), and overall within 0.5 points.
- So the 40 m window is kept to match the server. Expect live and analysed GAP to differ by a point or two on hilly runs until the server's elevation profile is barometric (#184 step 2). Per-fix gradient moves a few percent, so the tile jitters; split verdicts are on split averages and are steady.
