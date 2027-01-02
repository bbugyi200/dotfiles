"""What SASE's listed agents use, and the Cargo output of runs that ended."""

from __future__ import annotations

import json
import os
import re
from collections.abc import Iterator
from dataclasses import dataclass, field
from typing import Any, Callable

from reclaim.finders import Found
from reclaim.guards import Session, read_quietly
from reclaim.model import MINUTE, Ask, Candidate, Host, Kept
from reclaim.workspaces import find_program

RULE = "finished-builds"
# Reasons to keep a build that mean its agent is still at work.
UNFINISHED = "its agent has not finished"
FOLLOWED = "an agent still follows its run"
_UNREAD = "SASE's agent list could not be read"
# A scan asks about many folders at once. Nothing moves on an answer this old.
_MAX_AGE = 2 * MINUTE
_TARGET = re.compile(r".+-ws\d+-(\d{2})(\d{2})(\d{2})_(\d{6})")
_PROMPTS = ("raw_prompt.md", "submitted_prompt.md")


@dataclass
class Agents:
    """Every agent SASE lists, in all projects. `failure` set means unknown."""

    failure: str = ""
    # Artifact folders of listed agents and of the runs they continue.
    folders: set[str] = field(default_factory=set)
    # Names of the scratch folders that listed agents own.
    scratch: set[str] = field(default_factory=set)
    # Folders whose files hold each agent's instructions.
    _sources: list[tuple[str, str, bool]] = field(default_factory=list)
    _texts: list[str] | None = None
    _texts_failure: str = ""

    def names(self, paths: list[str]) -> str:
        """Why an agent's instructions may still need one of `paths`, or ""."""
        if self.failure:
            return self.failure
        if self._texts is None:
            texts: list[str] = []
            for source in self._sources:
                if not _add_instructions(texts, *source):
                    self._texts_failure = "an agent's prompt could not be read"
            # Set last, because another scan thread may be asking too.
            self._texts = texts
        if self._texts_failure:
            return self._texts_failure
        if any(path in text for path in paths for text in self._texts):
            return "named in an agent's instructions"
        return ""


def _add_instructions(
    texts: list[str], folder: str, starter: str, monitor: bool
) -> bool:
    """Collect prompts, and what a monitor will do next. False when unreadable."""
    found = [os.path.join(folder, name) for name in _PROMPTS]
    if monitor:
        # A monitor has no prompt of its own. Its successor gets the starter's.
        found += [os.path.join(starter, name) for name in _PROMPTS if starter]
        found.append(os.path.join(folder, "staged_monitor_launch.json"))
        for top, _, names in os.walk(os.path.join(folder, "continuation")):
            found += [os.path.join(top, name) for name in names]
    found = [path for path in found if os.path.lexists(path)]
    if monitor:
        found.append(os.path.join(folder, "agent_meta.json"))
    try:
        for path in found:
            text = read_quietly(path).decode("utf-8", "surrogateescape")
            # JSON may write a slash as "\\/".
            texts.append(text.replace("\\/", "/"))
    except OSError:
        return False
    return bool(found)


def read_agents(session: Session, fresh: bool = False) -> Agents:
    """Ask SASE which agents it lists, reusing a recent answer unless `fresh`."""
    with session.slow_lock:
        now = session.host.clock()
        saved = session.memo.get("agents")
        if saved and not fresh and now - saved[0] < _MAX_AGE:
            return saved[1]
        agents = _ask_sase(session)
        session.memo["agents"] = (now, agents)
        return agents


def _ask_sase(session: Session) -> Agents:
    sase = find_program(session.host, "sase")
    if not sase:
        return Agents(_UNREAD)
    result = session.host.run(
        [sase, "agent", "list", "-j"], timeout=session.time_left(60)
    )
    try:
        rows = json.loads(result.out) if result.ok else None
    except ValueError:
        rows = None
    if not isinstance(rows, list) or not all(isinstance(row, dict) for row in rows):
        return Agents(_UNREAD)
    agents = Agents()
    for row in rows:
        folder = row.get("artifacts_dir")
        if not folder:
            # SASE lists it, but nothing says what it uses.
            agents._texts_failure = "an agent has no artifacts folder"
            continue
        if not isinstance(folder, str):
            return Agents(_UNREAD)
        folder = os.path.normpath(folder)
        agents.folders.add(folder)
        try:
            meta = _read_json(os.path.join(folder, "agent_meta.json"))
        except FileNotFoundError:
            # An agent that is just starting has not written it yet.
            meta = {}
        except (OSError, ValueError):
            return Agents("an agent's own record could not be read")
        key, starter = (
            str(meta.get(name) or "")
            for name in ("launch_scratch_key", "monitor_starter_artifacts_dir")
        )
        if key:
            agents.scratch.add(key)
        if starter:
            starter = os.path.normpath(starter)
            agents.folders.add(starter)
        agents._sources.append((folder, starter, bool(row.get("is_monitor"))))
    return agents


def _read_json(path: str) -> dict[str, Any]:
    data = json.loads(read_quietly(path))
    if not isinstance(data, dict):
        raise ValueError(path)
    return data


# ---- Cargo output of finished runs ----


def targets_root(host: Host) -> str:
    return host.path(".cache", "sase", "tmp", "cargo-targets")


def find_finished_builds(session: Session) -> Iterator[Found]:
    root = targets_root(session.host)
    if session.host.mac:
        return
    try:
        names = sorted(os.listdir(root))
    except OSError:
        return
    agents = read_agents(session)
    if agents.failure and names:
        yield Kept(RULE, root, agents.failure, notable=True)
        return
    for name in names:
        path = os.path.join(root, name)
        problem = build_problem(session, agents, name)
        if problem:
            yield Kept(RULE, path, problem, path, recent=True)
            continue
        yield Candidate(RULE, (path,), root, check=_build_check(name))


def _build_check(name: str) -> Callable[[Session], str]:
    return lambda session: build_problem(session, read_agents(session), name)


def watch_builds(session: Session) -> Ask:
    """Read the agents again, just before and just after the builds move."""
    agents = read_agents(session, fresh=True)
    return lambda old, new: build_problem(session, agents, os.path.basename(old))


def build_problem(session: Session, agents: Agents, name: str) -> str:
    """Why this build may still be needed, or "" once its run has ended."""
    host = session.host
    if agents.failure:
        return agents.failure
    match = _TARGET.fullmatch(name)
    if not match:
        return "not named after an agent run"
    own = host.environ.get("CARGO_TARGET_DIR")
    if own and os.path.normpath(own) == os.path.join(targets_root(host), name):
        return "this run's own build output"
    if name in agents.scratch:
        return UNFINISHED
    year, month, day, clock = match.groups()
    stamp = f"20{year}{month}{day}{clock}"
    projects = host.path(".sase", "projects")
    try:
        folders = sorted(os.listdir(projects))
    except OSError:
        return "SASE's run history could not be read"
    ended = False
    for project in folders:
        run = os.path.join(projects, project, "artifacts", "ace-run")
        run = os.path.join(run, f"20{year}{month}", day, stamp)
        try:
            meta = _read_json(os.path.join(run, "agent_meta.json"))
            if meta.get("launch_scratch_key") != name:
                continue
            if run in agents.folders:
                return FOLLOWED
            outcome = _read_json(os.path.join(run, "done.json")).get("outcome")
        except (OSError, ValueError):
            continue
        ended = ended or outcome in ("completed", "failed")
    return "" if ended else "no finished run matches it"
