"""Build output, checked against real Git repositories."""

from __future__ import annotations

from pathlib import Path

import pytest

from reclaim.model import DAY
from reclaim.test.conftest import World, git, names, reasons, scan

_TAG = "Signature: 8a477f597d28d172789f06886806bc55\n"
RULE = "python-caches"
_DATA = {
    ".mypy_cache": "3.12/data",
    ".pytest_cache": "v/cache/data",
    ".ruff_cache": "0.14.2/data",
}


def _repo(folder: Path, ignore: str = "") -> Path:
    folder.mkdir(parents=True, exist_ok=True)
    git(folder, "init", "-q")
    if ignore:
        (folder / ".gitignore").write_text(ignore)
    return folder


def _cache(world: World, folder: Path, name: str, age: float = 30 * DAY) -> Path:
    path = folder / name
    world.text(path / "CACHEDIR.TAG", _TAG, age)
    world.text(path / ".gitignore", "*\n", age)
    world.file(path / _DATA[name], age)
    return path


def test_age_boundary(world: World) -> None:
    repo = _repo(world.home / "projects/app")
    _cache(world, repo, ".mypy_cache", 7 * DAY)
    _cache(world, repo, ".ruff_cache", 7 * DAY - 60)
    report = scan(world, RULE)
    assert names(report, RULE) == [".mypy_cache"]
    assert reasons(report)[".ruff_cache"] == "changed 6 days ago"


def test_cache_that_git_does_not_ignore_stays(world: World) -> None:
    repo = _repo(world.home / "projects/app")
    (_cache(world, repo, ".mypy_cache") / ".gitignore").unlink()
    report = scan(world, RULE)
    assert reasons(report)[".mypy_cache"] == "Git does not ignore it"


def test_tracked_cache_stays(world: World) -> None:
    repo = _repo(world.home / "projects/app", ".mypy_cache/\n")
    _cache(world, repo, ".mypy_cache")
    git(repo, "add", "-f", ".mypy_cache/3.12/data")
    report = scan(world, RULE)
    assert reasons(report)[".mypy_cache"] == "Git tracks files inside it"


def test_cache_outside_any_repository_stays(world: World) -> None:
    _cache(world, world.home / "projects/a/b/loose", ".mypy_cache")
    report = scan(world, RULE)
    assert reasons(report)[".mypy_cache"] == "Git could not check it"


def test_untagged_cache_stays(world: World) -> None:
    repo = _repo(world.home / "projects/app", ".ruff_cache\n")
    world.file(repo / ".ruff_cache/precious")
    report = scan(world, RULE)
    assert reasons(report)[".ruff_cache"] == "its cache tag is missing"


@pytest.mark.parametrize("name", sorted(_DATA))
def test_cache_with_files_its_tool_did_not_write_stays(world: World, name: str) -> None:
    repo = _repo(world.home / "projects/app")
    cache = _cache(world, repo, name)
    assert names(scan(world, RULE), RULE) == [name]
    world.file(cache / "ci-evidence/report.html")
    report = scan(world, RULE)
    assert names(report, RULE) == []
    assert reasons(report)[name] == "also holds ci-evidence, which may not be rebuilt"


def test_everything_the_tools_write_is_offered(world: World) -> None:
    repo = _repo(world.home / "projects/app")
    world.file(_cache(world, repo, ".mypy_cache") / "missing_stubs")
    world.file(_cache(world, repo, ".ruff_cache") / "content/old")
    cache = _cache(world, repo, ".pytest_cache")
    world.file(cache / "README.md")
    world.file(cache / "d/plugin/state")
    assert sorted(names(scan(world, RULE), RULE)) == sorted(_DATA)


@pytest.mark.parametrize("kind", ["untracked file", "recovery ref"])
def test_nested_repository_stays(world: World, kind: str) -> None:
    repo = _repo(world.home / "projects/app")
    cache = _cache(world, repo, ".pytest_cache")
    inner = _repo(cache / "nested")
    if kind == "untracked file":
        (inner / "draft").write_text("never committed")
    else:
        git(inner, "commit", "-q", "--allow-empty", "-m", "work")
        git(inner, "update-ref", "refs/recovery/1", "HEAD")
        git(inner, "update-ref", "-d", "HEAD")
    report = scan(world, RULE)
    assert names(report, RULE) == []
    assert reasons(report)[".pytest_cache"] == "holds a Git repository"


def test_hypothesis_and_dependencies_are_never_entered(world: World) -> None:
    repo = _repo(world.home / "projects/app", "*\n")
    for name in (".hypothesis", ".venv", "node_modules", "target"):
        _cache(world, repo / name, ".mypy_cache")
    report = scan(world, RULE)
    assert report.rows == [] and report.kept == []


def test_tox_offers_environments_not_the_folder(world: World) -> None:
    repo = _repo(world.home / "projects/app", ".tox\n")
    world.file(repo / ".tox/py312/pyvenv.cfg")
    world.file(repo / ".tox/py312/.tox-info.json")
    world.file(repo / ".tox/notes/file")
    report = scan(world, RULE)
    assert names(report, RULE) == ["py312"]
    assert reasons(report)["notes"] == "not a tox environment"


def test_sase_checkouts_follow_the_registry(world: World) -> None:
    _cache(world, _repo(world.checkout(1)), ".mypy_cache")
    _cache(world, _repo(world.checkout(2, claimed=True)), ".mypy_cache")
    _cache(world, _repo(world.checkout(0, role="primary")), ".mypy_cache")
    report = scan(world, RULE)
    found = [item.paths[0] for row in report.rows for item in row.items]
    assert len(found) == 1 and "/app_1/" in found[0]


def test_own_clone_that_sase_lists_is_offered_once(world: World) -> None:
    repo = _repo(world.home / "projects/app")
    _cache(world, repo, ".mypy_cache")
    row = {
        "checkout_dir": str(repo),
        "workspace_num": 0,
        "role": "primary",
        "materialization": "primary",
        "claimed": False,
        "pinned": True,
        "cwd_occupant_agents": [],
        "cwd_occupant_pids": [],
    }
    world.spaces = [row]
    report = scan(world, RULE)
    assert names(report, RULE) == [".mypy_cache"] and report.kept == []
    row["cwd_occupant_agents"] = ["someone"]
    report = scan(world, RULE)
    assert names(report, RULE) == []
    assert reasons(report)[".mypy_cache"] == "in a checkout that an agent is using"


def test_linked_clones_belong_to_sase(world: World) -> None:
    space = _repo(world.checkout(1), "sase/repos\n")
    _cache(world, _repo(space / "sase/repos/linked/other"), ".mypy_cache")
    assert scan(world, RULE).rows == []


def _swift(world: World, repo: Path, age: float) -> Path:
    world.text(repo / "Package.swift", "// swift")
    world.text(repo / ".build/workspace-state.json", '{"version": 6}')
    world.file(repo / ".build/evidence/proof.txt")
    world.file(repo / ".build/arm64-apple-macosx/release/app", age)
    return world.file(repo / ".build/arm64-apple-macosx/debug/app", age)


def test_swift_offers_only_debug_and_release(world: World) -> None:
    repo = _repo(world.home / "projects/app", ".build\n")
    world.age(_swift(world, repo, 7 * DAY), 7 * DAY - 60)
    report = scan(world, "swift-builds")
    assert names(report, "swift-builds") == ["release"]
    assert report.rows[0].summary == "1 idle for 7 days"


@pytest.mark.parametrize("missing", ["Package.swift", ".build/workspace-state.json"])
def test_swift_needs_both_markers(world: World, missing: str) -> None:
    repo = _repo(world.home / "projects/app", ".build\n")
    _swift(world, repo, 30 * DAY)
    (repo / missing).unlink()
    assert names(scan(world, "swift-builds"), "swift-builds") == []
