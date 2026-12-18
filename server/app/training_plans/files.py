"""Training plan files (issue #313, docs/TRAINING-PLANS-PLAN.md §5).

One training plan per file in a template repo (`sat-training-plan`), its
steps naming the repo's run plans by `uid`. An export is a bundle
(`sat-training-plans`) that also carries the run plans its steps use, so an
import on another server is complete. Import accepts either form.

Pure parsing and building: what to do with the result is in
app.training_plans.library."""

import json
from dataclasses import dataclass
from typing import Any, Literal

from pydantic import BaseModel, ConfigDict, Field, ValidationError, field_validator

from app.split_library import files as run_plan_files
from app.split_library.files import DocumentError, normalise_uid

FORMAT_ONE = "sat-training-plan"
FORMAT_BUNDLE = "sat-training-plans"
FORMAT_VERSION = 1
# Same limits as the editor (app.training_plans.service).
NAME_MAX_LENGTH = 200
DESCRIPTION_MAX_LENGTH = 2000
LABEL_MAX_LENGTH = 100
REPEATS_MAX = 50
STEPS_MAX = 200
MAX_PLANS_PER_DOCUMENT = 100


def _clean_text(value: str | None) -> str | None:
    if value is None:
        return None
    stripped = value.strip()
    return stripped or None


class _StepEntry(BaseModel):
    model_config = ConfigDict(extra="ignore")

    uid: str | None = None
    label: str | None = Field(default=None, max_length=LABEL_MAX_LENGTH)
    # Null: the run plan was missing when exported (the step keeps its place).
    run_plan_uid: str | None = None
    repeats: int = Field(ge=1, le=REPEATS_MAX)

    @field_validator("uid", "run_plan_uid")
    @classmethod
    def _uid(cls, value: str | None) -> str | None:
        return normalise_uid(value)

    @field_validator("label")
    @classmethod
    def _label(cls, value: str | None) -> str | None:
        return _clean_text(value)


class _PlanEntry(BaseModel):
    model_config = ConfigDict(extra="ignore")

    uid: str | None = None
    name: str = Field(min_length=1, max_length=NAME_MAX_LENGTH)
    description: str | None = Field(default=None, max_length=DESCRIPTION_MAX_LENGTH)
    steps: list[_StepEntry] = Field(default_factory=list, max_length=STEPS_MAX)

    @field_validator("uid")
    @classmethod
    def _uid(cls, value: str | None) -> str | None:
        return normalise_uid(value)

    @field_validator("name")
    @classmethod
    def _name(cls, value: str) -> str:
        stripped = value.strip()
        if not stripped:
            raise ValueError("name must not be blank")
        return stripped

    @field_validator("description")
    @classmethod
    def _description(cls, value: str | None) -> str | None:
        return _clean_text(value)


class _OneDocument(_PlanEntry):
    format: Literal["sat-training-plan"]
    version: int = Field(ge=1)


class _BundleDocument(BaseModel):
    model_config = ConfigDict(extra="ignore")

    format: Literal["sat-training-plans"]
    version: int = Field(ge=1)
    training_plans: list[dict[str, Any]] = Field(max_length=MAX_PLANS_PER_DOCUMENT)
    run_plans: list[dict[str, Any]] = Field(
        default_factory=list, max_length=run_plan_files.MAX_CONFIGS_PER_DOCUMENT
    )


@dataclass(frozen=True)
class ParsedStep:
    uid: str | None
    label: str | None
    run_plan_uid: str | None
    repeats: int


@dataclass(frozen=True)
class ParsedTrainingPlan:
    uid: str | None
    name: str
    description: str | None
    steps: tuple[ParsedStep, ...]


@dataclass
class ParsedDocument:
    """An import: its training plans, the run plans it carries, and one
    message per entry that couldn't be read."""

    training_plans: list[ParsedTrainingPlan]
    run_plans: list[run_plan_files.ParsedConfig]
    errors: list[str]


def _first_error(exc: ValidationError) -> str:
    errors = exc.errors()
    if not errors:
        return "invalid"
    first = errors[0]
    where = ".".join(str(p) for p in first.get("loc", ()))
    message = str(first.get("msg", "invalid"))
    return f"{where}: {message}" if where else message


def _load_json(data: bytes | str | object) -> object:
    if isinstance(data, bytes | str):
        try:
            return json.loads(data)
        except (ValueError, UnicodeDecodeError) as exc:
            raise DocumentError("not valid JSON") from exc
    return data


def document_format(data: bytes) -> str | None:
    """A file's "format", or None when it isn't a JSON object with one:
    lets a repo sync tell training plan files from run plan files."""
    try:
        document = json.loads(data)
    except (ValueError, UnicodeDecodeError):
        return None
    value = document.get("format") if isinstance(document, dict) else None
    return value if isinstance(value, str) else None


def _entry_to_parsed(entry: _PlanEntry) -> ParsedTrainingPlan:
    return ParsedTrainingPlan(
        uid=entry.uid,
        name=entry.name,
        description=entry.description,
        steps=tuple(
            ParsedStep(uid=s.uid, label=s.label, run_plan_uid=s.run_plan_uid, repeats=s.repeats)
            for s in entry.steps
        ),
    )


def parse_one(data: bytes | str | object) -> ParsedTrainingPlan:
    """A single training plan file (a template repo file). Raises
    DocumentError."""
    document = _load_json(data)
    if not isinstance(document, dict) or document.get("format") != FORMAT_ONE:
        raise DocumentError(f'not a training plan file (expected "format": "{FORMAT_ONE}")')
    try:
        return _entry_to_parsed(_OneDocument.model_validate(document))
    except ValidationError as exc:
        raise DocumentError(_first_error(exc)) from exc


def parse_document(data: bytes | str | object) -> ParsedDocument:
    """An import: a bundle or a single training plan. Raises DocumentError
    if the document as a whole is unusable."""
    document = _load_json(data)
    if not isinstance(document, dict):
        raise DocumentError("not a training plan file")
    if document.get("format") == FORMAT_ONE:
        return ParsedDocument(training_plans=[parse_one(document)], run_plans=[], errors=[])
    if document.get("format") != FORMAT_BUNDLE:
        raise DocumentError(
            f'not a training plan file (expected "format": "{FORMAT_BUNDLE}" or "{FORMAT_ONE}")'
        )
    try:
        bundle = _BundleDocument.model_validate(document)
    except ValidationError as exc:
        raise DocumentError(_first_error(exc)) from exc
    plans: list[ParsedTrainingPlan] = []
    errors: list[str] = []
    for i, raw in enumerate(bundle.training_plans, start=1):
        label = raw.get("name") if isinstance(raw.get("name"), str) else f"#{i}"
        try:
            plans.append(_entry_to_parsed(_PlanEntry.model_validate(raw)))
        except ValidationError as exc:
            errors.append(f"{label}: {_first_error(exc)}")
    run_plans, run_plan_errors = run_plan_files.parse_document(
        {
            "format": run_plan_files.FORMAT_BUNDLE,
            "version": run_plan_files.FORMAT_VERSION,
            "configs": bundle.run_plans,
        }
    )
    errors.extend(f"Run plan {message}" for message in run_plan_errors)
    return ParsedDocument(training_plans=plans, run_plans=run_plans, errors=errors)


@dataclass(frozen=True)
class StepForFile:
    uid: str
    label: str | None
    run_plan_uid: str | None
    repeats: int


@dataclass(frozen=True)
class PlanForFile:
    uid: str
    name: str
    description: str | None
    steps: list[StepForFile]


def plan_entry(plan: PlanForFile) -> dict[str, object]:
    return {
        "uid": plan.uid,
        "name": plan.name,
        "description": plan.description,
        "steps": [
            {
                "uid": s.uid,
                "label": s.label,
                "run_plan_uid": s.run_plan_uid,
                "repeats": s.repeats,
            }
            for s in plan.steps
        ],
    }


def bundle_document(
    plans: list[PlanForFile], run_plans: list[dict[str, object]]
) -> dict[str, object]:
    """Training plans with the run plans they use (entries as in a run plan
    bundle: uid, name, folder, plan)."""
    return {
        "format": FORMAT_BUNDLE,
        "version": FORMAT_VERSION,
        "training_plans": [plan_entry(p) for p in plans],
        "run_plans": run_plans,
    }
