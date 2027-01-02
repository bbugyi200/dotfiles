"""Report what holds the space on this disk. Nothing here changes the disk.

Several processes share the walk, because one is too slow for a busy machine.
Each job stops after a moment and hands back the folders it did not reach, so a
huge folder is soon split between all of them.
"""

from __future__ import annotations

import multiprocessing
import os
import queue
import signal
import stat
import textwrap
import time
from collections.abc import Iterable
from dataclasses import dataclass, field
from typing import Any, NamedTuple

from reclaim.areas import Area, find_areas
from reclaim.guards import Mounts, Session
from reclaim.model import Host, Kept, OutOfTime, clean, human_age, human_size
from reclaim.ui import WIDTH, fit_path
from reclaim.workspaces import Workspaces

SHOWN = 15
_PROCESSES = 8
_JOB_SECONDS = 1.0
# How long running jobs may take to hand in their results at the deadline.
_GRACE = 2.0
_INDENT: dict[str, Any] = {
    "initial_indent": " " * 13,
    "subsequent_indent": " " * 15,
    "break_on_hyphens": False,
}


class _Job(NamedTuple):
    """A piece of one area to measure."""

    area: int
    # Not counted yet.
    tops: list[str]
    # Folders that are counted, but whose contents are not.
    folders: list[str]
    device: int
    seconds: float


class _Part(NamedTuple):
    """What one job measured."""

    area: int
    size: int
    newest: float
    unread: int
    # Hard-linked files with links elsewhere: inode, links seen, links, bytes.
    links: list[tuple[int, int, int, int]]
    # Folders it had no time for.
    rest: list[str]


def _changed(info: os.stat_result, now: float) -> float:
    """When an entry last changed, by the rules that the temp rules use."""
    if info.st_mtime > now:
        return info.st_ctime
    # Linking another copy changes ctime, and so does moving a folder.
    if stat.S_ISDIR(info.st_mode) or info.st_nlink > 1:
        return info.st_mtime
    return max(info.st_mtime, info.st_ctime)


def measure_part(job: _Job) -> _Part:
    """Measure until done or out of time. Runs in its own process."""
    stop = time.monotonic() + job.seconds
    now = time.time()
    size, newest, unread = 0, 0.0, 0
    links: dict[int, list[int]] = {}
    folders = list(job.folders)

    def count(info: os.stat_result, path: str) -> None:
        nonlocal size, newest
        if info.st_dev != job.device:
            return
        newest = max(newest, _changed(info, now))
        if stat.S_ISDIR(info.st_mode):
            size += info.st_blocks * 512
            folders.append(path)
        elif info.st_nlink == 1:
            size += info.st_blocks * 512
        else:
            # Space comes back only when the last link goes.
            entry = [0, info.st_nlink, info.st_blocks * 512]
            links.setdefault(info.st_ino, entry)[0] += 1

    for top in job.tops:
        try:
            count(os.lstat(top), top)
        except OSError:
            continue
    while folders and time.monotonic() < stop:
        folder = folders.pop()
        try:
            with os.scandir(folder) as scan:
                for entry in scan:
                    try:
                        count(entry.stat(follow_symlinks=False), entry.path)
                    except OSError:
                        continue
        except FileNotFoundError:
            continue
        except OSError:
            unread += 1
    open_links = []
    for inode, (seen, total, bytes_) in links.items():
        if seen >= total:
            size += bytes_
        else:
            open_links.append((inode, seen, total, bytes_))
    return _Part(job.area, size, newest, unread, open_links, folders)


@dataclass
class Where:
    """The finished report."""

    # Every area, largest first.
    areas: list[Area] = field(default_factory=list)
    seconds: float = 0.0
    # Time ran out before everything was measured.
    partial: bool = False
    unread: int = 0
    used: int = 0

    @property
    def measured(self) -> int:
        return sum(area.size for area in self.areas)


def _ignore_interrupt() -> None:
    """Ctrl-C reaches every process. Only the parent should answer it."""
    signal.signal(signal.SIGINT, signal.SIG_IGN)


def _measure(
    areas: list[Area], device: int, seconds: float, processes: int
) -> tuple[bool, int]:
    """Fill in the areas. Returns whether time ran out and unreadable folders."""
    deadline = time.monotonic() + seconds
    links: list[dict[int, list[int]]] = [{} for _ in areas]
    waiting = [0] * len(areas)
    unread = 0
    done: queue.Queue[_Part | BaseException] = queue.Queue()
    # A fork would copy the locks of threads that a scan may have left behind.
    context = multiprocessing.get_context("spawn")
    with context.Pool(processes, _ignore_interrupt) as pool:

        def submit(job: _Job) -> None:
            waiting[job.area] += 1
            pool.apply_async(
                measure_part, (job,), callback=done.put, error_callback=done.put
            )

        for index, area in enumerate(areas):
            submit(_Job(index, area.paths, [], device, _JOB_SECONDS))
        while any(waiting):
            left = deadline - time.monotonic()
            try:
                part = done.get(timeout=max(0.01, left + _GRACE))
            except queue.Empty:
                break
            if isinstance(part, BaseException):
                raise part
            index, area = part.area, areas[part.area]
            waiting[index] -= 1
            area.size += part.size
            area.newest = max(area.newest, part.newest)
            unread += part.unread
            for inode, seen, total, size in part.links:
                links[index].setdefault(inode, [0, total, size])[0] += seen
            if part.rest and left <= 0:
                area.partial = True
            elif part.rest:
                for start in range(min(processes, len(part.rest))):
                    piece = part.rest[start::processes]
                    submit(_Job(index, [], piece, device, _JOB_SECONDS))
            if left <= -_GRACE:
                break
    for index, area in enumerate(areas):
        area.partial = area.partial or waiting[index] > 0
        area.size += sum(
            size for seen, total, size in links[index].values() if seen >= total
        )
    return any(area.partial for area in areas), unread


def find_where(
    host: Host, seconds: float, kept: Iterable[Kept] = (), processes: int = 0
) -> Where:
    """Measure this disk. `kept` is what a cleanup just refused, and why."""
    start = time.monotonic()
    device = os.stat(host.home).st_dev
    # Nothing is deleted, so the checks behind a normal session are not needed.
    limit = host.clock() + seconds
    session = Session(host, Mounts({}), Workspaces(host), device, False, limit)
    try:
        session.workspaces.refresh(timeout=session.time_left(30))
        areas = find_areas(session)
    except OutOfTime:
        return Where(seconds=time.monotonic() - start, partial=True)
    reasons = {
        entry.path: entry.reason for entry in kept if entry.path and not entry.unfit
    }
    for area in areas:
        reason = reasons.get(area.paths[0]) if len(area.paths) == 1 else None
        if reason:
            area.clears = f"reclaim kept it: {reason}"
    left = max(1.0, seconds - (time.monotonic() - start))
    workers = processes or min(_PROCESSES, os.cpu_count() or 1)
    partial, unread = _measure(areas, device, left, workers)
    areas.sort(key=lambda area: -area.size)
    disk = os.statvfs(host.home)
    used = (disk.f_blocks - disk.f_bfree) * disk.f_frsize
    return Where(areas, time.monotonic() - start, partial, unread, used)


# ---- showing it ----


def where_text(report: Where, host: Host) -> str:
    """A few lines for each of the largest areas, at most 80 columns wide."""
    lines = [" WHAT HOLDS THE SPACE", ""]
    for area in report.areas[:SHOWN]:
        size = human_size(area.size) + ("+" if area.partial else " ")
        label = clean(area.label)
        if len(area.paths) > 1:
            label += f" ({len(area.paths):,} items)"
        lines.append(f"{size:>11}  {fit_path(label, WIDTH - 14)}")
        owner = area.owner
        if area.newest:
            owner += f", idle {human_age(host.now() - area.newest)}"
        text = clean(f"{owner}; {area.clears}")
        lines += textwrap.wrap(text, WIDTH - 1, **_INDENT)
    notes = [
        f"Measured {human_size(report.measured)} of the {human_size(report.used)} "
        f"in use, in {report.seconds:.0f} seconds. Files with hard links count "
        "only where every link is in one area."
    ]
    if report.partial:
        notes.append(
            "The time ran out, so sizes with a + are too small and other large "
            "areas may be missing. Use --scan-seconds to allow more."
        )
    if report.unread:
        notes.append(f"{report.unread:,} folders could not be read.")
    lines.append("")
    for note in notes:
        lines += [f" {line}" for line in textwrap.wrap(note, WIDTH - 2)]
    return "\n".join(lines) + "\n"


def where_json(report: Where, host: Host) -> dict[str, Any]:
    return {
        "areas": [
            {
                "label": area.label,
                "paths": area.paths,
                "size_bytes": area.size,
                "idle_seconds": (
                    round(max(0.0, host.now() - area.newest)) if area.newest else None
                ),
                "owner": area.owner,
                "cleared_by": area.clears,
                "partial": area.partial,
            }
            for area in report.areas[:SHOWN]
        ],
        "measured_bytes": report.measured,
        "used_bytes": report.used,
        "unreadable_folders": report.unread,
        "out_of_time": report.partial,
        "seconds": round(report.seconds, 1),
    }
