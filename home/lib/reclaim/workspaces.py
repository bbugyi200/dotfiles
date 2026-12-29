"""Ask SASE and Git whether a path inside a checkout may go."""

from __future__ import annotations

import json
import os
import shutil
from typing import TYPE_CHECKING, Any

from reclaim.model import HOUR, Host, inside

if TYPE_CHECKING:
    from reclaim.guards import Session

_CLAIM_FLAGS = ("claimed", "pinned", "claim_pinned")


class Workspaces:
    """SASE's numbered checkouts, as its own registry describes them."""

    def __init__(self, host: Host) -> None:
        self.host = host
        self.rows: list[dict[str, Any]] = []
        self.roots: set[str] = {host.workspaces_root}
        # The user's own clones that SASE also lists, such as ones in ~/projects.
        self.clones: dict[str, dict[str, Any]] = {}
        self.failure = "SASE's workspace list has not been read"

    def refresh(self, timeout: float = 30.0) -> None:
        """Read the list again. A failure keeps every workspace."""
        self.rows = []
        self.failure = "SASE's workspace list could not be read"
        sase = find_program(self.host, "sase")
        if not sase:
            return
        result = self.host.run([sase, "workspace", "list", "-a", "-j"], timeout=timeout)
        try:
            data = json.loads(result.out) if result.ok else None
            if not isinstance(data, dict):
                return
            rows = data["workspaces"]
            roots = {str(project["root_dir"]) for project in data["projects"]}
        except (ValueError, KeyError, TypeError):
            return
        if not isinstance(rows, list) or not all(isinstance(row, dict) for row in rows):
            return
        self.rows = rows
        self.roots = {self.host.workspaces_root} | {
            os.path.normpath(root) for root in roots if root.startswith("/")
        }
        folders = {str(row.get("checkout_dir") or ""): row for row in rows}
        self.clones = {
            folder: row
            for folder, row in folders.items()
            if folder and not self._managed(folder)
        }
        self.failure = ""

    def _managed(self, path: str) -> bool:
        """True when `path` is somewhere SASE keeps its checkouts."""
        return any(path == root or inside(path, root) for root in self.roots)

    def _clone(self, path: str) -> dict[str, Any] | None:
        for folder, row in self.clones.items():
            if path == folder or inside(path, folder):
                return row
        return None

    def covers(self, path: str) -> bool:
        """True when SASE's list decides whether `path` is busy."""
        return self._managed(path) or self._clone(path) is not None

    def checkout(self, path: str) -> dict[str, Any] | None:
        """The only listed checkout that holds `path`, or None."""
        found = []
        for row in self.rows:
            folder = str(row.get("checkout_dir") or "")
            if folder and (path == folder or inside(path, folder)):
                found.append(row)
        return found[0] if len(found) == 1 else None

    def problem(self, path: str) -> str:
        """Why a path in a SASE workspace must stay, or "". Others always pass."""
        clone = self._clone(path)
        if clone is None and not self._managed(path):
            return ""
        if self.failure:
            return self.failure
        if clone is not None:
            busy = clone.get("claimed") is not False or _occupied(clone)
            return "in a checkout that an agent is using" if busy else ""
        row = self.checkout(path)
        if row is None:
            return "in a workspace that SASE does not list"
        number = row.get("workspace_num")
        if type(number) is not int or number <= 0:
            return "in a primary checkout"
        if "primary" in (row.get("role"), row.get("materialization")):
            return "in a primary checkout"
        if any(row.get(flag) is not False for flag in _CLAIM_FLAGS):
            return "in a workspace that an agent claimed or pinned"
        if _occupied(row):
            return "in a workspace that a program is using"
        used = row.get("last_used_at")
        if isinstance(used, bool) or not isinstance(used, (int, float)):
            return "in a workspace with no last-used time"
        if self.host.now() - used < HOUR:
            return "in a workspace used within the hour"
        return ""

    def idle_checkouts(self) -> list[str]:
        """SASE's own checkouts that pass `problem`, so build output may go."""
        folders = {str(row.get("checkout_dir") or "") for row in self.rows}
        return sorted(
            folder
            for folder in folders
            if self._managed(folder) and not self.problem(folder)
        )


def _occupied(row: dict[str, Any]) -> bool:
    return row.get("cwd_occupant_agents") != [] or row.get("cwd_occupant_pids") != []


def find_program(host: Host, name: str) -> str:
    """The full path of a command on this host's PATH, or ""."""
    return shutil.which(name, path=host.environ.get("PATH", "")) or ""


def git_problem(session: Session, path: str, probe: str) -> str:
    """Why Git might still need `path`, or "" when it is ignored and untracked.

    `probe` names the file to test, relative to the folder that holds `path`.
    Tools that write their own .gitignore ignore the contents of a folder
    rather than the folder itself, so the probe can point inside it.
    """
    git = find_program(session.host, "git")
    if not git:
        return "Git is not available to check it"
    folder, name = os.path.split(path)
    env = {
        key: value
        for key, value in session.host.environ.items()
        if not key.startswith("GIT_")
    }
    env.update(GIT_OPTIONAL_LOCKS="0", GIT_TERMINAL_PROMPT="0", LC_ALL="C")
    base = [git, "--no-optional-locks", "-c", "core.fsmonitor=false", "-C", folder]
    timeout = session.time_left(20)
    ignored = session.host.run(
        [*base, "check-ignore", "-q", "--", probe or name], timeout=timeout, env=env
    )
    if ignored.code == 1:
        return "Git does not ignore it"
    if not ignored.ok:
        return "Git could not check it"
    timeout = session.time_left(20)
    tracked = session.host.run(
        [*base, "ls-files", "-z", "--", name], timeout=timeout, env=env
    )
    if not tracked.ok:
        return "Git could not check it"
    if tracked.out:
        return "Git tracks files inside it"
    return ""
