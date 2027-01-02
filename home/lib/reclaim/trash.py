"""Move approved items into a private folder, check them again, then delete.

A slot is one batch of moves. Its manifest says "moving" until every item in
it has been checked in its new place, and "ready" after that. Only a ready slot
is ever deleted, so a run that stops half way cannot lose anything unchecked.
"""

from __future__ import annotations

import ctypes
import errno
import json
import os
import shutil
import stat
import sys
from dataclasses import dataclass, field
from typing import Any, Callable

from reclaim.guards import Limits, Session, examine, measure, same_tree
from reclaim.model import SAFE, Ask, Facts, Host, Item, Kept

_FULL = (errno.ENOSPC, errno.EDQUOT)
_BATCH = 1000
_MANIFESTS = {"manifest.new", "manifest.json"}
# Looks once for everything that could still need an item, then answers for each.
Watch = Callable[[Session], Ask]
# Why clones, named by their folder and the paths inside it, may not be deleted.
Verify = Callable[[Session, str, "tuple[str, ...]"], str]


def rename_new(source: str, target: str) -> None:
    """Rename without ever replacing something that already has the new name."""
    libc = ctypes.CDLL(None, use_errno=True)
    old, new = os.fsencode(source), os.fsencode(target)
    if sys.platform == "darwin":
        code = libc.renamex_np(old, new, 0x4)  # RENAME_EXCL
    else:
        code = libc.renameat2(-100, old, -100, new, 1)  # RENAME_NOREPLACE
    if code != 0:
        number = ctypes.get_errno()
        raise OSError(number, os.strerror(number), source)


@dataclass
class Leftover:
    """A slot from an earlier run whose items were all checked."""

    rule: str
    folder: str
    size: int
    names: list[str]
    # Where each name came from, and the verified clones inside it.
    sources: list[str] = field(default_factory=list)
    clones: list[tuple[str, ...]] = field(default_factory=list)


@dataclass
class Outcome:
    """What one deletion pass did."""

    freed: int = 0
    deleted: int = 0
    kept: list[Kept] = field(default_factory=list)
    errors: list[str] = field(default_factory=list)
    # Set when a rule must not touch anything more in this run.
    halted: str = ""


class _Slot:
    """One batch of moves in progress."""

    def __init__(self, trash: Trash, rule: str) -> None:
        self.trash = trash
        self.rule = rule
        self.folder = trash.new_folder()
        self.moved: list[tuple[Item, list[str]]] = []

    def write(self, state: str, items: list[tuple[Item, list[str]]]) -> None:
        """Record the batch. The rename makes the new manifest appear at once."""
        record = {
            "version": 1,
            "state": state,
            "rule": self.rule,
            "written_at": self.trash.host.now(),
            "items": [
                {
                    "from": list(item.paths),
                    "names": names,
                    "size": item.size,
                    "inodes": [[fact.dev, fact.ino] for fact in item.facts],
                    "clones": list(item.candidate.clones),
                }
                for item, names in items
            ],
        }
        self.trash.write_manifest(self.folder, record)

    def move(self, item: Item, number: int) -> None:
        """Move every path of one item, or none of them."""
        names = [f"{number}.{part}" for part in range(len(item.paths))]
        done: list[str] = []
        self.moved.append((item, done))
        for path, name in zip(item.paths, names):
            # Recorded first, so a signal during the rename cannot hide the move.
            done.append(name)
            rename_new(path, os.path.join(self.folder, name))

    def restore(self, item: Item, names: list[str]) -> list[str]:
        """Put an item back. Returns staged paths whose old place is taken."""
        stuck = []
        for path, name in reversed(list(zip(item.paths, names))):
            staged = os.path.join(self.folder, name)
            if not os.path.lexists(staged):
                continue
            try:
                rename_new(staged, path)
            except OSError:
                stuck.append(staged)
        self.moved = [entry for entry in self.moved if entry[0] is not item]
        return stuck


class Trash:
    """The private folder that items pass through on their way out."""

    def __init__(self, host: Host) -> None:
        self.host = host
        self.root = os.path.join(host.state_dir, "trash")
        self._count = 0

    def problem(self) -> str:
        """Why the folder cannot be trusted, or ""."""
        try:
            info = os.lstat(self.root)
        except FileNotFoundError:
            return ""
        except OSError as exc:
            return f"cannot read {self.root}: {exc.strerror}"
        if not stat.S_ISDIR(info.st_mode) or os.path.realpath(self.root) != self.root:
            return f"{self.root} is not a real folder"
        if info.st_uid != self.host.uid or stat.S_IMODE(info.st_mode) & 0o077:
            return f"{self.root} is not private"
        if info.st_dev != os.stat(self.host.home).st_dev:
            return f"{self.root} is on another disk"
        return ""

    def prepare(self) -> None:
        """Create the folder if needed and refuse one that others can reach."""
        os.makedirs(self.root, mode=0o700, exist_ok=True)
        problem = self.problem()
        if problem:
            raise PermissionError(errno.EPERM, problem)

    def new_folder(self) -> str:
        """Make an empty slot. Raises OSError when the disk is full."""
        self.prepare()
        while True:
            self._count += 1
            name = f"{int(self.host.now())}-{os.getpid()}-{self._count}"
            folder = os.path.join(self.root, name)
            try:
                os.mkdir(folder, 0o700)
            except FileExistsError:
                continue
            return folder

    def write_manifest(self, folder: str, record: dict[str, Any]) -> None:
        temporary = os.path.join(folder, "manifest.new")
        with open(temporary, "w", encoding="utf-8", errors="surrogateescape") as file:
            json.dump(record, file)
            file.flush()
            os.fsync(file.fileno())
        os.replace(temporary, os.path.join(folder, "manifest.json"))

    def drop_folder(self, folder: str) -> None:
        """Remove a slot's own files. A slot that still holds items stays."""
        try:
            names = os.listdir(folder)
            if set(names) <= _MANIFESTS:
                for name in names:
                    os.unlink(os.path.join(folder, name))
                os.rmdir(folder)
        except OSError:
            pass

    def interrupted(self) -> tuple[list[Leftover], list[Kept]]:
        """Slots that an earlier run left behind: ready ones, and the rest."""
        ready: list[Leftover] = []
        other: list[Kept] = []
        problem = self.problem()
        if problem:
            return [], [Kept("", "reclaim's own trash", problem, notable=True)]
        try:
            names = sorted(os.listdir(self.root))
        except OSError:
            return [], []
        for name in names:
            folder = os.path.join(self.root, name)
            if _holds_nothing(folder):
                continue
            left = self._read_slot(folder)
            if left is not None:
                ready.append(left)
                continue
            reason = "an interrupted move, left as it was"
            other.append(Kept("", folder, reason, path=folder, notable=True))
        return ready, other

    def _read_slot(self, folder: str) -> Leftover | None:
        """Verify a slot. Anything unexpected in it means None."""
        try:
            info = os.lstat(folder)
            if not stat.S_ISDIR(info.st_mode) or info.st_uid != self.host.uid:
                return None
            path = os.path.join(folder, "manifest.json")
            with open(path, encoding="utf-8", errors="surrogateescape") as file:
                record = json.load(file)
            if record["state"] != "ready" or record["version"] != 1:
                return None
            left = Leftover(str(record["rule"]), folder, 0, [])
            present = set(os.listdir(folder)) - {"manifest.json"}
            for item in record["items"]:
                clones = tuple(str(clone) for clone in item.get("clones", []))
                for name, inode, source in zip(
                    item["names"], item["inodes"], item["from"]
                ):
                    if name not in present:
                        continue
                    found = os.lstat(os.path.join(folder, name))
                    if [found.st_dev, found.st_ino] != inode:
                        return None
                    present.discard(name)
                    left.names.append(name)
                    left.sources.append(str(source))
                    left.clones.append(clones)
            if present or not left.names:
                return None
            return left
        except (OSError, ValueError, KeyError, TypeError):
            return None


class Deleter:
    """Deletes the items of one rule at a time."""

    def __init__(
        self, session: Session, trash: Trash, progress: Callable[[str], None]
    ) -> None:
        self.session = session
        self.trash = trash
        self.progress = progress

    def run(
        self,
        rule: str,
        tier: str,
        limits: Limits,
        items: list[Item],
        after_move: Callable[[Session], str] | None = None,
        group: int = _BATCH,
        watch: Watch | None = None,
    ) -> Outcome:
        """Delete items in batches, checking each one again first."""
        outcome = Outcome()
        done = 0
        for batch in self._batches(items, group):
            if outcome.halted:
                break
            self.session.programs(fresh=True)
            self.session.refresh_mounts()
            self._refresh_workspaces(batch)
            ready = []
            for item in batch:
                done += 1
                self.progress(f"checking {done} of {len(items)}")
                again = self._again(limits, item)
                if isinstance(again, Kept):
                    outcome.kept.append(again)
                else:
                    ready.append(again)
            if watch and ready:
                self.progress("looking for anything that still needs it")
                ready = self._unneeded(watch(self.session), ready, outcome)
            if not ready:
                continue
            self.progress(f"deleting {done} of {len(items)}")
            try:
                self._delete(rule, limits, ready, after_move, watch, outcome)
            except OSError as exc:
                if exc.errno in _FULL and tier == SAFE:
                    self._unlink(limits, ready, outcome)
                elif exc.errno in _FULL:
                    outcome.halted = "the disk is too full to move anything safely"
                else:
                    outcome.errors.append(str(exc))
                    outcome.halted = "the private trash folder cannot be used"
        return outcome

    def _unneeded(self, ask: Ask, items: list[Item], outcome: Outcome) -> list[Item]:
        ready = []
        for item in items:
            reasons = [ask(path, path) for path in item.paths]
            reason = next(filter(None, reasons), "")
            if reason:
                path = item.paths[0]
                outcome.kept.append(Kept(item.candidate.rule, path, reason, path))
            else:
                ready.append(item)
        return ready

    def _batches(self, items: list[Item], group: int) -> list[list[Item]]:
        """Split items so one checkout's moves share one workspace check."""
        checkouts: dict[str, list[Item]] = {}
        for item in items:
            row = self._checkout(item)
            folder = str(row["checkout_dir"]) if row else ""
            checkouts.setdefault(folder, []).append(item)
        return [
            members[start : start + group]
            for members in checkouts.values()
            for start in range(0, len(members), group)
        ]

    def _again(self, limits: Limits, item: Item) -> Any:
        try:
            return examine(self.session, item.candidate, limits, expected=item)
        except OSError:
            path = item.paths[0]
            return Kept(item.candidate.rule, path, "changed while being checked", path)

    def _refresh_workspaces(self, items: list[Item]) -> None:
        spaces = self.session.workspaces
        if any(spaces.covers(item.paths[0]) for item in items):
            spaces.refresh()

    def _checkout(self, item: Item) -> dict[str, Any] | None:
        spaces = self.session.workspaces
        path = item.paths[0]
        return spaces.checkout(path) if spaces.covers(path) else None

    def _delete(
        self,
        rule: str,
        limits: Limits,
        items: list[Item],
        after_move: Callable[[Session], str] | None,
        watch: Watch | None,
        outcome: Outcome,
    ) -> None:
        slot = _Slot(self.trash, rule)
        try:
            planned = [
                (item, [f"{number}.{part}" for part in range(len(item.paths))])
                for number, item in enumerate(items)
            ]
            slot.write("moving", planned)
            for number, item in enumerate(items):
                try:
                    slot.move(item, number)
                except OSError as exc:
                    if exc.errno in _FULL:
                        raise
                    reason = f"could not be moved ({exc.strerror})"
                    self._put_back(slot, item, slot.moved[-1][1], reason, outcome)
            self._recheck(slot, limits, after_move, watch, outcome)
            if slot.moved:
                slot.write("ready", slot.moved)
        except BaseException:
            for item, names in list(slot.moved):
                self._put_back(slot, item, names, "put back unchanged", outcome)
            self.trash.drop_folder(slot.folder)
            raise
        for item, names in slot.moved:
            errors = [
                error
                for name in names
                for error in _remove(os.path.join(slot.folder, name))
            ]
            if errors:
                outcome.errors += errors
            else:
                outcome.freed += item.size
                outcome.deleted += 1
        self.trash.drop_folder(slot.folder)

    def _recheck(
        self,
        slot: _Slot,
        limits: Limits,
        after_move: Callable[[Session], str] | None,
        watch: Watch | None,
        outcome: Outcome,
    ) -> None:
        """Look for anything that started using an item while it was moving."""
        # First, because it can be slow and the other answers must be fresh.
        ask = watch(self.session) if watch and slot.moved else None
        self.session.programs(fresh=True)
        self._refresh_workspaces([item for item, _ in slot.moved])
        halted = after_move(self.session) if after_move else ""
        if halted:
            outcome.halted = halted
        for item, names in list(slot.moved):
            staged = [os.path.join(slot.folder, name) for name in names]
            reason = halted
            programs = self.session.programs()
            for path, new, before in zip(item.paths, staged, item.facts):
                if reason:
                    break
                if programs.uses(path) or programs.uses(new):
                    reason = "a program started using it"
                elif not self._unchanged(before, new, limits, item.candidate.clones):
                    reason = "changed while it was being moved"
                elif os.path.lexists(path):
                    reason = "something new appeared in its place"
                else:
                    reason = self.session.workspaces.problem(path)
                    if ask and not reason:
                        reason = ask(path, new)
            if reason:
                self._put_back(slot, item, names, reason, outcome)

    def _unchanged(
        self, before: Facts, staged: str, limits: Limits, clones: tuple[str, ...]
    ) -> bool:
        try:
            after = measure(self.session, staged, links=limits.links, clones=clones)
        except OSError:
            return False
        return not after.problem and same_tree(before, after, moved=True)

    def _put_back(
        self, slot: _Slot, item: Item, names: list[str], reason: str, outcome: Outcome
    ) -> None:
        stuck = slot.restore(item, names)
        path = item.paths[0]
        if stuck:
            reason += f"; its old place is taken, so it is in {stuck[0]}"
            outcome.errors.append(f"{path}: {reason}")
        outcome.kept.append(
            Kept(item.candidate.rule, path, reason, path, item.size, notable=True)
        )

    def _unlink(self, limits: Limits, items: list[Item], outcome: Outcome) -> None:
        """Free space on a full disk by unlinking plain, rebuildable files only."""
        settled = {entry.path for entry in outcome.kept}
        for item in items:
            path = item.paths[0]
            if path in settled:
                continue
            again = self._again(limits, item)
            if isinstance(again, Kept):
                outcome.kept.append(again)
                continue
            plain = all(stat.S_ISREG(fact.mode) for fact in item.facts)
            if not (item.candidate.direct and plain and len(item.paths) == 1):
                reason = "the disk is too full to move it safely"
                outcome.kept.append(Kept(item.candidate.rule, path, reason, path))
                continue
            try:
                os.unlink(path)
            except OSError as exc:
                outcome.errors.append(f"{path}: {exc.strerror}")
                continue
            outcome.freed += item.size
            outcome.deleted += 1

    def finish(
        self,
        left: Leftover,
        watch: Watch | None = None,
        verify: Verify | None = None,
    ) -> Outcome:
        """Delete a slot that an earlier run had already checked."""
        outcome = Outcome()
        reason = ""
        ready = {entry.folder for entry in self.trash.interrupted()[0]}
        if left.folder not in ready:
            reason = "changed since the list was made"
        elif self.session.programs(fresh=True).uses(left.folder):
            reason = "in use by a running program"
        staged = [os.path.join(left.folder, name) for name in left.names]
        if verify and not reason:
            # Time has passed, so what made the clones safe to delete may not hold.
            for path, clones in zip(staged, left.clones):
                reason = reason or verify(self.session, path, clones)
        if watch and not reason:
            ask = watch(self.session)
            for path, source in zip(staged, left.sources):
                reason = reason or ask(source, path)
        if reason:
            outcome.kept.append(Kept(left.rule, left.folder, reason, left.folder))
            return outcome
        for name in left.names:
            outcome.errors += _remove(os.path.join(left.folder, name))
        if not outcome.errors:
            outcome.freed = left.size
            outcome.deleted = len(left.names)
        self.trash.drop_folder(left.folder)
        return outcome


def _holds_nothing(folder: str) -> bool:
    try:
        return set(os.listdir(folder)) <= _MANIFESTS
    except OSError:
        return False


def leftover_size(session: Session, left: Leftover) -> str:
    """Measure a verified slot. Returns why it must stay, or ""."""
    total = 0
    for name, clones in zip(left.names, left.clones):
        path = os.path.join(left.folder, name)
        if session.programs().uses(path):
            return "in use by a running program"
        fact = measure(session, path, clones=clones)
        if fact.problem:
            return fact.problem
        total += fact.size
    left.size = total
    return ""


def _remove(path: str) -> list[str]:
    """Delete a staged file or folder. Returns what went wrong."""
    try:
        if stat.S_ISDIR(os.lstat(path).st_mode):
            shutil.rmtree(path)
        else:
            os.unlink(path)
    except FileNotFoundError:
        return []
    except OSError as exc:
        return [f"{path}: {exc.strerror}"]
    return []
