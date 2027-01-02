"""Name the folders that can hold a lot of space, and say who clears each one.

This only describes. Nothing here decides what may be deleted.
"""

from __future__ import annotations

import os
import stat
from collections.abc import Iterator
from dataclasses import dataclass, field
from fnmatch import fnmatchcase
from typing import NamedTuple

from reclaim import agents
from reclaim.finders import temp_problem, temp_service
from reclaim.guards import Session

NO_OWNER = "no known owner"
NO_CLEANER = "nothing known clears it"
_KEEP = "yours to judge"
_TOOL = "installed; remove what you no longer use"
_TRANSCRIPTS = "cleared by the disk sweeper after 30 days"
_RUNS = "SASE keeps two months"
_SWEEPER = "cleared by the disk sweeper once it is idle"


class _Known(NamedTuple):
    """A folder below home that we know. "*" matches one name."""

    path: str
    owner: str
    clears: str


# The pattern with the most exact names wins, so order does not matter. A folder
# above a longer pattern is split up, and what no pattern names stands alone.
_KNOWN = (
    _Known(".sase/*", "SASE", "nothing known clears it"),
    _Known(".sase/projects/*/*", "SASE project data", "nothing known clears it"),
    _Known(".sase/projects/*/artifacts", "SASE run history", _RUNS),
    _Known(".sase/projects/*/repos", "SASE sidecar repos", "SASE needs these"),
    _Known(".sase/artifacts", "SASE artifacts", "SASE's own retention rules clear it"),
    _Known(".sase/chats", "SASE chat records", "nothing known clears it"),
    _Known(
        ".sase/tools", "SASE tool logs", "SASE clears it 14 to 180 days after a run"
    ),
    _Known(".sase/cache/*", "SASE cache", "SASE's own retention rules clear it"),
    _Known(".sase/cache/rust-prebuild", "SASE", "SASE keeps the newest two sets"),
    _Known(".cache/sase/*", NO_OWNER, NO_CLEANER),
    _Known(
        ".cache/sase/git-mirrors",
        "SASE Git mirrors",
        "SASE clears idle or oversized ones",
    ),
    _Known(
        ".cache/sase/tmp/*", "SASE scratch", "SASE clears it after 12 hours to 14 days"
    ),
    _Known(
        ".cache/sase/tmp/agent-tmp",
        "agents' scratch",
        "SASE clears it after 12 idle hours",
    ),
    _Known(".local/state/sase/*", "SASE", "nothing known clears it"),
    _Known(
        ".claude/projects", "Claude Code chats", "Claude Code clears old ones itself"
    ),
    _Known(".codex/sessions", "Codex chats", _TRANSCRIPTS),
    _Known(".grok/sessions", "Grok chats", _TRANSCRIPTS),
    _Known(".grok/downloads", "Grok versions", "cleared by reclaim old-versions"),
    _Known(".gemini/antigravity-cli/brain", "Gemini chats", _TRANSCRIPTS),
    _Known(".gemini/antigravity-cli/conversations", "Gemini chats", _TRANSCRIPTS),
    _Known(
        ".local/share/muse/sessions",
        "Muse chats",
        "cleared by reclaim muse-chats, if you ask",
    ),
    _Known(
        ".local/state/bob-cli/plugin-backups",
        "Bob plugin backups",
        "cleared by reclaim bob-plugin-backups, if you ask",
    ),
    _Known(
        ".cache/bob-cli/vault-cache", "Bob tests", "cleared by reclaim bob-test-vaults"
    ),
    _Known(".cache/huggingface", "Hugging Face", "cleared by reclaim browsers-models"),
    _Known(".cache/puppeteer", "Puppeteer", "cleared by reclaim browsers-models"),
    _Known(".cache/ms-playwright", "Playwright", "cleared by reclaim browsers-models"),
    _Known(
        "Library/Caches/ms-playwright",
        "Playwright",
        "cleared by reclaim browsers-models",
    ),
    _Known(".cache/uv", "uv cache", "cleared by uv cache prune"),
    _Known(".cache/pip", "pip cache", "cleared by reclaim package-caches"),
    _Known(".cache/go-build", "Go build cache", "cleared by reclaim package-caches"),
    _Known(".cache/gh", "GitHub CLI cache", _SWEEPER),
    _Known(".npm/_npx", "npx installs", "cleared by reclaim npx-installs"),
    _Known(".npm/_cacache", "npm cache", "cleared by npm cache clean --force"),
    _Known(".cargo/*", "Rust", _TOOL),
    _Known(
        ".cargo/registry",
        "Cargo downloads",
        "nothing known clears it, but Cargo can refetch it",
    ),
    _Known(".rustup/*", "Rust", _TOOL),
    _Known(".rustup/toolchains/*", "a Rust toolchain", _TOOL),
    _Known(".local/share/swiftly", "Swift toolchains", _TOOL),
    _Known(".local/share/uv", "uv tools and Pythons", _TOOL),
    _Known(".local/share/claude", "Claude Code", "cleared by reclaim old-versions"),
    _Known(".codex/packages", "Codex versions", "cleared by reclaim old-versions"),
    _Known(".config/nvm", "Node versions", _TOOL),
    _Known(".nvm", "Node versions", _TOOL),
    _Known(".local/bin", "installed programs", _TOOL),
    _Known(".local/state/reclaim", "reclaim", "cleared by the next reclaim run"),
    _Known(".Trash", "the Trash", "cleared by reclaim trash-installers, if you ask"),
    _Known(
        ".local/share/Trash",
        "the Trash",
        "cleared by reclaim trash-installers, if you ask",
    ),
    _Known(
        "Downloads", "your downloads", "cleared by reclaim trash-installers, if you ask"
    ),
    _Known("Library/Application Support/sase/*", "SASE", NO_CLEANER),
    _Known("bob", "you (Bob vault)", _KEEP),
    _Known("org", "you", _KEEP),
    _Known("tmp/*", "you", _KEEP),
    # What these hold is shown one by one, but nobody is known to own it.
    *(
        _Known(f"{folder}/*", NO_OWNER, NO_CLEANER)
        for folder in (
            ".cache",
            ".claude",
            ".codex",
            ".config",
            ".gemini",
            ".gemini/antigravity-cli",
            ".grok",
            ".local",
            ".local/share",
            ".local/share/muse",
            ".local/state",
            ".local/state/bob-cli",
            ".npm",
            "Library",
            "Library/Application Support",
            "Library/Caches",
            "Library/Containers",
            "Library/Developer",
            "Library/Group Containers",
        )
    ),
)
_PROJECT_DEPTH = 4
_RUNNING = "agent still running"
_IDLE_SPACE = "the disk sweeper clears builds and clones in it"


@dataclass
class Area:
    """Something that holds space, as one or more files and folders."""

    label: str
    owner: str
    clears: str
    paths: list[str] = field(default_factory=list)
    # Filled in while measuring.
    size: int = 0
    newest: float = 0.0
    # Part of it was not measured, because time ran out.
    partial: bool = False


def _rank(pattern: list[str], names: list[str]) -> int:
    """How exactly a pattern fits, or -1 when it does not."""
    if len(pattern) != len(names):
        return -1
    if not all(fnmatchcase(name, want) for name, want in zip(names, pattern)):
        return -1
    return sum(1 for want in pattern if want != "*")


_PATTERNS = [(known.path.split("/"), known) for known in _KNOWN]


def _known(relative: str) -> _Known | None:
    names = relative.split("/")
    ranked = [(_rank(pattern, names), known) for pattern, known in _PATTERNS]
    rank, known = max(ranked, key=lambda pair: pair[0])
    return known if rank >= 0 else None


def _splits(relative: str) -> bool:
    """True when a longer pattern names something inside this folder."""
    names = relative.split("/")
    count = len(names)
    return any(
        len(pattern) > count and _rank(pattern[:count], names) >= 0
        for pattern, _ in _PATTERNS
    )


def _children(folder: str, device: int) -> Iterator[tuple[str, bool]]:
    """Paths in a folder on this disk, and whether each is a real folder."""
    try:
        names = sorted(os.listdir(folder))
    except OSError:
        return
    for name in names:
        path = os.path.join(folder, name)
        try:
            info = os.lstat(path)
        except OSError:
            continue
        if info.st_dev == device:
            yield path, stat.S_ISDIR(info.st_mode)


def find_areas(session: Session) -> list[Area]:
    """Split this disk into areas without measuring them."""
    host = session.host
    found = [*_home_areas(session), *_temp_areas(session), *_system_areas(session)]
    grouped: dict[tuple[str, str, str], Area] = {}
    for area in found:
        key = (area.label, area.owner, area.clears)
        grouped.setdefault(key, Area(*key)).paths += area.paths
    for area in grouped.values():
        area.label = area.label.replace(host.home + "/", "~/", 1)
    return list(grouped.values())


def _home_areas(session: Session) -> Iterator[Area]:
    host = session.host
    projects = host.path("projects")
    special = {projects, *host.workspaces_roots, agents.targets_root(host)}
    yield from _projects(session, projects, _PROJECT_DEPTH)
    yield from _workspaces(session)
    yield from _builds(session)
    stack = [host.home]
    while stack:
        for path, folder in _children(stack.pop(), session.home_dev):
            if path in special:
                continue
            relative = os.path.relpath(path, host.home)
            if folder and _splits(relative):
                stack.append(path)
                continue
            known = _known(relative)
            owner = known.owner if known else NO_OWNER
            clears = known.clears if known else NO_CLEANER
            yield Area(path, owner, clears, [path])


def _projects(session: Session, folder: str, depth: int) -> Iterator[Area]:
    """Every repository below ~/projects, wherever it sits."""
    listed = session.workspaces.clones
    for path, real in _children(folder, session.home_dev):
        if path in listed:
            # Workspaces borrow Git objects from these.
            yield Area(path, "SASE primary checkout", "SASE needs it", [path])
        elif real and depth > 1 and not os.path.lexists(os.path.join(path, ".git")):
            yield from _projects(session, path, depth - 1)
        else:
            yield Area(path, "you (project)", _KEEP, [path])


def _workspaces(session: Session) -> Iterator[Area]:
    """Numbered checkouts sit at owner/project/checkout or home-<id>/checkout."""
    spaces = session.workspaces
    listed = {str(row.get("checkout_dir")) for row in spaces.rows}
    idle = NO_CLEANER if spaces.host.mac else _IDLE_SPACE
    stack = [
        (root, 0) for root in spaces.host.workspaces_roots if not os.path.islink(root)
    ]
    while stack:
        folder, depth = stack.pop()
        for path, real in _children(folder, session.home_dev):
            # A renamed owner leaves a link to the same checkouts behind.
            if not real:
                continue
            if depth < 2 and path not in listed:
                stack.append((path, depth + 1))
                continue
            problem = spaces.problem(path)
            clears = f"kept: {problem}" if problem else idle
            yield Area(path, "SASE workspace", clears, [path])


def _builds(session: Session) -> Iterator[Area]:
    """Cargo output of agent runs, grouped by what it is waiting for."""
    root = agents.targets_root(session.host)
    paths = [path for path, _ in _children(root, session.home_dev)]
    if not paths:
        return
    listed = agents.read_agents(session)
    for path in paths:
        problem = agents.build_problem(session, listed, os.path.basename(path))
        running = problem in (agents.UNFINISHED, agents.FOLLOWED)
        clears = problem or "cleared by reclaim finished-builds after 30 idle minutes"
        yield Area(root, "agents' builds", _RUNNING if running else clears, [path])


def _temp_areas(session: Session) -> Iterator[Area]:
    for root in session.host.temp_roots:
        try:
            if os.lstat(root).st_dev != session.home_dev:
                continue
        except OSError:
            continue
        for path, folder in _children(root, session.home_dev):
            service = temp_service(os.path.basename(path))
            if service:
                yield Area(path, "a running service", "in use", [path])
            elif folder and _has_clone(path):
                clears = "cleared by reclaim landed-clones once its work is on GitHub"
                yield Area(path, "a Git clone", clears, [path])
            elif not temp_problem(root, os.path.basename(path)):
                clears = "cleared by reclaim temp-files after a day"
                yield Area(path, "tests or builds", clears, [path])
            else:
                yield Area(path, NO_OWNER, _SWEEPER, [path])


def _has_clone(path: str) -> bool:
    try:
        inside = [path, *(entry.path for entry in os.scandir(path))]
    except OSError:
        return False
    return any(os.path.lexists(os.path.join(folder, ".git")) for folder in inside)


_SYSTEM = {
    "/var/log": ("the system's logs", "cleared by reclaim system-journal with sudo"),
    "/var/cache": ("the system's caches", "cleared by reclaim apt-cache with sudo"),
    "/var/crash": ("crash reports", "cleared by reclaim crash-reports, if you ask"),
}


def _system_areas(session: Session) -> Iterator[Area]:
    for path in session.host.system_roots:
        try:
            if os.lstat(path).st_dev != session.home_dev:
                continue
        except OSError:
            continue
        owner, clears = _SYSTEM.get(
            path, ("the system", "installed software and its data")
        )
        yield Area(path, owner, clears, [path])
