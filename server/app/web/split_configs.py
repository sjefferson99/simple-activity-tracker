"""Web editor for saved split configs (issue #126) — an ordinary
authenticated page (no admin gating), reachable from the main nav. Talks to
the repository layer directly, not to /api/v1/split-configs internally
(established rule — see CLAUDE.md's W2 notes), but reuses SplitPlanIn for
validation so a config saved from the web gets exactly the same checks as
one saved from the phone. See docs/SPLIT-CONFIGS-PLAN.md §4.
"""

import re
from collections.abc import Mapping
from dataclasses import dataclass, field
from datetime import UTC, datetime, timedelta
from typing import Annotated

from fastapi import APIRouter, BackgroundTasks, Depends, Form, Query, Request, Response
from pydantic import ValidationError
from sqlalchemy.exc import IntegrityError
from sqlalchemy.orm import Session

from app.analysis.gpx_parser import HR_TARGET_MAX_BPM, HR_TARGET_MIN_BPM, parse_target_mode
from app.api.v1.split_configs import build_export, export_response, schedule_due_syncs
from app.auth.rate_limit import run_plan_rate_limiter
from app.deps import db_session
from app.heart_rate_settings import heart_rate_zones, zone_range_text
from app.longest_run import LONGEST_RUN_WINDOW_DAYS, LongestRunComparison, longest_activity
from app.models.split_config import SplitConfig
from app.models.user import User
from app.paces import CORE_PACES, core_paces_of, is_core_pace, run_paces_of
from app.repositories.split_configs import SqlAlchemySplitConfigRepository
from app.split_library import files as split_files
from app.split_library import library
from app.training_plans.refs import release_run_plan
from app.training_plans.service import plans_using_run_plans
from app.validation import (
    SPLIT_CONFIG_MAX_CUSTOM_SPLITS,
    SPLIT_CONFIG_NAME_MAX_LENGTH,
    ValidationFailedError,
    validate_name,
)
from app.web.deps import WebUser, require_htmx_header
from app.web.formatting import format_duration
from app.web.split_config_forms import (
    SplitConfigFormError,
    parse_distance_size_to_meters,
    parse_mm_ss,
    parse_target_to_mps,
)
from app.web.templating import templates

router = APIRouter(tags=["web"], include_in_schema=False)

_METERS_PER_MILE = 1609.344


@dataclass
class _CustomRow:
    size: str
    target: str
    # How the target is judged (issue #226): "exact", "no_faster" or
    # "no_slower". A row in a repeat block applies it to every repetition.
    mode: str = "exact"
    # Issue #277: the pace the target names (a core key or one of the run
    # plan's paces), or "" for the typed number in `target`.
    pace: str = ""
    # Issue #308: the heart rate target, as the editor's select value (see
    # _hr_code) and, for "bpm", the typed lowest/highest bpm.
    hr: str = ""
    hr_min: str = ""
    hr_max: str = ""
    # Set by _number_entries for rendering: "#3" for a single split, "a",
    # "b", … inside a repeat block, and the row's flat position in the form.
    label: str = ""
    index: int = 0


@dataclass
class _PaceRow:
    """One of the run plan's own paces in the editor (issue #277), as typed:
    the value is in the form's pace/speed units. `prev` is the name the row
    had when the form was rendered, so a rename can follow through to the
    splits that use it."""

    name: str
    value: str
    prev: str = ""


@dataclass
class _Entry:
    """One entry of a custom plan as the editor lays it out (issue #233): a
    single split, or a repeat block of rows run `repeat` times. `repeat` is
    the typed text (None for a single split), so an invalid count survives a
    re-render for Save to report."""

    rows: list[_CustomRow]
    repeat: str | None = None
    # "splits #first-#last" for a block, when every count before it parses.
    first_number: int | None = None
    last_number: int | None = None
    # Expanded splits one more row in this block adds (its repeat count).
    add_cost: int = 1

    @property
    def is_repeat(self) -> bool:
        return self.repeat is not None


@dataclass
class _PreviewRow:
    label: str
    equivalent: str


@dataclass
class _Preview:
    """What the plan being edited works out to at its targets (issue #134),
    mirroring mobile's Splits screen: a distance split's target gives a
    time, a time split's target gives a distance. A custom plan's measured
    dimension is always totalled; the derived one only when every split has
    a target, since a partial sum would understate it."""

    plan_kind: str
    derived_label: str
    per_split: str = ""
    rows: list[_PreviewRow] = field(default_factory=list)
    total_distance: str = ""
    total_time: str = ""
    untargeted: int = 0
    invalid: bool = False
    over_cap: bool = False
    # Issue #227: the plan's total distance in metres when it's known (a
    # time plan needs a target on every split), and the user's longest run
    # in the last 30 days against it. `longest_run` is None until looked up.
    total_distance_m: float | None = None
    longest_run: LongestRunComparison | None = None


_MAX_SPLITS = SPLIT_CONFIG_MAX_CUSTOM_SPLITS


def _parse_repeat(raw: str | None) -> int | None:
    """A block's repeat count, or None when it isn't a whole number >= 1."""
    try:
        count = int((raw or "").strip())
    except ValueError:
        return None
    return count if count >= 1 else None


def _row_letter(j: int) -> str:
    # Same labels as mobile's repeat block rows: a…z, then numbers.
    return chr(ord("a") + j) if j < 26 else str(j + 1)


# The heart rate target select (issue #308): "" for none, "bpm" for a typed
# range, or a zone with its bound: "z2" (in zone 2), "z4-" (at most), "z2+"
# (at least), the GPX's sat:split_hr_target_zones spelling.
_HR_BOUND_SUFFIXES = {"in": "", "at_most": "-", "at_least": "+"}
_HR_CODE = re.compile(r"z([1-5])([-+]?)")


def _hr_code(target: object) -> tuple[str, str, str]:
    """A stored heart rate target as the editor's (select value, lowest,
    highest). Anything malformed reads as no target."""
    if not isinstance(target, Mapping):
        return "", "", ""
    zone, bound = target.get("zone"), target.get("bound")
    if isinstance(zone, int) and not isinstance(zone, bool) and 1 <= zone <= 5:
        return f"z{zone}{_HR_BOUND_SUFFIXES.get(str(bound), '')}", "", ""
    lo, hi = target.get("min_bpm"), target.get("max_bpm")
    lo_text = str(lo) if isinstance(lo, int) and not isinstance(lo, bool) else ""
    hi_text = str(hi) if isinstance(hi, int) and not isinstance(hi, bool) else ""
    return ("bpm", lo_text, hi_text) if lo_text or hi_text else ("", "", "")


def _hr_target_json(code: str, lo: str, hi: str, field: str) -> dict[str, object] | None:
    """The run plan's heart rate target for an editor row, or None. A typed
    range is checked here with the app's wording (hrTargetRangeError);
    SplitPlanIn checks everything again."""
    code = code.strip()
    if not code:
        return None
    match = _HR_CODE.fullmatch(code)
    if match is not None:
        bound = {"": "in", "-": "at_most", "+": "at_least"}[match.group(2)]
        return {"zone": int(match.group(1)), "bound": bound}
    if code != "bpm":
        raise SplitConfigFormError(field, "Choose a heart rate target")
    ends: list[int | None] = []
    for text in (lo, hi):
        if not text.strip():
            ends.append(None)
            continue
        # ASCII digits only: int() would also take "1_30", "+130" or other
        # scripts' digits (as in #301's GPX parsing).
        digits = text.strip()
        if not (digits.isascii() and digits.isdigit()):
            raise SplitConfigFormError(field, "Heart rate must be a whole number of bpm")
        bpm = int(digits)
        if not HR_TARGET_MIN_BPM <= bpm <= HR_TARGET_MAX_BPM:
            raise SplitConfigFormError(
                field, f"Heart rate must be from {HR_TARGET_MIN_BPM} to {HR_TARGET_MAX_BPM} bpm"
            )
        ends.append(bpm)
    min_bpm, max_bpm = ends
    if min_bpm is None and max_bpm is None:
        raise SplitConfigFormError(field, "Give a lowest or highest heart rate")
    if min_bpm is not None and max_bpm is not None and min_bpm >= max_bpm:
        raise SplitConfigFormError(field, "The lowest heart rate must be below the highest")
    return {"min_bpm": min_bpm, "max_bpm": max_bpm}


def _hr_options(session: Session, user: object) -> list[tuple[str, list[tuple[str, str]]]]:
    """The heart rate target select's options, grouped (issue #308): each
    zone shows the user's bpm, or "(no max HR)" when there are no zones.
    "No more than Z5" and "at least Z1" exclude nothing, so aren't offered.
    The bound wording matches the phone's editor (issue #314); summaries
    keep the short "≤ Z4" form, as the phone's do."""
    zones = heart_rate_zones(session, user).zones if isinstance(user, User) else None

    def label(prefix: str, number: int, bpm: str | None) -> str:
        if zones is None:
            return f"{prefix}Z{number} (no max HR)"
        return f"{prefix}Z{number} ({bpm})"

    def text(number: int, which: str) -> str | None:
        if zones is None:
            return None
        zone = zones[number - 1]
        if which == "in":
            return zone_range_text(zone).removesuffix(" bpm")
        if which == "max":
            return str(zone.max_bpm)
        return str(zone.min_bpm)

    return [
        ("", [("", "No HR target"), ("bpm", "bpm range")]),
        ("In zone", [(f"z{n}", label("", n, text(n, "in"))) for n in range(1, 6)]),
        (
            "No more than",
            [(f"z{n}-", label("No more than ", n, text(n, "max"))) for n in range(1, 5)],
        ),
        ("At least", [(f"z{n}+", label("At least ", n, text(n, "min"))) for n in range(2, 6)]),
    ]


def _entries_from_form(
    sizes: list[str],
    targets: list[str],
    entry_kind: list[str] | None,
    entry_repeat: list[str] | None,
    entry_rows: list[str] | None,
    modes: list[str] | None = None,
    paces: list[str] | None = None,
    hrs: tuple[list[str] | None, list[str] | None, list[str] | None] = (None, None, None),
) -> list[_Entry]:
    """Rebuilds the editor's entries from the posted form. The rows arrive
    as one flat list (DOM order); entry_kind/entry_repeat/entry_rows say how
    many of them each entry takes. Anything inconsistent (or a form from
    before issue #233) falls back to one single split per row. A missing
    target mode (a form from before issue #226) is "exact", and a missing
    pace (before issue #277) is a typed number."""
    row_modes = modes or []
    row_paces = paces or []
    row_hrs, row_hr_mins, row_hr_maxes = (h or [] for h in hrs)

    def at(values: list[str], i: int) -> str:
        return values[i] if i < len(values) else ""

    rows = [
        _CustomRow(
            size=s,
            target=t,
            mode=parse_target_mode(row_modes[i] if i < len(row_modes) else None),
            pace=at(row_paces, i),
            hr=at(row_hrs, i),
            hr_min=at(row_hr_mins, i),
            hr_max=at(row_hr_maxes, i),
        )
        for i, (s, t) in enumerate(zip(sizes, targets, strict=False))
    ]
    kinds = entry_kind or []
    repeats = entry_repeat or []
    try:
        counts = [int(c) for c in entry_rows or []]
    except ValueError:
        counts = []
    if (
        not kinds
        or not (len(kinds) == len(repeats) == len(counts))
        or any(c < 1 for c in counts)
        or sum(counts) != len(rows)
    ):
        return [_Entry(rows=[r]) for r in rows]
    entries: list[_Entry] = []
    position = 0
    for kind, repeat, count in zip(kinds, repeats, counts, strict=True):
        chunk = rows[position : position + count]
        position += count
        if kind == "repeat":
            entries.append(_Entry(rows=chunk, repeat=repeat))
        else:
            entries.extend(_Entry(rows=[r]) for r in chunk)
    return entries


def _entries_from_plan(plan: dict[str, object]) -> list[_Entry]:
    """A saved plan's entries: its stored layout when it has one (issue
    #233), else one single split per custom split. Target modes (issue
    #226) are stored per expanded split; a repeat block's rows take theirs
    from its first repetition."""
    raw_modes = plan.get("custom_target_modes")
    modes = raw_modes if isinstance(raw_modes, list) else []
    raw_paces = plan.get("custom_target_paces")
    paces = raw_paces if isinstance(raw_paces, list) else []
    raw_hrs = plan.get("custom_hr_targets")
    hrs = raw_hrs if isinstance(raw_hrs, list) else []

    def row(pair: object, position: int) -> _CustomRow:
        size, target = pair[0], pair[1]  # type: ignore[index]
        pace = paces[position] if position < len(paces) else None
        hr, hr_min, hr_max = _hr_code(hrs[position] if position < len(hrs) else None)
        named = isinstance(pace, str)
        return _CustomRow(
            size=_display_size(plan, float(size)),
            # A named pace (issue #277): the number box stays empty.
            target=""
            if named
            else _display_target(plan, float(target) if target is not None else None),
            mode=parse_target_mode(modes[position] if position < len(modes) else None),
            pace=pace if isinstance(pace, str) else "",
            hr=hr,
            hr_min=hr_min,
            hr_max=hr_max,
        )

    layout = plan.get("layout")
    if isinstance(layout, list) and layout:
        entries: list[_Entry] = []
        position = 0
        for item in layout:
            if "repeat" in item:
                block_rows = [row(p, position + j) for j, p in enumerate(item["splits"])]
                entries.append(_Entry(rows=block_rows, repeat=str(item["repeat"])))
                position += len(block_rows) * int(item["repeat"])
            else:
                entries.append(_Entry(rows=[row(item["split"], position)]))
                position += 1
        return entries
    custom_splits: list[object] = plan.get("custom_splits") or []  # type: ignore[assignment]
    return [_Entry(rows=[row(pair, i)]) for i, pair in enumerate(custom_splits)]


def _number_entries(entries: list[_Entry]) -> int:
    """Labels every row for rendering and returns the expanded split count
    (an unparseable repeat count counts as 1, so the cap checks still work
    while it's being typed)."""
    total = 0
    numbering_ok = True
    index = 0
    for entry in entries:
        if entry.is_repeat:
            count = _parse_repeat(entry.repeat)
            entry.add_cost = count or 1
            size = entry.add_cost * len(entry.rows)
            if count is None:
                numbering_ok = False
            entry.first_number = total + 1 if numbering_ok else None
            entry.last_number = total + size if numbering_ok else None
            for j, r in enumerate(entry.rows):
                r.label, r.index = _row_letter(j), index
                index += 1
            total += size
        else:
            for r in entry.rows:
                r.label = f"#{total + 1}" if numbering_ok else "#?"
                r.index = index
                index += 1
                total += 1
    return total


def _flat_rows(entries: list[_Entry]) -> list[_CustomRow]:
    return [r for e in entries for r in e.rows]


def _pace_rows_from_form(
    names: list[str] | None, values: list[str] | None, prevs: list[str] | None
) -> list[_PaceRow]:
    names, values, prevs = names or [], values or [], prevs or []
    return [
        _PaceRow(
            name=name,
            value=values[i] if i < len(values) else "",
            prev=prevs[i] if i < len(prevs) else "",
        )
        for i, name in enumerate(names)
    ]


def _pace_rows_from_plan(plan: dict[str, object]) -> list[_PaceRow]:
    return [
        _PaceRow(name=name, value=_display_target(plan, mps), prev=name)
        for name, mps in run_paces_of(plan).items()
    ]


def _follow_renames(entries: list[_Entry], rolling_pace: str, pace_rows: list[_PaceRow]) -> str:
    """Points splits (and the rolling target) at a run plan pace's new name
    after it's renamed, and returns the rolling target's pace. Every row's
    `prev` then becomes its current name for the next render."""
    renames = {
        row.prev: row.name.strip()
        for row in pace_rows
        if row.prev and row.name.strip() and row.prev != row.name.strip()
    }
    for r in _flat_rows(entries):
        r.pace = renames.get(r.pace, r.pace)
    rolling_pace = renames.get(rolling_pace, rolling_pace)
    for row in pace_rows:
        row.prev = row.name.strip()
    return rolling_pace


def _pace_in_use(name: str, entries: list[_Entry], rolling_pace: str, plan_kind: str) -> bool:
    if plan_kind == "custom":
        return any(r.pace == name for r in _flat_rows(entries))
    return rolling_pace == name


def _pace_values(
    user: object, pace_rows: list[_PaceRow], *, targets_as: str, split_type: str
) -> dict[str, float | None]:
    """What each pace name the editor can offer stands for, in m/s: the
    user's core paces (None when not set) and the run plan's own paces that
    parse. Feeds the estimate panel and the target dropdowns."""
    values: dict[str, float | None] = dict(core_paces_of(user))
    for row in pace_rows:
        name = row.name.strip()
        if name and not is_core_pace(name):
            values[name] = _parse_target_or_none(
                row.value, targets_as=targets_as, split_type=split_type
            )
    return values


def _trim_decimal(value: float) -> str:
    return f"{value:.2f}".rstrip("0").rstrip(".")


def _format_preview_distance(meters: float, distance_unit: str) -> str:
    """Mirrors mobile's formatSplitSizeMeters: whole metres/feet for short
    distances, otherwise km/mi trimmed to at most 2 decimals."""
    if distance_unit == "mi":
        miles = meters / _METERS_PER_MILE
        if miles < 0.1:
            return f"{round(meters * 3.280839895)} ft"
        return f"{_trim_decimal(miles)} mi"
    # Compare the rounded value: a computed 999.9999… m (e.g. 5 min at
    # 12 km/h) should read "1 km", not "1000 m".
    if round(meters) < 1000:
        return f"{round(meters)} m"
    return f"{_trim_decimal(meters / 1000)} km"


def _format_min_sec(seconds: float) -> str:
    minutes, secs = divmod(round(seconds), 60)
    return f"{minutes}:{secs:02d}"


def _estimate(
    split_type: str, size: float, target_mps: float | None
) -> tuple[float | None, float | None]:
    """(distance_m, duration_s) for one split; the derived half is None
    without a target."""
    if split_type == "time_min":
        return (size * target_mps if target_mps else None, size)
    return (size, size / target_mps if target_mps else None)


def _format_derived(
    split_type: str, distance_unit: str, distance: float | None, duration: float | None
) -> str:
    if split_type == "time_min":
        return _format_preview_distance(distance, distance_unit) if distance is not None else ""
    return _format_min_sec(duration) if duration is not None else ""


def _build_preview(
    *,
    split_type: str,
    split_value_raw: str,
    targets_as: str,
    plan_kind: str,
    rolling_target_raw: str,
    entries: list[_Entry],
    pace_values: Mapping[str, float | None] | None = None,
    rolling_pace: str = "",
) -> _Preview:
    """Best-effort: an unparseable field just leaves its estimate blank
    rather than erroring — reporting validation errors is Save's job. One
    row per split as it will run: a repeat block is listed in full,
    numbered as if every repetition had been typed out. A target naming a
    pace (issue #277) uses `pace_values`; an unset or unknown one counts as
    no target."""
    paces = pace_values or {}
    distance_unit = "mi" if split_type == "distance_mi" else "km"
    is_time = split_type == "time_min"
    preview = _Preview(
        plan_kind=plan_kind,
        derived_label="Distance at target" if is_time else "Time at target",
    )

    def target_or_none(raw: str, field_name: str) -> float | None:
        if not raw.strip():
            return None
        return parse_target_to_mps(
            raw, field=field_name, targets_as=targets_as, distance_unit=distance_unit
        )

    if plan_kind != "custom":
        try:
            value = int(split_value_raw)
            target = (
                paces.get(rolling_pace)
                if rolling_pace
                else target_or_none(rolling_target_raw, "rolling_target")
            )
        except (ValueError, SplitConfigFormError):
            return preview
        if value <= 0 or target is None:
            return preview
        meters_per_unit = _METERS_PER_MILE if split_type == "distance_mi" else 1000.0
        size = value * 60.0 if is_time else value * meters_per_unit
        distance, duration = _estimate(split_type, size, target)
        derived = _format_derived(split_type, distance_unit, distance, duration)
        preview.per_split = f"{derived} per split"
        return preview

    total_distance = 0.0
    total_duration = 0.0
    number = 0  # the split's position in the expanded plan, as it will run
    for entry in entries:
        # Each row's estimate, worked out once: (equivalent, distance,
        # duration, targeted), or None when it doesn't parse.
        estimates: list[tuple[str, float | None, float | None, bool] | None] = []
        for r in entry.rows:
            if not r.size.strip():
                continue
            try:
                size = (
                    parse_mm_ss(r.size, field="")
                    if is_time
                    else parse_distance_size_to_meters(
                        r.size, field="", distance_unit=distance_unit
                    )
                )
                target = paces.get(r.pace) if r.pace else target_or_none(r.target, "")
            except SplitConfigFormError:
                preview.invalid = True
                estimates.append(None)
                continue
            distance, duration = _estimate(split_type, size, target)
            equivalent = _format_derived(split_type, distance_unit, distance, duration)
            estimates.append((equivalent, distance, duration, target is not None))
        times = 1
        if entry.is_repeat:
            parsed = _parse_repeat(entry.repeat)
            if parsed is None:
                # Can't expand without a count: show the rows once, no totals.
                preview.invalid = True
            elif number + parsed * len(estimates) > _MAX_SPLITS:
                # Over the cap (Save will refuse it): don't expand a huge
                # typed count, just show the rows once and say why.
                preview.invalid = preview.over_cap = True
                parsed = None
            times = parsed or 1
        # A repeat block is listed in full, one row per split it runs, as if
        # every repetition had been typed out (issue #233).
        for _ in range(times):
            for estimate in estimates:
                number += 1
                if estimate is None:
                    preview.rows.append(_PreviewRow(label=f"#{number}", equivalent=""))
                    continue
                equivalent, distance, duration, targeted = estimate
                if not targeted:
                    preview.untargeted += 1
                total_distance += distance or 0.0
                total_duration += duration or 0.0
                preview.rows.append(_PreviewRow(label=f"#{number}", equivalent=equivalent))
    if not preview.rows or preview.invalid:
        return preview
    if not is_time or preview.untargeted == 0:
        preview.total_distance = _format_preview_distance(total_distance, distance_unit)
        preview.total_distance_m = total_distance
    if is_time or preview.untargeted == 0:
        preview.total_time = format_duration(total_duration)
    return preview


def _with_longest_run(preview: _Preview, session: Session, user_id: str) -> _Preview:
    """Issue #227: the user's longest run in the last 30 days, compared with
    the plan's total distance (0 when it has none, which never warns)."""
    since = datetime.now(UTC) - timedelta(days=LONGEST_RUN_WINDOW_DAYS)
    preview.longest_run = LongestRunComparison(
        previous=longest_activity(session, user_id, "running", since=since),
        distance_m=preview.total_distance_m or 0.0,
    )
    return preview


def _attach_preview(
    context: dict[str, object], session: Session, user_id: str
) -> dict[str, object]:
    """Adds the estimate panel plus what the entry list needs to render: row
    labels, the expanded split count and the 50-split cap."""
    entries: list[_Entry] = context["custom_entries"]  # type: ignore[assignment]
    context.setdefault("pace_rows", [])
    context.setdefault("rolling_pace", "")
    pace_rows: list[_PaceRow] = context["pace_rows"]  # type: ignore[assignment]
    values = _pace_values(
        context["user"],
        pace_rows,
        targets_as=str(context["targets_as"]),
        split_type=str(context["split_type"]),
    )
    context["preview"] = _with_longest_run(
        _build_preview(
            split_type=str(context["split_type"]),
            split_value_raw=str(context["split_value"]),
            targets_as=str(context["targets_as"]),
            plan_kind=str(context["plan_kind"]),
            rolling_target_raw=str(context["rolling_target"]),
            entries=entries,
            pace_values=values,
            rolling_pace=str(context["rolling_pace"]),
        ),
        session,
        user_id,
    )
    # The target dropdown (issue #277): a typed number, the core paces, then
    # the run plan's own, each with what it stands for.
    display_plan = {"split_type": context["split_type"], "targets_as": context["targets_as"]}

    def option_label(label: str, mps: float | None) -> str:
        return f"{label} ({_display_target(display_plan, mps) if mps else 'not set'})"

    options = [("", "Number")]
    options += [(key, option_label(label, values.get(key))) for key, label in CORE_PACES]
    own_names = [r.name.strip() for r in pace_rows if r.name.strip()]
    options += [(n, option_label(n, values.get(n))) for n in own_names if not is_core_pace(n)]
    context["pace_options"] = options
    context["hr_options"] = _hr_options(session, context["user"])
    for key in ("rolling_hr", "rolling_hr_min", "rolling_hr_max"):
        context.setdefault(key, "")
    context["expanded_total"] = _number_entries(entries)
    context["has_repeats"] = any(e.is_repeat for e in entries)
    context["max_splits"] = _MAX_SPLITS
    return context


def _display_size(plan: dict[str, object], size_value: float) -> str:
    split_type = plan.get("split_type") or "distance_km"
    if split_type == "time_min":
        minutes, seconds = divmod(round(size_value), 60)
        return f"{minutes}:{seconds:02d}"
    meters_per_unit = 1609.344 if split_type == "distance_mi" else 1000.0
    return f"{size_value / meters_per_unit:g}"


def _display_target(plan: dict[str, object], target_mps: float | None) -> str:
    if target_mps is None:
        return ""
    targets_as = plan.get("targets_as") or "pace"
    if targets_as == "speed":
        return f"{round(target_mps * 3.6, 1):g}"
    split_type = plan.get("split_type") or "distance_km"
    meters_per_unit = 1609.344 if split_type == "distance_mi" else 1000.0
    total_seconds = round(meters_per_unit / target_mps)
    minutes, seconds = divmod(total_seconds, 60)
    return f"{minutes}:{seconds:02d}"


def _convert_target_text(
    raw: str, *, from_targets_as: str, from_split_type: str, to_plan: dict[str, object]
) -> str:
    """Re-expresses a typed target in the form's new pace/speed or km/mi
    setting (issue #134) — the phone keeps targets as m/s and just
    re-displays them, so the web form does the same rather than leaving
    "5:00" sitting in a field that now expects km/h. Text that doesn't parse
    under the old setting is left untouched for Save to report."""
    mps = _parse_target_or_none(raw, targets_as=from_targets_as, split_type=from_split_type)
    return raw if mps is None else _display_target(to_plan, mps)


def _parse_target_or_none(raw: str, *, targets_as: str, split_type: str) -> float | None:
    if not raw.strip():
        return None
    try:
        return parse_target_to_mps(
            raw,
            field="",
            targets_as=targets_as,
            distance_unit="mi" if split_type == "distance_mi" else "km",
        )
    except SplitConfigFormError:
        return None


def _convert_size_text(
    raw: str, *, target_mps: float | None, from_split_type: str, to_split_type: str
) -> str:
    """A custom split's size across a Minutes <-> km/mi switch (issue #134):
    converted through the split's own target so the workout stays the same
    (5:00 at 6 km/h <-> 0.5 km). Without a target (or with a size that
    doesn't parse) there's no sensible equivalent, so the size is blanked
    for the user to fill in. km <-> mi keeps the typed number unchanged —
    the owner's call, not converted."""
    from_time = from_split_type == "time_min"
    if from_time == (to_split_type == "time_min"):
        return raw
    if target_mps is None or not raw.strip():
        return ""
    try:
        if from_time:
            seconds = parse_mm_ss(raw, field="")
        else:
            meters = parse_distance_size_to_meters(
                raw,
                field="",
                distance_unit="mi" if from_split_type == "distance_mi" else "km",
            )
    except SplitConfigFormError:
        return ""
    if from_time:
        meters_per_unit = _METERS_PER_MILE if to_split_type == "distance_mi" else 1000.0
        # 3 decimals (metre-level), matching mobile's own size field — 2
        # would round a short interval to "0" and drift on a round trip.
        return f"{seconds * target_mps / meters_per_unit:.3f}".rstrip("0").rstrip(".")
    return _format_min_sec(meters / target_mps)


def _default_form_context(user: object) -> dict[str, object]:
    return {
        "user": user,
        "config_id": None,
        "name": "",
        "split_type": "distance_km",
        "split_value": "1",
        "targets_as": "pace",
        "plan_kind": "rolling",
        "rolling_target": "",
        "rolling_mode": "exact",
        # Issue #254: a new plan starts from the user's default.
        "targets_on_gap": bool(getattr(user, "split_targets_on_gap_default", False)),
        "custom_entries": [_Entry(rows=[_CustomRow(size="", target="")])],
        "pace_rows": [],
        "rolling_pace": "",
        "error": None,
        "name_conflict": None,
        "folder": "",
    }


def _form_context_from_config(config: SplitConfig, *, original: bool = False) -> dict[str, object]:
    """The editor's fields for a config: a template's effective (customised)
    name and plan, or with `original` its repo version (issue #298)."""
    plan = config.plan if original else config.effective_plan
    is_custom = bool(plan.get("custom_splits"))
    rolling_target_mps = plan.get("rolling_target_mps")
    raw_rolling_pace = plan.get("rolling_target_pace")
    rolling_pace = raw_rolling_pace if isinstance(raw_rolling_pace, str) else ""
    rolling_target = ""
    if rolling_target_mps is not None and not rolling_pace:
        rolling_target = _display_target(plan, float(rolling_target_mps))
    entries = (
        _entries_from_plan(plan) if is_custom else [_Entry(rows=[_CustomRow(size="", target="")])]
    )
    return {
        "config_id": config.id,
        "name": config.name if original else config.effective_name,
        "split_type": plan.get("split_type") or "distance_km",
        "split_value": str(plan.get("split_value") or 1),
        "targets_as": plan.get("targets_as") or "pace",
        "plan_kind": "custom" if is_custom else "rolling",
        "rolling_target": rolling_target,
        "rolling_mode": parse_target_mode(plan.get("rolling_target_mode")),
        "targets_on_gap": plan.get("targets_on_gap") is True,
        "custom_entries": entries,
        "pace_rows": _pace_rows_from_plan(plan),
        "rolling_pace": rolling_pace,
        **dict(
            zip(
                ("rolling_hr", "rolling_hr_min", "rolling_hr_max"),
                _hr_code(None if is_custom else plan.get("rolling_hr_target")),
                strict=True,
            )
        ),
        "error": None,
        "name_conflict": None,
        "folder": config.folder or "",
    }


@dataclass
class _ListGroup:
    """One card on the splits page: an own folder, or one folder of a split
    repo's templates (issue #143)."""

    title: str
    configs: list[library.VisibleConfig]
    source_name: str | None = None
    description: str | None = None
    # For the group's Export link (own folders only; "" = unfiled).
    export_folder: str | None = None

    @property
    def is_template(self) -> bool:
        return self.source_name is not None


def _natural_key(text: str) -> list[object]:
    """Sorts "Week 2" before "Week 10"."""
    return [int(part) if part.isdigit() else part.casefold() for part in re.split(r"(\d+)", text)]


def _list_context(session: Session, user: object, user_id: str) -> dict[str, object]:
    visible = library.list_visible(session, user_id)
    own: dict[str | None, list[library.VisibleConfig]] = {}
    templates_by_folder: dict[tuple[str, str], list[library.VisibleConfig]] = {}
    sources = {}
    for v in visible:
        if v.source is None:
            own.setdefault(v.config.folder, []).append(v)
        else:
            sources[v.source.id] = v.source
            templates_by_folder.setdefault((v.source.id, v.config.folder or ""), []).append(v)
    groups: list[_ListGroup] = []
    if None in own:
        groups.append(_ListGroup(title="My run plans", configs=own.pop(None), export_folder=""))
    for folder in sorted(own, key=lambda f: _natural_key(f or "")):
        groups.append(_ListGroup(title=str(folder), configs=own[folder], export_folder=folder))
    folder_rows = library.folders_for(session, sources)
    source_order = sorted(sources.values(), key=lambda s: (not s.is_default, s.name.casefold()))
    for source in source_order:
        for folder_row in folder_rows[source.id]:
            configs = templates_by_folder.get((source.id, folder_row.folder))
            if configs:
                groups.append(
                    _ListGroup(
                        title=folder_row.display_name,
                        configs=configs,
                        source_name=source.name,
                        description=folder_row.description,
                    )
                )
    for group in groups:
        group.configs.sort(key=lambda v: _natural_key(v.config.effective_name))
    return {
        "user": user,
        "groups": groups,
        "core_paces": core_paces_of(user),
        # Issue #311 (§2.5): deleting a run plan leaves those training plan
        # steps with "run plan missing", so say which use it.
        "used_by": plans_using_run_plans(session, user_id),
    }


def _folder_options(session: Session, user_id: str) -> list[str]:
    return library.own_folders(session, user_id)


_NEW_FOLDER = "__new__"


def _folder_from_form(folder_choice: str | None, folder_new: str, folder: str) -> tuple[str, bool]:
    """(folder, typing a new one) from the editor's Folder dropdown: an
    existing folder, "" for none, or "New folder…" with its name typed in
    folder_new. A plain `folder` field (no dropdown posted) is taken as is."""
    if folder_choice is None:
        return folder, False
    if folder_choice == _NEW_FOLDER:
        return folder_new, True
    return folder_choice, False


def _template_context(session: Session, user_id: str, config_id: str | None) -> dict[str, object]:
    """Extra editor context for a template (issue #298): it's edited in
    place, but its folder is the repo's (T1), so the form shows that instead
    of the Folder dropdown, plus its "template" / "template, modified"
    marker. Empty for an own config or a new one."""
    if not config_id:
        return {}
    visible = library.visible_config(session, user_id, config_id)
    if visible is None or not visible.config.is_template:
        return {}
    config = visible.config
    return {
        "is_template": True,
        "template_modified": config.modified,
        "template_original_updated": config.original_updated,
        "template_original_name": config.name,
        "template_folder_name": visible.folder_name or "",
        "source_name": visible.source.name if visible.source else "",
    }


@router.get("/split-configs")
def split_configs_page(
    request: Request,
    user: WebUser,
    session: Annotated[Session, Depends(db_session)],
    background_tasks: BackgroundTasks,
) -> Response:
    """Own configs and subscribed templates, grouped by folder (issue
    #143). The very first visit syncs the default repo inline, so a new
    user sees its templates straight away; after that, stale repos re-sync
    in the background."""
    default = library.ensure_default_source(session, user.id)
    if default is not None and default.enabled and default.last_attempt_at is None:
        library.sync_source(session, default)
    schedule_due_syncs(session, user.id, background_tasks)
    context = _list_context(session, user, user.id)
    if request.headers.get("hx-request") == "true":
        return templates.TemplateResponse(request, "partials/split_config_list.html", context)
    return templates.TemplateResponse(request, "split_configs.html", context)


@router.get("/split-configs/new")
def new_split_config_page(
    request: Request, user: WebUser, session: Annotated[Session, Depends(db_session)]
) -> Response:
    context = _default_form_context(user)
    context["folder_options"] = _folder_options(session, user.id)
    return templates.TemplateResponse(
        request, "split_config_form.html", _attach_preview(context, session, user.id)
    )


@router.get("/split-configs/{config_id}/edit")
def edit_split_config_page(
    config_id: str,
    request: Request,
    user: WebUser,
    session: Annotated[Session, Depends(db_session)],
) -> Response:
    visible = library.visible_config(session, user.id, config_id)
    if visible is None:
        return Response(status_code=404)
    config = visible.config
    context = {
        "user": user,
        **_form_context_from_config(config),
        "folder_options": _folder_options(session, user.id),
        # A template (issue #298) is edited in place: Save stores a
        # customisation on top of its repo original.
        **_template_context(session, user.id, config.id),
        "template_note": config.template_note,
    }
    return templates.TemplateResponse(
        request, "split_config_form.html", _attach_preview(context, session, user.id)
    )


@router.get("/split-configs/{config_id}/duplicate")
def duplicate_split_config_page(
    config_id: str,
    request: Request,
    user: WebUser,
    session: Annotated[Session, Depends(db_session)],
    version: Annotated[str, Query(max_length=20)] = "current",
) -> Response:
    """Opens the editor as a *new* config pre-filled from an existing one
    (issue #231). Nothing is saved until Save, which goes through the normal
    create path (validation, name-collision handling), so abandoning the
    page leaves no stray copy behind.

    A template (issue #298) offers Copy original (`version=original`, its
    repo version) and Copy current (its customisation): either keeps the
    name when that's free and goes in the default folder (T8)."""
    visible = library.visible_config(session, user.id, config_id)
    if visible is None:
        return Response(status_code=404)
    config = visible.config
    original = version == "original"
    form = _form_context_from_config(config, original=original)
    taken = library.taken_names(session, user.id)
    base_name = str(form["name"])
    if config.is_template:
        name = library.copy_name(base_name, taken)
    else:
        name = library.copy_name(base_name, taken | {base_name})
    context = {
        "user": user,
        **form,
        "config_id": None,
        "name": name,
        "folder": "" if config.is_template else (config.folder or ""),
        "folder_options": _folder_options(session, user.id),
    }
    return templates.TemplateResponse(
        request, "split_config_form.html", _attach_preview(context, session, user.id)
    )


@router.post("/split-configs/custom-rows", dependencies=[Depends(require_htmx_header)])
def add_custom_row(
    request: Request,
    user: WebUser,
    session: Annotated[Session, Depends(db_session)],
    config_id: Annotated[str, Form()] = "",
    name: Annotated[str, Form()] = "",
    folder: Annotated[str, Form()] = "",
    folder_choice: Annotated[str | None, Form()] = None,
    folder_new: Annotated[str, Form()] = "",
    split_type: Annotated[str, Form()] = "distance_km",
    split_value: Annotated[str, Form()] = "1",
    targets_as: Annotated[str, Form()] = "pace",
    plan_kind: Annotated[str, Form()] = "custom",
    rolling_target: Annotated[str, Form()] = "",
    rolling_mode: Annotated[str, Form()] = "exact",
    targets_on_gap: Annotated[bool, Form()] = False,
    split_size: Annotated[list[str] | None, Form()] = None,
    split_target: Annotated[list[str] | None, Form()] = None,
    split_mode: Annotated[list[str] | None, Form()] = None,
    split_pace: Annotated[list[str] | None, Form()] = None,
    entry_kind: Annotated[list[str] | None, Form()] = None,
    entry_repeat: Annotated[list[str] | None, Form()] = None,
    entry_rows: Annotated[list[str] | None, Form()] = None,
    rolling_pace: Annotated[str, Form()] = "",
    pace_name: Annotated[list[str] | None, Form()] = None,
    pace_value: Annotated[list[str] | None, Form()] = None,
    pace_prev: Annotated[list[str] | None, Form()] = None,
    split_hr: Annotated[list[str] | None, Form()] = None,
    split_hr_min: Annotated[list[str] | None, Form()] = None,
    split_hr_max: Annotated[list[str] | None, Form()] = None,
    rolling_hr: Annotated[str, Form()] = "",
    rolling_hr_min: Annotated[str, Form()] = "",
    rolling_hr_max: Annotated[str, Form()] = "",
    remove_pace: Annotated[int | None, Form()] = None,
    remove_row: Annotated[int | None, Form()] = None,
    remove_entry: Annotated[int | None, Form()] = None,
    add_to_block: Annotated[int | None, Form()] = None,
    row_action: Annotated[str, Form()] = "refresh",
    prev_targets_as: Annotated[str, Form()] = "",
    prev_split_type: Annotated[str, Form()] = "",
) -> Response:
    """Re-renders the whole form: with one more custom-split row appended
    (row_action=add, sent only by the Add split button), one fewer
    (remove_row given), or otherwise unchanged — the Unit/Targets as/Every/
    plan-kind controls post here just to re-render for their new value, and
    must not grow the list (issue #134). The rest of the form's current
    values are carried through as hidden/regular fields on every request,
    same pattern as partials/activity_search_form.html's hidden filter
    fields. No validation here: rows are just text until Save is pressed,
    except that typed targets are converted when the pace/speed or km/mi
    setting changes (see _convert_target_text).

    Repeat blocks (issue #233): row_action=add_repeat appends a block of
    2 x [two blank rows]; add_to_block / remove_entry name an entry by its
    position, remove_row a row by its flat position. A block whose last
    row is removed goes with it. The 50-split cap applies to the expanded
    plan, so the add buttons are disabled at the cap and Save rejects a
    plan over it.

    Paces (issue #277): row_action=add_pace adds a blank run plan pace and
    remove_pace removes one, unless a split still uses it. A renamed pace
    stays selected in the splits that use it (pace_prev)."""
    chosen_folder, new_folder_mode = _folder_from_form(folder_choice, folder_new, folder)
    entries = _entries_from_form(
        split_size or [],
        split_target or [],
        entry_kind,
        entry_repeat,
        entry_rows,
        split_mode,
        split_pace,
        (split_hr, split_hr_min, split_hr_max),
    )
    pace_rows = _pace_rows_from_form(pace_name, pace_value, pace_prev)
    rolling_pace = _follow_renames(entries, rolling_pace, pace_rows)
    pace_error: str | None = None
    if remove_pace is not None and 0 <= remove_pace < len(pace_rows):
        doomed = pace_rows[remove_pace].name.strip()
        if doomed and _pace_in_use(doomed, entries, rolling_pace, plan_kind):
            pace_error = f'"{doomed}" is still used by a split. Choose another target there first.'
        else:
            pace_rows.pop(remove_pace)
    elif row_action == "add_pace":
        pace_rows.append(_PaceRow(name="", value=""))
    if remove_row is not None:
        position = 0
        for entry in entries:
            if remove_row < position + len(entry.rows):
                if remove_row >= position:
                    entry.rows.pop(remove_row - position)
                break
            position += len(entry.rows)
        entries = [e for e in entries if e.rows]
    elif remove_entry is not None and 0 <= remove_entry < len(entries):
        entries.pop(remove_entry)
    elif (
        add_to_block is not None
        and 0 <= add_to_block < len(entries)
        and entries[add_to_block].is_repeat
    ):
        entries[add_to_block].rows.append(_CustomRow(size="", target=""))
    elif row_action == "add":
        entries.append(_Entry(rows=[_CustomRow(size="", target="")]))
    elif row_action == "add_repeat":
        entries.append(
            _Entry(
                rows=[_CustomRow(size="", target=""), _CustomRow(size="", target="")],
                repeat="2",
            )
        )
    if not entries:
        entries = [_Entry(rows=[_CustomRow(size="", target="")])]
    rows = _flat_rows(entries)

    if (prev_targets_as and prev_targets_as != targets_as) or (
        prev_split_type and prev_split_type != split_type
    ):
        to_plan: dict[str, object] = {"split_type": split_type, "targets_as": targets_as}
        from_targets_as = prev_targets_as or targets_as
        from_split_type = prev_split_type or split_type

        def convert(text: str) -> str:
            return _convert_target_text(
                text,
                from_targets_as=from_targets_as,
                from_split_type=from_split_type,
                to_plan=to_plan,
            )

        for r in rows:
            r.size = _convert_size_text(
                r.size,
                target_mps=_parse_target_or_none(
                    r.target, targets_as=from_targets_as, split_type=from_split_type
                ),
                from_split_type=from_split_type,
                to_split_type=split_type,
            )
            r.target = convert(r.target)
        rolling_target = convert(rolling_target)
        for pace_row in pace_rows:
            pace_row.value = convert(pace_row.value)

    context: dict[str, object] = {
        "user": user,
        "config_id": config_id or None,
        "name": name,
        "split_type": split_type,
        "split_value": split_value,
        "targets_as": targets_as,
        "plan_kind": plan_kind,
        "rolling_target": rolling_target,
        "rolling_mode": parse_target_mode(rolling_mode),
        "targets_on_gap": targets_on_gap,
        "custom_entries": entries,
        "pace_rows": pace_rows,
        "rolling_pace": rolling_pace,
        "rolling_hr": rolling_hr,
        "rolling_hr_min": rolling_hr_min,
        "rolling_hr_max": rolling_hr_max,
        "error": pace_error,
        "name_conflict": None,
        "folder": chosen_folder,
        "folder_new_mode": new_folder_mode,
        "folder_options": _folder_options(session, user.id),
        **_template_context(session, user.id, config_id),
    }
    return templates.TemplateResponse(
        request,
        "partials/split_config_form_fields.html",
        _attach_preview(context, session, user.id),
    )


@router.post("/split-configs/preview", dependencies=[Depends(require_htmx_header)])
def split_config_preview(
    request: Request,
    user: WebUser,
    session: Annotated[Session, Depends(db_session)],
    split_type: Annotated[str, Form()] = "distance_km",
    split_value: Annotated[str, Form()] = "1",
    targets_as: Annotated[str, Form()] = "pace",
    plan_kind: Annotated[str, Form()] = "rolling",
    rolling_target: Annotated[str, Form()] = "",
    rolling_mode: Annotated[str, Form()] = "exact",
    split_size: Annotated[list[str] | None, Form()] = None,
    split_target: Annotated[list[str] | None, Form()] = None,
    split_mode: Annotated[list[str] | None, Form()] = None,
    split_pace: Annotated[list[str] | None, Form()] = None,
    entry_kind: Annotated[list[str] | None, Form()] = None,
    entry_repeat: Annotated[list[str] | None, Form()] = None,
    entry_rows: Annotated[list[str] | None, Form()] = None,
    rolling_pace: Annotated[str, Form()] = "",
    pace_name: Annotated[list[str] | None, Form()] = None,
    pace_value: Annotated[list[str] | None, Form()] = None,
) -> Response:
    """Re-renders just the estimate panel as the user types (issue #134) —
    swapping only this panel, not the whole form, keeps focus in whichever
    field is being edited. Pure computation, nothing persisted."""
    preview = _with_longest_run(
        _build_preview(
            split_type=split_type,
            split_value_raw=split_value,
            targets_as=targets_as,
            plan_kind=plan_kind,
            rolling_target_raw=rolling_target,
            entries=_entries_from_form(
                split_size or [],
                split_target or [],
                entry_kind,
                entry_repeat,
                entry_rows,
                split_mode,
                split_pace,
            ),
            pace_values=_pace_values(
                user,
                _pace_rows_from_form(pace_name, pace_value, None),
                targets_as=targets_as,
                split_type=split_type,
            ),
            rolling_pace=rolling_pace,
        ),
        session,
        user.id,
    )
    return templates.TemplateResponse(
        request, "partials/split_config_preview.html", {"user": user, "preview": preview}
    )


def _build_plan_json(
    *,
    split_type: str,
    split_value_raw: str,
    targets_as: str,
    plan_kind: str,
    rolling_target_raw: str,
    entries: list[_Entry],
    rolling_mode: str = "exact",
    pace_rows: list[_PaceRow] | None = None,
    rolling_pace: str = "",
    rolling_hr: tuple[str, str, str] = ("", "", ""),
) -> dict[str, object]:
    try:
        split_value = int(split_value_raw)
    except ValueError:
        raise SplitConfigFormError("split_value", "Enter a whole number") from None
    if split_value <= 0:
        raise SplitConfigFormError("split_value", "Must be greater than zero")

    distance_unit = "mi" if split_type == "distance_mi" else "km"

    # The run plan's own paces (issue #277). A fully blank row is ignored;
    # names are checked by SplitPlanIn.
    own_paces: dict[str, float] = {}
    for i, row in enumerate(pace_rows or []):
        name = row.name.strip()
        if not name and not row.value.strip():
            continue
        if not name:
            raise SplitConfigFormError(f"pace_name_{i}", "Each pace needs a name")
        if not row.value.strip():
            raise SplitConfigFormError(f"pace_value_{i}", f'Give the pace "{name}" a value')
        own_paces[name] = parse_target_to_mps(
            row.value, field=f"pace_value_{i}", targets_as=targets_as, distance_unit=distance_unit
        )
    paces_json = [{"name": n, "target_mps": v} for n, v in own_paces.items()]

    def paced_target(name: str) -> float | None:
        # A run plan pace's number; a core pace's is filled in per reader.
        return own_paces.get(name)

    if plan_kind == "custom":

        def parse_row(r: _CustomRow, i: int) -> list[float | None]:
            if split_type == "time_min":
                size = parse_mm_ss(r.size, field=f"split_size_{i}")
            else:
                size = parse_distance_size_to_meters(
                    r.size, field=f"split_size_{i}", distance_unit=distance_unit
                )
            target: float | None = None
            if r.pace:
                target = paced_target(r.pace)
            elif r.target.strip():
                target = parse_target_to_mps(
                    r.target,
                    field=f"split_target_{i}",
                    targets_as=targets_as,
                    distance_unit=distance_unit,
                )
            return [size, target]

        too_many = SplitConfigFormError(
            "custom_rows", f"A plan can have at most {_MAX_SPLITS} splits after repeats"
        )
        custom_splits: list[list[float | None]] = []
        custom_modes: list[str] = []
        custom_paces: list[str | None] = []
        custom_hrs: list[dict[str, object] | None] = []
        layout: list[dict[str, object]] = []
        index = 0
        for e, entry in enumerate(entries):
            parsed = []
            parsed_modes = []
            parsed_paces: list[str | None] = []
            parsed_hrs: list[dict[str, object] | None] = []
            for r in entry.rows:
                if r.size.strip():
                    parsed.append(parse_row(r, index))
                    parsed_modes.append(parse_target_mode(r.mode))
                    parsed_paces.append(r.pace or None)
                    parsed_hrs.append(
                        _hr_target_json(r.hr, r.hr_min, r.hr_max, f"split_hr_{index}")
                    )
                index += 1
            if not parsed:
                continue
            if not entry.is_repeat:
                for pair, pace, hr in zip(parsed, parsed_paces, parsed_hrs, strict=True):
                    layout.append({"split": pair, "pace": pace, "hr_target": hr})
                    custom_splits.append(pair)
                custom_modes.extend(parsed_modes)
                custom_paces.extend(parsed_paces)
                custom_hrs.extend(parsed_hrs)
                continue
            count = _parse_repeat(entry.repeat)
            if count is None:
                raise SplitConfigFormError(
                    f"entry_repeat_{e}", "Repeat counts must be whole numbers of at least 1"
                )
            # Check the size before expanding, so a huge count never
            # allocates a huge list.
            if len(custom_splits) + count * len(parsed) > _MAX_SPLITS:
                raise too_many
            layout.append(
                {"repeat": count, "splits": parsed, "paces": parsed_paces, "hr_targets": parsed_hrs}
            )
            custom_splits.extend(parsed * count)
            custom_modes.extend(parsed_modes * count)
            custom_paces.extend(parsed_paces * count)
            custom_hrs.extend(parsed_hrs * count)
        if not custom_splits:
            raise SplitConfigFormError("custom_rows", "Add at least one custom split")
        if len(custom_splits) > _MAX_SPLITS:
            raise too_many
        plan: dict[str, object] = {
            "split_type": split_type,
            "split_value": split_value,
            "rolling_target_mps": None,
            "custom_splits": custom_splits,
            "targets_as": targets_as,
            "custom_target_modes": custom_modes,
            "custom_target_paces": custom_paces,
            "custom_hr_targets": custom_hrs,
            "paces": paces_json,
        }
        if any("repeat" in item for item in layout):
            plan["layout"] = layout
        return plan

    rolling_target_mps = None
    if rolling_pace:
        rolling_target_mps = paced_target(rolling_pace)
    elif rolling_target_raw.strip():
        rolling_target_mps = parse_target_to_mps(
            rolling_target_raw,
            field="rolling_target",
            targets_as=targets_as,
            distance_unit=distance_unit,
        )
    return {
        "split_type": split_type,
        "split_value": split_value,
        "rolling_target_mps": rolling_target_mps,
        "custom_splits": [],
        "targets_as": targets_as,
        "rolling_target_mode": parse_target_mode(rolling_mode),
        "rolling_target_pace": rolling_pace or None,
        "rolling_hr_target": _hr_target_json(*rolling_hr, "rolling_hr"),
        "paces": paces_json,
    }


@router.post("/split-configs", dependencies=[Depends(require_htmx_header)])
def create_or_update_split_config(
    request: Request,
    user: WebUser,
    session: Annotated[Session, Depends(db_session)],
    config_id: Annotated[str, Form()] = "",
    name: Annotated[str, Form()] = "",
    folder: Annotated[str, Form()] = "",
    folder_choice: Annotated[str | None, Form()] = None,
    folder_new: Annotated[str, Form()] = "",
    split_type: Annotated[str, Form()] = "distance_km",
    split_value: Annotated[str, Form()] = "1",
    targets_as: Annotated[str, Form()] = "pace",
    plan_kind: Annotated[str, Form()] = "rolling",
    rolling_target: Annotated[str, Form()] = "",
    rolling_mode: Annotated[str, Form()] = "exact",
    targets_on_gap: Annotated[bool, Form()] = False,
    split_size: Annotated[list[str] | None, Form()] = None,
    split_target: Annotated[list[str] | None, Form()] = None,
    split_mode: Annotated[list[str] | None, Form()] = None,
    split_pace: Annotated[list[str] | None, Form()] = None,
    entry_kind: Annotated[list[str] | None, Form()] = None,
    entry_repeat: Annotated[list[str] | None, Form()] = None,
    entry_rows: Annotated[list[str] | None, Form()] = None,
    rolling_pace: Annotated[str, Form()] = "",
    pace_name: Annotated[list[str] | None, Form()] = None,
    pace_value: Annotated[list[str] | None, Form()] = None,
    pace_prev: Annotated[list[str] | None, Form()] = None,
    split_hr: Annotated[list[str] | None, Form()] = None,
    split_hr_min: Annotated[list[str] | None, Form()] = None,
    split_hr_max: Annotated[list[str] | None, Form()] = None,
    rolling_hr: Annotated[str, Form()] = "",
    rolling_hr_min: Annotated[str, Form()] = "",
    rolling_hr_max: Annotated[str, Form()] = "",
    overwrite: Annotated[bool, Form()] = False,
) -> Response:
    chosen_folder, new_folder_mode = _folder_from_form(folder_choice, folder_new, folder)
    pace_rows = _pace_rows_from_form(pace_name, pace_value, pace_prev)
    entries = _entries_from_form(
        split_size or [],
        split_target or [],
        entry_kind,
        entry_repeat,
        entry_rows,
        split_mode,
        split_pace,
        (split_hr, split_hr_min, split_hr_max),
    )
    # A pace renamed without a re-render still follows through to its splits.
    rolling_pace = _follow_renames(entries, rolling_pace, pace_rows)

    def form_entries() -> list[_Entry]:
        return entries

    def _rerender(
        error: str, *, name_conflict: str | None = None, status_code: int = 400
    ) -> Response:
        entries = form_entries() or [_Entry(rows=[_CustomRow(size="", target="")])]
        context: dict[str, object] = {
            "user": user,
            "config_id": config_id or None,
            "name": name,
            "split_type": split_type,
            "split_value": split_value,
            "targets_as": targets_as,
            "plan_kind": plan_kind,
            "rolling_target": rolling_target,
            "rolling_mode": parse_target_mode(rolling_mode),
            "targets_on_gap": targets_on_gap,
            "custom_entries": entries,
            "pace_rows": pace_rows,
            "rolling_pace": rolling_pace,
            "rolling_hr": rolling_hr,
            "rolling_hr_min": rolling_hr_min,
            "rolling_hr_max": rolling_hr_max,
            "error": error,
            "name_conflict": name_conflict,
            "folder": chosen_folder,
            "folder_new_mode": new_folder_mode,
            "folder_options": _folder_options(session, user.id),
            **_template_context(session, user.id, config_id),
        }
        return templates.TemplateResponse(
            request,
            "split_config_form.html",
            _attach_preview(context, session, user.id),
            status_code=status_code,
        )

    if not run_plan_rate_limiter.allow(f"user:{user.id}"):
        return _rerender("Too many changes, try again shortly", status_code=429)

    try:
        clean_name = validate_name(name, field="Name")
        if len(clean_name) > SPLIT_CONFIG_NAME_MAX_LENGTH:
            raise ValidationFailedError(
                f"Name must be at most {SPLIT_CONFIG_NAME_MAX_LENGTH} characters"
            )
        clean_folder = split_files.clean_folder(chosen_folder)
    except ValidationFailedError as exc:
        return _rerender(str(exc))
    except ValueError as exc:
        return _rerender(f"Folder: {exc}")

    try:
        plan_input = _build_plan_json(
            split_type=split_type,
            split_value_raw=split_value,
            targets_as=targets_as,
            plan_kind=plan_kind,
            rolling_target_raw=rolling_target,
            entries=form_entries(),
            rolling_mode=rolling_mode,
            pace_rows=pace_rows,
            rolling_pace=rolling_pace if plan_kind != "custom" else "",
            rolling_hr=(rolling_hr, rolling_hr_min, rolling_hr_max),
        )
        plan_input["targets_on_gap"] = targets_on_gap
    except SplitConfigFormError as exc:
        return _rerender(str(exc))

    # Reuse SplitPlanIn's own validation as the final boundary — same
    # checks as the JSON API, so a web-saved config can never be stricter
    # or looser than one saved from the phone (docs/SPLIT-CONFIGS-PLAN.md
    # §1) — and its storage shape too.
    from app.api.v1.schemas import SplitPlanIn, split_plan_in_to_json

    try:
        plan_json = split_plan_in_to_json(SplitPlanIn.model_validate(plan_input))
    except ValidationError as exc:
        message = str(exc.errors()[0]["msg"]) if exc.errors() else "Invalid run plan"
        return _rerender(message.removeprefix("Value error, "))

    repo = SqlAlchemySplitConfigRepository(session)

    if config_id:
        existing = repo.get_for_user(user.id, config_id)
        if existing is None:
            return Response(status_code=404)
        if existing.is_template:
            # Issue #298: a customisation on top of the repo original. The
            # folder isn't the user's to change (T1), so it isn't read.
            try:
                library.customise_template(session, existing, name=clean_name, plan=plan_json)
            except library.NameTakenError as exc:
                return _rerender(f"{exc} Choose another name.", status_code=409)
            return Response(status_code=200, headers={"HX-Redirect": "/split-configs"})
        if clean_name != existing.name and clean_name in library.taken_names(
            session, user.id, exclude_id=existing.id
        ):
            return _rerender(
                f"A run plan named '{clean_name}' already exists.",
                name_conflict=clean_name
                if repo.get_by_name_for_user(user.id, clean_name) is not None
                else None,
                status_code=409,
            )
        existing.name = clean_name
        existing.plan = plan_json
        existing.folder = clean_folder
        existing.updated_at = datetime.now(UTC)
        return Response(status_code=200, headers={"HX-Redirect": "/split-configs"})

    collision = repo.get_by_name_for_user(user.id, clean_name)
    if collision is None and library.modified_template_named(session, user.id, clean_name):
        # Issue #298 (T9): only own configs can be replaced.
        return _rerender(
            f"A run plan named '{clean_name}' already exists (a modified template). "
            "Choose another name.",
            status_code=409,
        )
    if collision is not None and not overwrite:
        return _rerender(
            f"A run plan named '{clean_name}' already exists.",
            name_conflict=clean_name,
            status_code=409,
        )
    if collision is not None and overwrite:
        collision.plan = plan_json
        collision.folder = clean_folder
        collision.updated_at = datetime.now(UTC)
        return Response(status_code=200, headers={"HX-Redirect": "/split-configs"})

    now = datetime.now(UTC)
    new_config = SplitConfig(
        user_id=user.id,
        name=clean_name,
        plan=plan_json,
        folder=clean_folder,
        created_at=now,
        updated_at=now,
    )
    repo.add(new_config)
    try:
        with session.begin_nested():
            session.flush()
    except IntegrityError:
        # See app/api/v1/split_configs.py's create_split_config for why the
        # explicit rollback is required before the Session is usable again.
        session.rollback()
        return _rerender(
            f"A run plan named '{clean_name}' already exists.",
            name_conflict=clean_name,
            status_code=409,
        )
    return Response(status_code=200, headers={"HX-Redirect": "/split-configs"})


_RATE_LIMITED_NOTICE = "Too many changes in a short time. Wait a moment and try again."


def _list_with_notice(
    request: Request, session: Session, user: User, notice: str, status_code: int
) -> Response:
    """Issue #330: htmx swaps 4xx responses into the list (base.html), so a
    refused list action re-renders the list, unchanged, with a notice. An
    empty body would blank it."""
    context = _list_context(session, user, user.id)
    context["notice"] = notice
    return templates.TemplateResponse(
        request, "partials/split_config_list.html", context, status_code=status_code
    )


@router.post("/split-configs/{config_id}/reset", dependencies=[Depends(require_htmx_header)])
def reset_split_config(
    config_id: str,
    request: Request,
    user: WebUser,
    session: Annotated[Session, Depends(db_session)],
    return_to: Annotated[str, Form()] = "list",
) -> Response:
    """Reset to original (issue #298): drops a template's customisation.
    From the list, re-renders it; from the editor, reloads the editor."""
    if not run_plan_rate_limiter.allow(f"user:{user.id}"):
        if return_to == "editor":
            # No swap: the editor's button is its own target (issue #330).
            return Response(status_code=204)
        return _list_with_notice(request, session, user, _RATE_LIMITED_NOTICE, 429)
    visible = library.visible_config(session, user.id, config_id)
    if visible is None or not visible.config.is_template:
        if return_to == "editor":
            return Response(status_code=404, headers={"HX-Redirect": "/split-configs"})
        return _list_with_notice(
            request, session, user, "That run plan isn't a template you can reset.", 404
        )
    library.reset_template(visible.config)
    session.flush()
    if return_to == "editor":
        return Response(
            status_code=200, headers={"HX-Redirect": f"/split-configs/{config_id}/edit"}
        )
    return templates.TemplateResponse(
        request, "partials/split_config_list.html", _list_context(session, user, user.id)
    )


@router.delete("/split-configs/{config_id}", dependencies=[Depends(require_htmx_header)])
def delete_split_config(
    config_id: str,
    request: Request,
    user: WebUser,
    session: Annotated[Session, Depends(db_session)],
) -> Response:
    if not run_plan_rate_limiter.allow(f"user:{user.id}"):
        return _list_with_notice(request, session, user, _RATE_LIMITED_NOTICE, 429)

    repo = SqlAlchemySplitConfigRepository(session)
    config = repo.get_for_user(user.id, config_id)
    if config is not None and config.read_only:
        return _list_with_notice(
            request, session, user, "That run plan is read-only and can't be deleted.", 403
        )
    if config is not None:
        # Training plan steps using it show "run plan missing" (issue #311).
        release_run_plan(session, config.id)
        repo.delete(config)
        # get_session_factory() disables autoflush (app/db.py) — without an
        # explicit flush, the immediately-following list_for_user query
        # below would still see the just-deleted row (caught by
        # test_delete_removes_config_from_list, which re-lists in the same
        # request rather than redirecting like activity_delete does).
        session.flush()
    return templates.TemplateResponse(
        request, "partials/split_config_list.html", _list_context(session, user, user.id)
    )


@router.get("/split-configs/export")
def export_split_configs_file(
    user: WebUser,
    session: Annotated[Session, Depends(db_session)],
    folder: Annotated[str | None, Query(max_length=200)] = None,
    config_id: Annotated[list[str] | None, Query(alias="id", max_length=500)] = None,
) -> Response:
    """Downloads a split config file (issue #143): one config (own or
    template) by id, or every own config, or one own folder's."""
    built = build_export(session, user.id, folder=folder, ids=config_id or [])
    if built is None:
        return Response(status_code=404)
    return export_response(*built)
