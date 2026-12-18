import math
from datetime import datetime
from typing import Any, Literal

from pydantic import (
    AwareDatetime,
    BaseModel,
    ConfigDict,
    Field,
    field_validator,
    model_validator,
)

from app.analysis.gpx_parser import (
    HR_TARGET_MAX_BPM,
    HR_TARGET_MIN_BPM,
    HrZoneBound,
    TargetMode,
)
from app.analysis.hr_zones import (
    MAX_HR_MAX_BPM,
    MAX_HR_MIN_BPM,
    RESTING_HR_MAX_BPM,
    RESTING_HR_MIN_BPM,
    ZONE_COUNT,
    ZoneBasis,
    zone_scheme_error,
)
from app.paces import RUN_PACES_MAX, is_core_pace, pace_name_error
from app.validation import (
    EMAIL_MAX_LENGTH,
    LIVE_POINTS_MAX_PER_REQUEST,
    LIVE_VIEWERS_MAX,
    NAME_MAX_LENGTH,
    NOTES_MAX_LENGTH,
    PASSWORD_MAX_LENGTH,
    SPLIT_CONFIG_MAX_CUSTOM_SPLITS,
    SPLIT_CONFIG_NAME_MAX_LENGTH,
    SPLITS_MAX_COUNT,
    TAG_NAME_MAX_LENGTH,
    TITLE_MAX_LENGTH,
    ValidationFailedError,
    normalize_email,
    validate_name,
    validate_password,
)

# Every request model uses extra="ignore", never "forbid": a newer app sends
# fields this server doesn't know yet, and rejecting them (as every server up
# to v1.2.4 did) makes the upload fail outright. See docs/VERSIONING.md §5.
# test_api_contract.py separately proves the *current* app's payload has no
# field this server ignores.


class SplitSummary(BaseModel):
    model_config = ConfigDict(extra="ignore")

    index: int = Field(ge=1)
    duration_seconds: float = Field(ge=0)
    avg_speed_mps: float = Field(ge=0)
    # Optional: older app versions (before #43's configurable splits) never
    # sent this. Constant across every split for a distance-based
    # preference, but varies per split for a time-based one.
    distance_m: float | None = Field(default=None, ge=0, allow_inf_nan=False)
    # Optional: older app versions (before #106) never sent this. Null when
    # the split had no target (no split-targets feature in use, or a custom
    # plan's rolled-on split beyond the last planned one).
    target_speed_mps: float | None = Field(default=None, ge=0, allow_inf_nan=False)
    # Optional (API level 7, issue #226): how the target was judged. Null
    # when the split had no target, or from an app older than #226.
    target_mode: TargetMode | None = None
    # Optional (API level 13, issue #249): the heart rate target the split
    # was judged on, in whole bpm, either end open. Both null when the split
    # had none, or from an app older than #249.
    hr_target_min_bpm: int | None = Field(default=None, ge=0)
    hr_target_max_bpm: int | None = Field(default=None, ge=0)


class ActivitySource(BaseModel):
    model_config = ConfigDict(extra="ignore")

    platform: str
    app_version: str


class ActivitySummary(BaseModel):
    """The phone's own numbers, uploaded verbatim — mirrors LiveMetrics.
    See docs/WEB-PLAN.md §5.3."""

    model_config = ConfigDict(extra="ignore")

    client_activity_id: str
    activity_type: Literal["running", "cycling", "walking"]
    started_at: datetime
    ended_at: datetime
    moving_seconds: float = Field(ge=0, allow_inf_nan=False)
    distance_meters: float = Field(ge=0, allow_inf_nan=False)
    avg_speed_mps: float | None = Field(default=None, ge=0, allow_inf_nan=False)
    # Optional: older app versions (before #106) never sent these.
    max_speed_mps: float | None = Field(default=None, ge=0, allow_inf_nan=False)
    elevation_gain_meters: float = Field(default=0, ge=0, allow_inf_nan=False)
    splits: list[SplitSummary] = Field(default_factory=list, max_length=SPLITS_MAX_COUNT)
    source: ActivitySource


def known_summary_fields(raw: dict[str, Any]) -> dict[str, Any]:
    """The uploaded summary JSON minus any field this server doesn't know.

    Uploads store the phone's summary verbatim as ``client_summary`` (original
    values and formatting intact), but request models now ignore unknown
    fields rather than rejecting them — so strip those here too, keeping the
    stored record limited to what this server actually understands. Call only
    after ``ActivitySummary`` validation has passed (shapes are assumed valid).
    """

    def pick(model: type[BaseModel], data: dict[str, Any]) -> dict[str, Any]:
        return {key: value for key, value in data.items() if key in model.model_fields}

    known = pick(ActivitySummary, raw)
    known["source"] = pick(ActivitySource, raw["source"])
    if "splits" in raw:
        known["splits"] = [pick(SplitSummary, split) for split in raw["splits"]]
    return known


# --- Auth ---


class LoginRequest(BaseModel):
    model_config = ConfigDict(extra="ignore")

    email: str
    password: str = Field(max_length=PASSWORD_MAX_LENGTH)
    device_name: str = Field(min_length=1, max_length=NAME_MAX_LENGTH)

    @field_validator("email")
    @classmethod
    def _normalize_email(cls, value: str) -> str:
        # Login intentionally accepts a malformed-looking email rather than
        # rejecting it here — the generic "invalid credentials" message
        # (docs/WEB-PLAN.md §5.6) must not distinguish "bad email shape" from
        # "wrong password", or it becomes a user-enumeration/format oracle.
        # Just lowercase+trim so lookups still match what registration stored.
        return value.strip().lower()

    @field_validator("device_name")
    @classmethod
    def _strip_device_name(cls, value: str) -> str:
        stripped = value.strip()
        if not stripped:
            raise ValueError("device_name must not be blank")
        return stripped


class UserOut(BaseModel):
    id: str
    email: str
    display_name: str
    is_admin: bool


class DeviceOut(BaseModel):
    id: str
    name: str
    created_at: datetime
    last_used_at: datetime | None


class LoginResponse(BaseModel):
    token: str
    device: DeviceOut
    user: UserOut


class ChangePasswordRequest(BaseModel):
    model_config = ConfigDict(extra="ignore")

    current_password: str = Field(max_length=PASSWORD_MAX_LENGTH)
    new_password: str

    @field_validator("new_password")
    @classmethod
    def _validate_new_password(cls, value: str) -> str:
        try:
            return validate_password(value)
        except ValidationFailedError as exc:
            raise ValueError(str(exc)) from exc


# --- Activities ---


class TagOut(BaseModel):
    id: str
    name: str


class AddTagRequest(BaseModel):
    model_config = ConfigDict(extra="ignore")

    name: str = Field(max_length=TAG_NAME_MAX_LENGTH)


class ActivityListItem(BaseModel):
    id: str
    activity_type: Literal["running", "cycling", "walking"]
    started_at: datetime
    ended_at: datetime
    title: str | None
    distance_meters: float
    moving_seconds: float
    tags: list[TagOut]


class ActivityListResponse(BaseModel):
    activities: list[ActivityListItem]
    next_cursor: str | None


class AnalysisOut(BaseModel):
    status: Literal["pending", "done", "failed"]
    result: dict[str, Any] | None = None


class SplitPlanOut(BaseModel):
    """The split plan an activity was uploaded with (issue #100) — mirrors
    Activity.split_plan/app.analysis.gpx_parser.SplitPlanData. None on
    ActivityOut for an activity with no plan at all (an old upload, or a
    plain rolling preference with no target)."""

    rolling_target_mps: float | None
    # (size, target) pairs, splits 1..N of a custom plan; empty for a
    # rolling plan. Size is metres/seconds per the activity's own
    # split_type; target is null for an untargeted custom split.
    custom_splits: list[tuple[float, float | None]]
    targets_as: Literal["pace", "speed"]
    # Issue #226 (API level 7): how rolling_target_mps is judged, and one
    # mode per custom split (empty when every target is "exact").
    rolling_target_mode: TargetMode = "exact"
    custom_target_modes: list[TargetMode] = Field(default_factory=list)
    # Issue #254 (API level 8): judge the targets on grade adjusted pace.
    targets_on_gap: bool = False


class HrTargetIn(BaseModel):
    """A split's heart rate target in a run plan (issue #308, API level 14,
    docs/HR-SPLIT-TARGETS-PLAN.md D1/D3): a bpm range with either end
    optional, or a zone with a bound. A zone is stored as the zone, never as
    one user's bpm: the app turns it into bpm from the runner's zones at
    Start. A zone wins over any bpm sent beside it."""

    model_config = ConfigDict(extra="ignore")

    min_bpm: int | None = Field(
        default=None, ge=HR_TARGET_MIN_BPM, le=HR_TARGET_MAX_BPM, strict=True
    )
    max_bpm: int | None = Field(
        default=None, ge=HR_TARGET_MIN_BPM, le=HR_TARGET_MAX_BPM, strict=True
    )
    zone: int | None = Field(default=None, ge=1, le=ZONE_COUNT, strict=True)
    # Only for a zone ("in" when left out); null for a bpm range.
    bound: HrZoneBound | None = None

    @model_validator(mode="after")
    def _validate_shape(self) -> "HrTargetIn":
        if self.zone is not None:
            self.min_bpm = self.max_bpm = None
            self.bound = self.bound or "in"
            return self
        self.bound = None
        if self.min_bpm is None and self.max_bpm is None:
            raise ValueError("A heart rate target needs a zone, or a lowest or highest bpm")
        if self.min_bpm is not None and self.max_bpm is not None and self.min_bpm >= self.max_bpm:
            raise ValueError("A heart rate target's lowest bpm must be below its highest")
        return self

    def stored(self) -> dict[str, object]:
        """The run plan format: {"zone", "bound"} or {"min_bpm", "max_bpm"},
        a missing end left out, as the app writes it."""
        if self.zone is not None:
            return {"zone": self.zone, "bound": self.bound}
        return {
            k: v for k, v in (("min_bpm", self.min_bpm), ("max_bpm", self.max_bpm)) if v is not None
        }


def _stored_hr(target: HrTargetIn | None) -> dict[str, object] | None:
    return target.stored() if target is not None else None


class SplitLayoutSplit(BaseModel):
    """One single split in a saved config's editor layout (issue #233)."""

    model_config = ConfigDict(extra="ignore")

    split: tuple[float, float | None]
    # Issue #277 (API level 11): the split's pace name, or null for a plain
    # number. A sibling key, not a third tuple element, so older apps reading
    # the [size, target] pair are unaffected.
    pace: str | None = None
    # Issue #308 (API level 14): the split's heart rate target, the same way.
    hr_target: HrTargetIn | None = None


class SplitLayoutRepeat(BaseModel):
    """`repeat x [splits...]` in a saved config's editor layout (issue #233),
    e.g. 5 x [3:00 @ 10 km/h, 2:00 @ 7 km/h]."""

    model_config = ConfigDict(extra="ignore")

    repeat: int = Field(ge=1, le=SPLIT_CONFIG_MAX_CUSTOM_SPLITS)
    splits: list[tuple[float, float | None]] = Field(
        min_length=1, max_length=SPLIT_CONFIG_MAX_CUSTOM_SPLITS
    )
    # Issue #277 (API level 11): one pace name (or null) per split in the
    # block; null/omitted means plain numbers throughout.
    paces: list[str | None] | None = Field(default=None, max_length=SPLIT_CONFIG_MAX_CUSTOM_SPLITS)
    # Issue #308 (API level 14): one heart rate target (or null) per split in
    # the block; null/omitted means none.
    hr_targets: list[HrTargetIn | None] | None = Field(
        default=None, max_length=SPLIT_CONFIG_MAX_CUSTOM_SPLITS
    )


class RunPaceIn(BaseModel):
    """One of a run plan's own named paces (issue #277): free-form name,
    target speed in m/s."""

    model_config = ConfigDict(extra="ignore")

    name: str = Field(max_length=200)
    target_mps: float = Field(gt=0, allow_inf_nan=False)


class SplitPlanIn(BaseModel):
    """A client-supplied split plan (issue #126) — the same five fields as
    SplitPlanOut/app.analysis.gpx_parser.SplitPlanData, but as an untrusted
    write-side model with real validation, used to create/update a
    SplitConfig. Unlike SplitPlanOut (built server-side from a parsed GPX,
    never re-validated) this is the boundary that stops a malformed plan —
    negative sizes, an over-long custom list, both/neither of rolling vs
    custom — from ever reaching the database. Mirrors mobile's
    SplitPlan.fromJson validation exactly (see
    docs/SPLIT-CONFIGS-PLAN.md §2.2)."""

    model_config = ConfigDict(extra="ignore")

    split_type: Literal["distance_km", "distance_mi", "time_min"]
    split_value: int = Field(gt=0)
    rolling_target_mps: float | None = Field(default=None, gt=0, allow_inf_nan=False)
    custom_splits: list[tuple[float, float | None]] = Field(
        default_factory=list, max_length=SPLIT_CONFIG_MAX_CUSTOM_SPLITS
    )
    targets_as: Literal["pace", "speed"] = "pace"
    # Issue #226 (API level 7): how the targets are judged. One mode per
    # custom split when given (null = every target "exact"). Modes aren't
    # part of `layout`, which carries sizes and targets only.
    rolling_target_mode: TargetMode = "exact"
    custom_target_modes: list[TargetMode] | None = Field(
        default=None, max_length=SPLIT_CONFIG_MAX_CUSTOM_SPLITS
    )
    # Issue #254 (API level 8): judge the targets on grade adjusted pace
    # rather than actual pace, on runs and walks with altitude. Omitted
    # means false: the server never applies the user's default itself, so
    # an older app saving a plan back can't switch it on unasked.
    targets_on_gap: bool = False
    # How an editor groups custom_splits into repeat blocks (issue #233).
    # custom_splits stays the expanded list that runs, so older apps and the
    # analyzer never need this; when given it must expand to exactly
    # custom_splits. A layout with no repeat block carries nothing the flat
    # list doesn't, so it's normalised to None.
    layout: list[SplitLayoutSplit | SplitLayoutRepeat] | None = Field(
        default=None, max_length=SPLIT_CONFIG_MAX_CUSTOM_SPLITS
    )
    # Issue #277 (API level 11, docs/RUN-PACES-PLAN.md): named paces. The run
    # plan's own paces; then, in place of a number, a pace name per custom
    # split (parallel to custom_splits, null = a plain number) or for the
    # rolling target. A name is a core pace key (walk, slow_run, fast_run,
    # sprint: the user's own, from Settings) or one of `paces`. Responses
    # always carry the resolved numbers too, so older apps keep working.
    paces: list[RunPaceIn] | None = Field(default=None, max_length=RUN_PACES_MAX)
    rolling_target_pace: str | None = None
    custom_target_paces: list[str | None] | None = Field(
        default=None, max_length=SPLIT_CONFIG_MAX_CUSTOM_SPLITS
    )
    # Issue #308 (API level 14, docs/HR-SPLIT-TARGETS-PLAN.md): heart rate
    # targets, the rolling plan's or one per custom split (null = none), in
    # the same parallel-list pattern as custom_target_paces. Zones are kept
    # as zones; older apps ignore these fields, and refuse to save a plan
    # with heart rate targets to a server below this level.
    rolling_hr_target: HrTargetIn | None = None
    custom_hr_targets: list[HrTargetIn | None] | None = Field(
        default=None, max_length=SPLIT_CONFIG_MAX_CUSTOM_SPLITS
    )

    @field_validator("custom_splits")
    @classmethod
    def _validate_custom_splits(
        cls, value: list[tuple[float, float | None]]
    ) -> list[tuple[float, float | None]]:
        for size, target in value:
            if not (size > 0) or not math.isfinite(size):
                raise ValueError("Each custom split's size must be greater than 0")
            if target is not None and (not (target > 0) or not math.isfinite(target)):
                raise ValueError("Each custom split's target must be greater than 0")
        return value

    @model_validator(mode="after")
    def _validate_rolling_vs_custom(self) -> "SplitPlanIn":
        # Mirrors mobile's SplitPlan: rolling_target_mps only ever applies to
        # a rolling plan (empty custom_splits) — a custom plan's per-split
        # targets are the only targets that apply once it is non-empty (see
        # SplitPlan.targetOf). Silently accepting both would let a client
        # send a rolling_target_mps that the server (and every other client)
        # would then ignore without any indication why.
        if self.custom_splits and self.rolling_target_mps is not None:
            raise ValueError("rolling_target_mps must not be set when custom_splits is non-empty")
        return self

    @model_validator(mode="after")
    def _validate_target_modes(self) -> "SplitPlanIn":
        modes = self.custom_target_modes
        if modes is not None and len(modes) != len(self.custom_splits):
            raise ValueError("custom_target_modes must have one entry per custom split")
        # Nothing but "exact" says nothing the plan didn't already; dropping
        # it keeps such a plan stored exactly as before #226.
        if modes is not None and all(m == "exact" for m in modes):
            self.custom_target_modes = None
        return self

    @model_validator(mode="after")
    def _validate_paces(self) -> "SplitPlanIn":
        """Names must be valid and unique, and every reference must name a
        core pace or one of the plan's own (P4). A run plan pace's slot takes
        the pace's value. A core pace's slot is left as sent: storage nulls it
        (split_plan_in_to_json), but nulling it here would also wipe the
        resolved numbers when FastAPI re-validates a response."""
        own: dict[str, float] = {}
        seen: set[str] = set()
        for pace in self.paces or []:
            pace.name = pace.name.strip()
            error = pace_name_error(pace.name)
            if error is not None:
                raise ValueError(error)
            if pace.name.casefold() in seen:
                raise ValueError(f'Two paces are named "{pace.name}"')
            seen.add(pace.name.casefold())
            own[pace.name] = pace.target_mps
        if not self.paces:
            self.paces = None

        def check(name: str | None) -> str | None:
            if name is not None and name not in own and not is_core_pace(name):
                raise ValueError(f'Unknown pace "{name}": define it in the run plan\'s paces')
            return name

        def value(name: str | None, current: float | None) -> float | None:
            return own[name] if name is not None and name in own else current

        if self.rolling_target_pace is not None:
            if self.custom_splits:
                raise ValueError(
                    "rolling_target_pace must not be set when custom_splits is non-empty"
                )
            check(self.rolling_target_pace)
            self.rolling_target_mps = value(self.rolling_target_pace, self.rolling_target_mps)

        names = self.custom_target_paces
        if names is not None:
            if len(names) != len(self.custom_splits):
                raise ValueError("custom_target_paces must have one entry per custom split")
            for name in names:
                check(name)
            self.custom_splits = [
                (size, value(name, target))
                for (size, target), name in zip(self.custom_splits, names, strict=True)
            ]
            if all(name is None for name in names):
                self.custom_target_paces = None

        layout_names: list[str | None] = []
        for entry in self.layout or []:
            if isinstance(entry, SplitLayoutRepeat):
                block = entry.paces
                if block is not None and len(block) != len(entry.splits):
                    raise ValueError("A repeat block's paces must have one entry per split")
                block = block or [None] * len(entry.splits)
                for name in block:
                    check(name)
                entry.splits = [
                    (size, value(name, target))
                    for (size, target), name in zip(entry.splits, block, strict=True)
                ]
                entry.paces = block if any(n is not None for n in block) else None
                layout_names.extend(block * entry.repeat)
            else:
                check(entry.pace)
                entry.split = (entry.split[0], value(entry.pace, entry.split[1]))
                layout_names.append(entry.pace)
        if self.layout and any(isinstance(e, SplitLayoutRepeat) for e in self.layout):
            expected = self.custom_target_paces or [None] * len(self.custom_splits)
            if len(layout_names) == len(expected) and layout_names != list(expected):
                raise ValueError("layout paces must match custom_target_paces")
        return self

    @model_validator(mode="after")
    def _validate_hr_targets(self) -> "SplitPlanIn":
        """The same rules as pace names: the rolling target only on a rolling
        plan, one entry per custom split (all-null dropped), and a layout's
        targets must expand to exactly custom_hr_targets."""
        if self.rolling_hr_target is not None and self.custom_splits:
            raise ValueError("rolling_hr_target must not be set when custom_splits is non-empty")
        targets = self.custom_hr_targets
        if targets is not None:
            if len(targets) != len(self.custom_splits):
                raise ValueError("custom_hr_targets must have one entry per custom split")
            if all(t is None for t in targets):
                self.custom_hr_targets = None

        layout_targets: list[HrTargetIn | None] = []
        for entry in self.layout or []:
            if isinstance(entry, SplitLayoutRepeat):
                block = entry.hr_targets
                if block is not None and len(block) != len(entry.splits):
                    raise ValueError("A repeat block's hr_targets must have one entry per split")
                block = block or [None] * len(entry.splits)
                entry.hr_targets = block if any(t is not None for t in block) else None
                layout_targets.extend(block * entry.repeat)
            else:
                layout_targets.append(entry.hr_target)
        if self.layout and any(isinstance(e, SplitLayoutRepeat) for e in self.layout):
            expected = self.custom_hr_targets or [None] * len(self.custom_splits)
            if len(layout_targets) == len(expected) and layout_targets != list(expected):
                raise ValueError("layout hr targets must match custom_hr_targets")
        return self

    @model_validator(mode="after")
    def _validate_layout(self) -> "SplitPlanIn":
        if self.layout is None:
            return self
        if not any(isinstance(e, SplitLayoutRepeat) for e in self.layout):
            self.layout = None
            return self
        if not self.custom_splits:
            raise ValueError("layout must not be set for a rolling plan")
        # Check the size arithmetically before expanding, so a huge repeat
        # count can't allocate a huge list.
        expanded_length = sum(
            e.repeat * len(e.splits) if isinstance(e, SplitLayoutRepeat) else 1 for e in self.layout
        )
        if expanded_length != len(self.custom_splits) or (
            expand_layout(self.layout) != list(self.custom_splits)
        ):
            raise ValueError("layout must expand to exactly custom_splits")
        return self


def split_plan_in_to_json(plan: SplitPlanIn) -> dict[str, object]:
    """The JSON stored in SplitConfig.plan. `layout` is only written when the
    plan has repeat blocks, so a flat plan is stored exactly as before."""
    stored: dict[str, object] = {
        "split_type": plan.split_type,
        "split_value": plan.split_value,
        "rolling_target_mps": plan.rolling_target_mps,
        "custom_splits": [[size, target] for size, target in plan.custom_splits],
        "targets_as": plan.targets_as,
    }
    # Target modes (issue #226) only when some target isn't "exact".
    if plan.rolling_target_mode != "exact" and (
        plan.rolling_target_mps is not None or plan.rolling_target_pace is not None
    ):
        stored["rolling_target_mode"] = plan.rolling_target_mode
    if plan.custom_target_modes is not None:
        stored["custom_target_modes"] = list(plan.custom_target_modes)
    # Issue #254, only when set, so a plan without it is stored as before.
    if plan.targets_on_gap:
        stored["targets_on_gap"] = True

    # Issue #277: pace names, only when used. A core pace's slot is stored
    # as null, so a stored plan (or a template, or an export) never holds one
    # user's own pace; responses fill it in per reader (app.paces.resolve_plan).
    def stored_target(name: str | None, target: float | None) -> float | None:
        return None if is_core_pace(name) else target

    if plan.paces:
        stored["paces"] = [{"name": p.name, "target_mps": p.target_mps} for p in plan.paces]
    if plan.rolling_target_pace is not None:
        stored["rolling_target_pace"] = plan.rolling_target_pace
        stored["rolling_target_mps"] = stored_target(
            plan.rolling_target_pace, plan.rolling_target_mps
        )
    names = plan.custom_target_paces
    if names is not None:
        stored["custom_target_paces"] = list(names)
        stored["custom_splits"] = [
            [size, stored_target(name, target)]
            for (size, target), name in zip(plan.custom_splits, names, strict=True)
        ]
    # Issue #308: heart rate targets, only when set.
    if plan.rolling_hr_target is not None and not plan.custom_splits:
        stored["rolling_hr_target"] = plan.rolling_hr_target.stored()
    if plan.custom_hr_targets is not None:
        stored["custom_hr_targets"] = [_stored_hr(t) for t in plan.custom_hr_targets]
    if plan.layout is not None:
        layout: list[dict[str, object]] = []
        for e in plan.layout:
            if isinstance(e, SplitLayoutRepeat):
                block = e.paces or [None] * len(e.splits)
                item: dict[str, object] = {
                    "repeat": e.repeat,
                    "splits": [
                        [size, stored_target(name, target)]
                        for (size, target), name in zip(e.splits, block, strict=True)
                    ],
                }
                if e.paces is not None:
                    item["paces"] = list(e.paces)
                if e.hr_targets is not None:
                    item["hr_targets"] = [_stored_hr(t) for t in e.hr_targets]
            else:
                item = {"split": [e.split[0], stored_target(e.pace, e.split[1])]}
                if e.pace is not None:
                    item["pace"] = e.pace
                if e.hr_target is not None:
                    item["hr_target"] = e.hr_target.stored()
            layout.append(item)
        stored["layout"] = layout
    return stored


def expand_layout(
    layout: list[SplitLayoutSplit | SplitLayoutRepeat],
) -> list[tuple[float, float | None]]:
    """The flat custom_splits a layout stands for, in run order."""
    expanded: list[tuple[float, float | None]] = []
    for entry in layout:
        if isinstance(entry, SplitLayoutRepeat):
            expanded.extend(list(entry.splits) * entry.repeat)
        else:
            expanded.append(entry.split)
    return expanded


class SplitConfigSourceRef(BaseModel):
    id: str
    name: str


class SplitConfigOut(BaseModel):
    """A saved, named split plan (issue #126).

    plan is typed as SplitPlanIn, not SplitPlanOut — unlike an activity's
    split_plan (where split_type/split_value already live on separate
    Activity columns, so SplitPlanOut only needs the other three fields), a
    SplitConfig is a standalone plan with nothing else to fall back on: its
    plan JSON carries split_type/split_value directly, and SplitPlanIn is
    the model with all five fields plus the validation new plan data must
    already have passed to be stored here."""

    id: str
    name: str
    plan: SplitPlanIn
    created_at: datetime
    updated_at: datetime
    # Split library (issue #143, API level 4). Absent from older servers, so
    # apps read them as optional.
    uid: str | None = None
    # Own configs: the folder as typed. Templates: the folder's path in the
    # repo ("" for the repo's top folder); show folder_name instead.
    folder: str | None = None
    folder_name: str | None = None
    # A template: PATCH/DELETE refuse it with 403, so older apps treat it
    # as load-only. Still true once it's modified.
    read_only: bool = False
    source: SplitConfigSourceRef | None = None
    # Editable templates (issue #298, API level 12). `name` and `plan` above
    # are always the effective (customised) ones. A customisable config is
    # changed through /{id}/customisation, not PATCH.
    customisable: bool = False
    # A template with the user's changes saved on top of its original.
    modified: bool = False
    # The modified template's original changed in its repo since then.
    original_updated: bool = False
    # A modified template's original name (what Reset goes back to).
    original_name: str | None = None
    # An own config that used to be a modified template: why it moved to the
    # default folder (its file was deleted upstream, or its repo removed).
    template_note: str | None = None


class SplitConfigListResponse(BaseModel):
    configs: list[SplitConfigOut]


def _clean_folder_field(value: str | None) -> str | None:
    if value is None:
        return None
    stripped = " ".join(value.split())
    return stripped or None


class SplitConfigCreateRequest(BaseModel):
    model_config = ConfigDict(extra="ignore")

    name: str = Field(min_length=1, max_length=SPLIT_CONFIG_NAME_MAX_LENGTH)
    plan: SplitPlanIn
    # When true and a config with this name already exists for the caller,
    # overwrite it in place (same id, bumped updated_at) instead of
    # rejecting with 409 — see docs/SPLIT-CONFIGS-PLAN.md §3.
    overwrite: bool = False
    # Issue #143 (API level 4): the folder to file it in; blank = none. When
    # overwriting, an omitted folder keeps the existing one.
    folder: str | None = Field(default=None, max_length=SPLIT_CONFIG_NAME_MAX_LENGTH)

    @field_validator("name")
    @classmethod
    def _strip_name(cls, value: str) -> str:
        stripped = value.strip()
        if not stripped:
            raise ValueError("name must not be blank")
        return stripped

    @field_validator("folder")
    @classmethod
    def _folder(cls, value: str | None) -> str | None:
        return _clean_folder_field(value)


class SplitConfigPatchRequest(BaseModel):
    model_config = ConfigDict(extra="ignore")

    name: str | None = Field(default=None, min_length=1, max_length=SPLIT_CONFIG_NAME_MAX_LENGTH)
    plan: SplitPlanIn | None = None
    # Issue #143 (API level 4): omitted = unchanged, "" = no folder.
    folder: str | None = Field(default=None, max_length=SPLIT_CONFIG_NAME_MAX_LENGTH)

    @field_validator("name")
    @classmethod
    def _strip_name(cls, value: str | None) -> str | None:
        if value is None:
            return None
        stripped = value.strip()
        if not stripped:
            raise ValueError("name must not be blank")
        return stripped


class SplitConfigCustomiseRequest(BaseModel):
    """Saves a customisation of a template (issue #298). Omitted fields
    keep their current (effective) value. There's no folder: a template's
    folder is its repo's (T1); copy it to move it."""

    model_config = ConfigDict(extra="ignore")

    name: str | None = Field(default=None, min_length=1, max_length=SPLIT_CONFIG_NAME_MAX_LENGTH)
    plan: SplitPlanIn | None = None

    @field_validator("name")
    @classmethod
    def _strip_name(cls, value: str | None) -> str | None:
        if value is None:
            return None
        stripped = value.strip()
        if not stripped:
            raise ValueError("name must not be blank")
        return stripped


class SplitConfigCopyRequest(BaseModel):
    """Copies a config into the caller's own configs, in the default folder
    (issue #298, T8): a template's repo version (`original`) or its
    current, possibly customised, one."""

    model_config = ConfigDict(extra="ignore")

    version: Literal["original", "current"] = "current"


class SplitConfigImportResponse(BaseModel):
    """Result of importing a split config file (issue #143)."""

    created: int
    updated: int
    # "Old name → new name" for each config renamed because its name was taken.
    renamed: list[str]
    # One message per entry that couldn't be imported.
    errors: list[str]


class SplitSourceFolderOut(BaseModel):
    id: str
    folder: str
    name: str
    description: str | None
    enabled: bool
    template_count: int


class SplitSourceOut(BaseModel):
    """A split template repo the user subscribes to (issue #143). The access
    token is never returned, only whether one is set."""

    id: str
    name: str
    url: str
    host_kind: Literal["github", "gitlab", "gitea"]
    ref: str
    path: str
    enabled: bool
    is_default: bool
    has_token: bool
    last_synced_at: datetime | None
    last_commit: str | None
    last_error: str | None
    warnings: list[str]
    folders: list[SplitSourceFolderOut]


class SplitSourceListResponse(BaseModel):
    sources: list[SplitSourceOut]
    # Whether this server lets users add their own repos.
    can_add: bool


class SplitSourceCreateRequest(BaseModel):
    model_config = ConfigDict(extra="ignore")

    url: str = Field(min_length=1, max_length=500)
    # Omitted: github.com/gitlab.com by name, anything else Gitea/Forgejo.
    host_kind: Literal["github", "gitlab", "gitea"] | None = None
    ref: str = Field(default="main", max_length=200)
    path: str = Field(default="splits", max_length=500)
    name: str | None = Field(default=None, max_length=SPLIT_CONFIG_NAME_MAX_LENGTH)
    token: str | None = Field(default=None, max_length=1000)


class SplitSourcePatchRequest(BaseModel):
    model_config = ConfigDict(extra="ignore")

    name: str | None = Field(default=None, max_length=SPLIT_CONFIG_NAME_MAX_LENGTH)
    ref: str | None = Field(default=None, max_length=200)
    path: str | None = Field(default=None, max_length=500)
    # A new token replaces the stored one; clear_token removes it.
    token: str | None = Field(default=None, max_length=1000)
    clear_token: bool = False
    enabled: bool | None = None


class SplitSourceFolderPatchRequest(BaseModel):
    model_config = ConfigDict(extra="ignore")

    enabled: bool


class SplitSourceSyncResponse(BaseModel):
    ok: bool
    added: int
    updated: int
    removed: int
    error: str | None
    source: SplitSourceOut


class ActivityOut(BaseModel):
    id: str
    client_activity_id: str
    activity_type: Literal["running", "cycling", "walking"]
    started_at: datetime
    ended_at: datetime
    title: str | None
    notes: str | None
    device_name: str | None
    client_summary: dict[str, Any]
    source_platform: str
    source_app_version: str
    created_at: datetime
    updated_at: datetime
    analysis: AnalysisOut
    tags: list[TagOut]
    split_plan: SplitPlanOut | None = None


class ActivityPatchRequest(BaseModel):
    model_config = ConfigDict(extra="ignore")

    title: str | None = Field(default=None, max_length=TITLE_MAX_LENGTH)
    notes: str | None = Field(default=None, max_length=NOTES_MAX_LENGTH)
    device_name: str | None = Field(default=None, max_length=NAME_MAX_LENGTH)


class TrackPointOut(BaseModel):
    lat: float
    lon: float
    ele: float | None
    t: float


class TrackOut(BaseModel):
    segments: list[list[TrackPointOut]]


class ExportRequest(BaseModel):
    model_config = ConfigDict(extra="ignore")

    # None means "export every activity the caller owns".
    activity_ids: list[str] | None = None


class ExportManifestEntry(BaseModel):
    """One activity's metadata inside an export archive's manifest.json —
    deliberately excludes server-assigned fields (id, gpx_sha256/bytes,
    created_at/updated_at) since import re-derives all of those."""

    client_activity_id: str
    activity_type: Literal["running", "cycling", "walking"]
    started_at: datetime
    ended_at: datetime
    title: str | None
    notes: str | None
    device_name: str | None = None
    client_summary: dict[str, Any]
    source_platform: str
    source_app_version: str
    gpx_filename: str
    # Issue #190. Defaulted so archives from older servers still import.
    is_virtual: bool = False


class ExportManifest(BaseModel):
    activities: list[ExportManifestEntry]


class ImportResultItem(BaseModel):
    client_activity_id: str
    status: Literal["imported", "skipped", "failed"]
    reason: str | None = None
    # API level 5 (issue #244): true for an existing activity whose GPX a
    # Strava import with update_existing replaced. Its status is "imported"
    # rather than a new enum value, which a client written against the
    # older contract might not handle (VERSIONING.md §5).
    updated: bool = False


class ImportResult(BaseModel):
    imported: int
    skipped: int
    failed: int
    items: list[ImportResultItem]
    # API level 5 (issue #244): see ImportResultItem.status.
    updated: int = 0


class StravaImportJobCreated(BaseModel):
    """Returned by POST /activities/import/strava (202 Accepted): the client
    polls GET /activities/import/strava/{job_id}/status for progress/result,
    mirroring the web app's own background-job flow for the same import."""

    job_id: str
    total: int


class StravaImportJobStatus(BaseModel):
    status: Literal["pending", "running", "done", "error"]
    processed: int
    total: int
    error: str | None = None
    result: ImportResult | None = None


# --- Admin ---


class AdminUserOut(BaseModel):
    id: str
    email: str
    display_name: str
    is_admin: bool
    disabled: bool
    activity_count: int
    last_activity_at: datetime | None
    created_at: datetime


class AdminCreateUserRequest(BaseModel):
    model_config = ConfigDict(extra="ignore")

    email: str = Field(max_length=EMAIL_MAX_LENGTH)
    display_name: str = Field(min_length=1, max_length=NAME_MAX_LENGTH)
    password: str
    is_admin: bool = False

    @field_validator("email")
    @classmethod
    def _normalize_email(cls, value: str) -> str:
        try:
            return normalize_email(value)
        except ValidationFailedError as exc:
            raise ValueError(str(exc)) from exc

    @field_validator("display_name")
    @classmethod
    def _strip_display_name(cls, value: str) -> str:
        try:
            return validate_name(value, field="Display name")
        except ValidationFailedError as exc:
            raise ValueError(str(exc)) from exc

    @field_validator("password")
    @classmethod
    def _validate_password(cls, value: str) -> str:
        try:
            return validate_password(value)
        except ValidationFailedError as exc:
            raise ValueError(str(exc)) from exc


class AdminPatchUserRequest(BaseModel):
    model_config = ConfigDict(extra="ignore")

    display_name: str | None = Field(default=None, max_length=NAME_MAX_LENGTH)
    is_admin: bool | None = None
    disabled: bool | None = None

    @field_validator("display_name")
    @classmethod
    def _strip_display_name(cls, value: str | None) -> str | None:
        if value is None:
            return None
        try:
            return validate_name(value, field="Display name")
        except ValidationFailedError as exc:
            raise ValueError(str(exc)) from exc


class AdminSetPasswordRequest(BaseModel):
    model_config = ConfigDict(extra="ignore")

    new_password: str

    @field_validator("new_password")
    @classmethod
    def _validate_new_password(cls, value: str) -> str:
        try:
            return validate_password(value)
        except ValidationFailedError as exc:
            raise ValueError(str(exc)) from exc


class ServerInfoOut(BaseModel):
    version: str
    api_level: int
    min_app_api_level: int


# --- live tracking and sharing (issue #130, API level 2) -------------------


class UserDirectoryEntry(BaseModel):
    """Another user, as anyone signed in may see them: never their email."""

    id: str
    display_name: str


class UserDirectoryResponse(BaseModel):
    users: list[UserDirectoryEntry]


class ShareOut(BaseModel):
    viewer_id: str
    display_name: str
    can_view_live: bool
    can_view_history: bool


class MySharesResponse(BaseModel):
    live_sharing_paused: bool
    shares: list[ShareOut]


class HeartRateZonesSetting(BaseModel):
    """A user's own heart rate zones (issue #248, API level 9): the floor of
    each of the five zones, as `basis` says. `percent_max_hr` is % of max HR
    (the default, 50/60/70/80/90); `percent_hr_reserve` is % of heart rate
    reserve (Karvonen: resting + (max - resting) * pct / 100), which falls
    back to % of max HR while no resting HR is set; `bpm` is the floors
    themselves, needing no max HR. Floors are whole numbers, strictly
    increasing, 0-100 for a % basis and 30-240 for bpm."""

    model_config = ConfigDict(extra="ignore")

    basis: ZoneBasis
    floors: list[int] = Field(min_length=5, max_length=5)

    @model_validator(mode="after")
    def _valid_floors(self) -> "HeartRateZonesSetting":
        error = zone_scheme_error(self.basis, self.floors)
        if error is not None:
            raise ValueError(error)
        return self


class CorePaces(BaseModel):
    """The user's four core paces (issue #277, API level 11), m/s each; null
    means not set. Run plans reference them by key. None is set by default."""

    model_config = ConfigDict(extra="ignore")

    walk: float | None = Field(default=None, gt=0, allow_inf_nan=False)
    slow_run: float | None = Field(default=None, gt=0, allow_inf_nan=False)
    fast_run: float | None = Field(default=None, gt=0, allow_inf_nan=False)
    sprint: float | None = Field(default=None, gt=0, allow_inf_nan=False)


class UserSettingsResponse(BaseModel):
    """The caller's settings (issue #245, API level 6). Zones are worked out
    from the effective max HR: `max_hr_bpm` when set, otherwise
    `observed_max_hr_bpm`."""

    # Set by the user; null means "use the highest recorded".
    max_hr_bpm: int | None
    # Highest heart rate held for ~10 s in any activity in the past year
    # (read-only); null when none has heart rate.
    observed_max_hr_bpm: int | None
    # Issue #254 (API level 8): whether new split plans judge their targets
    # on grade adjusted pace. Clients apply it when creating a plan; each
    # plan's own targets_on_gap is what counts.
    split_targets_on_gap_default: bool = False
    # Issue #248 (API level 9): resting heart rate, for zones on % of heart
    # rate reserve. Null when not set.
    resting_hr_bpm: int | None = None
    # Issue #248 (API level 9): the user's own zones; null means the default,
    # 50/60/70/80/90 % of max HR.
    hr_zones: HeartRateZonesSetting | None = None
    # Issue #277 (API level 11): core paces for run plans.
    core_paces: CorePaces = Field(default_factory=CorePaces)


class UserSettingsPatch(BaseModel):
    """Only the fields present change, so an older app can never clear a
    setting it doesn't know about. `max_hr_bpm: null` clears it (back to the
    highest recorded), `resting_hr_bpm: null` clears it, and `hr_zones: null`
    resets the zones to the default. `core_paces` replaces all four."""

    model_config = ConfigDict(extra="ignore")

    max_hr_bpm: int | None = Field(default=None, ge=MAX_HR_MIN_BPM, le=MAX_HR_MAX_BPM)
    split_targets_on_gap_default: bool = False
    resting_hr_bpm: int | None = Field(default=None, ge=RESTING_HR_MIN_BPM, le=RESTING_HR_MAX_BPM)
    hr_zones: HeartRateZonesSetting | None = None
    # Issue #277: replaces all four core paces; a missing or null one is
    # cleared. Omit the field to leave them alone.
    core_paces: CorePaces | None = None


class LiveSharingRequest(BaseModel):
    """The phone's whole live-sharing setting in one idempotent document, so
    a change queued while offline can be replayed as-is (last write wins).
    Sets the Live grant for exactly `live_viewer_ids`; History is untouched."""

    model_config = ConfigDict(extra="ignore")

    live_sharing_paused: bool
    live_viewer_ids: list[str] = Field(default_factory=list, max_length=LIVE_VIEWERS_MAX)


class LiveSessionIn(BaseModel):
    model_config = ConfigDict(extra="ignore")

    activity_type: Literal["running", "cycling", "walking"]
    # Aware only: a naive time can't be stored (TZDateTime), and must be a 422
    # here rather than a failure at commit time, after the response is sent.
    started_at: AwareDatetime
    split_plan: SplitPlanIn | None = None


class LivePointIn(BaseModel):
    model_config = ConfigDict(extra="ignore")

    t: AwareDatetime  # see LiveSessionIn.started_at
    lat: float = Field(ge=-90, le=90, allow_inf_nan=False)
    lon: float = Field(ge=-180, le=180, allow_inf_nan=False)
    ele: float | None = Field(default=None, ge=-1000, le=10000, allow_inf_nan=False)
    accuracy: float | None = Field(default=None, ge=0, le=100_000, allow_inf_nan=False)
    speed: float | None = Field(default=None, ge=0, le=1000, allow_inf_nan=False)
    # Increments on each resume after a pause.
    segment: int = Field(default=0, ge=0, le=10_000)


class LiveMetricsIn(BaseModel):
    """What the phone currently shows, displayed verbatim on the live page."""

    model_config = ConfigDict(extra="ignore")

    distance_meters: float = Field(ge=0, allow_inf_nan=False)
    elapsed_seconds: float = Field(ge=0, allow_inf_nan=False)
    moving_seconds: float = Field(ge=0, allow_inf_nan=False)
    avg_speed_mps: float | None = Field(default=None, ge=0, allow_inf_nan=False)
    current_speed_mps: float | None = Field(default=None, ge=0, allow_inf_nan=False)
    splits: list[SplitSummary] = Field(default_factory=list, max_length=SPLITS_MAX_COUNT)


class LivePointsIn(BaseModel):
    model_config = ConfigDict(extra="ignore")

    from_index: int = Field(ge=0)
    points: list[LivePointIn] = Field(default_factory=list, max_length=LIVE_POINTS_MAX_PER_REQUEST)
    metrics: LiveMetricsIn | None = None
    state: Literal["active", "paused", "finished"] = "active"


class LiveSessionStateOut(BaseModel):
    """`next_index` is the next point the server expects; the phone resends
    from there. `state` is the server's view of the session."""

    next_index: int
    state: Literal["active", "paused", "finished", "converted"]


class ErrorDetail(BaseModel):
    code: str
    message: str


class ErrorResponse(BaseModel):
    error: ErrorDetail


class LongestActivityResponse(BaseModel):
    """The caller's longest activity of one type over the past `days` days
    (issue #227, API level 10), for the phone's "more than 10% longer than
    your longest run in the last 30 days" warning. The distance and the
    activity fields are null when there's no analysed activity of that type
    in the window."""

    activity_type: str
    days: int
    # Start of the window: activities that started at or after this count.
    since: datetime
    # The server's analysed distance of the longest activity in the window.
    distance_meters: float | None
    activity_id: str | None
    started_at: datetime | None


# --- Training plans (issue #311, API level 15, docs/TRAINING-PLANS-PLAN.md §3.2) ---


class TrainingPlanStepIn(BaseModel):
    """One step of a training plan as the client sends the whole list: `id`
    of an existing step (keeps its ticks), or none for a new one. A step
    left out of the list is removed (its ticks stay in history)."""

    model_config = ConfigDict(extra="ignore")

    id: str | None = Field(default=None, max_length=36)
    # The run plan (saved split config, own or template). Null only for an
    # existing step whose run plan was deleted ("run plan missing").
    split_config_id: str | None = Field(default=None, max_length=36)
    repeats: int = Field(ge=1, le=50)
    label: str | None = Field(default=None, max_length=100)


class TrainingPlanCreateRequest(BaseModel):
    model_config = ConfigDict(extra="ignore")

    name: str = Field(min_length=1, max_length=200)
    description: str | None = Field(default=None, max_length=2000)
    steps: list[TrainingPlanStepIn] = Field(default_factory=list, max_length=200)


class TrainingPlanPatchRequest(BaseModel):
    """Only the fields present change. `steps` is the whole list, in order."""

    model_config = ConfigDict(extra="ignore")

    name: str | None = Field(default=None, min_length=1, max_length=200)
    description: str | None = Field(default=None, max_length=2000)
    steps: list[TrainingPlanStepIn] | None = Field(default=None, max_length=200)


class TrainingPlanStepOut(BaseModel):
    id: str
    uid: str
    position: int
    label: str | None
    repeats: int
    split_config_id: str | None
    # "ok"; "hidden" (a template whose folder or repo is turned off: still
    # runnable, shown so it can be swapped); "missing" (deleted). Clients
    # treat an unknown value as "missing".
    split_config_status: str
    # The run plan's content, for the phone's offline cache (§4.3). Null
    # when missing.
    split_config: SplitConfigOut | None


class TrainingPlanToleranceDetail(BaseModel):
    """The numbers behind a verdict: planned and actual size in `unit`
    ("seconds" or "meters"), and actual/planned."""

    planned: float | None
    actual: float | None
    unit: str | None
    ratio: float | None


class TrainingPlanCompletionOut(BaseModel):
    id: str
    uid: str
    step_id: str
    # Which run of the step, 1 to its repeats.
    repeat: int
    # Null: marked done with no activity (or its activity was deleted).
    activity_id: str | None
    completed_at: datetime
    # "in_tolerance", "too_short" or "no_check"; null when marked done.
    tolerance: str | None
    tolerance_detail: TrainingPlanToleranceDetail | None
    # False for an extra run (a run that already had a tick), a run past a
    # lowered repeat count, or a removed step: kept as history, not counted.
    counted: bool


class TrainingPlanAttemptOut(BaseModel):
    id: str
    uid: str
    training_plan_id: str
    # "active", "completed" or "abandoned".
    status: str
    started_at: datetime
    ended_at: datetime | None
    # The first step with a run not done yet, and that run; null when
    # every step is done.
    next_step_id: str | None
    next_repeat: int | None
    # Counted ticks, and the sum of the steps' repeats ("7 of 27").
    done: int
    total: int
    completions: list[TrainingPlanCompletionOut]


class TrainingPlanOut(BaseModel):
    id: str
    uid: str
    name: str
    description: str | None
    created_at: datetime
    updated_at: datetime
    steps: list[TrainingPlanStepOut]
    active_attempt: TrainingPlanAttemptOut | None
    # The active attempt's next step, or the first step when none is active.
    next_step_id: str | None
    # Templates from a split repo (issue #313, API level 16). Absent from
    # older servers, so apps read them as optional. A template is started
    # like any plan, but PATCH/DELETE refuse it with 403 `read_only`: copy
    # it (POST /{id}/copy) to change it.
    read_only: bool = False
    source: SplitConfigSourceRef | None = None
    # A template's folder: its path in the repo ("" for the top folder) and
    # the name to show. Null for own plans.
    folder: str | None = None
    folder_name: str | None = None


class TrainingPlanListResponse(BaseModel):
    """Own plans, and templates from enabled library folders (plus any
    template with an attempt in progress, whatever its folder's state)."""

    training_plans: list[TrainingPlanOut]


class TrainingPlanImportResponse(BaseModel):
    """Result of importing a training plan file (issue #313)."""

    created: int
    updated: int
    # "Old name → new name" for each plan renamed because its name was taken.
    renamed: list[str]
    # Run plans the file carried that weren't on this server yet, added to
    # the caller's run plans.
    run_plans_created: int
    # One message per entry that couldn't be imported, or step whose run
    # plan couldn't be found.
    errors: list[str]


class TrainingPlanAttemptListResponse(BaseModel):
    """Newest first."""

    attempts: list[TrainingPlanAttemptOut]


class TrainingPlanAttemptStartRequest(BaseModel):
    model_config = ConfigDict(extra="ignore")

    # Client-generated, optional: the same uid again returns that attempt.
    uid: str | None = Field(default=None, max_length=36)


class TrainingPlanAttemptPatchRequest(BaseModel):
    model_config = ConfigDict(extra="ignore")

    status: Literal["abandoned"]


class TrainingPlanCompletionPutRequest(BaseModel):
    model_config = ConfigDict(extra="ignore")

    step_id: str = Field(max_length=36)
    # Which run of the step, 1 to its repeats. Absent: the step's first run
    # not done yet (its last run, as an extra run, when all are done).
    repeat: int | None = Field(default=None, ge=1, le=50)
    # Null or absent: marked done with no activity.
    activity_id: str | None = Field(default=None, max_length=36)
    # Defaults to the activity's end, or now when marked done.
    completed_at: datetime | None = None


class TrainingPlanToleranceCheckRequest(BaseModel):
    model_config = ConfigDict(extra="ignore")

    step_id: str = Field(max_length=36)
    activity_id: str = Field(max_length=36)


class TrainingPlanToleranceCheckOut(BaseModel):
    """Whether the activity matches the step's run plan (T7): a
    recommendation only, it can always be counted."""

    # "in_tolerance", "too_short" or "no_check".
    verdict: str
    detail: TrainingPlanToleranceDetail
    # What to tell the user, e.g. "didn't match the plan (12% short)".
    message: str
