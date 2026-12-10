"""Named paces (issue #277, docs/RUN-PACES-PLAN.md).

A split's target can name a pace instead of holding a number: one of the
user's four core paces (set in Settings, none set by default) or one of the
run plan's own paces. The stored run plan keeps the names; core pace slots are
stored as null, so a stored plan, a template or an export never carries one
user's personal paces. The numbers are filled in per reader (resolve_plan)
whenever a plan is handed out, so older apps, which only read numbers, still
get the targets.

Pure functions over plain dicts: used by the API schema validation, the API
responses and the web editor alike.
"""

import math
from collections.abc import Mapping
from typing import Any, TypeGuard

# (key, label), in display order. Keys are what a plan references.
CORE_PACES: tuple[tuple[str, str], ...] = (
    ("walk", "Walk"),
    ("slow_run", "Slow run"),
    ("fast_run", "Fast run"),
    ("sprint", "Sprint"),
)
CORE_PACE_KEYS: frozenset[str] = frozenset(key for key, _ in CORE_PACES)
CORE_PACE_LABELS: dict[str, str] = dict(CORE_PACES)

RUN_PACES_MAX = 20
PACE_NAME_MAX_LENGTH = 40

# Names a run plan pace can't take: a core key or label, in any case, so a
# reference always means exactly one pace.
_RESERVED_NAMES = frozenset(
    name.casefold() for key, label in CORE_PACES for name in (key, label, key.replace("_", " "))
)


def is_core_pace(name: str | None) -> bool:
    return name in CORE_PACE_KEYS


def pace_label(name: str) -> str:
    """How a referenced pace is shown: a core pace's label, or the run plan
    pace's own name."""
    return CORE_PACE_LABELS.get(name, name)


def valid_speed(value: object) -> TypeGuard[int | float]:
    return (
        isinstance(value, int | float)
        and not isinstance(value, bool)
        and math.isfinite(value)
        and value > 0
    )


def core_paces_of(user: object) -> dict[str, float | None]:
    """The user's core paces, every key present (None = not set). Anything
    unexpected in the stored JSON reads as not set."""
    stored = getattr(user, "core_paces", None)
    stored = stored if isinstance(stored, Mapping) else {}
    result: dict[str, float | None] = {}
    for key in CORE_PACE_KEYS:
        value = stored.get(key)
        result[key] = float(value) if valid_speed(value) else None
    return result


def stored_core_paces(paces: Mapping[str, float | None]) -> dict[str, float] | None:
    """The JSON to store for a set of core paces: only set ones, or None."""
    kept = {k: float(v) for k, v in paces.items() if k in CORE_PACE_KEYS and valid_speed(v)}
    return kept or None


def pace_name_error(name: str) -> str | None:
    """Why `name` can't be a run plan pace's name, or None. `name` is
    already trimmed."""
    if not name:
        return "Each pace needs a name"
    if len(name) > PACE_NAME_MAX_LENGTH:
        return f"Pace names must be at most {PACE_NAME_MAX_LENGTH} characters"
    if name.casefold() in _RESERVED_NAMES:
        return f'"{name}" is a core pace from Settings, so a run plan pace can\'t use that name'
    return None


def run_paces_of(plan: Mapping[str, Any]) -> dict[str, float]:
    """A stored plan's own paces, name -> m/s. Malformed entries are skipped."""
    raw = plan.get("paces")
    paces: dict[str, float] = {}
    if isinstance(raw, list):
        for entry in raw:
            if isinstance(entry, Mapping):
                name, value = entry.get("name"), entry.get("target_mps")
                if isinstance(name, str) and valid_speed(value):
                    paces[name] = float(value)
    return paces


def _pace_list(raw: object, length: int) -> list[str | None]:
    """A parallel list of pace names, padded or cut to `length`."""
    names = list(raw) if isinstance(raw, list) else []
    names = [n if isinstance(n, str) else None for n in names[:length]]
    return names + [None] * (length - len(names))


def resolve_plan(plan: Mapping[str, Any], core: Mapping[str, float | None]) -> dict[str, Any]:
    """A copy of a stored plan with every referenced pace's number filled
    in: run plan paces from the plan, core paces from `core` (an unset one
    gives null, no target). Slots without a pace name keep their number.
    A plan without pace names comes back unchanged."""
    resolved = dict(plan)
    own = run_paces_of(plan)

    def value_of(name: str | None, current: object) -> object:
        if name is None:
            return current
        if name in CORE_PACE_KEYS:
            return core.get(name)
        return own.get(name, current)

    rolling_pace = plan.get("rolling_target_pace")
    if isinstance(rolling_pace, str):
        resolved["rolling_target_mps"] = value_of(rolling_pace, plan.get("rolling_target_mps"))

    custom = plan.get("custom_splits")
    if isinstance(custom, list) and custom:
        names = _pace_list(plan.get("custom_target_paces"), len(custom))
        resolved["custom_splits"] = [
            [pair[0], value_of(name, pair[1])] for pair, name in zip(custom, names, strict=True)
        ]

    layout = plan.get("layout")
    if isinstance(layout, list):
        new_layout: list[Any] = []
        for entry in layout:
            if not isinstance(entry, Mapping):
                new_layout.append(entry)
                continue
            item = dict(entry)
            if "repeat" in item and isinstance(item.get("splits"), list):
                names = _pace_list(item.get("paces"), len(item["splits"]))
                item["splits"] = [
                    [pair[0], value_of(name, pair[1])]
                    for pair, name in zip(item["splits"], names, strict=True)
                ]
            elif isinstance(item.get("split"), list | tuple):
                pair = item["split"]
                name = item.get("pace") if isinstance(item.get("pace"), str) else None
                item["split"] = [pair[0], value_of(name, pair[1])]
            new_layout.append(item)
        resolved["layout"] = new_layout
    return resolved
