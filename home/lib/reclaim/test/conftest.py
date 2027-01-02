"""A fake machine: temporary folders, clock, program list and commands."""

from __future__ import annotations

import json
import os
import shutil
import subprocess
import time
from collections.abc import Sequence
from pathlib import Path
from typing import Any, Callable

import pytest

from reclaim.guards import Session
from reclaim.model import DAY, Host, Result, run_command
from reclaim.programs import Programs
from reclaim.rules import RULES
from reclaim.scanner import Report, run_scan
from reclaim.trash import Deleter, Trash

MOUNTS = "1 1 0:1 / / rw,relatime shared:1 - ext4 /dev/root rw\n"
Reply = Callable[[list[str]], Result]


def ok(out: str = "") -> Result:
    return Result(0, out, "")


class World:
    """Everything a test can arrange. Nothing here is outside `top`."""

    def __init__(self, top: Path) -> None:
        self.top = Path(os.path.realpath(top))
        self.home = self.top / "home"
        self.bin = self.top / "fakebin"
        self.temp = self.top / "tmp"
        for folder in (self.home, self.bin, self.temp, self.top / "block"):
            folder.mkdir()
        # Files made during a test have a ctime of now, so the fake clock runs
        # ahead and `age` moves a file's mtime forward from there.
        self.now = float(int(time.time()) + 100 * DAY)
        self.ticks = 1000.0
        self.used_paths: list[str] = []
        self.program_names: list[str] = ["zsh"]
        self.program_scans = 0
        self.scan_error: Exception | None = None
        self.on_scan: Callable[[], None] | None = None
        self.mounts = MOUNTS
        self.spaces: list[dict[str, Any]] = []
        # What `sase agent list` prints, or None when it fails.
        self.agents: list[dict[str, Any]] | None = []
        # What GitHub answers for each "owner/name".
        self.github: dict[str, Path] = {}
        self.calls: list[list[str]] = []
        self.replies: dict[str, Reply] = {"sase": self._sase}
        git = shutil.which("git")
        assert git
        os.symlink(git, self.bin / "git")
        find = shutil.which("find")
        assert find
        os.symlink(find, self.bin / "find")
        self.program("sase")
        self.host = Host(
            home=str(self.home),
            uid=os.getuid(),
            system="linux",
            name="testbox",
            environ={"PATH": str(self.bin), "HOME": str(self.home)},
            now=lambda: self.now,
            clock=self._clock,
            run=self._run,
            scan_programs=self._programs,
            mount_table=lambda: self.mounts,
            temp_roots=(str(self.temp),),
            crash_root=str(self.top / "crash"),
            snap_root=str(self.top / "snaps"),
            apt_root=str(self.top / "apt"),
            loop_root=str(self.top / "block"),
            system_roots=(),
            system_bins=(),
            system_node_modules=(),
        )

    def _clock(self) -> float:
        self.ticks += 0.001
        return self.ticks

    def _programs(self, host: Host) -> Programs:
        self.program_scans += 1
        if self.on_scan:
            self.on_scan()
        if self.scan_error:
            raise self.scan_error
        programs = Programs(self.ticks, host.mac)
        programs.seen = 1
        for path in self.used_paths:
            programs.add_path(path)
        for name in self.program_names:
            programs.add_name(name)
        return programs

    def _run(
        self,
        argv: Sequence[str],
        timeout: float = 30.0,
        env: dict[str, str] | None = None,
    ) -> Result:
        assert timeout > 0
        words = list(argv)
        name = os.path.basename(words[0])
        self.calls.append([name, *words[1:]])
        if name == "git" and "ls-remote" in words:
            return self._ls_remote(words, env or {})
        if name in ("git", "find"):
            return run_command(words, timeout, env)
        reply = self.replies.get(name)
        return reply(words) if reply else Result(127, "", "no such fake")

    def _ls_remote(self, words: list[str], env: dict[str, str]) -> Result:
        """Answer for GitHub from a local repository, and never use the network."""
        assert env["GIT_TERMINAL_PROMPT"] == "0"
        assert words[1:3] == ["-C", "/"]
        for name, server in self.github.items():
            url = f"https://github.com/{name}.git"
            if url in words:
                words[words.index(url)] = str(server)
                return run_command(words, 20, {**env, "GIT_ALLOW_PROTOCOL": "file"})
        return Result(128, "", "not found")

    def _sase(self, argv: list[str]) -> Result:
        if argv[1:3] == ["agent", "list"]:
            if self.agents is None:
                return Result(1, "", "no")
            return ok(json.dumps(self.agents))
        if argv[1:3] != ["workspace", "list"]:
            return Result(1, "", "unexpected")
        roots = [{"root_dir": self.host.workspaces_root}]
        return ok(json.dumps({"projects": roots, "workspaces": self.spaces}))

    def program(self, name: str) -> str:
        """Put a command on the fake PATH."""
        path = self.bin / name
        path.write_text("#!/bin/sh\nexit 99\n")
        path.chmod(0o755)
        return str(path)

    def file(self, path: Path | str, age: float = 90 * DAY, size: int = 5000) -> Path:
        """Make a file below home that last changed `age` seconds ago."""
        target = self.home / path
        target.parent.mkdir(parents=True, exist_ok=True)
        target.write_bytes(b"x" * size)
        self.age(target, age)
        return target

    def text(self, path: Path | str, text: str, age: float = 90 * DAY) -> Path:
        target = self.file(path, age)
        target.write_text(text)
        self.age(target, age)
        return target

    def age(self, path: Path, age: float, read: float | None = None) -> None:
        """Set how long ago a file changed and, if given, was read."""
        when = self.now - age
        used = when if read is None else self.now - read
        os.utime(path, (used, when), follow_symlinks=False)

    def session(self) -> Session:
        session = Session.start(self.host)
        session.workspaces.refresh()
        return session

    def deleter(self, session: Session) -> Deleter:
        return Deleter(session, Trash(self.host), lambda text: None)

    def run_folder(self, stamp: str, key: str, outcome: str = "") -> Path:
        """One agent run's artifacts. `stamp` is YYYYMMDDHHMMSS."""
        folder = self.home / ".sase/projects/app/artifacts/ace-run"
        folder = folder / stamp[:6] / stamp[6:8] / stamp
        self.text(folder / "agent_meta.json", json.dumps({"launch_scratch_key": key}))
        self.text(folder / "raw_prompt.md", "do the work")
        if outcome:
            self.text(folder / "done.json", json.dumps({"outcome": outcome}))
        return folder

    def checkout(self, number: int = 7, **changes: Any) -> Path:
        """A numbered SASE checkout that passes every check unless changed."""
        default = Path(self.host.workspaces_root) / "me" / "app" / f"app_{number}"
        folder = Path(changes.get("checkout_dir", default))
        folder.mkdir(parents=True, exist_ok=True)
        row = {
            "checkout_dir": str(folder),
            "project": "app",
            "workspace_num": number,
            "role": "managed",
            "materialization": "clone",
            "claimed": False,
            "pinned": False,
            "claim_pinned": False,
            "cwd_occupant_agents": [],
            "cwd_occupant_pids": [],
            "last_used_at": self.now - 2 * DAY,
            "stale": False,
        }
        row.update(changes)
        self.spaces = [
            entry for entry in self.spaces if entry["checkout_dir"] != str(folder)
        ]
        self.spaces.append(row)
        return folder


def git(folder: Path, *words: str) -> str:
    """Run real Git with a fixed identity and none of the user's settings."""
    env = {
        "PATH": os.environ["PATH"],
        "HOME": str(folder),
        "GIT_CONFIG_NOSYSTEM": "1",
        "GIT_AUTHOR_NAME": "t",
        "GIT_AUTHOR_EMAIL": "t@example.com",
        "GIT_COMMITTER_NAME": "t",
        "GIT_COMMITTER_EMAIL": "t@example.com",
    }
    done = subprocess.run(
        ["git", "-C", str(folder), *words],
        env=env,
        check=True,
        capture_output=True,
        text=True,
    )
    return done.stdout


@pytest.fixture
def world(tmp_path: Path) -> World:
    return World(tmp_path)


def scan(world: World, *rules: str, named: bool = True, seconds: float = 60) -> Report:
    """Scan with real threads. No rules means all of them."""
    session = Session.start(world.host)
    trash = Trash(world.host)
    wanted = rules or tuple(rule.id for rule in RULES)
    return run_scan(session, trash, wanted, named, False, seconds, lambda age: None)


def names(report: Report, rule: str) -> list[str]:
    """Base names of what one rule offers."""
    for row in report.rows:
        if row.rule == rule:
            return sorted(os.path.basename(item.paths[0]) for item in row.items)
    return []


def reasons(report: Report) -> dict[str, str]:
    """Why each thing was kept, by base name."""
    return {os.path.basename(entry.label): entry.reason for entry in report.kept}
