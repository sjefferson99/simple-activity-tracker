"""The repo's own splits/ folder is every user's default template library
(issue #143). Every file in it must sync cleanly: a broken one would be
skipped with a warning on every server."""

import json
from pathlib import Path

import pytest

from app.split_library import files
from app.split_library.fetch import read_archive
from tests.split_library_helpers import make_tarball

_SPLITS = Path(__file__).parent.parent.parent / "splits"
_CONFIG_FILES = sorted(p for p in _SPLITS.rglob("*.json") if p.name != files.FOLDER_META_FILE)


def test_there_are_templates() -> None:
    assert len(_CONFIG_FILES) >= 13


@pytest.mark.parametrize("path", _CONFIG_FILES, ids=lambda p: str(p.relative_to(_SPLITS)))
def test_config_file_is_valid(path: Path) -> None:
    config = files.parse_one(path.read_bytes())
    assert config.uid, "repo templates carry a uid so a moved file keeps its identity"
    assert config.plan["custom_splits"] or config.plan["rolling_target_mps"]


def test_folder_meta_files_are_valid() -> None:
    for path in _SPLITS.rglob(files.FOLDER_META_FILE):
        name, _ = files.parse_folder_meta(path.read_bytes())
        assert name


def test_uids_and_names_are_unique() -> None:
    uids = [json.loads(p.read_bytes())["uid"] for p in _CONFIG_FILES]
    names = [json.loads(p.read_bytes())["name"] for p in _CONFIG_FILES]
    assert len(set(uids)) == len(uids)
    assert len(set(names)) == len(names)


def test_whole_folder_reads_as_an_archive() -> None:
    archive = make_tarball(
        {
            f"splits/{p.relative_to(_SPLITS).as_posix()}": p.read_bytes()
            for p in _SPLITS.rglob("*.json")
        }
    )
    repo = read_archive(archive, "splits")
    assert repo.warnings == []
    assert len([k for k in repo.files if not k.endswith(files.FOLDER_META_FILE)]) == len(
        _CONFIG_FILES
    )


def test_couch_to_5k_paces() -> None:
    """Walks use the user's Walk pace and runs their Slow run pace (issue
    #277): no numbers are shipped. A 5-minute walk at either end."""
    for path in (_SPLITS / "couch-to-5k").glob("week-*.json"):
        plan = files.parse_one(path.read_bytes()).plan
        assert {t for _, t in plan["custom_splits"]} == {None}
        paces = plan["custom_target_paces"]
        assert set(paces) == {"walk", "slow_run"}
        assert plan["custom_splits"][0][0] == plan["custom_splits"][-1][0] == 300.0
        assert paces[0] == paces[-1] == "walk"
        assert "paces" not in plan


# Total time of each run in the NHS plan, warm-up and cool-down included
# (https://www.nhs.uk/better-health/get-active/get-running-with-couch-to-5k/couch-to-5k-running-plan).
_NHS_TOTAL_SECONDS = {
    "week-1": 1710,
    "week-2": 1740,
    "week-3": 1500,
    "week-4": 1890,
    "week-5-run-1": 1860,
    "week-5-run-2": 1860,
    "week-5-run-3": 1800,
    "week-6-run-1": 2040,
    "week-6-run-2": 1980,
    "week-6-run-3": 2100,
    "week-7": 2100,
    "week-8": 2280,
    "week-9": 2400,
}


def test_couch_to_5k_matches_the_nhs_plan() -> None:
    """One file per distinct run plan, each as long as the NHS run, and every
    run ends with a final run straight into the cool-down walk: no extra walk
    before it (issue #299)."""
    folder = _SPLITS / "couch-to-5k"
    assert {p.stem for p in folder.glob("week-*.json")} == set(_NHS_TOTAL_SECONDS)
    for stem, total in _NHS_TOTAL_SECONDS.items():
        plan = files.parse_one((folder / f"{stem}.json").read_bytes()).plan
        assert sum(s for s, _ in plan["custom_splits"]) == total, stem
        assert plan["custom_target_paces"][-2] == "slow_run", stem
