"""The one set of guards that every quick deletion must pass.

`examine` runs them all. The scan calls it to build the screen, and the
deletion code calls it again just before each move. Anything unclear is kept,
and the reason is reported.
"""

from __future__ import annotations

import errno
import os
import re
import stat
import threading
from dataclasses import dataclass, field
from hashlib import blake2b
from typing import Any, Callable

from reclaim.model import (
    MINUTE,
    Candidate,
    Facts,
    Host,
    Item,
    Kept,
    OutOfTime,
    SafetyScanError,
    add_with_parents,
    human_age,
    inside,
)
from reclaim.programs import Programs, scan_programs
from reclaim.workspaces import Workspaces, git_problem

# Never delete these, anything inside them, or a folder that contains them.
_PROTECTED = (
    "bob",
    "org",
    "tmp",
    ".sase",
    ".cache/sase",
    ".claude",
    ".config",
    ".ssh",
    ".gnupg",
    ".password-store",
    ".cargo",
    ".rustup",
    ".local/state/reclaim",
)
# The one folder inside a protected one that a rule may clean, by rule.
_OPENED = {"finished-builds": ".cache/sase/tmp/cargo-targets"}
_BARE_REPO = frozenset({"HEAD", "objects", "refs"})
_HOLDS_REPO = "holds a Git repository"
# BSD file flags: immutable or append-only, set by the user or the system, and
# macOS "restricted".
_LOCKED_FLAGS = 0x2 | 0x4 | 0x20000 | 0x40000 | 0x80000
# Program lists older than this are taken again before anything moves.
PROGRAMS_MAX_AGE = 20.0


@dataclass(frozen=True)
class Mounts:
    """Where filesystems are mounted, with their type and options."""

    points: dict[str, tuple[str, frozenset[str]]]

    def holding(self, path: str) -> tuple[str, frozenset[str]]:
        """The type and options of the filesystem that holds `path`."""
        best = ""
        for point in self.points:
            if (path == point or inside(path, point)) and len(point) > len(best):
                best = point
        return self.points.get(best, ("", frozenset()))

    def within(self, path: str) -> bool:
        """True when something is mounted on `path` or below it."""
        return any(point == path or inside(point, path) for point in self.points)


def read_mounts(host: Host) -> Mounts:
    """Read the mount table, or fail the safety scan."""
    if host.mount_table is not None:
        text = host.mount_table()
    elif host.mac:
        result = host.run(["/sbin/mount"], timeout=10)
        text = result.out if result.ok else ""
    else:
        try:
            with open(os.path.join(host.proc_root, "self", "mountinfo")) as file:
                text = file.read()
        except OSError:
            text = ""
    points = _parse_mac_mounts(text) if host.mac else _parse_linux_mounts(text)
    if not points:
        raise SafetyScanError("cannot read the list of mounted disks")
    return Mounts(points)


def _parse_linux_mounts(text: str) -> dict[str, tuple[str, frozenset[str]]]:
    points = {}
    for line in text.splitlines():
        before, _, after = line.partition(" - ")
        fields = before.split()
        kind = after.split()
        if len(fields) < 6 or not kind:
            continue
        point = re.sub(r"\\([0-7]{3})", lambda m: chr(int(m[1], 8)), fields[4])
        points[point] = (kind[0], frozenset(fields[5].split(",")))
    return points


def _parse_mac_mounts(text: str) -> dict[str, tuple[str, frozenset[str]]]:
    points = {}
    for line in text.splitlines():
        match = re.match(r"^.+? on (/.*) \(([^()]*)\)$", line)
        if match:
            options = [option.strip() for option in match[2].split(",")]
            points[match[1]] = (options[0], frozenset(options[1:]))
    return points


def access_times_work(host: Host, mounts: Mounts) -> bool:
    """True when reading a file reliably updates its access time within a day."""
    if host.mac:
        # APFS skips most updates unless the volume is mounted strictatime.
        _, options = mounts.holding("/System/Volumes/Data")
        return "strictatime" in options
    kind, options = mounts.holding(host.home)
    return bool(kind) and "noatime" not in options


@dataclass
class Session:
    """What the guards know about the machine during one run."""

    host: Host
    mounts: Mounts
    workspaces: Workspaces
    home_dev: int
    access_times: bool
    deadline: float | None = None
    _programs: Programs | None = None
    memo: dict[str, Any] = field(default_factory=dict)
    # Held while filling `memo`, so that scan threads do not repeat slow work.
    lock: threading.RLock = field(default_factory=threading.RLock)
    # The same for answers that can take many seconds, so others need not wait.
    slow_lock: threading.RLock = field(default_factory=threading.RLock)

    @classmethod
    def start(cls, host: Host) -> Session:
        mounts = read_mounts(host)
        session = cls(
            host=host,
            mounts=mounts,
            workspaces=Workspaces(host),
            home_dev=os.stat(host.home).st_dev,
            access_times=access_times_work(host, mounts),
        )
        session.programs(fresh=True)
        return session

    def programs(self, fresh: bool = False) -> Programs:
        """Paths that running programs use. Taken again once it is too old.

        During a timed scan one list serves the whole scan, because nothing is
        deleted from it without a new list.
        """
        current = self._programs
        if current is not None and not fresh:
            age = self.host.clock() - current.taken_at
            if self.deadline is not None or age < PROGRAMS_MAX_AGE:
                return current
        scan = self.host.scan_programs or scan_programs
        self._programs = scan(self.host)
        return self._programs

    def check_time(self) -> None:
        if self.deadline is not None and self.host.clock() >= self.deadline:
            raise OutOfTime

    def time_left(self, limit: float) -> float:
        """How long a helper command may run, at most `limit` seconds."""
        if self.deadline is None:
            return limit
        left = self.deadline - self.host.clock()
        if left <= 0:
            raise OutOfTime
        return min(limit, left)

    def refresh_mounts(self) -> None:
        self.mounts = read_mounts(self.host)


@dataclass(frozen=True)
class Limits:
    """How old a rule's targets must be."""

    age: int = 0
    # Also require that no file inside was read within `age`.
    unused: bool = False
    git: bool = False
    # Judge hard-linked files by mtime alone. Linking or unlinking another copy
    # of a file, as uv does all day, updates the ctime of every copy.
    links: bool = False


def path_problem(session: Session, path: str, root: str, rule: str = "") -> str:
    """Why `path` cannot be a target of a rule rooted at `root`, or ""."""
    host = session.host
    if not path.startswith("/") or os.path.normpath(path) != path:
        return "unusual path"
    if not inside(path, root):
        return "outside its rule's folder"
    if ".git" in path.split("/"):
        return "part of a Git repository"
    opened = host.path(_OPENED[rule]) if rule in _OPENED else ""
    for name in _PROTECTED:
        kept = host.path(name)
        if inside(opened, kept) and root == opened == os.path.dirname(path):
            continue
        if path == kept or inside(path, kept) or inside(kept, path):
            return "a protected folder"
    try:
        root_stat = os.lstat(root)
        if not stat.S_ISDIR(root_stat.st_mode) or os.path.realpath(root) != root:
            return "its folder is redirected by a link"
        if root_stat.st_uid not in (host.uid, 0):
            return "its folder belongs to someone else"
        parent = os.path.dirname(path)
        if os.path.realpath(parent) != parent:
            return "its folder is redirected by a link"
        top = os.lstat(path)
    except FileNotFoundError:
        return "already gone"
    except OSError as exc:
        return f"cannot read it ({exc.strerror})"
    if stat.S_ISLNK(top.st_mode):
        return "a link, not a real file or folder"
    if session.mounts.within(path):
        return "a disk is mounted inside"
    return ""


def read_quietly(path: str, limit: int = 4 * 1024 * 1024) -> bytes:
    """Read a small regular file without following a link or marking it as read."""
    flags = os.O_RDONLY | os.O_NOFOLLOW | os.O_NONBLOCK
    try:
        handle = os.open(path, flags | getattr(os, "O_NOATIME", 0))
    except PermissionError:
        handle = os.open(path, flags)
    with os.fdopen(handle, "rb") as file:
        if not stat.S_ISREG(os.fstat(file.fileno()).st_mode):
            raise OSError(errno.EINVAL, "not a regular file")
        data = file.read(limit + 1)
    if len(data) > limit:
        raise OSError(errno.EFBIG, "too large")
    return data


def _entry_problem(info: os.stat_result, session: Session) -> str:
    mode = info.st_mode
    if info.st_uid != session.host.uid:
        return "holds files that belong to someone else"
    if info.st_dev != session.home_dev:
        return "on another disk"
    if not (stat.S_ISREG(mode) or stat.S_ISDIR(mode) or stat.S_ISLNK(mode)):
        return "holds a socket, pipe or device"
    if getattr(info, "st_flags", 0) & _LOCKED_FLAGS:
        return "holds locked files"
    return ""


class _Walk:
    """Accumulates one `measure` call."""

    def __init__(
        self, session: Session, now: float, cutoff: float | None, links: bool
    ) -> None:
        self.session = session
        self.by_mtime = links
        self.now = now
        self.cutoff = cutoff
        self.size = 0
        self.newest = 0.0
        self.used = 0.0
        self.entries = 0
        self.digest = 0
        self.links: dict[tuple[int, int], list[int]] = {}

    def add(self, info: os.stat_result, name: str) -> str:
        """Count one entry. Returns why the whole tree must stay, or ""."""
        problem = _entry_problem(info, self.session)
        if problem:
            return problem
        changed = info.st_ctime
        if changed > self.now + MINUTE:
            return "holds a file dated in the future"
        # Tools can write a future mtime. Only the kernel sets ctime.
        future = info.st_mtime > self.now
        linked = stat.S_ISREG(info.st_mode) and info.st_nlink > 1
        mtime_only = self.by_mtime and linked and not future
        newest = changed if future else max(info.st_mtime, changed)
        if mtime_only:
            newest = info.st_mtime
        self.newest = max(self.newest, newest)
        if self.cutoff is not None and newest > self.cutoff:
            return f"changed {human_age(self.now - newest)} ago"
        self.entries += 1
        folder = stat.S_ISDIR(info.st_mode)
        if stat.S_ISREG(info.st_mode):
            self.used = max(self.used, info.st_atime)
        if folder or info.st_nlink == 1:
            self.size += info.st_blocks * 512
        else:
            key = (info.st_dev, info.st_ino)
            seen = self.links.setdefault(key, [0, info.st_nlink, info.st_blocks * 512])
            seen[0] += 1
        # Moving a folder changes its own ctime but nothing below it.
        ctime = info.st_ctime_ns if name and not mtime_only else 0
        text = (
            f"{name}\0{info.st_ino}\0{info.st_mode}\0{info.st_size}\0"
            f"{info.st_mtime_ns}\0{ctime}"
        )
        entry = blake2b(text.encode("utf-8", "surrogateescape"), digest_size=8)
        self.digest = (self.digest + int.from_bytes(entry.digest(), "big")) % 2**64
        return ""

    def facts(self, top: os.stat_result, problem: str) -> Facts:
        # Space comes back only when the last link to a file goes away.
        freed = sum(size for seen, total, size in self.links.values() if seen >= total)
        return Facts(
            dev=top.st_dev,
            ino=top.st_ino,
            mode=top.st_mode,
            mtime_ns=top.st_mtime_ns,
            ctime_ns=top.st_ctime_ns,
            size=self.size + freed,
            newest=self.newest,
            used=self.used,
            entries=self.entries,
            digest=self.digest,
            problem=problem,
        )


def measure(
    session: Session,
    path: str,
    age: int | None = None,
    links: bool = False,
    clones: tuple[str, ...] = (),
) -> Facts:
    """Walk a file or folder without following links.

    Stops at the first entry that means the tree must stay, including one that
    changed within `age` seconds. `links` is explained in `Limits`. `clones`
    names the folders inside whose `.git` has been verified and may be measured.
    """
    now = session.host.now()
    walk = _Walk(session, now, None if age is None else now - age, links)
    verified = {os.path.normpath(os.path.join(clone, ".git")) for clone in clones}
    top = os.lstat(path)
    problem = walk.add(top, "")
    folder_mode = stat.S_ISDIR(top.st_mode)
    if folder_mode and not problem and top.st_mode & 0o700 != 0o700:
        problem = "a folder that cannot be changed"
    stack = [""] if folder_mode else []
    while stack and not problem:
        session.check_time()
        folder = stack.pop()
        try:
            with os.scandir(os.path.join(path, folder)) as scan:
                entries = list(scan)
        except OSError:
            problem = "holds a folder that cannot be read"
            break
        names = {entry.name for entry in entries}
        if _BARE_REPO <= names and folder not in verified:
            problem = _HOLDS_REPO
            break
        for count, entry in enumerate(entries):
            if count % 512 == 511:
                session.check_time()
            name = os.path.join(folder, entry.name)
            try:
                info = entry.stat(follow_symlinks=False)
            except OSError:
                problem = "changed while being checked"
                break
            if entry.name == ".git" and not (
                empty_marker(info) or (stat.S_ISDIR(info.st_mode) and name in verified)
            ):
                problem = _HOLDS_REPO
                break
            problem = walk.add(info, name)
            if problem:
                break
            if stat.S_ISDIR(info.st_mode):
                if info.st_mode & 0o700 != 0o700:
                    problem = "holds a folder that cannot be changed"
                    break
                stack.append(name)
    return walk.facts(top, problem)


def empty_marker(info: os.stat_result) -> bool:
    """uv leaves empty .git files in its cache. They are not repositories."""
    return stat.S_ISREG(info.st_mode) and info.st_size == 0


def same_tree(before: Facts, after: Facts, moved: bool = False) -> bool:
    """True when nothing changed between two measurements of one tree."""
    fields = ["dev", "ino", "mode", "mtime_ns", "entries", "digest"]
    if not moved:
        fields.append("ctime_ns")
    return all(getattr(before, name) == getattr(after, name) for name in fields)


def examine(
    session: Session,
    candidate: Candidate,
    limits: Limits,
    expected: Item | None = None,
) -> Item | Kept:
    """Run every guard on one candidate.

    `expected` is what the user agreed to. Any difference from it keeps the
    candidate, because it may no longer be the thing they saw.
    """

    def kept(path: str, reason: str, **extra: bool) -> Kept:
        label = candidate.label or path
        return Kept(candidate.rule, label, reason, path=path, **extra)

    if limits.unused and not session.access_times:
        reason = "this disk does not record when files were last read"
        return kept(candidate.paths[0], reason)
    facts = []
    for path in candidate.paths:
        problem = path_problem(session, path, candidate.root, candidate.rule)
        if not problem and session.programs().uses(path):
            problem = "in use by a running program"
        if not problem:
            problem = session.workspaces.problem(path)
        if problem:
            return kept(path, problem)
        try:
            age = limits.age or None
            fact = measure(session, path, age, limits.links, candidate.clones)
        except OSError:
            return kept(path, "changed while being checked")
        if fact.problem:
            recent = fact.problem.startswith("changed ")
            unfit = fact.problem == _HOLDS_REPO
            return kept(path, fact.problem, recent=recent, unfit=unfit)
        facts.append(fact)
    item = Item(candidate, tuple(facts))
    now = session.host.now()
    if limits.unused and now - item.used < limits.age:
        reason = f"used {human_age(now - item.used)} ago"
        return kept(candidate.paths[0], reason, recent=True)
    if expected is not None and not all(
        same_tree(old, new) for old, new in zip(expected.facts, item.facts)
    ):
        return kept(candidate.paths[0], "changed since the list was made")
    problem = candidate.check(session) if candidate.check else ""
    if not problem and limits.git:
        problem = git_problem(session, candidate.paths[0], candidate.git_probe)
    if problem:
        return kept(candidate.paths[0], problem)
    return item


def drop_conflicts(
    found: dict[str, list[Item]], kept: list[Kept], report: Callable[[Kept], None]
) -> None:
    """Remove items that touch a path a rule decided to keep, or already chose.

    A kept path protects itself, its contents and every folder above it, unless
    the rule only said that it is not the right one for that path.
    """
    kept_paths = {entry.path for entry in kept if entry.path and not entry.unfit}
    kept_tree: set[str] = set()
    for path in kept_paths:
        add_with_parents(kept_tree, path)
    chosen: set[str] = set()
    chosen_tree: set[str] = set()
    for rule, items in found.items():
        passed = []
        for item in items:
            reason = ""
            for path in item.paths:
                if path in kept_tree or _covered(path, kept_paths):
                    reason = "touches something another rule kept"
                elif path in chosen_tree or _covered(path, chosen):
                    reason = "already part of another row"
            if reason:
                report(Kept(rule, item.paths[0], reason, item.paths[0], item.size))
                continue
            passed.append(item)
            for path in item.paths:
                chosen.add(path)
                add_with_parents(chosen_tree, path)
        found[rule] = passed


def _covered(path: str, paths: set[str]) -> bool:
    parent = os.path.dirname(path)
    while parent != path:
        if parent in paths:
            return True
        path, parent = parent, os.path.dirname(parent)
    return False
