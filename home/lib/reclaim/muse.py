"""Find Muse chats that nothing newer still refers to.

A chat is a dated folder plus one folder of the same name in each view. Chats
that link to each other, as a parent, fork or spawned chat, stay or go
together. The session index is only ever read.
"""

from __future__ import annotations

import json
import os
import re
import sqlite3
import stat
from collections.abc import Iterator
from dataclasses import dataclass
from typing import Any, Callable
from urllib.parse import quote

from reclaim.finders import Found
from reclaim.guards import Session
from reclaim.model import DAY, Candidate, Host, Kept

RULE = "muse-chats"
_AGE = 30 * DAY
_ID = re.compile(r"[0-9a-f]{8}(?:-[0-9a-f]{4}){3}-[0-9a-f]{12}")
_LINKS = (
    "msp_fork_source_session_id",
    "msp_parent_session_id",
    "msp_spawned_by_parent_session_id",
)
_TIMES = (
    "created_at_us",
    "updated_at_us",
    "msp_created_at_us",
    "msp_updated_at_us",
    "msp_last_activity_at_us",
)
_ANY_ID = re.compile(_ID.pattern.encode())
_LOG = "session.jsonl"
_UNCLEAR = "the session index or a chat's log is unclear"
_UNINDEXED = "missing from Muse's index, or linked to a chat that is"
# Reading more log than this would take up the whole scan.
_MOST_LOGS = 1024**3
_PROGRAMS = r"muse(?:-bin.*|-server.*|d)?"


@dataclass
class _Chat:
    folder: str
    paths: tuple[str, ...]
    links: tuple[str, ...]
    active: float
    indexed: bool = True


def _data_folder(host: Host) -> str:
    return host.path(".local", "share", "muse")


def sessions_root(host: Host) -> str:
    return os.path.join(_data_folder(host), "sessions")


def _index_path(host: Host) -> str:
    return os.path.join(_data_folder(host), "session-index.db")


def _index_state(host: Host) -> tuple[int, ...] | None:
    try:
        info = os.stat(_index_path(host))
    except OSError:
        return None
    return (info.st_ino, info.st_size, info.st_mtime_ns)


def _read_index(host: Host) -> dict[str, tuple[Any, ...]] | None:
    """Each session's folder, links and times, or None when anything is missing."""
    wanted = ("session_id", "session_dir", *_LINKS, *_TIMES)
    uri = f"file:{quote(_index_path(host))}?mode=ro"
    try:
        database = sqlite3.connect(uri, uri=True, timeout=2)
    except sqlite3.Error:
        return None
    try:
        query = f"SELECT {', '.join(wanted)} FROM sessions"
        return {str(row[0]): row for row in database.execute(query)}
    except sqlite3.Error:
        return None
    finally:
        database.close()


def _dated_folders(root: str) -> dict[str, str] | None:
    """Session id to dated folder. None when the layout is not fully understood."""
    found: dict[str, str] = {}

    def children(folder: str) -> list[str]:
        return [os.path.join(folder, name) for name in sorted(os.listdir(folder))]

    try:
        years = [
            os.path.join(root, name)
            for name in sorted(os.listdir(root))
            if re.fullmatch(r"\d{4}", name)
        ]
        for year in years:
            for month in children(year):
                for day in children(month):
                    for folder in children(day):
                        name = os.path.basename(folder)
                        if not _ID.fullmatch(name) or name in found:
                            return None
                        found[name] = folder
    except OSError:
        return None
    return found


def _logs(folder: str) -> dict[str, os.stat_result] | None:
    """Every log in a chat and its subagents, or None when one is unclear."""
    logs = {}
    try:
        for top, _, names in os.walk(folder, onerror=_fail):
            if _LOG in names:
                path = os.path.join(top, _LOG)
                logs[path] = os.lstat(path)
    except OSError:
        return None
    regular = all(stat.S_ISREG(info.st_mode) for info in logs.values())
    return logs if regular else None


def _logged_ids(session: Session, folder: str) -> set[str] | None:
    """Every id in the logs of a chat that has no index row, or None when unclear.

    The log names other chats in many kinds of record, so any id counts. A chat
    without a log names nobody.
    """
    logs = _logs(folder)
    if logs is None:
        return None
    read: dict[tuple[int, ...], set[str]] = session.memo.setdefault("muse-logs", {})
    found: set[str] = set()
    for path, info in logs.items():
        # Each family asks again before it moves. Only a changed log is reread.
        times = (info.st_mtime_ns, info.st_ctime_ns)
        key = (info.st_dev, info.st_ino, info.st_size, *times)
        if key not in read:
            session.check_time()
            try:
                read[key] = _ids_in(path)
            except (OSError, ValueError):
                return None
        found |= read[key]
    return found


def _ids_in(path: str) -> set[str]:
    """Ids in one log. Raises ValueError unless every line is a JSON record."""
    found: set[str] = set()
    with open(os.open(path, os.O_RDONLY | os.O_NOFOLLOW), "rb") as file:
        for line in file:
            if not isinstance(json.loads(line), dict):
                raise ValueError(path)
            found.update(name.decode() for name in _ANY_ID.findall(line))
    return found


def _fail(error: OSError) -> None:
    raise error


def _load(session: Session) -> dict[str, _Chat] | str:
    """Every chat on disk, or why the whole rule must wait."""
    host = session.host
    root = sessions_root(host)
    folders = _dated_folders(root)
    rows = _read_index(host)
    if folders is None or rows is None:
        return _UNCLEAR
    unlisted = [_logs(folder) for name, folder in folders.items() if name not in rows]
    sizes = [info.st_size for logs in unlisted for info in (logs or {}).values()]
    if sum(sizes) > _MOST_LOGS:
        return f"{len(unlisted):,} chats are missing from Muse's index"
    try:
        views = [name for name in sorted(os.listdir(root)) if ".msp-view-" in name]
    except OSError:
        return _UNCLEAR
    chats = {}
    for name, folder in folders.items():
        copies = [os.path.join(root, view, name) for view in views]
        paths = (folder, *(path for path in copies if os.path.lexists(path)))
        row = rows.get(name)
        if row is None:
            logged = _logged_ids(session, folder)
            if logged is None:
                return _UNCLEAR
            chats[name] = _Chat(folder, paths, tuple(logged), 0, indexed=False)
            continue
        if row[1] != folder:
            return _UNCLEAR
        links = tuple(str(value) for value in row[2 : 2 + len(_LINKS)] if value)
        times = [value for value in row[2 + len(_LINKS) :] if value]
        if not all(isinstance(value, int) for value in times):
            return _UNCLEAR
        chats[name] = _Chat(folder, paths, links, max(times, default=0) / 1e6)
    # A session that is only in the index can still name one on disk.
    for name, row in rows.items():
        if name not in chats:
            for value in row[2 : 2 + len(_LINKS)]:
                if value in chats:
                    chats[str(value)].active = float("inf")
    return chats


def _families(chats: dict[str, _Chat]) -> list[list[str]]:
    """Split chats into groups that are connected by links."""
    near: dict[str, set[str]] = {name: set() for name in chats}
    for name, chat in chats.items():
        for link in chat.links:
            if link in chats:
                near[name].add(link)
                near[link].add(name)
    seen: set[str] = set()
    families = []
    for name in chats:
        if name in seen:
            continue
        family = []
        stack = [name]
        seen.add(name)
        while stack:
            current = stack.pop()
            family.append(current)
            for other in near[current] - seen:
                seen.add(other)
                stack.append(other)
        families.append(sorted(family))
    return families


def find_muse_chats(session: Session) -> Iterator[Found]:
    host = session.host
    root = sessions_root(host)
    if not os.path.isdir(root):
        return
    state = _index_state(host)
    chats = _load(session)
    if state is None or isinstance(chats, str):
        reason = chats if isinstance(chats, str) else _UNCLEAR
        yield Kept(RULE, "Muse chats", reason, notable=True)
        return
    indexed = frozenset(name for name, chat in chats.items() if chat.indexed)
    for family in _families(chats):
        members = [chats[name] for name in family]
        paths = tuple(path for chat in members for path in chat.paths)
        problem, recent = _family_problem(session, members)
        if problem:
            yield Kept(RULE, paths[0], problem, paths[0], recent=recent)
            continue
        check = _muse_check(frozenset(family), paths, indexed, state)
        yield Candidate(RULE, paths, root, check=check)


def _family_problem(session: Session, members: list[_Chat]) -> tuple[str, bool]:
    if not all(chat.indexed for chat in members):
        return _UNINDEXED, False
    if session.host.now() - max(chat.active for chat in members) < _AGE:
        return "used within 30 days, or linked to a chat that was", True
    for chat in members:
        log = os.path.join(chat.folder, _LOG)
        if os.path.islink(log) or not os.path.isfile(log):
            return "has no session log", False
    return "", False


def _muse_check(
    family: frozenset[str],
    paths: tuple[str, ...],
    indexed: frozenset[str],
    state: tuple[int, ...],
) -> Callable[[Session], str]:
    def check(session: Session) -> str:
        if _index_state(session.host) != state:
            return "the Muse session index changed"
        root = sessions_root(session.host)
        # The index says nothing about chats that it does not list.
        folders = _dated_folders(root)
        if folders is None:
            return "the Muse chats changed"
        for name, folder in folders.items():
            if name not in indexed:
                logged = _logged_ids(session, folder)
                if logged is None or logged & family:
                    return _UNINDEXED
        views = [name for name in os.listdir(root) if ".msp-view-" in name]
        for name in family:
            for view in views:
                path = os.path.join(root, view, name)
                if path not in paths and os.path.lexists(path):
                    return "gained a new view"
        return ""

    return check


def muse_is_running(session: Session) -> str:
    """Why Muse chats cannot move right now, or ""."""
    if session.programs(fresh=True).running(_PROGRAMS):
        return "Muse is running"
    return ""


def wait_for_muse(session: Session, sleep: Callable[[float], None]) -> str:
    """Give a running Muse up to a minute to finish. Returns "" once it has."""
    start = session.host.clock()
    while True:
        problem = muse_is_running(session)
        if not problem or session.host.clock() - start >= 60:
            return problem
        sleep(2)
