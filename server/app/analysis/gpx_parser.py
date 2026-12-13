import math
from dataclasses import dataclass, field
from datetime import UTC, datetime
from typing import Literal

import gpxpy
import gpxpy.gpx

from app.analysis.track import Point, Segment, Track, plausible_cadence, plausible_hr


class GpxParseError(Exception):
    pass


class GpxNoTrackPointsError(GpxParseError):
    """Raised specifically when parsing succeeded but the file has zero
    usable (timestamped) points — distinct from a malformed/corrupt file, so
    callers that care about that distinction (e.g. the Strava importer,
    which treats a genuinely GPS-less activity as a normal skip rather than
    a failure) can catch this subclass specifically."""


_EXTENSIONS_NS = "https://simple-activity-tracker.local/gpx-extensions"
_ACCURACY_TAG = f"{{{_EXTENSIONS_NS}}}accuracy"
_HAS_ACCURACY_TAG = f"{{{_EXTENSIONS_NS}}}has_accuracy"
_SPEED_TAG = f"{{{_EXTENSIONS_NS}}}speed"
_HAS_SPEED_TAG = f"{{{_EXTENSIONS_NS}}}has_speed"
_PRESSURE_TAG = f"{{{_EXTENSIONS_NS}}}pressure_hpa"
_CLOCK_SPANS_TAG = f"{{{_EXTENSIONS_NS}}}clock_spans"
_WHEEL_DISTANCE_TAG = f"{{{_EXTENSIONS_NS}}}wheel_distance"
_WHEEL_SPEED_TAG = f"{{{_EXTENSIONS_NS}}}wheel_speed"


def _point_accuracy_m(gpx_point: gpxpy.gpx.GPXTrackPoint) -> float | None:
    """The point's sat:accuracy extension value, or None if absent/unmeasured
    (sat:has_accuracy is "false") or unparseable — same "missing is not the
    same as good" treatment mobile's own MetricsEngine gives this field."""
    accuracy_text: str | None = None
    has_accuracy = True
    for element in gpx_point.extensions:
        tag = getattr(element, "tag", None)
        if tag == _ACCURACY_TAG:
            accuracy_text = element.text
        elif tag == _HAS_ACCURACY_TAG:
            has_accuracy = (element.text or "").strip().lower() == "true"

    if not has_accuracy or accuracy_text is None:
        return None
    try:
        return float(accuracy_text)
    except ValueError:
        return None


def _point_speed_mps(gpx_point: gpxpy.gpx.GPXTrackPoint) -> float | None:
    """The point's sat:speed extension value (GNSS chip Doppler speed), or
    None if absent/unmeasured (sat:has_speed is "false") or unparseable —
    same "missing is not the same as a measured zero" treatment as
    _point_accuracy_m, trusted only when sat:has_speed is true (see
    mobile's LocationSample.hasSpeed doc: a platform can report a bare 0.0
    for "no speed available" rather than omitting the field)."""
    speed_text: str | None = None
    has_speed = True
    for element in gpx_point.extensions:
        tag = getattr(element, "tag", None)
        if tag == _SPEED_TAG:
            speed_text = element.text
        elif tag == _HAS_SPEED_TAG:
            has_speed = (element.text or "").strip().lower() == "true"

    if not has_speed or speed_text is None:
        return None
    try:
        return float(speed_text)
    except ValueError:
        return None


def _point_pressure_hpa(gpx_point: gpxpy.gpx.GPXTrackPoint) -> float | None:
    """The point's sat:pressure_hpa extension value (issue #184), or None if
    absent, unparseable or not a usable pressure."""
    for element in gpx_point.extensions:
        if getattr(element, "tag", None) == _PRESSURE_TAG:
            try:
                pressure = float(element.text or "")
            except ValueError:
                return None
            return pressure if math.isfinite(pressure) and pressure > 0 else None
    return None


def _point_non_negative(gpx_point: gpxpy.gpx.GPXTrackPoint, tag: str) -> float | None:
    """The point's `tag` extension value (a sat: wheel reading, issue #281),
    or None if absent, unparseable, negative or not finite."""
    for element in gpx_point.extensions:
        if getattr(element, "tag", None) == tag:
            try:
                value = float(element.text or "")
            except ValueError:
                return None
            return value if math.isfinite(value) and value >= 0 else None
    return None


def _local_name(tag: object) -> str:
    """An ElementTree tag without its {namespace} prefix ("" for a comment
    or processing instruction, whose tag isn't a string)."""
    return tag.rsplit("}", 1)[-1] if isinstance(tag, str) else ""


def _point_extension_value(gpx_point: gpxpy.gpx.GPXTrackPoint, name: str) -> float | None:
    """The first <name> element's number in the point's extensions, matched
    by local name at any depth and in any namespace, since producers use
    Garmin's TrackPointExtension v1 (the phone, Strava) or v2 (newer Garmin),
    and a few put it directly under <extensions>. None when absent or
    unparseable."""
    for element in gpx_point.extensions:
        for child in element.iter():
            if _local_name(child.tag) == name:
                try:
                    return float((child.text or "").strip())
                except ValueError:
                    return None
    return None


def _point_hr_bpm(gpx_point: gpxpy.gpx.GPXTrackPoint) -> float | None:
    """Heart rate from the Garmin TrackPointExtension's <hr> (issue #244),
    None when absent, unparseable or implausible (see plausible_hr)."""
    return plausible_hr(_point_extension_value(gpx_point, "hr"))


def _point_cadence(gpx_point: gpxpy.gpx.GPXTrackPoint) -> float | None:
    """Cadence from the Garmin TrackPointExtension's <cad> (issue #253),
    found the same way as <hr>. None when absent, unparseable or implausible
    (see plausible_cadence)."""
    return plausible_cadence(_point_extension_value(gpx_point, "cad"))


def parse_gpx(data: bytes) -> Track:
    """Parses GPX bytes into a Track. Points with no timestamp are dropped —
    a Track without complete timing can't support any of the analysis this
    module does (splits, speed, moving time). Raises GpxParseError on
    anything gpxpy itself rejects, or if there's not a single usable point,
    so callers can map both to a 400 without inspecting gpxpy's exceptions.
    """
    try:
        text = data.decode("utf-8")
    except UnicodeDecodeError as exc:
        raise GpxParseError("GPX file is not valid UTF-8") from exc

    # GPX never legitimately needs a DOCTYPE or a custom entity declaration —
    # reject both outright rather than relying solely on the stdlib expat
    # parser's own protections (billion-laughs is blocked in modern Python,
    # but external entity resolution history is worth not depending on). See
    # R8 in docs/SERVER-PRODUCTION-PLAN.md.
    if "<!DOCTYPE" in text or "<!ENTITY" in text:
        raise GpxParseError("GPX file must not contain a DOCTYPE or ENTITY declaration")

    try:
        gpx = gpxpy.parse(text)
    except Exception as exc:  # gpxpy raises its own GPXException plus XML errors
        raise GpxParseError(f"Could not parse GPX: {exc}") from exc

    segments: list[Segment] = []
    for gpx_track in gpx.tracks:
        for gpx_segment in gpx_track.segments:
            points = [
                Point(
                    lat=p.latitude,
                    lon=p.longitude,
                    ele=p.elevation,
                    time=_as_utc(p.time),
                    accuracy_m=_point_accuracy_m(p),
                    speed_mps=_point_speed_mps(p),
                    pressure_hpa=_point_pressure_hpa(p),
                    hr_bpm=_point_hr_bpm(p),
                    cadence=_point_cadence(p),
                    wheel_distance_m=_point_non_negative(p, _WHEEL_DISTANCE_TAG),
                    wheel_speed_mps=_point_non_negative(p, _WHEEL_SPEED_TAG),
                )
                for p in gpx_segment.points
                if p.time is not None
            ]
            if points:
                segments.append(Segment(points=points))

    track = Track(
        segments=segments,
        creator=(gpx.creator or "").strip() or None,
        clock_spans=_clock_spans(gpx),
    )
    if track.point_count == 0:
        raise GpxNoTrackPointsError("GPX file has no timestamped track points")
    return track


def _as_utc(value: datetime) -> datetime:
    return value if value.tzinfo is not None else value.replace(tzinfo=UTC)


def _clock_spans(gpx: gpxpy.gpx.GPX) -> tuple[tuple[datetime, datetime | None], ...] | None:
    """The root sat:clock_spans extension (issue #161; written by mobile's
    RunGpxLog.formatClockSpans): `start/end;start/end`, ISO 8601 UTC, the
    last end possibly empty for a span still open. None (never raises) when
    absent or not a well-formed, ordered, non-overlapping list — the
    analyzer then times the activity from its fixes instead."""
    raw = next(
        (
            (element.text or "").strip()
            for element in gpx.extensions
            if getattr(element, "tag", None) == _CLOCK_SPANS_TAG
        ),
        None,
    )
    if not raw:
        return None
    spans: list[tuple[datetime, datetime | None]] = []
    try:
        for part in raw.split(";"):
            start_raw, end_raw = part.split("/")
            start = _as_utc(datetime.fromisoformat(start_raw))
            end = _as_utc(datetime.fromisoformat(end_raw)) if end_raw else None
            spans.append((start, end))
    except ValueError:
        return None
    for i, (start, end) in enumerate(spans):
        is_last = i == len(spans) - 1
        if end is None and not is_last:
            return None
        if end is not None and end < start:
            return None
        if not is_last and spans[i + 1][0] < end:  # type: ignore[operator]
            return None
    return tuple(spans)


def guess_device_name(data: bytes) -> str | None:
    """Best-effort device name for a manually-uploaded GPX, read from the
    root <gpx creator="..."> attribute (what Garmin/most standalone trackers
    set — e.g. "Foretrex 401") or the <metadata><author><name> as a fallback.
    Never raises: this is only ever used to prefill an editable form field,
    so a file gpxpy can't even parse just yields no suggestion rather than
    failing the whole upload (parse_gpx already does the real validation).
    """
    try:
        text = data.decode("utf-8")
    except UnicodeDecodeError:
        return None
    if "<!DOCTYPE" in text or "<!ENTITY" in text:
        return None
    try:
        gpx = gpxpy.parse(text)
    except Exception:
        return None

    creator = (gpx.creator or "").strip()
    if creator:
        return creator
    author = (gpx.author_name or "").strip()
    return author or None


_SPLIT_EXTENSIONS_NS = "https://simple-activity-tracker.local/gpx-extensions"
_VALID_SPLIT_TYPES = {"distance_km", "distance_mi", "time_min"}


def parse_split_preference(data: bytes) -> tuple[str, int] | None:
    """Best-effort split preference from the uploaded GPX's root
    <extensions> (written by mobile — see
    mobile/lib/core/files/run_gpx_log.dart's sat:split_type/sat:split_value).
    Returns None (never raises) for any GPX with no/invalid/partial split
    extensions — an old activity, a manually-uploaded file, or a malformed
    value — so callers fall back to AnalyzerV1's own default rather than
    failing the upload.
    """
    try:
        text = data.decode("utf-8")
    except UnicodeDecodeError:
        return None
    if "<!DOCTYPE" in text or "<!ENTITY" in text:
        return None
    try:
        gpx = gpxpy.parse(text)
    except Exception:
        return None

    split_type: str | None = None
    split_value_raw: str | None = None
    for element in gpx.extensions:
        tag = getattr(element, "tag", None)
        if tag == f"{{{_SPLIT_EXTENSIONS_NS}}}split_type":
            split_type = (element.text or "").strip()
        elif tag == f"{{{_SPLIT_EXTENSIONS_NS}}}split_value":
            split_value_raw = (element.text or "").strip()

    if split_type not in _VALID_SPLIT_TYPES or split_value_raw is None:
        return None
    try:
        split_value = int(split_value_raw)
    except ValueError:
        return None
    if split_value <= 0:
        return None

    return split_type, split_value


TargetMode = Literal["exact", "no_faster", "no_slower"]
"""How a split's target is judged (issue #226): "exact" is off target either
way (the original ±tolerance band); "no_faster" only when too fast (an easy
run's ceiling); "no_slower" only when too slow (a floor). Mirrors mobile's
SplitTargetMode; the wire names are the same everywhere (GPX, API, analysis)."""

TARGET_MODES: tuple[TargetMode, ...] = ("exact", "no_faster", "no_slower")


def parse_target_mode(raw: object) -> TargetMode:
    """A mode name, or "exact" for anything unknown or missing, so a mode a
    future app adds degrades to today's judging rather than failing."""
    for mode in TARGET_MODES:
        if raw == mode:
            return mode
    return "exact"


HrZoneBound = Literal["in", "at_most", "at_least"]
"""How a zone heart rate target is judged against its zone (issue #249):
the run plan format's `bound`, mirroring mobile's HrZoneBound wire names."""

# The plausible bpm of a heart rate target (issue #249), the same range the
# app's editor and run plan validation accept (mobile's kHrTargetMinBpm/
# kHrTargetMaxBpm).
HR_TARGET_MIN_BPM = 30
HR_TARGET_MAX_BPM = 240
HR_ZONE_COUNT = 5

_ZONE_BOUND_SUFFIXES: dict[str, HrZoneBound] = {"": "in", "-": "at_most", "+": "at_least"}


@dataclass(frozen=True)
class HrTargetData:
    """A split's heart rate target (issue #249, docs/HR-SPLIT-TARGETS-PLAN.md
    D1): the bpm range it was judged on, either end open, from
    sat:split_hr_targets. `zone`/`zone_bound` say which zone it was entered
    as, from sat:split_hr_target_zones: display only, since the phone turned
    the zone into these bpm at Start (D3)."""

    min_bpm: int | None
    max_bpm: int | None
    zone: int | None = None
    zone_bound: HrZoneBound | None = None

    def contains(self, bpm: float) -> bool:
        """Whether `bpm` is in range, both ends inclusive (mobile's
        HrTarget.contains)."""
        return (self.min_bpm is None or bpm >= self.min_bpm) and (
            self.max_bpm is None or bpm <= self.max_bpm
        )


def _parse_hr_bpm_entry(entry: str) -> tuple[int | None, int | None] | None:
    """A sat:split_hr_targets entry, `lo-hi` with either end optional
    (`130-148`, `-162`, `120-`), as (lo, hi); None if malformed."""
    lo_text, sep, hi_text = entry.partition("-")
    if not sep or (not lo_text and not hi_text):
        return None
    bounds: list[int | None] = []
    for text in (lo_text, hi_text):
        if not text:
            bounds.append(None)
            continue
        if not (text.isascii() and text.isdigit()):
            return None
        bpm = int(text)
        if not HR_TARGET_MIN_BPM <= bpm <= HR_TARGET_MAX_BPM:
            return None
        bounds.append(bpm)
    lo, hi = bounds
    if lo is not None and hi is not None and lo >= hi:
        return None
    return lo, hi


def _parse_hr_zone_entry(entry: str) -> tuple[int, HrZoneBound] | None:
    """A sat:split_hr_target_zones entry, `z2`, `z4-` or `z2+`, as (zone,
    bound); None if malformed."""
    if len(entry) not in (2, 3) or entry[0] != "z" or entry[1] not in "12345":
        return None
    zone = int(entry[1])
    bound = _ZONE_BOUND_SUFFIXES.get(entry[2:])
    if bound is None or not 1 <= zone <= HR_ZONE_COUNT:
        return None
    return zone, bound


def _parse_hr_targets(
    bpm_raw: str | None, zones_raw: str | None, expected_count: int
) -> list[HrTargetData | None]:
    """The plan's heart rate targets (issue #249), one per split
    (`expected_count`: one for a rolling plan, one per sat:split_plan entry).
    Like sat:split_target_modes, a list that doesn't line up with the plan,
    or has any malformed entry, is ignored: no heart rate targets. The zones
    are display only, so a bad zone list just loses the zones."""
    if not bpm_raw:
        return []
    bpm_entries = [e.strip() for e in bpm_raw.split(";")]
    if len(bpm_entries) != expected_count:
        return []
    ranges: list[tuple[int | None, int | None] | None] = []
    for entry in bpm_entries:
        parsed = _parse_hr_bpm_entry(entry) if entry else None
        if entry and parsed is None:
            return []
        ranges.append(parsed)

    zones: list[tuple[int, HrZoneBound] | None] = [None] * expected_count
    zone_entries = [e.strip() for e in zones_raw.split(";")] if zones_raw else []
    if len(zone_entries) == expected_count:
        parsed_zones = [_parse_hr_zone_entry(e) if e else None for e in zone_entries]
        if all(z is not None or not e for z, e in zip(parsed_zones, zone_entries, strict=True)):
            zones = parsed_zones

    targets: list[HrTargetData | None] = []
    for bpm_range, zone in zip(ranges, zones, strict=True):
        if bpm_range is None:
            targets.append(None)
            continue
        targets.append(
            HrTargetData(
                min_bpm=bpm_range[0],
                max_bpm=bpm_range[1],
                zone=zone[0] if zone else None,
                zone_bound=zone[1] if zone else None,
            )
        )
    return targets if any(t is not None for t in targets) else []


@dataclass(frozen=True)
class SplitPlanData:
    """The phone's split plan (issue #99/#100), parsed from the GPX's
    sat:split_target/sat:split_plan/sat:split_targets_as extensions —
    written alongside the unchanged sat:split_type/sat:split_value (see
    mobile's RunGpxLog and docs/SPLIT-TARGETS-PLAN.md §4.2). Mirrors
    mobile's SplitPlan: split_type/split_value are the same rolling
    base every activity already has; rolling_target_mps and custom_splits
    are mutually exclusive (a custom plan's own per-split targets, or one
    target applied to every rolling split — never both, matching mobile's
    SplitPlan.isCustom split between rollingTargetSpeedMps and
    customSplits)."""

    split_type: str
    split_value: int
    rolling_target_mps: float | None
    # (size, target) pairs, in order, splits 1..N of a custom plan. Size is
    # metres for a distance split_type, seconds for time_min. Empty for a
    # rolling plan (mirrors mobile's SplitPlan.customSplits).
    custom_splits: list[tuple[float, float | None]] = field(default_factory=list)
    targets_as: Literal["pace", "speed"] = "pace"
    # Issue #226, from sat:split_target_modes: how rolling_target_mps is
    # judged, and one mode per custom split (empty = every split "exact",
    # which is also what a GPX from before #226 means).
    rolling_target_mode: TargetMode = "exact"
    custom_target_modes: list[TargetMode] = field(default_factory=list)
    # Issue #254, from sat:split_targets_on_gap: judge the targets on grade
    # adjusted pace rather than actual pace (where the activity has GAP).
    targets_on_gap: bool = False
    # Issue #249, from sat:split_hr_targets/sat:split_hr_target_zones: one
    # heart rate target (or None) per custom split, or a single one for a
    # rolling plan. Empty when no split has one.
    hr_targets: list[HrTargetData | None] = field(default_factory=list)

    @property
    def is_custom(self) -> bool:
        return bool(self.custom_splits)

    def hr_target_of(self, index: int) -> HrTargetData | None:
        """The 1-based split's heart rate target: a custom split's own (none
        once the plan has rolled on past its last split), or the rolling
        target for every split of a rolling plan. Mirrors mobile's
        SplitPlan.hrTargetOf."""
        if not self.hr_targets:
            return None
        if self.is_custom:
            return self.hr_targets[index - 1] if index <= len(self.hr_targets) else None
        return self.hr_targets[0]

    def custom_target_mode(self, index: int) -> TargetMode:
        """The 0-based custom split's mode ("exact" when none was given)."""
        if index < len(self.custom_target_modes):
            return self.custom_target_modes[index]
        return "exact"

    @property
    def has_target_modes(self) -> bool:
        """Whether any target is judged other than "exact"."""
        return self.rolling_target_mode != "exact" or any(
            m != "exact" for m in self.custom_target_modes
        )


def _parse_custom_splits(raw: str) -> list[tuple[float, float | None]] | None:
    """Parses a sat:split_plan value ("size@target;size@target;size") into
    (size, target) pairs, or None if any entry is malformed — a partially
    unparseable plan is treated as entirely absent rather than silently
    dropping just the bad entry (see docs/SPLIT-TARGETS-SERVER-PLAN.md §2)."""
    entries = raw.split(";")
    if not entries or any(not e for e in entries):
        return None
    result: list[tuple[float, float | None]] = []
    for entry in entries:
        if "@" in entry:
            size_text, target_text = entry.split("@", 1)
            try:
                size = float(size_text)
                target: float | None = float(target_text)
            except ValueError:
                return None
        else:
            try:
                size = float(entry)
            except ValueError:
                return None
            target = None
        if size <= 0 or (target is not None and target <= 0):
            return None
        result.append((size, target))
    return result


def parse_split_plan(data: bytes) -> SplitPlanData | None:
    """Best-effort split plan from the uploaded GPX's root <extensions>
    (issue #100 — see mobile's RunGpxLog and docs/SPLIT-TARGETS-PLAN.md
    §4.2). Returns None (never raises) whenever parse_split_preference
    itself would — no/invalid split_type/split_value — since a plan without
    a valid base preference makes no sense. sat:split_target/sat:split_plan/
    sat:split_targets_as are all optional on top of that: a GPX with none of
    them still yields a SplitPlanData (rolling, no target, targets_as
    defaulting to "pace") so callers have one code path rather than having
    to special-case "old GPX with no plan extensions at all"."""
    base = parse_split_preference(data)
    if base is None:
        return None
    split_type, split_value = base

    try:
        text = data.decode("utf-8")
    except UnicodeDecodeError:
        return None
    if "<!DOCTYPE" in text or "<!ENTITY" in text:
        return None
    try:
        gpx = gpxpy.parse(text)
    except Exception:
        return None

    target_raw: str | None = None
    plan_raw: str | None = None
    targets_as_raw: str | None = None
    modes_raw: str | None = None
    on_gap_raw: str | None = None
    hr_targets_raw: str | None = None
    hr_zones_raw: str | None = None
    for element in gpx.extensions:
        tag = getattr(element, "tag", None)
        if tag == f"{{{_SPLIT_EXTENSIONS_NS}}}split_target":
            target_raw = (element.text or "").strip()
        elif tag == f"{{{_SPLIT_EXTENSIONS_NS}}}split_plan":
            plan_raw = (element.text or "").strip()
        elif tag == f"{{{_SPLIT_EXTENSIONS_NS}}}split_targets_as":
            targets_as_raw = (element.text or "").strip()
        elif tag == f"{{{_SPLIT_EXTENSIONS_NS}}}split_target_modes":
            modes_raw = (element.text or "").strip()
        elif tag == f"{{{_SPLIT_EXTENSIONS_NS}}}split_targets_on_gap":
            on_gap_raw = (element.text or "").strip()
        elif tag == f"{{{_SPLIT_EXTENSIONS_NS}}}split_hr_targets":
            hr_targets_raw = (element.text or "").strip()
        elif tag == f"{{{_SPLIT_EXTENSIONS_NS}}}split_hr_target_zones":
            hr_zones_raw = (element.text or "").strip()

    custom_splits: list[tuple[float, float | None]] = []
    rolling_target_mps: float | None = None
    if plan_raw:
        parsed = _parse_custom_splits(plan_raw)
        if parsed is not None:
            custom_splits = parsed
    if not custom_splits and target_raw:
        try:
            value = float(target_raw)
        except ValueError:
            value = 0.0
        if value > 0:
            rolling_target_mps = value

    targets_as: Literal["pace", "speed"] = "speed" if targets_as_raw == "speed" else "pace"

    # sat:split_target_modes (issue #226): one mode per sat:split_plan entry
    # for a custom plan, or a single mode for the rolling target. A list that
    # doesn't line up with the plan is ignored (every target "exact"), the
    # same "partial is worse than none" rule as sat:split_plan itself.
    modes = [parse_target_mode(m.strip()) for m in modes_raw.split(";")] if modes_raw else []
    rolling_target_mode: TargetMode = "exact"
    custom_target_modes: list[TargetMode] = []
    if custom_splits:
        if len(modes) == len(custom_splits) and any(m != "exact" for m in modes):
            custom_target_modes = modes
    elif rolling_target_mps is not None and len(modes) == 1:
        rolling_target_mode = modes[0]

    return SplitPlanData(
        split_type=split_type,
        split_value=split_value,
        rolling_target_mps=rolling_target_mps,
        custom_splits=custom_splits,
        targets_as=targets_as,
        rolling_target_mode=rolling_target_mode,
        custom_target_modes=custom_target_modes,
        # sat:split_targets_on_gap (issue #254): "true", or absent.
        targets_on_gap=on_gap_raw == "true",
        hr_targets=_parse_hr_targets(
            hr_targets_raw, hr_zones_raw, len(custom_splits) if custom_splits else 1
        ),
    )
