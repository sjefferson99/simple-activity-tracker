"""Display formatting for templates — mirrors mobile/lib/core/units so the
web UI shows the same km/h-and-min/km convention as the app (see CLAUDE.md
"Conventions")."""

from collections.abc import Mapping

from app.paces import is_core_pace, pace_label


def format_kmh(speed_mps: float | None) -> str:
    if speed_mps is None:
        return "—"
    return f"{speed_mps * 3.6:.1f} km/h"


def format_bpm(bpm: float | None) -> str:
    """A heart rate (issue #244), rounded to a whole beat: "142 bpm"."""
    if bpm is None:
        return "—"
    return f"{bpm:.0f} bpm"


def format_hr_target(target: object) -> str:
    """A split's heart rate target (issue #249), from analysis.result's
    hr_target, as the app's hrTargetLabel shows it: "Z2 (130-150)",
    "Z5 (170+)", "≤ Z4 (161)", "≥ Z2 (108)" for a zone, "130-148 bpm",
    "≤ 162 bpm", "≥ 120 bpm" for a range, with an en dash in the range.
    A run plan's zone target (issue #308: `bound` rather than `zone_bound`,
    and no bpm) is just "Z2", "≤ Z4". "—" for anything else."""
    if not isinstance(target, Mapping):
        return "—"
    lo, hi = target.get("min_bpm"), target.get("max_bpm")
    lo = lo if isinstance(lo, int) and not isinstance(lo, bool) else None
    hi = hi if isinstance(hi, int) and not isinstance(hi, bool) else None
    zone = target.get("zone")
    zone = zone if isinstance(zone, int) and not isinstance(zone, bool) else None
    if lo is not None and hi is not None:
        bpm = f"{lo}\u2013{hi}"
    elif lo is not None or hi is not None:
        bpm = str(lo if lo is not None else hi)
    elif zone is None:
        return "—"
    else:
        bpm = ""
    if zone is not None:
        bound = target.get("zone_bound", target.get("bound"))
        name = {"at_most": "≤ ", "at_least": "≥ "}.get(str(bound), "") + f"Z{zone}"
        if not bpm:
            return name
        # Zone 5 is open-ended.
        open_end = "+" if bound == "in" and hi is None else ""
        return f"{name} ({bpm}{open_end})"
    if lo is not None and hi is not None:
        return f"{bpm} bpm"
    return f"{'≤' if hi is not None else '≥'} {bpm} bpm"


def format_cadence(cad: float | None, activity_type: str) -> str:
    """A cadence (issue #253) as Strava shows it: "88 rpm" for a ride, and
    steps per minute on foot, which is twice the stored one-foot value:
    "172 spm"."""
    if cad is None:
        return "—"
    if activity_type == "cycling":
        return f"{cad:.0f} rpm"
    return f"{cad * 2:.0f} spm"


def format_distance_km(meters: float | None) -> str:
    if meters is None:
        return "—"
    return f"{meters / 1000:.2f} km"


_NAMED_EFFORT_DISTANCES = {1609.344: "1 mile", 21097.5: "Half marathon", 42195.0: "Marathon"}


def format_effort_distance(meters: float | None) -> str:
    """A best-effort distance by name (issue #190): "400 m", "5 km",
    "1 mile", "Half marathon"."""
    if meters is None:
        return "—"
    for named, label in _NAMED_EFFORT_DISTANCES.items():
        if abs(meters - named) < 0.5:
            return label
    if meters < 1000:
        return f"{meters:.0f} m"
    return f"{meters / 1000:g} km"


def format_rank(rank: int | None) -> str:
    """A "PR / 2nd / 3rd best" badge label, or "" outside the top three."""
    return {1: "PR", 2: "2nd best", 3: "3rd best"}.get(rank or 0, "")


def format_duration(seconds: float | None) -> str:
    if seconds is None or seconds < 0:
        return "—"
    total = round(seconds)
    hours, remainder = divmod(total, 3600)
    minutes, secs = divmod(remainder, 60)
    if hours:
        return f"{hours}:{minutes:02d}:{secs:02d}"
    return f"{minutes}:{secs:02d}"


def split_display_seconds(splits: list[dict[str, object]]) -> list[int | None]:
    """Whole-second times for consecutive splits, chosen so the list adds up
    to its rounded running total (issue #161) — mirrors mobile's
    splitDisplayDurations. Rounding each split on its own could make a list
    of them add up to several seconds off the activity's Time; instead each
    running total is rounded (as format_duration rounds) and the splits are
    the differences. None for a split with no duration_seconds."""
    total = 0.0
    shown_total = 0
    result: list[int | None] = []
    for split in splits:
        seconds = split.get("duration_seconds")
        if not isinstance(seconds, int | float):
            result.append(None)
            continue
        total += seconds
        whole = round(total)
        result.append(whole - shown_total)
        shown_total = whole
    return result


def format_pace(speed_mps: float | None) -> str:
    """min/km, the app's secondary unit — see mobile/lib/core/units."""
    if speed_mps is None or speed_mps <= 0:
        return "—"
    seconds_per_km = 1000 / speed_mps
    minutes, secs = divmod(round(seconds_per_km), 60)
    return f"{minutes}:{secs:02d} /km"


def target_bound_symbol(mode: str | None, targets_as: str | None) -> str:
    """ "≤ "/"≥ " before a bounded target (issue #226), as the number shown
    reads: "no faster than" caps a speed (≤ 10.0 km/h) but floors a pace
    (≥ 6:00 /km), and "no slower than" the reverse. "" for an exact target.
    Mirrors mobile's targetBoundSymbol (domain/tracking/split_target.dart)."""
    if mode not in ("no_faster", "no_slower"):
        return ""
    caps_number = (mode == "no_faster") == (targets_as == "speed")
    return "≤ " if caps_number else "≥ "


def format_split_target(
    target_speed_mps: float | None, targets_as: str | None, mode: str | None = None
) -> str:
    """A split's target, in whichever unit the phone's Splits screen was set
    to (issue #100) — "speed" as km/h (format_kmh), anything else (including
    None, an older activity with no explicit preference) as pace, mirroring
    mobile's own pace-first default (docs/SPLIT-TARGETS-PLAN.md D4). A
    bounded target (issue #226) is prefixed with ≤/≥ (target_bound_symbol)."""
    if target_speed_mps is None:
        return "—"
    value = format_kmh(target_speed_mps) if targets_as == "speed" else format_pace(target_speed_mps)
    return target_bound_symbol(mode, targets_as) + value


# Mirrors splitVerdict's tolerance (app/analysis/v1.py's
# _SPLIT_TARGET_TOLERANCE, mobile's splitTargetTolerance) — duplicated here
# rather than imported so the on/off-target decision below uses the exact
# same ±1.3% ratio the cell's own colour class (verdict) was computed with.
# Using a separate near-zero absolute threshold (the original version of
# this function) let the two disagree: a split well inside the band
# would render green (on target) but still show a nonzero correction arrow.
_SPEED_DELTA_TOLERANCE = 0.013


_SPLIT_TYPE_LABELS = {
    "distance_km": "km",
    "distance_mi": "mi",
    "time_min": "min",
}


def format_split_plan_summary(
    plan: dict[str, object], core_paces: Mapping[str, float | None] | None = None
) -> str:
    """A one-line human summary of a saved SplitConfig's plan (issue #126),
    e.g. "Rolling, every 1 km @ 5:00 /km" or "Custom, 6 splits" — used on the
    run plans list page. Mirrors the equivalent summary mobile's home
    screen shows for the current plan (docs/SPLIT-TARGETS-PLAN.md §5.4).
    A plan judged on grade adjusted pace (issue #254) says so at the end.
    Named paces (issue #277) are listed, with "not set" for a core pace the
    user (`core_paces`) hasn't set."""
    summary = _split_plan_summary(plan, core_paces or {})
    if plan.get("targets_on_gap") is True:
        summary += " · judged on GAP"
    return summary


def _pace_text(name: str, core_paces: Mapping[str, float | None]) -> str:
    if is_core_pace(name) and core_paces.get(name) is None:
        return f"{pace_label(name)} (not set)"
    return pace_label(name)


def _split_plan_summary(plan: dict[str, object], core_paces: Mapping[str, float | None]) -> str:
    split_type = str(plan.get("split_type") or "distance_km")
    unit = _SPLIT_TYPE_LABELS.get(split_type, split_type)
    custom_splits = plan.get("custom_splits") or []
    if custom_splits:
        count = len(custom_splits) if isinstance(custom_splits, list) else 0
        summary = f"Custom, {count} split{'s' if count != 1 else ''}"
        names = plan.get("custom_target_paces")
        used: list[str] = []
        for name in names if isinstance(names, list) else []:
            if isinstance(name, str) and name not in used:
                used.append(name)
        if used:
            summary += " · " + ", ".join(_pace_text(n, core_paces) for n in used)
        return summary + _hr_targets_text(plan.get("custom_hr_targets"))

    split_value = plan.get("split_value") or 1
    rolling_target_mps_raw = plan.get("rolling_target_mps")
    targets_as = plan.get("targets_as")
    base = f"Rolling, every {split_value} {unit}"
    hr = _hr_targets_text([plan.get("rolling_hr_target")])
    rolling_pace = plan.get("rolling_target_pace")
    if isinstance(rolling_pace, str):
        return f"{base} @ {_pace_text(rolling_pace, core_paces)}{hr}"
    if rolling_target_mps_raw is None:
        return base + hr
    rolling_target_mps = (
        rolling_target_mps_raw
        if isinstance(rolling_target_mps_raw, int | float)
        else float(str(rolling_target_mps_raw))
    )
    target_str = format_split_target(
        float(rolling_target_mps),
        str(targets_as) if targets_as else None,
        str(plan.get("rolling_target_mode") or "exact"),
    )
    return f"{base} @ {target_str}{hr}"


def _hr_targets_text(targets: object) -> str:
    """ " · HR Z2, ≤ 162 bpm": a run plan's heart rate targets (issue #308),
    each different one once, in order; "" with none."""
    labels: list[str] = []
    for target in targets if isinstance(targets, list) else []:
        label = format_hr_target(target)
        if label != "—" and label not in labels:
            labels.append(label)
    return f" · HR {', '.join(labels)}" if labels else ""


def format_speed_delta(
    avg_speed_mps: float | None,
    target_speed_mps: float | None,
    targets_as: str | None,
    mode: str | None = None,
) -> str:
    """The correction the runner must make to hit target_speed_mps, mirroring
    mobile's formatSpeedDelta (mobile/lib/core/units/units.dart) and issue
    #99 D7: the arrow points the way to go, not the way they were off — too
    fast means slow down (▼), too slow means speed up (▲). Empty string when
    there's nothing to show (no target, or no avg yet). A bounded target
    (issue #226) is "on target" anywhere on its allowed side, the same as
    the analyzer's verdict."""
    if target_speed_mps is None or avg_speed_mps is None or avg_speed_mps <= 0:
        return ""
    ratio = avg_speed_mps / target_speed_mps
    too_fast = ratio > 1 + _SPEED_DELTA_TOLERANCE and mode != "no_slower"
    too_slow = ratio < 1 - _SPEED_DELTA_TOLERANCE and mode != "no_faster"
    if not too_fast and not too_slow:
        return "on target"
    # The difference is between the two numbers as shown (0.1 km/h, whole
    # seconds), so it always adds up on the page: unrounded, 7.76 against
    # 7.94 shows as 7.8 and 7.9 but "0.2 km/h slow". Off target, two values
    # can still round alike at the band's edge, so it's at least one step.
    arrow = "▼" if too_fast else "▲"
    if targets_as == "speed":
        # Rounded exactly as format_kmh shows them.
        shown_avg, shown_target = (
            float(f"{v * 3.6:.1f}") for v in (avg_speed_mps, target_speed_mps)
        )
        delta_kmh = max(abs(shown_avg - shown_target), 0.1)
        return f"{arrow} {delta_kmh:.1f} km/h {'fast' if too_fast else 'slow'}"
    # Pace: a *faster* runner has a *lower* seconds-per-km number, so "fast"
    # (too fast, slow down) corresponds to a negative pace delta.
    delta_s = abs(round(1000 / avg_speed_mps) - round(1000 / target_speed_mps))
    return f"{arrow} {max(delta_s, 1)} s/km {'fast' if too_fast else 'slow'}"
