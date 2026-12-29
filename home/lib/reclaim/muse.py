"""Find Muse chats that nothing newer still refers to.

A chat is a dated folder plus one folder of the same name in each view. Chats
that link to each other, as a parent, fork or spawned chat, stay or go
together. The session index is only ever read.
"""

from __future__ import annotations

import os
import re
import sqlite3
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
_PROGRAMS = r"muse(?:-bin.*|-server.*|d)?"


@dataclass
class _Chat:
    folder: str
    paths: tuple[str, ...]
    links: tuple[str, ...]
    active: float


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


def _load(host: Host) -> dict[str, _Chat] | None:
    root = sessions_root(host)
    folders = _dated_folders(root)
    rows = _read_index(host)
    if folders is None or rows is None:
        return None
    try:
        views = [name for name in sorted(os.listdir(root)) if ".msp-view-" in name]
    except OSError:
        return None
    chats = {}
    for name, folder in folders.items():
        row = rows.get(name)
        if row is None or row[1] != folder:
            return None
        links = tuple(str(value) for value in row[2 : 2 + len(_LINKS)] if value)
        times = [value for value in row[2 + len(_LINKS) :] if value]
        if not all(isinstance(value, int) for value in times):
            return None
        copies = [os.path.join(root, view, name) for view in views]
        paths = (folder, *(path for path in copies if os.path.lexists(path)))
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
    chats = _load(host)
    if chats is None or state is None:
        yield Kept(RULE, "Muse chats", "incomplete session index", notable=True)
        return
    for family in _families(chats):
        members = [chats[name] for name in family]
        paths = tuple(path for chat in members for path in chat.paths)
        problem, recent = _family_problem(session, members)
        if problem:
            yield Kept(RULE, paths[0], problem, paths[0], recent=recent)
            continue
        check = _muse_check(paths, state)
        yield Candidate(RULE, paths, root, check=check)


def _family_problem(session: Session, members: list[_Chat]) -> tuple[str, bool]:
    if session.host.now() - max(chat.active for chat in members) < _AGE:
        return "used within 30 days, or linked to a chat that was", True
    for chat in members:
        log = os.path.join(chat.folder, "session.jsonl")
        if os.path.islink(log) or not os.path.isfile(log):
            return "has no session log", False
    return "", False


def _muse_check(
    paths: tuple[str, ...], state: tuple[int, ...]
) -> Callable[[Session], str]:
    def check(session: Session) -> str:
        if _index_state(session.host) != state:
            return "the Muse session index changed"
        root = sessions_root(session.host)
        views = [name for name in os.listdir(root) if ".msp-view-" in name]
        for name in {os.path.basename(path) for path in paths}:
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
