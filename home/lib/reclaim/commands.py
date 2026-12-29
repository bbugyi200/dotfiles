"""Cleaning that belongs to other tools: package caches, sudo and slow cleaners."""

from __future__ import annotations

import json
import os
import re
import shlex
import stat
import subprocess
from collections.abc import Iterator
from dataclasses import dataclass, field
from typing import Any, Callable, NamedTuple

from reclaim.finders import Found
from reclaim.guards import Session, measure, path_problem
from reclaim.model import (
    MIB,
    MINUTE,
    Action,
    Candidate,
    Host,
    Kept,
    Stopped,
    human_age,
    human_size,
)
from reclaim.workspaces import find_program

PACKAGE_CACHES = "package-caches"
_APT_LIMIT = 100 * MIB
_JOURNAL_LIMIT = 400 * MIB
_JOURNAL_TARGET = "300M"


# ---- package manager caches ----


class _Tool(NamedTuple):
    """A package manager that knows how to clean its own cache."""

    name: str
    programs: str
    ask: tuple[str, ...]
    clean: tuple[str, ...]
    # The folder the tool must report, and the part of it that gets smaller.
    folder: str
    measured: str
    mac_only: bool = False


def _tools(host: Host) -> list[_Tool]:
    caches = host.cache_dir
    pip = os.path.join(caches, "pip")
    go = os.path.join(caches, "go-build")
    npm = host.path(".npm")
    return [
        _Tool(
            "pip3",
            r"pip[\d.]*",
            ("cache", "dir"),
            ("cache", "purge"),
            pip,
            pip,
        ),
        _Tool("go", r"go|gopls", ("env", "GOCACHE"), ("clean", "-cache"), go, go),
        _Tool(
            "npm",
            r"npm|npx|npm-cli\.js|npx-cli\.js",
            ("config", "get", "cache"),
            ("cache", "clean", "--force"),
            npm,
            os.path.join(npm, "_cacache"),
            mac_only=True,
        ),
        _Tool(
            "uv",
            r"uvx?",
            ("cache", "dir"),
            ("cache", "prune"),
            host.path(".cache", "uv"),
            "",
            mac_only=True,
        ),
    ]


def find_package_caches(session: Session) -> Iterator[Found]:
    host = session.host
    for tool in _tools(host):
        program = find_program(host, tool.name)
        if (tool.mac_only and not host.mac) or not program:
            continue
        if not os.path.isdir(tool.measured or tool.folder):
            continue
        problem = _tool_problem(session, tool, program)
        if problem:
            yield Kept(PACKAGE_CACHES, f"{tool.name} cache", problem)
            continue
        size = _folder_size(session, tool.measured) if tool.measured else None
        yield Action(
            f"{tool.name} cache",
            (program, *tool.clean),
            size,
            tool.measured or tool.folder,
            check=_tool_check(tool, program),
        )
    if host.mac:
        yield from _brew_downloads(session)


def _tool_check(tool: _Tool, program: str) -> Callable[[Session], str]:
    return lambda session: _tool_problem(session, tool, program)


def _tool_problem(session: Session, tool: _Tool, program: str) -> str:
    """Make sure the tool is idle and will clean the folder we expect."""
    if session.programs().running(tool.programs):
        return f"{tool.name} is running"
    problem = path_problem(session, tool.folder, os.path.dirname(tool.folder))
    if problem:
        return problem
    result = session.host.run([program, *tool.ask], timeout=session.time_left(20))
    if not result.ok:
        return f"{tool.name} did not say where its cache is"
    if os.path.normpath(result.out.strip()) != tool.folder:
        return f"{tool.name} uses a different cache folder"
    return ""


def _folder_size(session: Session, path: str) -> int | None:
    """Allocated bytes in a cache, or None when part of it cannot be measured."""
    try:
        fact = measure(session, path)
    except OSError:
        return None
    return None if fact.problem else fact.size


def _brew_downloads(session: Session) -> Iterator[Found]:
    """Homebrew's own cleanup also removes old programs, so take only downloads."""
    host = session.host
    root = os.path.join(host.cache_dir, "Homebrew", "downloads")
    brew = find_program(host, "brew")
    if not brew or not os.path.isdir(root):
        return
    expected = os.path.dirname(root)

    def check(session: Session) -> str:
        if session.programs().running(r"brew(?:\.rb|\.sh)?"):
            return "Homebrew is running"
        saved = session.memo.get("brew")
        if saved is None:
            result = session.host.run([brew, "--cache"], timeout=session.time_left(20))
            saved = result.out.strip() if result.ok else ""
            session.memo["brew"] = saved
        return "" if saved == expected else "Homebrew uses a different cache folder"

    for name in sorted(os.listdir(root)):
        path = os.path.join(root, name)
        if os.path.isfile(path) and not os.path.islink(path):
            yield Candidate(PACKAGE_CACHES, (path,), root, check=check, direct=True)


@dataclass
class ActionResult:
    """What a command did, in words the user can act on."""

    ok: bool
    note: str
    freed: int = 0
    details: list[str] = field(default_factory=list)
    # The user stopped waiting, so nothing else may start.
    stopped: bool = False


def run_tool(session: Session, action: Action) -> ActionResult:
    """Run one package manager's cleaner after checking it again."""
    session.programs(fresh=True)
    problem = action.check(session) if action.check else ""
    if problem:
        return ActionResult(True, f"kept: {problem}")
    result = session.host.run(action.argv, timeout=10 * MINUTE)
    if not result.ok:
        reason = result.err.strip().splitlines()[-1:] or [f"exit {result.code}"]
        return ActionResult(False, reason[0])
    after = 0
    if action.size is not None and os.path.isdir(action.path):
        after = _folder_size(session, action.path) or 0
    return ActionResult(True, "cleaned", max(0, (action.size or 0) - after))


# ---- sudo ----


def find_old_snaps(session: Session) -> Iterator[Found]:
    snap = find_program(session.host, "snap")
    if not snap:
        return
    for name, revision in _disabled_snaps(session, snap):
        path = os.path.join(session.host.snap_root, f"{name}_{revision}.snap")
        try:
            size: int | None = os.lstat(path).st_blocks * 512
        except OSError:
            size = None
        argv = ("sudo", "snap", "remove", name, f"--revision={revision}")
        check = _snap_check(snap, name, revision)
        yield Action(f"{name} revision {revision}", argv, size, check=check)


def _disabled_snaps(session: Session, snap: str) -> list[tuple[str, str]]:
    result = session.host.run([snap, "list", "--all"], timeout=session.time_left(20))
    found = []
    for line in result.out.splitlines() if result.ok else []:
        fields = line.split()
        if len(fields) < 6 or "disabled" not in fields[-1].split(","):
            continue
        name, revision = fields[0], fields[2]
        if re.fullmatch(r"[a-z0-9][a-z0-9_-]*", name) and re.fullmatch(
            r"x?\d+", revision
        ):
            found.append((name, revision))
    return found


def _snap_check(snap: str, name: str, revision: str) -> Callable[[Session], str]:
    def check(session: Session) -> str:
        if (name, revision) in _disabled_snaps(session, snap):
            return ""
        return "that revision is no longer disabled"

    return check


def find_apt_cache(session: Session) -> Iterator[Found]:
    apt = find_program(session.host, "apt-get")
    size = 0
    try:
        with os.scandir(session.host.apt_root) as scan:
            for entry in scan:
                info = entry.stat(follow_symlinks=False)
                if stat.S_ISREG(info.st_mode):
                    size += info.st_blocks * 512
    except OSError:
        return
    if apt and size > _APT_LIMIT:
        yield Action("apt package files", ("sudo", "apt-get", "clean"), size)


def find_journal(session: Session) -> Iterator[Found]:
    program = find_program(session.host, "journalctl")
    if not program:
        return
    result = session.host.run([program, "--disk-usage"], timeout=session.time_left(20))
    match = re.search(r"take up ([\d.]+)([KMGT])", result.out)
    if not result.ok or not match:
        return
    size = int(float(match[1]) * 1024 ** ("KMGT".index(match[2]) + 1))
    if size > _JOURNAL_LIMIT:
        argv = ("sudo", "journalctl", f"--vacuum-size={_JOURNAL_TARGET}")
        yield Action("system journal", argv, size - 300 * MIB)


def sudo_allowed(host: Host, terminal: bool, yes: bool) -> bool:
    """Only a person at a terminal may run sudo from here."""
    return terminal and not yes and not host.agent_shell


def run_sudo(session: Session, action: Action) -> ActionResult:
    """Run one sudo command in the terminal, so it can ask for a password."""
    problem = action.check(session) if action.check else ""
    if problem:
        return ActionResult(True, f"kept: {problem}")
    code = subprocess.run(list(action.argv), check=False).returncode
    if code != 0:
        return ActionResult(False, f"exit {code}")
    return ActionResult(True, "done", action.size or 0)


# ---- slow cleaners ----


def _sweeper_name(host: Host) -> str:
    return f"{host.name}-disk-sweep"


def find_sweeper(session: Session) -> Iterator[Found]:
    """The machine's own disk sweeper, run with its pressure thresholds."""
    host = session.host
    name = _sweeper_name(host)
    script = host.path(".local", "libexec", name, name)
    if not os.path.isfile(script):
        return
    python = "/usr/bin/python3" if host.mac else find_program(host, "python3")
    argv = [python or "python3", "-I", script, "--pressure", "--apply", "--json"]
    if host.mac:
        # Its default folders include ~/tmp, which is never reclaim's to clean.
        argv += ["--root", host.path("projects")]
    elif _in_memory(session, "/tmp"):
        argv += ["--tmp-root", "/var/tmp"]
    yield Action("Disk sweeper", tuple(argv))


def _in_memory(session: Session, path: str) -> bool:
    return session.mounts.holding(path)[0] == "tmpfs"


def sweeper_summary(host: Host) -> str:
    """How long it takes and when it last finished."""
    takes = "a few seconds" if host.mac else "about 4 min"
    path = host.path(".local", "state", _sweeper_name(host), "status.json")
    try:
        with open(path, encoding="utf-8") as file:
            finished = float(json.load(file)["finished_at"])
    except (OSError, ValueError, KeyError, TypeError):
        return takes
    return f"{takes}, last ran {human_age(host.now() - finished)} ago"


def find_sase_cleanup(session: Session) -> Iterator[Found]:
    sase = find_program(session.host, "sase")
    if sase:
        yield Action("SASE cleanup", (sase, "disk", "reap", "--apply", "-j"))


def run_cleaner(
    host: Host,
    rule: str,
    action: Action,
    waiting: Callable[[float], None],
    poll: float = 0.5,
) -> ActionResult:
    """Run a slow cleaner in its own session with its output in a file.

    Ctrl-C then stops the waiting, not the cleaner, so a sweep is never cut off
    between moving something and deleting it.
    """
    folder = os.path.join(host.state_dir, "runs")
    base = os.path.join(folder, f"{int(host.now())}-{os.getpid()}-{rule}")
    try:
        os.makedirs(folder, mode=0o700, exist_ok=True)
        _drop_old_runs(folder)
        with open(base + ".out", "xb") as out, open(base + ".err", "xb") as err:
            process = subprocess.Popen(
                list(action.argv),
                stdin=subprocess.DEVNULL,
                stdout=out,
                stderr=err,
                start_new_session=True,
                env=host.environ,
            )
    except OSError as exc:
        return ActionResult(False, f"could not start: {exc.strerror}")
    start = host.clock()
    try:
        while True:
            try:
                process.wait(timeout=poll)
                break
            except subprocess.TimeoutExpired:
                waiting(host.clock() - start)
    except (KeyboardInterrupt, Stopped):
        note = f"still running on its own; its result will be in {base}.out"
        return ActionResult(False, note, stopped=True)
    with open(base + ".out", encoding="utf-8", errors="replace") as file:
        text = file.read()
    read = _read_sweep if rule == "disk-sweeper" else _read_reap
    result = read(text, process.returncode)
    if not result.ok:
        result.details.append(f"full output: {base}.out and {base}.err")
    return result


def _drop_old_runs(folder: str, keep: int = 20) -> None:
    """Remove this program's own oldest output files."""
    names = [name for name in os.listdir(folder) if re.match(r"\d+-\d+-", name)]
    for name in sorted(names, key=lambda name: int(name.split("-")[0]))[:-keep]:
        try:
            os.unlink(os.path.join(folder, name))
        except OSError:
            pass


def _load_report(text: str) -> dict[str, Any] | None:
    try:
        data = json.loads(text)
    except ValueError:
        return None
    return data if isinstance(data, dict) else None


def _read_sweep(text: str, code: int) -> ActionResult:
    if code == 0 and "already_running" in text[:200]:
        return ActionResult(True, "a scheduled sweep is already running")
    data = _load_report(text)
    if data is None:
        return ActionResult(False, f"exit {code} without a readable report")
    freed = data.get("freed_bytes")
    size = freed if isinstance(freed, int) else 0
    if code == 0:
        return ActionResult(True, f"deleted {human_size(size)}", size)
    reason = str(data.get("error") or f"{data.get('failed', '?')} deletions failed")
    return ActionResult(False, reason, size)


def _read_reap(text: str, code: int) -> ActionResult:
    data = _load_report(text)
    if data is None:
        return ActionResult(False, f"exit {code} without a readable report")
    freed = data.get("reclaimed_bytes")
    size = freed if isinstance(freed, int) else 0
    details = []
    steps = data.get("steps")
    for step in steps if isinstance(steps, list) else []:
        if not isinstance(step, dict):
            continue
        bad = (
            step.get("failed") or step.get("owner_error") or step.get("blocked_reason")
        )
        why = step.get("owner_error") or step.get("blocked_reason") or "failed"
        amount = step.get("reclaimed_bytes")
        state = (
            str(why) if bad else human_size(amount if isinstance(amount, int) else 0)
        )
        details.append(f"{step.get('owner', '?')}: {state}")
    ok = code == 0 and not data.get("failed")
    note = f"deleted {human_size(size)}"
    if not ok:
        note += f", but some of it failed (exit {code})"
    return ActionResult(ok, note, size, details)


# ---- things to mention but never delete ----


def find_stale_workspaces(session: Session) -> Iterator[Kept]:
    """Workspaces that SASE itself calls stale. Its cleanup skips Git checks."""
    host = session.host
    sase = find_program(host, "sase")
    projects = sorted(
        {
            str(row.get("project"))
            for row in session.workspaces.rows
            if row.get("stale") is True and row.get("project")
        }
    )
    for project in projects if sase else []:
        argv = [sase, "workspace", "cleanup", "-p", project, "-s", "-n"]
        result = host.run(argv, timeout=session.time_left(30))
        count = sum(
            1 for line in result.out.splitlines() if re.search(r" #\d+: /", line)
        )
        if result.ok and count:
            reason = f"review, then: {shlex.join(['sase', *argv[1:-1]])}"
            label = f"{count} stale {project} workspace" + ("" if count == 1 else "s")
            yield Kept("", label, reason, notable=True)


def find_large_tmp(session: Session, least: int = 1024 * MIB) -> Iterator[Kept]:
    """Big things in ~/tmp, which only their owner can judge."""
    host = session.host
    root = host.path("tmp")
    try:
        names = sorted(os.listdir(root))
    except OSError:
        return
    for name in names:
        path = os.path.join(root, name)
        size, newest = _rough_size(session, path)
        if size >= least:
            idle = human_age(host.now() - newest)
            label = f"~/tmp/{name}"
            reason = f"yours to judge, idle {idle}"
            yield Kept("", label, reason, path, size, notable=True)


def _rough_size(session: Session, path: str) -> tuple[int, float]:
    """Size and newest change of a tree that will not be deleted."""
    size, newest = 0, 0.0
    seen: set[tuple[int, int]] = set()
    stack = [path]
    while stack:
        session.check_time()
        current = stack.pop()
        try:
            info = os.lstat(current)
            key = (info.st_dev, info.st_ino)
            if info.st_dev != session.home_dev or key in seen:
                continue
            seen.add(key)
            size += info.st_blocks * 512
            newest = max(newest, info.st_mtime)
            if stat.S_ISDIR(info.st_mode):
                stack += [os.path.join(current, name) for name in os.listdir(current)]
        except OSError:
            continue
    return size, newest
