"""Shared types and formatting for reclaim.

Everything the program reads from the machine goes through `Host`, so tests can
replace the clock, the commands, the program list and the folders.
"""

from __future__ import annotations

import os
import signal
import socket
import subprocess
import sys
import time
from collections.abc import Sequence
from dataclasses import dataclass, field
from typing import Any, Callable, NamedTuple

VERSION = "1.1.1"

MIB = 1024**2
GIB = 1024**3
MINUTE = 60
HOUR = 60 * MINUTE
DAY = 24 * HOUR

SAFE = "safe"
YOUR_CALL = "your-call"
SUDO = "sudo"
SLOW = "slow"
TIERS = (SAFE, YOUR_CALL, SUDO, SLOW)

# Rows smaller than this stay hidden unless -v or --only asks for them.
SMALL_ROW = 20 * MIB

EXIT_OK = 0
EXIT_FAILED = 1
EXIT_REFUSED = 2
EXIT_SHORT = 3

AGENT_MARKERS = (
    "SASE_AGENT",
    "LC_SASE_AGENT",
    "CLAUDECODE",
    "CODEX_THREAD_ID",
    "AI_AGENT",
)


# Asks, with an item's old and new path, why it must stay. "" lets it go.
Ask = Callable[[str, str], str]


class OutOfTime(Exception):
    """The scan deadline passed before a measurement finished."""


class SafetyScanError(Exception):
    """A check that every deletion depends on could not run."""


class Stopped(BaseException):
    """A signal asked the run to stop. Staged files are put back first."""


class Result(NamedTuple):
    """What a finished command returned."""

    code: int
    out: str
    err: str

    @property
    def ok(self) -> bool:
        return self.code == 0


def run_command(
    argv: Sequence[str],
    timeout: float = 30.0,
    env: dict[str, str] | None = None,
) -> Result:
    """Run a command quietly. A missing program or a timeout is a failed Result."""
    try:
        proc = subprocess.Popen(
            list(argv),
            stdin=subprocess.DEVNULL,
            stdout=subprocess.PIPE,
            stderr=subprocess.PIPE,
            env=env,
            start_new_session=True,
        )
    except (OSError, ValueError) as exc:
        return Result(127, "", str(exc))
    try:
        out, err = proc.communicate(timeout=max(0.1, timeout))
    except subprocess.TimeoutExpired:
        _kill_group(proc)
        return Result(124, "", "timed out")
    except BaseException:
        _kill_group(proc)
        raise
    return Result(
        proc.returncode,
        out.decode("utf-8", "surrogateescape"),
        err.decode("utf-8", "surrogateescape"),
    )


def _kill_group(proc: subprocess.Popen[bytes]) -> None:
    try:
        os.killpg(proc.pid, signal.SIGKILL)
    except OSError:
        proc.kill()
    proc.communicate()


@dataclass
class Host:
    """The machine being cleaned."""

    home: str
    uid: int
    system: str
    name: str
    environ: dict[str, str]
    now: Callable[[], float] = time.time
    clock: Callable[[], float] = time.monotonic
    run: Callable[..., Result] = run_command
    # Replaces the real program scan in tests; see programs.scan_programs.
    scan_programs: Callable[[Host], Any] | None = None
    proc_root: str = "/proc"
    mount_table: Callable[[], str] | None = None
    temp_roots: tuple[str, ...] = ("/tmp", "/var/tmp")
    crash_root: str = "/var/crash"
    snap_root: str = "/var/lib/snapd/snaps"
    apt_root: str = "/var/cache/apt/archives"
    loop_root: str = "/sys/block"
    # Measured for the --where report only.
    system_roots: tuple[str, ...] = (
        "/opt",
        "/swap.img",
        "/swapfile",
        "/usr",
        "/var/cache",
        "/var/crash",
        "/var/lib",
        "/var/log",
    )
    system_bins: tuple[str, ...] = ("/usr/local/bin", "/opt/homebrew/bin")
    system_node_modules: tuple[str, ...] = (
        "/usr/lib/node_modules",
        "/usr/local/lib/node_modules",
        "/opt/homebrew/lib/node_modules",
    )

    def path(self, *parts: str) -> str:
        """A path under the home directory."""
        return os.path.join(self.home, *parts)

    @property
    def mac(self) -> bool:
        return self.system == "darwin"

    @property
    def state_dir(self) -> str:
        return self.path(".local", "state", "reclaim")

    @property
    def cache_dir(self) -> str:
        """The folder where apps on this system keep their caches."""
        return self.path("Library", "Caches") if self.mac else self.path(".cache")

    @property
    def workspaces_root(self) -> str:
        return self.path(".local", "state", "sase", "workspaces")

    @property
    def workspaces_roots(self) -> tuple[str, ...]:
        """All the places SASE keeps numbered checkouts on this machine."""
        if self.mac:
            library = self.path("Library", "Application Support", "sase", "workspaces")
            return self.workspaces_root, library
        return (self.workspaces_root,)

    @property
    def agent_shell(self) -> bool:
        """True when an AI agent, here or at the far end of SSH, started this run."""
        return any(self.environ.get(name) for name in AGENT_MARKERS)


def real_host() -> Host:
    """Describe the machine this process runs on."""
    system = "darwin" if sys.platform == "darwin" else "linux"
    home = os.path.realpath(os.path.expanduser("~"))
    host = Host(
        home=home,
        uid=os.getuid(),
        system=system,
        name=socket.gethostname().split(".")[0],
        environ=dict(os.environ),
    )
    if host.mac:
        host.temp_roots = ("/private/tmp", "/private/var/tmp")
        host.crash_root = host.path("Library", "Logs", "DiagnosticReports")
        host.system_roots = ()
    return host


class Facts(NamedTuple):
    """One measurement of a file or a whole folder."""

    dev: int
    ino: int
    mode: int
    mtime_ns: int
    ctime_ns: int
    size: int
    newest: float
    used: float
    entries: int
    digest: int
    # Why this tree must stay. Empty means every entry passed.
    problem: str


@dataclass
class Candidate:
    """Something a rule would like to delete, before any guard has looked at it."""

    rule: str
    paths: tuple[str, ...]
    root: str
    # Rule-specific test. Returns why to keep it, or "". Runs again before the move.
    check: Callable[[Any], str] | None = None
    label: str = ""
    # Path, relative to the parent folder, that Git must ignore.
    git_probe: str = ""
    # A plain file that a full disk may force us to unlink in place.
    direct: bool = False
    # Clones inside, as paths relative to the target, whose Git work is saved
    # elsewhere. Any other repository keeps the target.
    clones: tuple[str, ...] = ()


@dataclass
class Item:
    """A candidate that passed every guard."""

    candidate: Candidate
    facts: tuple[Facts, ...]

    @property
    def paths(self) -> tuple[str, ...]:
        return self.candidate.paths

    @property
    def size(self) -> int:
        return sum(fact.size for fact in self.facts)

    @property
    def newest(self) -> float:
        return max(fact.newest for fact in self.facts)

    @property
    def used(self) -> float:
        return max(fact.used for fact in self.facts)


@dataclass
class Kept:
    """Something a rule looked at and left alone."""

    rule: str
    label: str
    reason: str
    path: str = ""
    size: int | None = None
    # Changed or used too recently, which is normal and rarely worth showing.
    recent: bool = False
    # Always worth a line under LEFT ALONE.
    notable: bool = False
    # Only says that this rule is the wrong one, so another rule may still offer it.
    unfit: bool = False


@dataclass
class Action:
    """A command that cleans up instead of reclaim moving files itself."""

    label: str
    argv: tuple[str, ...]
    size: int | None = None
    path: str = ""
    # Returns why not to run it, or "". Runs again just before the command.
    check: Callable[[Any], str] | None = None


@dataclass
class Row:
    """One numbered line on the screen."""

    rule: str
    title: str
    tier: str
    summary: str = ""
    items: list[Item] = field(default_factory=list)
    actions: list[Action] = field(default_factory=list)
    # Verified moves that an earlier run did not finish deleting.
    leftovers: list[Any] = field(default_factory=list)
    partial: bool = False
    number: int = 0
    hidden: bool = False

    @property
    def size(self) -> int | None:
        """Known bytes, or None when nothing here has a known size."""
        sizes = [item.size for item in self.items]
        sizes += [left.size for left in self.leftovers]
        sizes += [act.size for act in self.actions if act.size is not None]
        return sum(sizes) if sizes else None

    @property
    def empty(self) -> bool:
        return not (self.items or self.actions or self.leftovers)


def inside(path: str, parent: str) -> bool:
    """True when `path` is strictly below `parent`."""
    return path != parent and path.startswith(parent.rstrip("/") + "/")


def add_with_parents(tree: set[str], path: str) -> None:
    """Add a path and every folder above it, so one lookup answers "is this in use?"."""
    while path and path not in tree:
        tree.add(path)
        path = os.path.dirname(path)


def human_size(size: int | None) -> str:
    """Format bytes the way the screen shows them. Unknown is a question mark."""
    if size is None:
        return "?"
    if size >= GIB:
        return f"{size / GIB:.1f} GiB"
    if size >= MIB:
        return f"{size / MIB:.0f} MiB"
    return f"{size / 1024:.0f} KiB"


def human_age(seconds: float) -> str:
    """Format a duration with one unit, such as "9 hours"."""
    seconds = max(0.0, seconds)
    for unit, length in (("day", DAY), ("hour", HOUR), ("minute", MINUTE)):
        if seconds >= length:
            count = int(seconds // length)
            return f"{count} {unit}" + ("" if count == 1 else "s")
    return "under a minute"


def clean(text: str) -> str:
    """Escape anything in a filename that could move the cursor or hide text."""
    out = []
    for char in text:
        code = ord(char)
        if 0xDC80 <= code <= 0xDCFF:
            out.append(f"\\x{code - 0xDC00:02x}")
        elif char.isprintable():
            out.append(char)
        else:
            out.append(char.encode("unicode_escape").decode("ascii"))
    return "".join(out)
