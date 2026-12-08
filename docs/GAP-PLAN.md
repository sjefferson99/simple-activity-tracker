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
3. **Mobile.** A GAP metric tile and the per-plan option, driving the tile colour and audio cues. The live gradient comes from GPS altitude, which is probably too noisy without #184, so turn it on only once replay shows it's stable.
