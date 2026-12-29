"""Find build output in ~/projects and in idle SASE checkouts."""

from __future__ import annotations

import json
import os
import re
import stat
from collections.abc import Iterator
from typing import Callable

from reclaim.finders import Found
from reclaim.guards import Session, read_quietly
from reclaim.model import Candidate

PYTHON_CACHES = "python-caches"
SWIFT_BUILDS = "swift-builds"

# Never enter these. Linked and sidecar clones below sase/repos belong to SASE.
_SKIP = frozenset(
    {
        ".git",
        ".hg",
        ".jj",
        ".sase",
        ".direnv",
        ".hypothesis",
        ".venv",
        "venv",
        "node_modules",
        "site-packages",
        "target",
        "__pycache__",
    }
)
_TAG = "CACHEDIR.TAG"
# What each tool writes at the top of its cache. People and other tools save
# files in these folders too, and nothing would rebuild those.
_CACHES = {
    ".mypy_cache": re.compile(r"\d+\.\d+t?|missing_stubs"),
    ".pytest_cache": re.compile(r"v|d|README\.md"),
    ".ruff_cache": re.compile(r"\d+\.\d+\.\d+[a-z0-9.+-]*|content"),
}
_TAG_START = b"Signature: 8a477f597d28d172789f06886806bc55"
_TRIPLE = re.compile(r"(?:arm64|aarch64|x86_64)-[a-z0-9_.-]+")


def project_folders(session: Session) -> list[str]:
    """Folders to search, one per repository so that threads can share them."""
    found = []
    stack = [(session.host.path("projects"), 0)]
    while stack:
        folder, depth = stack.pop()
        try:
            with os.scandir(folder) as scan:
                entries = list(scan)
        except OSError:
            continue
        if depth and (depth == 3 or any(entry.name == ".git" for entry in entries)):
            found.append(folder)
            continue
        for entry in entries:
            if entry.is_dir(follow_symlinks=False) and entry.name not in _SKIP:
                stack.append((entry.path, depth + 1))
    return sorted(found) + session.workspaces.idle_checkouts()


def search_project(session: Session, top: str) -> Iterator[Found]:
    """Offer every tool cache and SwiftPM build below one project."""
    stack = [top]
    while stack:
        session.check_time()
        folder = stack.pop()
        try:
            with os.scandir(folder) as scan:
                entries = list(scan)
        except OSError:
            continue
        names = {entry.name for entry in entries}
        for entry in entries:
            name = entry.name
            if name in _SKIP or not entry.is_dir(follow_symlinks=False):
                continue
            if name in _CACHES:
                yield Candidate(
                    PYTHON_CACHES,
                    (entry.path,),
                    folder,
                    check=_cache_check(entry.path),
                    git_probe=f"{name}/{_TAG}",
                )
            elif name == ".tox":
                yield from _tox_environments(entry.path)
            elif name == ".build":
                if "Package.swift" in names:
                    yield from _swift_outputs(entry.path)
            elif not (name == "repos" and os.path.basename(folder) == "sase"):
                stack.append(entry.path)


def _regular(path: str) -> bool:
    try:
        return stat.S_ISREG(os.lstat(path).st_mode)
    except OSError:
        return False


def _cache_check(path: str) -> Callable[[Session], str]:
    """Require the tool's cache tag and nothing that the tool did not write."""
    own = _CACHES[os.path.basename(path)]

    def check(session: Session) -> str:
        try:
            tag = read_quietly(os.path.join(path, _TAG), 4096)
            names = sorted(os.listdir(path))
        except OSError:
            return "its cache tag is missing"
        if not tag.startswith(_TAG_START):
            return "its cache tag is missing"
        for name in names:
            if name not in (_TAG, ".gitignore") and not own.fullmatch(name):
                return f"also holds {name}, which may not be rebuilt"
        return ""

    return check


def _tox_environments(folder: str) -> Iterator[Found]:
    try:
        names = sorted(os.listdir(folder))
    except OSError:
        return
    for name in names:
        path = os.path.join(folder, name)
        if name.startswith(".") or not os.path.isdir(path) or os.path.islink(path):
            continue
        check = _tox_check(path)
        yield Candidate(PYTHON_CACHES, (path,), folder, check=check)


def _tox_check(path: str) -> Callable[[Session], str]:
    def check(session: Session) -> str:
        marks = (".tox-info.json", ".tox-config1")
        tagged = any(_regular(os.path.join(path, mark)) for mark in marks)
        if tagged and _regular(os.path.join(path, "pyvenv.cfg")):
            return ""
        return "not a tox environment"

    return check


def _swift_outputs(build: str) -> Iterator[Found]:
    """Offer debug and release output only. Other folders in .build stay."""
    try:
        triples = sorted(os.listdir(build))
    except OSError:
        return
    for triple in triples:
        folder = os.path.join(build, triple)
        if not _TRIPLE.fullmatch(triple) or os.path.islink(folder):
            continue
        for kind in ("debug", "release"):
            path = os.path.join(folder, kind)
            if os.path.isdir(path) and not os.path.islink(path):
                check = _swift_check(build)
                yield Candidate(SWIFT_BUILDS, (path,), folder, check=check)


def _swift_check(build: str) -> Callable[[Session], str]:
    def check(session: Session) -> str:
        if not _regular(os.path.join(os.path.dirname(build), "Package.swift")):
            return "not next to a Package.swift"
        try:
            state = json.loads(
                read_quietly(os.path.join(build, "workspace-state.json"))
            )
        except (OSError, ValueError):
            return "not a SwiftPM build folder"
        if not isinstance(state, dict) or "version" not in state:
            return "not a SwiftPM build folder"
        return ""

    return check
