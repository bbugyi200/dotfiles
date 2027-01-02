"""Find Git repositories that read objects out of another repository.

Git writes the lender's folder into the borrower's objects/info/alternates and
records nothing in the lender. So the only way to know is to look at every
repository that could be a borrower: everything below home, the temporary
folders and each checkout SASE lists. That takes a minute or more on a big
disk, so it only happens when a clone is about to go.
"""

from __future__ import annotations

import os
import re
from collections import deque
from collections.abc import Iterable
from concurrent.futures import ThreadPoolExecutor
from dataclasses import dataclass, field

from reclaim.guards import Session, read_quietly
from reclaim.model import MINUTE, inside
from reclaim.workspaces import find_program

_WORKERS = 8
# Split the search into this many folders, so one big tree cannot hold it up.
_STARTS = 30_000
_BATCH = 100
_TIMEOUT = 15 * MINUTE
_INFO = "/objects/info"
# Loose objects. There are a great many of these folders and nothing is in them.
_LOOSE = re.compile(r"[0-9a-f]{2}")
# find starts each message with its own name, as it was called.
_DENIED = re.compile(
    r"(?:/.*/)?find: [`'\"]?(/.*?)['\"]?: Permission denied", re.DOTALL
)
_GONE = re.compile(r"(?:/.*/)?find: .*: (?:No such file or directory|Not a directory)")


@dataclass
class Borrowers:
    """Which object folders other repositories read. `failure` means unknown."""

    failure: str = ""
    # The borrowing repository's alternates file, and a folder that it names.
    loans: list[tuple[str, str]] = field(default_factory=list)

    def problem(self, paths: list[str]) -> str:
        """Why something in `paths` may still be read from elsewhere, or ""."""
        if self.failure:
            return self.failure
        for source, lender in self.loans:
            if any(inside(source, path) for path in paths):
                continue
            if any(lender == path or inside(lender, path) for path in paths):
                return f"another repository borrows from it: {source}"
        return ""


def find_borrowers(session: Session) -> Borrowers:
    """Search the whole machine. A folder that cannot be searched is a failure."""
    found = Borrowers()
    try:
        for source in _alternates_files(session):
            _read_alternates(source, found.loans)
    except OSError as exc:
        where = exc.filename or "this machine"
        found.failure = f"cannot search {where} for repositories that borrow from it"
    return found


def _alternates_files(session: Session) -> list[str]:
    host = session.host
    find = find_program(host, "find")
    if not find:
        raise FileNotFoundError
    found, starts = _split(session, _roots(session))
    env = {**host.environ, "LC_ALL": "C"}

    def search(batch: list[str]) -> list[str]:
        loose = f"*{os.path.dirname(_INFO)}/[0-9a-f][0-9a-f]"
        argv = [find, *batch, "-type", "d", "-path", loose, "-prune"]
        argv += ["-o", "-path", f"*{_INFO}/alternates", "-print0"]
        result = host.run(argv, timeout=session.time_left(_TIMEOUT), env=env)
        session.check_time()
        if not result.ok:
            _require_harmless(session, result.err)
        return [path for path in result.out.split("\0") if path]

    count = -(-len(starts) // _BATCH)
    with ThreadPoolExecutor(_WORKERS) as pool:
        for paths in pool.map(search, [starts[n::count] for n in range(count)]):
            found += paths
    return found


def _roots(session: Session) -> Iterable[str]:
    host = session.host
    rows = session.workspaces.rows
    listed = [str(row.get("checkout_dir") or "") for row in rows]
    roots = {os.path.realpath(host.home), *map(os.path.realpath, host.temp_roots)}
    roots |= {os.path.realpath(path) for path in listed if path.startswith("/")}
    return [
        root for root in sorted(roots) if not any(inside(root, top) for top in roots)
    ]


def _split(session: Session, roots: Iterable[str]) -> tuple[list[str], list[str]]:
    """Search from the top until there are enough folders to share out."""
    found = []
    waiting = deque(roots)
    while waiting and len(waiting) < _STARTS:
        session.check_time()
        folder = waiting.popleft()
        try:
            with os.scandir(folder) as scan:
                entries = list(scan)
        except (FileNotFoundError, NotADirectoryError):
            continue
        except PermissionError:
            _require_foreign(session, folder)
            continue
        objects = os.path.basename(folder) == "objects"
        for entry in entries:
            if entry.is_dir(follow_symlinks=False):
                if not (objects and _LOOSE.fullmatch(entry.name)):
                    waiting.append(entry.path)
            elif entry.name == "alternates" and folder.endswith(_INFO):
                found.append(entry.path)
    return found, list(waiting)


def _require_foreign(session: Session, folder: str) -> None:
    """Skip what other users keep private. Our own unreadable folders are unclear."""
    try:
        owner = os.lstat(folder).st_uid
    except FileNotFoundError:
        return
    if owner == session.host.uid:
        raise PermissionError(0, "cannot be searched", folder)


def _require_harmless(session: Session, errors: str) -> None:
    """Accept only folders that vanished or that belong to someone else."""
    lines = errors.splitlines()
    for line in lines:
        denied = _DENIED.fullmatch(line)
        if denied:
            _require_foreign(session, denied[1])
        elif not _GONE.fullmatch(line):
            raise OSError(0, "find failed")
    if not lines:
        raise OSError(0, "find failed")


def _read_alternates(source: str, loans: list[tuple[str, str]]) -> None:
    """Add each folder that one alternates file names."""
    try:
        text = read_quietly(source).decode("utf-8", "surrogateescape")
    except FileNotFoundError:
        return
    objects = os.path.dirname(os.path.dirname(source))
    for line in text.splitlines():
        if not line or line.startswith("#"):
            continue
        if line.startswith('"'):
            # Git quotes odd names in its own way, which is not decoded here.
            raise OSError(0, "unusual alternates", source)
        lender = os.path.join(objects, line)
        loans.append((source, os.path.realpath(lender)))
