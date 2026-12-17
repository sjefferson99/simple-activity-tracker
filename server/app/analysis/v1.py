import bisect
import itertools
from dataclasses import dataclass, field, replace
from datetime import datetime, timedelta

from app.analysis.analyzer import AnalysisResult
from app.analysis.elevation import gain_and_loss, is_phone_gps_track, smooth_profile
from app.analysis.gap import GAP_ACTIVITY_TYPES, ElevationByDistance, cost_factor
from app.analysis.geo_math import haversine_distance_meters, speed_mps_between
from app.analysis.gpx_parser import HrTargetData, SplitPlanData, TargetMode
from app.analysis.terrain import TerrainCorrection
from app.analysis.track import Point, Track, drop_inaccurate_points

# 12: elevation gain/loss on phone-recorded tracks uses a time-based EMA plus
# a 3 m dead-band (app/analysis/elevation.py, issue #181), the same filter the
# phone now runs live — the old 3-point average left nearly all GPS altitude
# jitter in and overstated climb up to ~2.5x. The chart, min/max and per-split
# elevation deltas use the zero-lag version of the same smoothing. Imported
# tracks (not written by our app) are unchanged.
# 11: split target verdicts use a ±1.3% band instead of ±5% (issue #152),
# matching mobile's splitTargetTolerance. Stored history is re-judged by the
# startup auto-reanalyze.
# 10: moving-time now uses the phone's tuned hysteresis instead of being
# independently (and, it turns out, inconsistently) derived — issue #50.
# _StationaryDetector mirrors mobile's own (metrics_engine.dart): entering
# "moving" needs 3 consecutive fixes at/above 0.6 m/s, exiting needs one
# fix below 0.4 m/s — replacing a single-step >=0.5 m/s threshold with no
# confirmation. The same gate now decides *both* total_distance_m and
# moving_s, closing a prior inconsistency where a segment could count
# toward the numerator (no gate at all) but not the denominator (the old
# 0.5 m/s gate), or vice versa. A step's credited distance is still the
# position delta (haversine) — sat:speed is read and used only to drive
# this gate, not to compute distance: a Doppler chip-speed-integration
# formula was tried and reverted after replaying real Wahoo wheel-speed-
# sensor-verified rides showed it consistently *less* accurate than plain
# position-summing (3-6 percentage points worse across three cycling rides
# against genuine non-GPS ground truth) — see the "Wheel Sensor vs Doppler"
# writeup for the evidence. Best-effort windows are also now trimmed to the
# exact target distance via interpolation instead of reporting the raw
# overshot window's time (see _best_efforts). elapsed_seconds now sums each
# GPX track segment's own span rather than the whole track's first-to-last,
# excluding the gap a pause/resume leaves between segments — closes most of
# the drift against the phone's own pause-excluding "Time" tile, without
# a new upload field (since replaced by _ElapsedClock, v13).
# 13: splits are timed on the elapsed clock — wall-clock since Start, minus
# pauses — not moving time (issue #161), matching the phone, whose splits now
# add up to its Time tile. The stationary gate and the implausible-step check
# decide only distance, never how long a split lasts. The timeline comes from
# the GPX's sat:clock_spans when present (Start, pause, resume and Stop
# instants, so it includes the time before the first fix and after the
# last), else from each track segment's own first-to-last span as before.
# elapsed_seconds is that timeline's total, the chart's time axis (series
# and split boundary t_s) is on it too, and a time split that ends after the
# last fix but before Stop is now listed. Moving time, average moving speed
# and best efforts are unchanged.
# 14: best efforts cover more distances, chosen per activity type (issue
# #190): running and walking 400 m, 1 km, 1 mi, 5 km, 10 km, half and full
# marathon; cycling 1, 5, 10, 20, 40, 50 and 100 km. 1 km and 5 km stay in
# both lists, since released apps look those two up by distance. The
# per-window algorithm is unchanged.
# 15: heart rate (issue #244), read from gpxtpx:hr. Activities with HR get
# heart_rate {avg_bpm, max_bpm}, avg_hr_bpm on every split and hr_bpm on
# every series sample (null where that stretch has none); activities without
# HR have none of these keys. Averages are time-weighted on the elapsed
# clock, so pauses don't count. Also, a fix with no altitude or HR gets one
# interpolated from readings up to 30 s either side (_fill_sparse_readings):
# devices that record them only every ~10 s drew a broken chart and lost
# most of each split's elevation change.
# 16: heart rate zones (issue #245). heart_rate gains peak_bpm, the highest
# heart rate held over a 10 s rolling median (so a strap's one-off spike
# isn't a max HR), and seconds_by_bpm, [[bpm, seconds], ...] time-weighted
# like the average, from which the web page works out time in each zone for
# whatever max HR is set when it's viewed.
# 17: per-split target modes (issue #226, sat:split_target_modes). A split
# with a target gains target_mode ("exact", "no_faster" or "no_slower"; null
# without a target), and its verdict is only off target in the direction the
# mode cares about: a "no_faster" split is never "too_slow".
# 18: grade adjusted pace (issue #254, app/analysis/gap.py). Running and
# walking activities with altitude gain gap_speed_mps on every split and an
# overall avg_moving_gap_speed_mps (moving distance at its grade-adjusted
# equivalent over moving time); other activities have neither key. Verdicts
# are still judged on actual speed.
# 19: targets judged on grade adjusted pace (issue #254, step 2). A plan
# with sat:split_targets_on_gap has its splits' verdicts judged on
# gap_speed_mps instead of avg_speed_mps, and the result gains
# split_targets_on_gap: true. Without GAP (a ride, no altitude) the plan's
# targets are judged on actual speed as before and the key is absent.
# 20: cadence (issue #253), read from gpxtpx:cad (and TCX/FIT imports) in
# Garmin's unit: rpm cycling, one foot's steps per minute on foot. Activities
# with cadence get cadence {avg_cad, max_cad} and cad on every series sample
# (null where that stretch has none); activities without have neither. The
# average is time-weighted like heart rate's but leaves out zeros (coasting,
# standing), as Garmin and Strava do.
# 21: a ride's wheel speed sensor (issue #281). Where consecutive fixes both
# carry sat:wheel_distance (the metres the phone credited from the wheel so
# far), the step credits their difference instead of the GPS position delta,
# and counts as moving time if the wheel turned, matching the phone's
# distance. A flat wheel stretch longer than 5 s, and anywhere without wheel
# readings, is GPS as before. Distance, moving time, average speed, splits
# and best efforts all follow. Rides without a sensor are unchanged.
# 22: a ride with wheel speed sensor readings gets wheel_sensor: true (issue
# #250, for the activity list's sensor filter); others don't have the key.
# Nothing else changes.
# 23: heart rate split targets (issue #249, docs/HR-SPLIT-TARGETS-PLAN.md D4,
# D6, D8), from sat:split_hr_targets/sat:split_hr_target_zones. A split with
# a heart rate target gains hr_target {min_bpm, max_bpm, zone, zone_bound},
# hr_seconds_judged, hr_seconds_in_range and hr_verdict ("on_target" with at
# least 80% of its judged time in range, else "too_high"/"too_low", null
# under 30 s judged). Judged on a 10 s rolling median of the heart rate, and
# not for the first 60 s after the target changes. `verdict` still means
# pace (D9). Splits without a heart rate target are unchanged.
# 24: the heart rate target grace (D6) applies only to a bound that
# tightened, ends once heart rate is inside it, and lasts at most half a
# time split; a time split needs at most a third of its length judged
# (issue #320). Short intervals that alternate targets are now judged.
# Bump this whenever the result shape or algorithm changes, then run
# `simple-activity-tracker-server reanalyze --all` on each deployment so
# stored analyses catch up — the web UI reads stored results as-is.
ANALYSIS_VERSION = 24

# Green within ±1.3% of target speed (about ±4 s/km at 5:00/km), red outside
# in either direction — one relative band for pace and speed targets alike
# (issue #152; see README "How split targets are judged"). Same
# rule and tolerance as mobile's splitTargetTolerance
# (mobile/lib/domain/tracking/split_target.dart), so a split judged on the
# live screen is judged identically once the activity is analyzed here.
# Unlike the live tile, a finished split's verdict has no grace period: the
# live grace only exists to avoid tinting a split that has barely started,
# which is not a concept a completed split has.
_SPLIT_TARGET_TOLERANCE = 0.013

# ~2:08 min/km for running; a cyclist routinely exceeds that, so use a higher
# cap for cycling — mirrors mobile MetricsEngine's per-ActivityMode
# _PlausibilityLimits.maxPlausibleSpeedMps (mobile/lib/domain/tracking/metrics_engine.dart),
# same values, same reasoning: no one sustains more than this for the given
# activity, so a faster-implied segment is a bad fix, not real motion.
_MAX_IMPLIED_SPEED_MPS_BY_ACTIVITY_TYPE: dict[str, float] = {
    "running": 12.0,
    "cycling": 25.0,  # 90 km/h
    # Walking is tagged separately from running (issue #129) but shares its
    # cap — same physiological limits, no reason to treat it differently.
    "walking": 12.0,
}
_DEFAULT_MAX_IMPLIED_SPEED_MPS = 12.0

_SERIES_MAX_SAMPLES = 300

# Some devices record altitude and heart rate far less often than position:
# a Samsung watch's export (via Strava's FIT) has them on about one fix in
# ten. A fix without one gets a value interpolated between the readings on
# either side when they're at most this far apart, so the chart draws a line
# rather than scattered fragments and split elevation/HR count the whole
# split. A longer gap (a strap off for minutes) stays a gap.
_MAX_INTERPOLATION_GAP_S = 30.0
_FOOT_BEST_EFFORT_DISTANCES_METERS = (
    400.0,
    1000.0,
    1609.344,  # 1 mile
    5000.0,
    10000.0,
    21097.5,
    42195.0,
)
# Issue #190. Released apps read the 1 km and 5 km entries by distance
# (contract/analysis-result/app-reads.json), so every list keeps those two.
BEST_EFFORT_DISTANCES_METERS_BY_ACTIVITY_TYPE: dict[str, tuple[float, ...]] = {
    "running": _FOOT_BEST_EFFORT_DISTANCES_METERS,
    "walking": _FOOT_BEST_EFFORT_DISTANCES_METERS,
    "cycling": (1000.0, 5000.0, 10000.0, 20000.0, 40000.0, 50000.0, 100000.0),
}

_METERS_PER_MILE = 1609.344

# Mirrors mobile's _StationaryDetector exactly (same values, same reasoning
# — see its doc in mobile/lib/domain/tracking/metrics_engine.dart): entering
# "moving" needs 3 consecutive fixes at/above 0.6 m/s (a single stationary
# noise blip was observed to ring for two consecutive fixes on real
# hardware, so a 2-fix confirmation still let noise through); leaving
# "moving" needs just one fix below 0.4 m/s, so pace jitter right at walking
# speed doesn't flicker distance on/off mid-stride once already moving.
_ENTER_MOVING_MPS = 0.6
_EXIT_MOVING_MPS = 0.4
_ENTER_CONFIRM_FIXES = 3

# Mirrors mobile's _noiseFloorMeters: the position-delta fallback used when
# a step has no usable chip speed at all (an old GPX, a non-mobile import).
_NOISE_FLOOR_METERS = 1.2

# Mirror the phone's wheel speed sensor rules (issue #281; mobile
# MetricsEngine, docs/WHEEL-SPEED-SENSOR-PLAN.md W7): GPS takes distance back
# once the wheel has been quiet for more than 5 s, and a wheel reading more
# than the plausibility cap plus 2 s of slack is a glitch.
_WHEEL_SILENT_AFTER_S = 5.0
_WHEEL_SLACK_S = 2.0


def distance_and_duration_from_result(result: dict[str, object] | None) -> tuple[float, float]:
    """Extracts the denormalized ActivityAnalysis.distance_meters/moving_seconds
    pair from an AnalyzerV1.analyze() result — shared by the upload/import path
    and the `reanalyze` CLI so both keep those columns in sync with `result`.
    0/0 for a missing/failed analysis, matching the columns' own default."""
    if result is None:
        return 0.0, 0.0
    return float(result.get("distance_meters", 0.0)), float(result.get("moving_seconds", 0.0))  # type: ignore[arg-type]


def endpoints_from_result(
    result: dict[str, object] | None,
) -> tuple[float | None, float | None, float | None, float | None]:
    """Extracts the denormalized ActivityAnalysis.start_lat/start_lon/end_lat/end_lon
    quadruple from an AnalyzerV1.analyze() result (issue #76) — shared by the
    upload/import path and the `reanalyze` CLI, mirroring
    distance_and_duration_from_result above. All-None for a missing/failed
    analysis, matching the columns' own nullable default (null, not 0/0 —
    (0, 0) is a real place off the coast of West Africa)."""
    if result is None:
        return None, None, None, None
    start = result.get("start")
    end = result.get("end")
    start_lat = start.get("lat") if isinstance(start, dict) else None
    start_lon = start.get("lon") if isinstance(start, dict) else None
    end_lat = end.get("lat") if isinstance(end, dict) else None
    end_lon = end.get("lon") if isinstance(end, dict) else None
    return start_lat, start_lon, end_lat, end_lon


def elapsed_and_gain_from_result(
    result: dict[str, object] | None,
) -> tuple[float | None, float | None]:
    """Extracts the denormalized ActivityAnalysis.elapsed_seconds/elevation_gain_m
    pair (issue #190, for the Progress page's period totals), mirroring
    distance_and_duration_from_result above. None for a missing/failed
    analysis, or a track with no altitude."""
    if result is None:
        return None, None
    elapsed = result.get("elapsed_seconds")
    elevation = result.get("elevation")
    gain = elevation.get("gain_m") if isinstance(elevation, dict) else None
    return (
        float(elapsed) if isinstance(elapsed, int | float) else None,
        float(gain) if isinstance(gain, int | float) else None,
    )


def avg_hr_from_result(result: dict[str, object] | None) -> float | None:
    """Extracts the denormalized ActivityAnalysis.avg_hr_bpm (issue #244, for
    the activity list and the Progress page's HR trend), mirroring
    distance_and_duration_from_result above. None for a missing/failed
    analysis or an activity with no heart rate."""
    if result is None:
        return None
    heart_rate = result.get("heart_rate")
    avg = heart_rate.get("avg_bpm") if isinstance(heart_rate, dict) else None
    return float(avg) if isinstance(avg, int | float) else None


def peak_hr_from_result(result: dict[str, object] | None) -> float | None:
    """Extracts the denormalized ActivityAnalysis.peak_hr_bpm (issue #245):
    heart_rate.peak_bpm, the source of the default max HR. None for a
    missing/failed analysis, no heart rate, or one too sparse to have a
    peak."""
    if result is None:
        return None
    heart_rate = result.get("heart_rate")
    peak = heart_rate.get("peak_bpm") if isinstance(heart_rate, dict) else None
    return float(peak) if isinstance(peak, int | float) else None


def avg_cadence_from_result(result: dict[str, object] | None) -> float | None:
    """Extracts the denormalized ActivityAnalysis.avg_cadence (issue #250,
    for the activity list's sensor filter): cadence.avg_cad. None for a
    missing/failed analysis or an activity with no cadence."""
    if result is None:
        return None
    cadence = result.get("cadence")
    avg = cadence.get("avg_cad") if isinstance(cadence, dict) else None
    return float(avg) if isinstance(avg, int | float) else None


def wheel_sensor_from_result(result: dict[str, object] | None) -> bool:
    """Extracts the denormalized ActivityAnalysis.has_wheel_sensor (issue
    #250): whether the activity has wheel speed sensor readings."""
    return result is not None and result.get("wheel_sensor") is True


_DEFAULT_SPLIT_TYPE = "distance_km"
_DEFAULT_SPLIT_VALUE = 1

# Matches mobile MetricsEngine's _currentSpeedWindow: a per-step instant
# speed (distance / dt between two consecutive fixes ~0.5-1.5s apart) is
# dominated by GPS position jitter at that timescale, since the noise is
# comparable in size to the actual distance covered per step. A time-based
# displacement window smooths that out — and unlike summing per-step
# distances, straight-line displacement over the window also cancels out
# small back-and-forth wobble instead of accumulating it.
_SPEED_WINDOW_SECONDS = 3.0


@dataclass
class _Step:
    """One accepted point-to-point step, with its running totals."""

    prev_point: Point  # start of this step, needed to interpolate a split
    # boundary's crossing position (see _interpolate_latlon)
    point: Point
    distance_m: float  # this step's own *credited* distance (see _credited_distance)
    dt_s: float
    speed_mps: float | None  # position-derived instant speed — plausibility/series only
    cum_distance_m: float  # cumulative credited distance including this step
    cum_time_s: float  # cumulative *moving* time including this step (issue #50: gated
    # the same way as cum_distance_m — zero for a non-moving step, not wall-clock)
    is_moving: bool  # whether the stationary gate credits this step as motion
    # Both ends of the step on the elapsed timeline (_ElapsedClock): what
    # splits are timed on (issue #161), unlike cum_time_s.
    prev_elapsed_s: float = 0.0
    elapsed_s: float = 0.0


@dataclass
class _HrAverage:
    """A running time-weighted heart rate average (issue #244)."""

    weighted_sum: float = 0.0
    weight_s: float = 0.0

    def add_step(self, step: "_Step") -> None:
        """Weights the step's heart rate (the mean of its two ends' readings,
        or whichever end has one) by its span on the elapsed timeline, so a
        pause adds nothing and a sparse stretch counts for as long as it
        lasted."""
        readings = [hr for hr in (step.prev_point.hr_bpm, step.point.hr_bpm) if hr is not None]
        span_s = step.elapsed_s - step.prev_elapsed_s
        if readings and span_s > 0:
            self.weighted_sum += sum(readings) / len(readings) * span_s
            self.weight_s += span_s

    @property
    def value(self) -> float | None:
        return self.weighted_sum / self.weight_s if self.weight_s > 0 else None


@dataclass
class _SplitBuilder:
    index: int
    start_distance_m: float
    start_time_s: float
    start_ele: float | None
    elevation_delta_m: float = 0.0
    hr: _HrAverage = field(default_factory=_HrAverage)
    # This split's distance at its grade-adjusted equivalent (issue #254).
    gap_distance_m: float = 0.0

    def add_gap(self, step: "_Step", up_to_m: float, factor: float | None) -> None:
        """Credits the part of `step` from where this split (or the step)
        starts up to `up_to_m` cumulative distance, at `factor`."""
        if factor is None:
            return
        from_m = max(step.cum_distance_m - step.distance_m, self.start_distance_m)
        if up_to_m > from_m:
            self.gap_distance_m += (up_to_m - from_m) * factor

    def gap_speed(self, duration_s: float) -> float:
        return self.gap_distance_m / duration_s if duration_s > 0 else 0.0


def _smoothed_elevations(points: list[Point]) -> list[float | None]:
    """3-point centered moving average on ele, edges left as-is — raw GPS
    elevation is noisy and inflates gain/loss badly if summed directly."""
    n = len(points)
    result: list[float | None] = [p.ele for p in points]
    for i in range(1, n - 1):
        a, b, c = points[i - 1].ele, points[i].ele, points[i + 1].ele
        if a is not None and b is not None and c is not None:
            result[i] = (a + b + c) / 3
    return result


class _StationaryDetector:
    """Ports mobile's _StationaryDetector verbatim (same thresholds, same
    hysteresis, same "verdict is whatever was true before this fix" rule —
    see the class doc in mobile/lib/domain/tracking/metrics_engine.dart).
    Stateful across an entire activity's steps, in fix order — the same
    instance must be fed every step of one activity in order, never reused
    across activities."""

    def __init__(self) -> None:
        self._is_moving = False
        self._above_enter_streak = 0

    def accepts(
        self, *, has_speed: bool, speed_mps: float | None, segment_distance_m: float
    ) -> bool:
        if not has_speed or speed_mps is None:
            return segment_distance_m >= _NOISE_FLOOR_METERS

        was_moving = self._is_moving
        if was_moving:
            if speed_mps < _EXIT_MOVING_MPS:
                self._is_moving = False
                self._above_enter_streak = 0
        else:
            self._above_enter_streak = (
                self._above_enter_streak + 1 if speed_mps >= _ENTER_MOVING_MPS else 0
            )
            if self._above_enter_streak >= _ENTER_CONFIRM_FIXES:
                self._is_moving = True
        return was_moving


class _ElapsedClock:
    """The activity's elapsed timeline: wall-clock seconds since Start with
    pauses left out — the phone's RunClock, the clock its "Time" tile and
    splits run on (issue #161). Built from the GPX's sat:clock_spans when the
    app wrote them, else from each track segment's first-to-last fix (the
    app starts a segment on every resume, so the gaps between segments are
    the pauses; this misses only the time before a segment's first fix and
    after its last)."""

    def __init__(self, spans: list[tuple[datetime, datetime]]) -> None:
        self._spans: list[tuple[datetime, datetime, float]] = []
        offset = 0.0
        for start, end in spans:
            self._spans.append((start, end, offset))
            offset += (end - start).total_seconds()
        self.total_s = offset

    @classmethod
    def for_track(
        cls,
        clock_spans: tuple[tuple[datetime, datetime | None], ...] | None,
        segments: list[list[Point]],
    ) -> "_ElapsedClock":
        fixes = [p.time for points in segments for p in points]
        if clock_spans and fixes:
            last_fix = max(fixes)
            # A span left open (the app crashed, or the file was written
            # mid-run) is taken to end at the last fix.
            return cls([(start, end or max(start, last_fix)) for start, end in clock_spans])
        return cls([(points[0].time, points[-1].time) for points in segments if points])

    def at(self, t: datetime) -> float:
        """Elapsed seconds at `t`. A time while paused (or before Start)
        reads as the previous span's end, so the timeline never runs
        backwards."""
        elapsed = 0.0
        for start, end, offset in self._spans:
            if t <= start:
                return offset
            if t < end:
                return offset + (t - start).total_seconds()
            elapsed = offset + (end - start).total_seconds()
        return elapsed


def _wheel_credits(points: list[Point], max_implied_speed_mps: float) -> list[float | None]:
    """What a ride's wheel speed sensor credited for each consecutive pair of
    `points` (issue #281), from their cumulative sat:wheel_distance: the
    difference where the wheel turned, 0 where it covered the step without
    turning, None where GPS decides as usual.

    Mirrors how the phone shares distance (docs/WHEEL-SPEED-SENSOR-PLAN.md,
    W7): the wheel comes first while it reports, and once it has been quiet
    for more than _WHEEL_SILENT_AFTER_S, GPS takes the stretch since its last
    turn. The phone keeps writing an unchanged wheel distance while the
    sensor is connected but silent, so a flat stretch is the wheel's (0)
    only when it is that short; a longer one goes to GPS. A pair without
    both readings, or whose difference is negative or implausibly fast,
    also goes to GPS."""
    credits: list[float | None] = []
    for prev, curr in itertools.pairwise(points):
        if prev.wheel_distance_m is None or curr.wheel_distance_m is None:
            credits.append(None)
            continue
        delta = curr.wheel_distance_m - prev.wheel_distance_m
        dt = max((curr.time - prev.time).total_seconds(), 0.0)
        # The phone's own restart rule: more than the cap plus 2 s of slack.
        if delta < 0 or delta > max_implied_speed_mps * (dt + _WHEEL_SLACK_S):
            credits.append(None)
        else:
            credits.append(delta)

    # Flat runs (consecutive zero credits) longer than the silence limit go
    # back to GPS, the whole run, as the phone credits the held part too.
    i = 0
    while i < len(credits):
        if credits[i] != 0.0:
            i += 1
            continue
        end = i
        while end + 1 < len(credits) and credits[end + 1] == 0.0:
            end += 1
        run_s = (points[end + 1].time - points[i].time).total_seconds()
        if run_s > _WHEEL_SILENT_AFTER_S:
            credits[i : end + 1] = [None] * (end + 1 - i)
        i = end + 1
    return credits


def _build_steps(
    segments: list[list[Point]], max_implied_speed_mps: float, clock: _ElapsedClock
) -> list[_Step]:
    steps: list[_Step] = []
    cum_distance = 0.0
    cum_time = 0.0
    detector = _StationaryDetector()
    for points in segments:
        wheel_credits = _wheel_credits(points, max_implied_speed_mps)
        # Wheel distance and moving time from steps dropped for a GPS jump
        # (issue #281), carried to the next kept step the wheel covers.
        held_wheel_m = 0.0
        held_wheel_s = 0.0
        for (prev, curr), wheel_m in zip(itertools.pairwise(points), wheel_credits, strict=True):
            position_distance = haversine_distance_meters(prev, curr)
            speed = speed_mps_between(prev, curr)
            dt = (curr.time - prev.time).total_seconds()
            if speed is not None and speed > max_implied_speed_mps:
                # v1 behaviour: drop the step entirely rather than try to
                # re-anchor (unlike the phone's live filter, which needs to
                # keep tracking through a jump) — a finished GPX is analysed
                # once, so simply excluding the bad step is enough. Its bad
                # position stays out of the chart and split markers even when
                # the wheel covers it; the wheel's distance is kept for later.
                if wheel_m is not None and wheel_m > 0:
                    held_wheel_m += wheel_m
                    held_wheel_s += max(dt, 0.0)
                continue

            is_moving = detector.accepts(
                has_speed=curr.speed_mps is not None,
                speed_mps=curr.speed_mps,
                segment_distance_m=position_distance,
            )
            # Credited distance is the position delta, not a chip-speed
            # integration — issue #50: replaying real Wahoo wheel-speed-
            # sensor-verified rides showed plain position-summing was
            # consistently closer to true distance than Doppler trapezoid
            # integration (which underread by 3-6 percentage points across
            # three cycling rides against genuine non-GPS ground truth).
            # sat:speed is still read above, for the stationary gate only.
            credited_distance = position_distance if is_moving else 0.0
            credited_dt = max(dt, 0.0) if is_moving else 0.0
            if wheel_m is not None:
                # Issue #281: the wheel's distance instead, as on the phone,
                # which also counts the step as moving time if it turned. The
                # gate above still sees every step, so it is in the right
                # state when GPS takes over.
                credited_distance = wheel_m + held_wheel_m
                credited_dt = (max(dt, 0.0) if wheel_m > 0 else 0.0) + held_wheel_s
                is_moving = credited_distance > 0
            # Held wheel distance goes to the next kept step only if the
            # wheel covers it; if GPS took over, it's lost, as any dropped
            # step's distance is.
            held_wheel_m = 0.0
            held_wheel_s = 0.0

            cum_distance += credited_distance
            cum_time += credited_dt
            steps.append(
                _Step(
                    prev_point=prev,
                    point=curr,
                    distance_m=credited_distance,
                    dt_s=dt,
                    speed_mps=speed,
                    cum_distance_m=cum_distance,
                    cum_time_s=cum_time,
                    is_moving=is_moving,
                    prev_elapsed_s=clock.at(prev.time),
                    elapsed_s=clock.at(curr.time),
                )
            )
    return steps


def _split_boundary_meters(split_type: str, split_value: int) -> float | None:
    """The distance boundary a distance-mode split crosses, or None for a
    time-mode split (which crosses a time boundary instead — see
    _compute_splits)."""
    if split_type == "distance_km":
        return split_value * 1000.0
    if split_type == "distance_mi":
        return split_value * _METERS_PER_MILE
    return None


def _verdict(
    avg_speed_mps: float, target_speed_mps: float | None, mode: TargetMode = "exact"
) -> str | None:
    """ "on_target"/"too_fast"/"too_slow" against ±_SPLIT_TARGET_TOLERANCE of
    target_speed_mps, or None when there is no target — mirrors mobile's
    splitVerdict (domain/tracking/split_target.dart) with no grace period,
    since a completed split's full-duration average is never "too early".
    A bounded mode (issue #226) only judges one side: "no_faster" is never
    too slow, "no_slower" never too fast."""
    if target_speed_mps is None:
        return None
    ratio = avg_speed_mps / target_speed_mps
    if ratio > 1 + _SPLIT_TARGET_TOLERANCE and mode != "no_slower":
        return "too_fast"
    if ratio < 1 - _SPLIT_TARGET_TOLERANCE and mode != "no_faster":
        return "too_slow"
    return "on_target"


@dataclass(frozen=True)
class _SplitSizing:
    """Per-index split size/target lookup — a constant rolling boundary when
    split_plan is None or has no custom splits, else the custom plan's own
    sizes/targets for splits 1..N, rolling on at the rolling size with no
    target once exhausted (mirrors mobile's SplitPlan.sizeOf/targetOf,
    issue #99 D5). base_size is metres for a distance split_type, seconds
    for time_min — same unit _compute_distance_splits/_compute_time_splits
    already worked in before this generalization."""

    base_size: float
    rolling_target_mps: float | None
    custom_splits: tuple[tuple[float, float | None], ...] = ()
    rolling_target_mode: TargetMode = "exact"
    custom_target_modes: tuple[TargetMode, ...] = ()
    # Judge verdicts on grade adjusted pace (issue #254); only ever set when
    # the activity has GAP.
    on_gap: bool = False

    def size_of(self, index: int) -> float:
        """1-based split index."""
        if index <= len(self.custom_splits):
            return self.custom_splits[index - 1][0]
        return self.base_size

    def target_of(self, index: int) -> float | None:
        if index <= len(self.custom_splits):
            return self.custom_splits[index - 1][1]
        if self.custom_splits:
            return None  # rolled on past a custom plan: no target (D5)
        return self.rolling_target_mps

    def mode_of(self, index: int) -> TargetMode | None:
        """The 1-based split's target mode, or None when it has no target."""
        if self.target_of(index) is None:
            return None
        if self.custom_splits:
            if index <= len(self.custom_target_modes):
                return self.custom_target_modes[index - 1]
            return "exact"
        return self.rolling_target_mode


def _compute_splits(
    steps: list[_Step],
    first_point: Point,
    split_type: str = _DEFAULT_SPLIT_TYPE,
    split_value: int = _DEFAULT_SPLIT_VALUE,
    split_plan: SplitPlanData | None = None,
    elapsed_total_s: float | None = None,
    include_hr: bool = False,
    gap_factors: list[float] | None = None,
) -> list[dict[str, object]]:
    """Splits timed on the elapsed timeline (_Step.elapsed_s, issue #161).
    `elapsed_total_s` is where that timeline ends (Stop): a time split whose
    boundary falls after the last fix but by then is still listed.
    `include_hr` adds avg_hr_bpm to every split (issue #244), None for a
    split with no heart rate; leave it False for an activity with none.
    `gap_factors`, one cost factor per step (_gap_factors), adds
    gap_speed_mps to every split (issue #254)."""
    if not steps:
        return []

    boundary_meters = _split_boundary_meters(split_type, split_value)
    custom_splits = tuple(split_plan.custom_splits) if split_plan else ()
    rolling_target = split_plan.rolling_target_mps if split_plan else None
    rolling_mode: TargetMode = split_plan.rolling_target_mode if split_plan else "exact"
    custom_modes = tuple(split_plan.custom_target_modes) if split_plan else ()
    on_gap = judges_on_gap(split_plan, gap_factors)

    if boundary_meters is not None:
        sizing = _SplitSizing(
            base_size=boundary_meters,
            rolling_target_mps=rolling_target,
            custom_splits=custom_splits,
            rolling_target_mode=rolling_mode,
            custom_target_modes=custom_modes,
            on_gap=on_gap,
        )
        splits = _compute_distance_splits(steps, first_point, sizing, gap_factors)
    else:
        sizing = _SplitSizing(
            base_size=split_value * 60.0,
            rolling_target_mps=rolling_target,
            custom_splits=custom_splits,
            rolling_target_mode=rolling_mode,
            custom_target_modes=custom_modes,
            on_gap=on_gap,
        )
        splits = _compute_time_splits(
            steps,
            first_point,
            sizing,
            steps[-1].elapsed_s if elapsed_total_s is None else elapsed_total_s,
            gap_factors,
        )
    for split in splits:
        if not include_hr:
            del split["avg_hr_bpm"]
        if gap_factors is None:
            del split["gap_speed_mps"]
    return splits


def _compute_distance_splits(
    steps: list[_Step],
    first_point: Point,
    sizing: _SplitSizing,
    gap_factors: list[float] | None = None,
) -> list[dict[str, object]]:
    splits: list[dict[str, object]] = []
    builder = _SplitBuilder(
        index=1, start_distance_m=0.0, start_time_s=0.0, start_ele=first_point.ele
    )
    prev_ele = first_point.ele
    next_boundary = builder.start_distance_m + sizing.size_of(builder.index)

    for i, step in enumerate(steps):
        builder.elevation_delta_m += _elevation_delta(prev_ele, step.point.ele)
        # A step that crosses a boundary counts towards the split it ends,
        # like its elevation: one ~1 s step either side makes no difference.
        builder.hr.add_step(step)
        prev_ele = step.point.ele
        # Grade-adjusted distance is shared exactly at the boundary, like
        # the distance itself.
        gap_factor = gap_factors[i] if gap_factors is not None else None

        # A while loop, not if: a single sparse step (a gap between fixes)
        # can span more than one split boundary, e.g. a backgrounded app
        # resuming after several minutes — every boundary it crosses needs
        # its own split, not just the first. Each iteration re-derives
        # next_boundary from sizing.size_of(builder.index), since a custom
        # plan's splits may each be a different size.
        while step.cum_distance_m >= next_boundary and step.distance_m > 0:
            # Interpolate the crossing time — a point rarely lands exactly on
            # the boundary (mirrors mobile MetricsEngine's approach).
            overshoot = step.cum_distance_m - next_boundary
            fraction = 1 - (overshoot / step.distance_m)
            # On the elapsed timeline (issue #161): time the stationary gate
            # didn't credit still counts toward the split.
            crossing_time_s = step.prev_elapsed_s + fraction * (
                step.elapsed_s - step.prev_elapsed_s
            )
            crossing_time_s = max(crossing_time_s, builder.start_time_s)
            duration_s = crossing_time_s - builder.start_time_s
            split_distance_m = next_boundary - builder.start_distance_m
            avg_speed = split_distance_m / duration_s if duration_s > 0 else 0.0
            target_speed_mps = sizing.target_of(builder.index)
            target_mode = sizing.mode_of(builder.index)
            lat, lon = _interpolate_latlon(step, fraction)
            builder.add_gap(step, next_boundary, gap_factor)
            gap_speed = builder.gap_speed(duration_s)
            judged_speed = gap_speed if sizing.on_gap else avg_speed
            splits.append(
                {
                    "index": builder.index,
                    "duration_seconds": duration_s,
                    "avg_speed_mps": avg_speed,
                    "elevation_delta_m": builder.elevation_delta_m,
                    "distance_m": split_distance_m,
                    "target_speed_mps": target_speed_mps,
                    "target_mode": target_mode,
                    "verdict": _verdict(judged_speed, target_speed_mps, target_mode or "exact"),
                    "avg_hr_bpm": builder.hr.value,
                    "gap_speed_mps": gap_speed,
                    "boundary": {
                        "t_s": crossing_time_s,
                        "dist_m": next_boundary,
                        "lat": lat,
                        "lon": lon,
                    },
                }
            )
            builder = _SplitBuilder(
                index=builder.index + 1,
                start_distance_m=next_boundary,
                start_time_s=crossing_time_s,
                start_ele=step.point.ele,
            )
            next_boundary = builder.start_distance_m + sizing.size_of(builder.index)
        builder.add_gap(step, step.cum_distance_m, gap_factor)

    return splits


def _compute_time_splits(
    steps: list[_Step],
    first_point: Point,
    sizing: _SplitSizing,
    elapsed_total_s: float,
    gap_factors: list[float] | None = None,
) -> list[dict[str, object]]:
    """Time-kind splits close at fixed points on the elapsed timeline (issue
    #161), so a split is exactly its size on any stopwatch. A step's credited
    distance is shared by time between the splits it straddles; an
    uncredited (stationary) step adds no distance but its time still counts.
    Boundaries after the last fix, up to `elapsed_total_s`, close with the
    distance already covered — the phone closes them on its clock too."""
    splits: list[dict[str, object]] = []
    builder = _SplitBuilder(
        index=1, start_distance_m=0.0, start_time_s=0.0, start_ele=first_point.ele
    )
    prev_ele = first_point.ele
    next_boundary = builder.start_time_s + sizing.size_of(builder.index)

    def close(crossing_distance_m: float, lat: float, lon: float, ele: float | None) -> None:
        nonlocal builder, next_boundary
        duration_s = next_boundary - builder.start_time_s
        split_distance_m = crossing_distance_m - builder.start_distance_m
        avg_speed = split_distance_m / duration_s if duration_s > 0 else 0.0
        target_speed_mps = sizing.target_of(builder.index)
        target_mode = sizing.mode_of(builder.index)
        gap_speed = builder.gap_speed(duration_s)
        judged_speed = gap_speed if sizing.on_gap else avg_speed
        splits.append(
            {
                "index": builder.index,
                "duration_seconds": duration_s,
                "avg_speed_mps": avg_speed,
                "elevation_delta_m": builder.elevation_delta_m,
                "distance_m": split_distance_m,
                "target_speed_mps": target_speed_mps,
                "target_mode": target_mode,
                "verdict": _verdict(judged_speed, target_speed_mps, target_mode or "exact"),
                "avg_hr_bpm": builder.hr.value,
                "gap_speed_mps": gap_speed,
                "boundary": {
                    "t_s": next_boundary,
                    "dist_m": crossing_distance_m,
                    "lat": lat,
                    "lon": lon,
                },
            }
        )
        builder = _SplitBuilder(
            index=builder.index + 1,
            start_distance_m=crossing_distance_m,
            start_time_s=next_boundary,
            start_ele=ele,
        )
        next_boundary = builder.start_time_s + sizing.size_of(builder.index)

    for i, step in enumerate(steps):
        builder.elevation_delta_m += _elevation_delta(prev_ele, step.point.ele)
        # A step that crosses a boundary counts towards the split it ends,
        # like its elevation: one ~1 s step either side makes no difference.
        builder.hr.add_step(step)
        prev_ele = step.point.ele
        gap_factor = gap_factors[i] if gap_factors is not None else None
        prev_cum_distance = step.cum_distance_m - step.distance_m
        span_s = step.elapsed_s - step.prev_elapsed_s

        # A while loop, not if: one sparse step (or a dropped implausible
        # one before it) can cover several boundaries, and next_boundary is
        # re-derived per split for a custom plan's varying sizes.
        while step.elapsed_s >= next_boundary and sizing.size_of(builder.index) > 0:
            fraction = (next_boundary - step.prev_elapsed_s) / span_s if span_s > 0 else 1.0
            fraction = min(max(fraction, 0.0), 1.0)
            lat, lon = _interpolate_latlon(step, fraction)
            crossing_distance_m = prev_cum_distance + fraction * step.distance_m
            builder.add_gap(step, crossing_distance_m, gap_factor)
            close(crossing_distance_m, lat, lon, step.point.ele)
        builder.add_gap(step, step.cum_distance_m, gap_factor)

    if steps:
        last = steps[-1]
        while elapsed_total_s >= next_boundary and sizing.size_of(builder.index) > 0:
            close(last.cum_distance_m, last.point.lat, last.point.lon, last.point.ele)

    return splits


def _interpolate_latlon(step: _Step, fraction: float) -> tuple[float, float]:
    """Position at `fraction` of the way through `step`, linearly interpolated
    between its two endpoints — consecutive GPS fixes are close enough
    together that straight-line interpolation is indistinguishable from the
    great-circle path (same precision tradeoff as the crossing-time
    interpolation these boundary points share a fraction with)."""
    lat = step.prev_point.lat + fraction * (step.point.lat - step.prev_point.lat)
    # Take the short way round the antimeridian: a step from lon 179.99 to
    # -179.99 is ~2km, not ~40000km the wrong way. Distances elsewhere are
    # already wrap-safe (haversine works on sin(d_lon/2)), so without this
    # only the marker position would be wrong.
    delta_lon = (step.point.lon - step.prev_point.lon + 540) % 360 - 180
    lon = (step.prev_point.lon + fraction * delta_lon + 540) % 360 - 180
    return lat, lon


def _elevation_delta(prev_ele: float | None, curr_ele: float | None) -> float:
    if prev_ele is None or curr_ele is None:
        return 0.0
    return curr_ele - prev_ele


def _elevation_stats(smoothed: list[float | None]) -> dict[str, float | None]:
    values = [e for e in smoothed if e is not None]
    if not values:
        return {"gain_m": None, "loss_m": None, "min_m": None, "max_m": None}

    gain = 0.0
    loss = 0.0
    for prev, curr in itertools.pairwise(values):
        delta = curr - prev
        if delta > 0:
            gain += delta
        else:
            loss += -delta
    return {"gain_m": gain, "loss_m": loss, "min_m": min(values), "max_m": max(values)}


def best_effort_distances(activity_type: str) -> tuple[float, ...]:
    """The best-effort distances analysed for this activity type; an unknown
    type gets running's."""
    return BEST_EFFORT_DISTANCES_METERS_BY_ACTIVITY_TYPE.get(
        activity_type, _FOOT_BEST_EFFORT_DISTANCES_METERS
    )


def _best_efforts(steps: list[_Step], distances: tuple[float, ...]) -> list[dict[str, object]]:
    """Fastest window for each target distance, via a two-pointer sweep over
    cumulative distance/time (steps are monotonically increasing in both).

    A window is accepted the moment its distance reaches or passes `target`
    at a step boundary — steps[start] is then trimmed back to the exact
    fractional point where the window's distance equals `target` exactly,
    the same interpolation approach _compute_distance_splits already uses
    for split boundaries (issue #50: previously this used the window's raw
    overshot time, which both overstated duration_seconds and — since
    avg_speed_mps divided the clean nominal target by that overshot time —
    understated pace)."""
    if not steps:
        return []

    total_distance = steps[-1].cum_distance_m
    results: list[dict[str, object]] = []
    # cum_distance_m/cum_time_s *before* step i is the previous step's
    # cumulative total, or 0 for the first step.
    prev_cum_distance = [0.0] + [s.cum_distance_m for s in steps[:-1]]
    prev_cum_time = [0.0] + [s.cum_time_s for s in steps[:-1]]

    for target in distances:
        if target > total_distance:
            continue

        best_duration: float | None = None
        start = 0

        for end in range(len(steps)):
            while (
                start < end and steps[end].cum_distance_m - prev_cum_distance[start + 1] >= target
            ):
                start += 1
            window_distance = steps[end].cum_distance_m - prev_cum_distance[start]
            if window_distance < target:
                continue

            # steps[start] is the earliest step the window still needs — its
            # own distance/time are trimmed to the fraction that brings the
            # window down to exactly `target`, mirroring
            # _compute_distance_splits's overshoot/fraction interpolation.
            leading_step = steps[start]
            overshoot = window_distance - target
            if leading_step.distance_m > 0:
                fraction_excluded = overshoot / leading_step.distance_m
                trimmed_time = leading_step.dt_s * fraction_excluded
            else:
                # A zero-distance (non-moving) leading step contributes no
                # overshoot to trim — the boundary falls exactly at its end.
                trimmed_time = 0.0
            window_time = (steps[end].cum_time_s - prev_cum_time[start]) - trimmed_time
            if window_time <= 0:
                continue
            if best_duration is None or window_time < best_duration:
                best_duration = window_time

        if best_duration is not None:
            results.append(
                {
                    "distance_meters": target,
                    "duration_seconds": best_duration,
                    "avg_speed_mps": target / best_duration,
                }
            )

    return results


def _windowed_speeds(steps: list[_Step], first_point: Point) -> list[float | None]:
    """Speed at each step, smoothed the same way mobile MetricsEngine smooths
    its live current-speed reading (see _SPEED_WINDOW_SECONDS): displacement
    over the last ~3s of *wall-clock* time, not the single-step instant
    speed. Windowed on each point's own timestamp, not cum_time_s — that's
    moving-gated (issue #50) and freezes during a non-moving stretch, which
    would otherwise pin the window's start to a stale pre-stop point and
    badly understate speed for several samples once motion resumes. Returns
    one value per step (same length/order as `steps`), None where fewer than
    2 points fall in the window (only possible for the very first step)."""
    if not steps:
        return []

    result: list[float | None] = []
    start = 0  # index into steps of the oldest step still inside the window
    for end in range(len(steps)):
        while (
            start < end
            and (steps[end].point.time - steps[start].point.time).total_seconds()
            > _SPEED_WINDOW_SECONDS
        ):
            start += 1
        window_start_point = first_point if start == 0 else steps[start - 1].point
        result.append(speed_mps_between(window_start_point, steps[end].point))
    return result


def _series(
    steps: list[_Step],
    smoothed: list[float | None],
    windowed_speeds: list[float | None],
    first_point: Point,
    include_hr: bool = False,
    include_cadence: bool = False,
) -> list[dict[str, object]]:
    """t_s is on the elapsed timeline (_ElapsedClock, issue #161) — the same
    clock as elapsed_seconds and the split boundaries' t_s, so the chart's
    split markers land where the splits table says. Pauses are left out, so
    the chart doesn't stretch across them; standing still without pausing
    shows, as it does in the splits. `include_hr` adds hr_bpm to every
    sample (issue #244): the mean reading over the steps that sample stands
    for, so downsampling a long activity doesn't just pick every Nth beat.
    `include_cadence` adds cad the same way (issue #253)."""
    if not steps:
        return []

    n = len(steps)
    # Reserve room for the leading t=0 anchor and a possible trailing
    # closing sample, so the total never exceeds _SERIES_MAX_SAMPLES.
    budget = max(1, _SERIES_MAX_SAMPLES - 2)
    stride = max(1, -(-n // budget))  # ceil division
    samples: list[dict[str, object]] = [
        {
            "t_s": steps[0].prev_elapsed_s,
            "dist_m": 0.0,
            "speed_mps": None,
            "ele_m": first_point.ele,
        }
    ]
    if include_hr:
        samples[0]["hr_bpm"] = first_point.hr_bpm
    if include_cadence:
        samples[0]["cad"] = first_point.cadence
    for i in range(0, n, stride):
        step = steps[i]
        sample: dict[str, object] = {
            "t_s": step.elapsed_s,
            "dist_m": step.cum_distance_m,
            "speed_mps": windowed_speeds[i],
            "ele_m": smoothed[i + 1] if i + 1 < len(smoothed) else step.point.ele,
        }
        if include_hr:
            readings = [s.point.hr_bpm for s in steps[i : i + stride] if s.point.hr_bpm is not None]
            sample["hr_bpm"] = sum(readings) / len(readings) if readings else None
        if include_cadence:
            cadences = [
                s.point.cadence for s in steps[i : i + stride] if s.point.cadence is not None
            ]
            sample["cad"] = sum(cadences) / len(cadences) if cadences else None
        samples.append(sample)
    if samples[-1]["t_s"] != steps[-1].elapsed_s:
        last_index = len(steps) - 1
        last = steps[last_index]
        closing: dict[str, object] = {
            "t_s": last.elapsed_s,
            "dist_m": last.cum_distance_m,
            "speed_mps": windowed_speeds[last_index],
            "ele_m": smoothed[-1] if smoothed else last.point.ele,
        }
        if include_hr:
            closing["hr_bpm"] = last.point.hr_bpm
        if include_cadence:
            closing["cad"] = last.point.cadence
        samples.append(closing)
    return samples


def _heart_rate(steps: list[_Step], points: list[Point]) -> dict[str, object] | None:
    """Activity heart rate (issue #244): average time-weighted like the
    splits' (_HrAverage), max the highest single reading. None when no point
    has one. A track too short to weigh anything (one fix, or every step
    dropped) falls back to the plain mean of its readings. Issue #245 adds
    peak_bpm (_peak_hr) and seconds_by_bpm (_seconds_by_bpm)."""
    readings = [p.hr_bpm for p in points if p.hr_bpm is not None]
    if not readings:
        return None
    average = _HrAverage()
    for step in steps:
        average.add_step(step)
    avg = average.value
    return {
        "avg_bpm": avg if avg is not None else sum(readings) / len(readings),
        "max_bpm": max(readings),
        "peak_bpm": _peak_hr(points),
        "seconds_by_bpm": _seconds_by_bpm(steps),
    }


def _cadence(steps: list[_Step], points: list[Point]) -> dict[str, object] | None:
    """Activity cadence (issue #253), in Garmin's unit (see Point.cadence).
    avg_cad is time-weighted on the elapsed clock like heart rate, over the
    steps with a non-zero reading at either end: zeros (coasting, standing)
    are left out, as Garmin and Strava do, so a ride's freewheeling doesn't
    drag its pedalling cadence down. A track too short to weigh falls back
    to the plain mean of its non-zero readings. max_cad is the highest
    cadence held for a while (_peak_held over the non-zero readings, like
    peak_bpm), so one misread fix (a phone's step count doubled by a GPS
    speed blip) can't set it; the highest single reading when the track is
    too sparse for that. None when no point has cadence, or every reading
    is 0."""
    moving = [p.cadence for p in points if p.cadence is not None and p.cadence > 0]
    if not moving:
        return None
    weighted_sum = 0.0
    weight_s = 0.0
    for step in steps:
        readings = [
            c for c in (step.prev_point.cadence, step.point.cadence) if c is not None and c > 0
        ]
        span_s = step.elapsed_s - step.prev_elapsed_s
        if readings and span_s > 0:
            weighted_sum += sum(readings) / len(readings) * span_s
            weight_s += span_s
    return {
        "avg_cad": weighted_sum / weight_s if weight_s > 0 else sum(moving) / len(moving),
        "max_cad": _peak_held(
            [(p.time, p.cadence) for p in points if p.cadence is not None and p.cadence > 0]
        )
        or max(moving),
    }


# _peak_held's window, and how many readings it needs to count: a median of
# at least three ignores a single spike.
_PEAK_WINDOW_S = 10.0
_PEAK_MIN_READINGS = 3


def _peak_hr(points: list[Point]) -> float | None:
    """The highest heart rate held for a while (issue #245): the maximum, over
    every point, of the median reading in the 10 s up to and including it.
    A strap's brief spike (poor contact, static) is under half the window,
    so it never reaches the median, unlike max_bpm. None when no window has
    enough readings (a very sparsely recorded track). Feeds the default max
    HR, the highest of these over the past year."""
    return _peak_held([(p.time, p.hr_bpm) for p in points if p.hr_bpm is not None])


def _peak_held(timed: list[tuple[datetime, float]]) -> float | None:
    """The maximum, over every reading, of the median reading in the
    _PEAK_WINDOW_S up to and including it; None when no window holds
    _PEAK_MIN_READINGS. [timed] is (time, reading) in time order."""
    peak: float | None = None
    start = 0
    for end, (t_end, _) in enumerate(timed):
        while (t_end - timed[start][0]).total_seconds() > _PEAK_WINDOW_S:
            start += 1
        window = sorted(hr for _, hr in timed[start : end + 1])
        if len(window) < _PEAK_MIN_READINGS:
            continue
        mid = len(window) // 2
        median = window[mid] if len(window) % 2 else (window[mid - 1] + window[mid]) / 2
        if peak is None or median > peak:
            peak = median
    return peak


def _seconds_by_bpm(steps: list[_Step]) -> list[list[float]]:
    """Time at each whole bpm (issue #245), [[bpm, seconds], ...] in bpm
    order: each step's heart rate (the mean of its ends' readings, as in
    _HrAverage) rounded to the nearest bpm, for its span on the elapsed
    timeline. Kept rather than zone totals so zones can be worked out for any
    max HR, edited zone bands included."""
    totals: dict[int, float] = {}
    for step in steps:
        readings = [hr for hr in (step.prev_point.hr_bpm, step.point.hr_bpm) if hr is not None]
        span_s = step.elapsed_s - step.prev_elapsed_s
        if readings and span_s > 0:
            bpm = round(sum(readings) / len(readings))
            totals[bpm] = totals.get(bpm, 0.0) + span_s
    return [[bpm, round(seconds, 1)] for bpm, seconds in sorted(totals.items())]


def _fill_sparse_readings(points: list[Point]) -> list[Point]:
    """Fills a missing ele or hr_bpm by linear interpolation in time
    between the nearest readings before and after it in the same segment,
    when those are at most _MAX_INTERPOLATION_GAP_S apart (see there). Never
    extrapolates past the first or last reading, so max HR and overall gain
    and loss are unchanged. A track with every reading present is returned
    as it was."""
    filled = {"ele": [p.ele for p in points], "hr_bpm": [p.hr_bpm for p in points]}
    changed = False
    for attr, values in filled.items():
        known = [i for i, v in enumerate(values) if v is not None]
        for a, b in itertools.pairwise(known):
            if b - a < 2:
                continue
            t_a, t_b = points[a].time, points[b].time
            span_s = (t_b - t_a).total_seconds()
            if span_s <= 0 or span_s > _MAX_INTERPOLATION_GAP_S:
                continue
            v_a, v_b = values[a], values[b]
            if v_a is None or v_b is None:  # can't happen: both are known indexes
                continue
            for i in range(a + 1, b):
                fraction = (points[i].time - t_a).total_seconds() / span_s
                values[i] = v_a + fraction * (v_b - v_a)
                changed = True
        filled[attr] = values
    if not changed:
        return points
    return [
        replace(p, ele=ele, hr_bpm=hr)
        for p, ele, hr in zip(points, filled["ele"], filled["hr_bpm"], strict=True)
    ]


# Heart rate split targets (issue #249, docs/HR-SPLIT-TARGETS-PLAN.md). D4: a
# split is on target when at least this share of its judged time was in
# range. D6: a bound of the target that tightened isn't judged for this long
# after the target changes (heart rate lags a change of effort), or for this
# share of a shorter time split, measured on the elapsed clock as on the
# phone (issue #320). D8: under this much judged time, or a third of a
# shorter split, the split has no verdict ("no data"). The first three are
# the phone's (hrTargetGrace, hrTargetGraceMaxSplitShare, and the 80% its
# replay tool reports against); keep them in step.
_HR_TARGET_ON_SHARE = 0.8
_HR_TARGET_GRACE_S = 60.0
_HR_TARGET_GRACE_MAX_SPLIT_SHARE = 0.5
_HR_TARGET_MIN_JUDGED_S = 30.0
_HR_TARGET_MIN_JUDGED_SPLIT_SHARE = 1 / 3


def _step_hr_medians(steps: list[_Step], points: list[Point]) -> list[float | None]:
    """The heart rate each step is judged on (D5, D8): the median of the
    readings in the _PEAK_WINDOW_S up to the step's end, as the phone judges
    live and as _peak_hr filters. None when the step's end has no reading
    (the strap dropped for longer than _fill_sparse_readings bridges) or the
    window has fewer than _PEAK_MIN_READINGS."""
    timed = [(p.time, p.hr_bpm) for p in points if p.hr_bpm is not None]
    times = [t for t, _ in timed]
    medians: list[float | None] = []
    for step in steps:
        end = step.point.time
        if step.point.hr_bpm is None:
            medians.append(None)
            continue
        lo = bisect.bisect_left(times, end - timedelta(seconds=_PEAK_WINDOW_S))
        hi = bisect.bisect_right(times, end)
        window = sorted(hr for _, hr in timed[lo:hi])
        if len(window) < _PEAK_MIN_READINGS:
            medians.append(None)
            continue
        mid = len(window) // 2
        medians.append(window[mid] if len(window) % 2 else (window[mid - 1] + window[mid]) / 2)
    return medians


def _hr_target_split_seconds(
    split_type: str, split_value: int, split_plan: SplitPlanData, index: int
) -> float | None:
    """The planned length of a time split in seconds (mirrors the phone's
    CurrentSplitInfo.size), or None for a distance split."""
    if _split_boundary_meters(split_type, split_value) is not None:
        return None
    if index <= len(split_plan.custom_splits):
        return split_plan.custom_splits[index - 1][0]
    return split_value * 60.0


def _judge_hr_targets(
    splits: list[dict[str, object]],
    steps: list[_Step],
    points: list[Point],
    split_plan: SplitPlanData | None,
    split_type: str = _DEFAULT_SPLIT_TYPE,
    split_value: int = _DEFAULT_SPLIT_VALUE,
) -> None:
    """Adds hr_target, hr_seconds_judged, hr_seconds_in_range and hr_verdict
    to every split with a heart rate target (ANALYSIS_VERSION 23; the grace
    below is from 24). Each step
    counts for its span on the elapsed timeline that falls inside the split,
    if it has a heart rate (D8), unless the D6 grace holds it back.

    A split whose target is the same as the one before carries on being
    judged across the boundary. Any other change, a split without a target
    in between included, and Start, starts a grace that, as on the phone's
    LiveHrVerdictTracker (issue #320):
    - applies only to a bound that tightened (a lower max holds back time
      above it, a higher min time below it), and to both at Start or after
      a split with no target;
    - ends for a bound once the heart rate is inside it;
    - lasts _HR_TARGET_GRACE_S, or half a shorter time split."""
    if split_plan is None or not split_plan.hr_targets:
        return
    medians = _step_hr_medians(steps, points)
    previous_target: HrTargetData | None = None
    grace_end_s = 0.0
    max_in_grace = min_in_grace = False
    split_start_s = 0.0
    first_step = 0  # steps before this one end before the current split
    for split in splits:
        boundary = split["boundary"]
        split_end_s = float(boundary["t_s"]) if isinstance(boundary, dict) else split_start_s
        index = split["index"]
        target = split_plan.hr_target_of(index) if isinstance(index, int) else None
        planned_s = (
            _hr_target_split_seconds(split_type, split_value, split_plan, index)
            if isinstance(index, int)
            else None
        )
        if target != previous_target:
            grace_s = _HR_TARGET_GRACE_S
            if planned_s is not None:
                grace_s = min(grace_s, planned_s * _HR_TARGET_GRACE_MAX_SPLIT_SHARE)
            grace_end_s = split_start_s + grace_s
            prev_max = previous_target.max_bpm if previous_target else None
            prev_min = previous_target.min_bpm if previous_target else None
            max_in_grace = (
                target is not None
                and target.max_bpm is not None
                and (prev_max is None or target.max_bpm < prev_max)
            )
            min_in_grace = (
                target is not None
                and target.min_bpm is not None
                and (prev_min is None or target.min_bpm > prev_min)
            )
            previous_target = target
        while first_step < len(steps) and steps[first_step].elapsed_s <= split_start_s:
            first_step += 1
        if target is not None:
            judged = above = below = 0.0
            for i in range(first_step, len(steps)):
                step, median = steps[i], medians[i]
                if step.prev_elapsed_s >= split_end_s:
                    break
                if median is None:
                    continue
                seg_start = max(step.prev_elapsed_s, split_start_s)
                seg_end = min(step.elapsed_s, split_end_s)
                if seg_end <= seg_start:
                    continue
                is_above = target.max_bpm is not None and median > target.max_bpm
                is_below = target.min_bpm is not None and median < target.min_bpm
                if step.elapsed_s < grace_end_s:
                    # Heart rate has caught up with a tightened bound.
                    if not is_above:
                        max_in_grace = False
                    if not is_below:
                        min_in_grace = False
                held_back = (is_above and max_in_grace) or (is_below and min_in_grace)
                overlap = seg_end - seg_start
                if held_back:
                    # Only the part of the step after the grace counts.
                    overlap = seg_end - max(seg_start, grace_end_s)
                    if overlap <= 0:
                        continue
                judged += overlap
                if is_above:
                    above += overlap
                elif is_below:
                    below += overlap
            in_range = judged - above - below
            min_judged_s = _HR_TARGET_MIN_JUDGED_S
            if planned_s is not None:
                min_judged_s = min(min_judged_s, planned_s * _HR_TARGET_MIN_JUDGED_SPLIT_SHARE)
            verdict: str | None = None
            if judged >= min_judged_s:
                if in_range >= _HR_TARGET_ON_SHARE * judged:
                    verdict = "on_target"
                else:
                    verdict = "too_high" if above >= below else "too_low"
            split["hr_target"] = {
                "min_bpm": target.min_bpm,
                "max_bpm": target.max_bpm,
                "zone": target.zone,
                "zone_bound": target.zone_bound,
            }
            split["hr_seconds_judged"] = round(judged, 1)
            split["hr_seconds_in_range"] = round(in_range, 1)
            split["hr_verdict"] = verdict
        split_start_s = split_end_s


def judges_on_gap(split_plan: SplitPlanData | None, gap_factors: list[float] | None) -> bool:
    """Whether the splits' verdicts are judged on grade adjusted pace
    (issue #254): the plan asks for it and this activity has GAP. A plan
    that asks on a ride or a track without altitude is judged on actual
    pace, since there's nothing else to judge it on."""
    return split_plan is not None and split_plan.targets_on_gap and gap_factors is not None


def _continuous_elevations(steps: list[_Step], first_point: Point) -> list[float | None]:
    """The elevation at the start and at each step's end, with any change
    *between* steps taken out: across a pause (a new track segment) or a
    dropped implausible step, the runner covered no credited distance, so a
    height change there (stairs, a lift, a bad fix) isn't a gradient. Left
    in, it would land within a few metres and read as a steep climb."""
    elevations: list[float | None] = [first_point.ele]
    offset = 0.0
    prev_end = first_point
    for step in steps:
        if (
            step.prev_point is not prev_end
            and step.prev_point.ele is not None
            and prev_end.ele is not None
        ):
            offset += step.prev_point.ele - prev_end.ele
        elevations.append(None if step.point.ele is None else step.point.ele - offset)
        prev_end = step.point
    return elevations


def _gap_factors(steps: list[_Step], first_point: Point, activity_type: str) -> list[float] | None:
    """Each step's grade-adjusted cost factor (issue #254, app/analysis/gap.py),
    from the gradient around the step's midpoint on the same elevation
    profile the splits use. None, meaning no GAP for this activity, for
    anything but running and walking, or a track without enough altitude."""
    if activity_type not in GAP_ACTIVITY_TYPES or not steps:
        return None
    profile = ElevationByDistance(
        [0.0] + [s.cum_distance_m for s in steps], _continuous_elevations(steps, first_point)
    )
    if not profile:
        return None
    return [cost_factor(profile.gradient_at(s.cum_distance_m - s.distance_m / 2)) for s in steps]


def _bounds(segments: list[list[Point]]) -> dict[str, float] | None:
    lats = [p.lat for points in segments for p in points]
    lons = [p.lon for points in segments for p in points]
    if not lats:
        return None
    return {
        "min_lat": min(lats),
        "max_lat": max(lats),
        "min_lon": min(lons),
        "max_lon": max(lons),
    }


@dataclass
class AnalyzerV1:
    version: int = field(default=ANALYSIS_VERSION, init=False)

    def analyze(
        self,
        track: Track,
        split_type: str = _DEFAULT_SPLIT_TYPE,
        split_value: int = _DEFAULT_SPLIT_VALUE,
        activity_type: str = "running",
        split_plan: SplitPlanData | None = None,
        terrain: TerrainCorrection | None = None,
    ) -> AnalysisResult:
        """`terrain` is what app.terrain.terrain_correct did to `track` before
        it got here (issue #5), recorded as elevation.terrain for the web page
        and for the next re-analysis to reuse."""
        all_points = [p for segment in track.segments for p in segment.points]
        if not all_points:
            raise ValueError("Track has no points")

        # Drop poor-accuracy points (e.g. a stale fix before GPS locks) per
        # segment, before anything else derives start/end/bounds/steps from
        # them — issue #83. Never let this empty out a segment that had real
        # points; if filtering would remove everything in a segment, keep its
        # original points instead (the implied-speed jump check in
        # _build_steps is still there as a second line of defense).
        filtered_segments = [
            _fill_sparse_readings(drop_inaccurate_points(segment.points) or segment.points)
            for segment in track.segments
        ]
        all_points = [p for points in filtered_segments for p in points]

        if is_phone_gps_track(track.creator):
            # Gain/loss from the raw altitude through the live-matching
            # filter; everything downstream (steps, splits, series, min/max)
            # then sees the zero-lag smoothed profile in place of raw <ele>.
            gain_m, loss_m = gain_and_loss(filtered_segments)
            filtered_segments = [smooth_profile(points) for points in filtered_segments]
            all_points = [p for points in filtered_segments for p in points]
            smoothed = [p.ele for p in all_points]
            elevation: dict[str, object] = dict(_elevation_stats(smoothed))
            if elevation["gain_m"] is not None:
                elevation["gain_m"], elevation["loss_m"] = gain_m, loss_m
        else:
            smoothed = _smoothed_elevations(all_points)
            elevation = dict(_elevation_stats(smoothed))

        if terrain is not None:
            elevation["terrain"] = terrain

        max_implied_speed_mps = _MAX_IMPLIED_SPEED_MPS_BY_ACTIVITY_TYPE.get(
            activity_type, _DEFAULT_MAX_IMPLIED_SPEED_MPS
        )
        clock = _ElapsedClock.for_track(track.clock_spans, filtered_segments)
        steps = _build_steps(filtered_segments, max_implied_speed_mps, clock)
        windowed_speeds = _windowed_speeds(steps, all_points[0])

        total_distance_m = steps[-1].cum_distance_m if steps else 0.0
        elapsed_s = clock.total_s
        # cum_time_s is already moving-gated (_build_steps zeroes a
        # non-moving step's own contribution), so the running total on the
        # last step *is* moving_s — same gate now decides both this and
        # total_distance_m above, closing the old numerator/denominator
        # mismatch (issue #50).
        moving_s = steps[-1].cum_time_s if steps else 0.0
        avg_moving_speed_mps = total_distance_m / moving_s if moving_s > 0 else None
        heart_rate = _heart_rate(steps, all_points)
        has_hr = heart_rate is not None
        gap_factors = _gap_factors(steps, all_points[0], activity_type)
        cadence = _cadence(steps, all_points)
        splits = _compute_splits(
            steps,
            all_points[0],
            split_type,
            split_value,
            split_plan,
            elapsed_s,
            has_hr,
            gap_factors,
        )
        _judge_hr_targets(splits, steps, all_points, split_plan, split_type, split_value)

        result: AnalysisResult = {
            "analysis_version": ANALYSIS_VERSION,
            "distance_meters": total_distance_m,
            "elapsed_seconds": elapsed_s,
            "moving_seconds": moving_s,
            "avg_moving_speed_mps": avg_moving_speed_mps,
            "elevation": elevation,
            "split_type": split_type,
            "split_value": split_value,
            "split_targets_as": split_plan.targets_as if split_plan else None,
            "splits": splits,
            "best_efforts": _best_efforts(steps, best_effort_distances(activity_type)),
            "series": _series(
                steps, smoothed, windowed_speeds, all_points[0], has_hr, cadence is not None
            ),
            "bounds": _bounds(filtered_segments),
            "start": {"lat": all_points[0].lat, "lon": all_points[0].lon},
            "end": {"lat": all_points[-1].lat, "lon": all_points[-1].lon},
            "point_count": track.point_count,
            "segment_count": len(track.segments),
        }
        if heart_rate is not None:
            result["heart_rate"] = heart_rate
        if gap_factors is not None:
            # Moving distance only, like avg_moving_speed_mps: a stationary
            # step credits no distance, so it adds nothing here either.
            gap_distance_m = sum(s.distance_m * f for s, f in zip(steps, gap_factors, strict=True))
            result["avg_moving_gap_speed_mps"] = gap_distance_m / moving_s if moving_s > 0 else None
        if judges_on_gap(split_plan, gap_factors):
            result["split_targets_on_gap"] = True
        if cadence is not None:
            result["cadence"] = cadence
        if any(p.wheel_distance_m is not None for p in all_points):
            result["wheel_sensor"] = True
        return result
