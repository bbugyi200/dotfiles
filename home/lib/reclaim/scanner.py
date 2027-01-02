"""Run every finder and guard at once, and stop on time."""

from __future__ import annotations

import os
import queue
import threading
from collections.abc import Iterable
from dataclasses import dataclass, field, replace
from typing import Callable

from reclaim import commands, projects
from reclaim.finders import Found
from reclaim.guards import Session, drop_conflicts, examine
from reclaim.model import (
    SMALL_ROW,
    Action,
    Candidate,
    Item,
    Kept,
    OutOfTime,
    Row,
)
from reclaim.rules import BY_ID, RULES, Rule
from reclaim.trash import Trash, leftover_size

_THREADS = 8
_CHUNK = 100
_PROJECT_RULES = (projects.PYTHON_CACHES, projects.SWIFT_BUILDS)
_NOTES = ""


@dataclass
class Report:
    """Everything one scan learned."""

    rows: list[Row] = field(default_factory=list)
    kept: list[Kept] = field(default_factory=list)
    seconds: float = 0.0
    # Titles of the rules that ran out of time.
    unfinished: list[str] = field(default_factory=list)
    restricted: int = 0

    def numbered(self) -> list[Row]:
        return [row for row in self.rows if not row.hidden]


Job = Callable[[], None]


class _Scan:
    """A small pool of threads working through jobs in priority order."""

    def __init__(self, session: Session, wanted: Iterable[str]) -> None:
        self.session = session
        self.wanted = set(wanted)
        self.items: dict[str, list[Item]] = {rule.id: [] for rule in RULES}
        self.actions: dict[str, list[Action]] = {rule.id: [] for rule in RULES}
        self.kept: list[Kept] = []
        self.partial: set[str] = set()
        self.failures: list[str] = []
        self._jobs: queue.PriorityQueue[tuple[int, int, tuple[str, ...], Job]] = (
            queue.PriorityQueue()
        )
        self._lock = threading.Lock()
        self._count = 0
        self._open = 0
        self._closed = False
        self._running: list[tuple[str, ...]] = []
        self._idle = threading.Event()

    def add(self, priority: int, rules: tuple[str, ...], job: Job) -> None:
        with self._lock:
            self._count += 1
            self._open += 1
            self._idle.clear()
            self._jobs.put((priority, self._count, rules, job))

    def work(self) -> None:
        """Thread body. A job that runs out of time marks its rules partial."""
        while True:
            _, _, rules, job = self._jobs.get()
            with self._lock:
                if self._closed:
                    return
                self._running.append(rules)
            try:
                self.session.check_time()
                job()
            except OutOfTime:
                self._mark(rules)
            except Exception as exc:  # one broken rule must not hide the others
                self._mark(rules)
                with self._lock:
                    name = rules[0] or "notes"
                    self.failures.append(f"{name}: {type(exc).__name__}: {exc}")
            with self._lock:
                self._running.remove(rules)
                self._open -= 1
                if self._open == 0:
                    self._idle.set()

    def _mark(self, rules: tuple[str, ...]) -> None:
        with self._lock:
            if not self._closed:
                self.partial.update(rules)

    def finished(self, seconds: float) -> bool:
        return self._idle.wait(seconds)

    def close(self) -> None:
        """Ignore anything a stuck thread finds from now on."""
        with self._lock:
            self._closed = True
            waiting = [entry[2] for entry in list(self._jobs.queue)]
            for rules in waiting + self._running:
                self.partial.update(rules)

    def collect(self, rule: Rule, found: Iterable[Found], priority: int) -> None:
        """Sort what a finder yields, sharing the guards between threads."""
        chunk: list[Candidate] = []
        for entry in found:
            if rule.id not in self.wanted:
                continue
            if isinstance(entry, Candidate):
                chunk.append(entry)
                if len(chunk) == _CHUNK:
                    self._examine_later(rule, chunk, priority)
                    chunk = []
            else:
                self.record(rule.id, entry)
        if chunk:
            self._examine_later(rule, chunk, priority)

    def _examine_later(self, rule: Rule, chunk: list[Candidate], priority: int) -> None:
        def job() -> None:
            for candidate in chunk:
                self.session.check_time()
                self.record(rule.id, examine(self.session, candidate, rule.limits))

        self.add(priority, (rule.id,), job)

    def record(self, rule: str, entry: object) -> None:
        with self._lock:
            if self._closed:
                return
            if isinstance(entry, Item):
                self.items[rule].append(entry)
            elif isinstance(entry, Action):
                self.actions[rule].append(entry)
            elif isinstance(entry, Kept):
                self.kept.append(entry)


def _plan(scan: _Scan, notes: bool) -> None:
    """Queue every job: cheap rules, then projects, then the long lists."""
    session = scan.session
    for rule in RULES:
        find = rule.find
        if rule.id not in scan.wanted or find is None:
            continue
        priority = 8 if rule.last else 1

        def job(
            rule: Rule = rule, find: Callable = find, first: int = priority
        ) -> None:
            scan.collect(rule, find(session), first)

        scan.add(priority, (rule.id,), job)
    shared = tuple(name for name in _PROJECT_RULES if name in scan.wanted)
    if shared:
        scan.add(0, shared, lambda: _plan_projects(scan, shared))
    if notes:

        def stale() -> None:
            for entry in commands.find_stale_workspaces(session):
                scan.record(_NOTES, entry)

        def large() -> None:
            for entry in commands.find_large_tmp(session):
                scan.record(_NOTES, entry)

        scan.add(2, (_NOTES,), stale)
        scan.add(9, (_NOTES,), large)


def _plan_projects(scan: _Scan, shared: tuple[str, ...]) -> None:
    for folder in projects.project_folders(scan.session):

        def job(folder: str = folder) -> None:
            found: dict[str, list[Found]] = {name: [] for name in _PROJECT_RULES}
            try:
                for entry in projects.search_project(scan.session, folder):
                    if isinstance(entry, Candidate):
                        found[entry.rule].append(entry)
            finally:
                for name in shared:
                    scan.collect(BY_ID[name], found[name], 3)

        scan.add(4, shared, job)


def run_scan(
    session: Session,
    trash: Trash,
    wanted: Iterable[str],
    named: bool,
    verbose: bool,
    seconds: float,
    progress: Callable[[float], None],
) -> Report:
    """Scan with a deadline and build the rows for the screen."""
    clock = session.host.clock
    start = clock()
    # A thread that is stuck past the deadline keeps this copy, so it stops soon.
    timed = replace(session, deadline=start + seconds)
    timed.workspaces.refresh(timeout=timed.time_left(30))
    scan = _Scan(timed, wanted)
    _plan(scan, notes=not named)
    for _ in range(_THREADS):
        threading.Thread(target=scan.work, daemon=True).start()
    # Threads notice the deadline themselves. The extra second lets them finish.
    while not scan.finished(0.1) and clock() < start + seconds + 1:
        progress(clock() - start)
    scan.close()
    report = _build(session, trash, scan, named, verbose)
    report.seconds = clock() - start
    return report


def _build(
    session: Session, trash: Trash, scan: _Scan, named: bool, verbose: bool
) -> Report:
    kept = list(scan.kept)
    for failure in scan.failures:
        kept.append(Kept(_NOTES, "A rule stopped early", failure, notable=True))
    found: dict[str, list[Item]] = {}
    for rule in RULES:
        items = sorted(scan.items[rule.id], key=lambda item: item.paths[0])
        if rule.choose:
            mine = [entry for entry in kept if entry.rule == rule.id]
            late = rule.id in scan.partial
            items, extra = rule.choose(session, items, mine, late)
            kept += extra
        found[rule.id] = items
    drop_conflicts(found, kept, kept.append)
    kept = _settled(found, kept)
    leftovers, interrupted = trash.interrupted()
    kept += interrupted
    report = Report()
    report.unfinished = [rule.title for rule in RULES if rule.id in scan.partial]
    if _NOTES in scan.partial:
        report.unfinished.append("large ~/tmp items or stale workspaces")
    for left in leftovers:
        if left.rule not in BY_ID:
            reason = "an interrupted move of an unknown kind"
            kept.append(Kept(_NOTES, left.folder, reason, notable=True))
    report.restricted = session.programs().restricted
    for rule in RULES:
        if rule.id not in scan.wanted:
            continue
        row = Row(rule.id, _title(rule, found[rule.id]), rule.tier)
        row.items = found[rule.id]
        row.actions = sorted(scan.actions[rule.id], key=lambda act: act.label)
        row.partial = rule.id in scan.partial
        for left in leftovers:
            if left.rule == rule.id:
                problem = leftover_size(session, left)
                if problem:
                    reason = f"an interrupted move: {problem}"
                    kept.append(Kept(rule.id, left.folder, reason, notable=True))
                else:
                    row.leftovers.append(left)
        if row.empty:
            continue
        row.summary = rule.summary(session.host, row)
        size = row.size
        row.hidden = size is not None and size < SMALL_ROW and not (named or verbose)
        report.rows.append(row)
    for number, row in enumerate(report.numbered(), 1):
        row.number = number
    report.kept = kept
    return report


def _settled(found: dict[str, list[Item]], kept: list[Kept]) -> list[Kept]:
    """Drop what one rule said about a path once a fitting rule has judged it."""
    judged = {path for items in found.values() for item in items for path in item.paths}
    judged |= {entry.path for entry in kept if entry.path and not entry.unfit}
    settled: dict[tuple[str, str, str], Kept] = {}
    for entry in kept:
        if not (entry.unfit and entry.path in judged):
            # Rules that share a folder can keep the same thing for one reason.
            settled.setdefault((entry.label, entry.reason, entry.path), entry)
    return list(settled.values())


def _title(rule: Rule, items: list[Item]) -> str:
    """Name the tool when a versions row is only about one of them."""
    if rule.id == "old-versions" and items:
        tools = {item.candidate.label.rsplit(" ", 1)[0] for item in items}
        if len(tools) == 1:
            return f"Old {tools.pop()} versions"
    return rule.title


def lower_priority() -> None:
    """Give way to everything else on the machine."""
    try:
        os.nice(10)
    except OSError:
        pass
