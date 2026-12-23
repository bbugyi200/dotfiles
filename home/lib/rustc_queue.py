"""Shared rustc admission queue for Apollo and Athena.

Both hosts run one `run_queued` loop. Each entry point names its own policy:

* `~/bin/apollo-rustc-wrapper` loads this file by absolute path and passes
  `ApolloPolicy`.
* `~/bin/sase-rustc-wrapper` (Athena) execs
  `python3 -I rustc_queue.py athena CRATE COMPILER [args...]`.

The loop publishes a ticket, removes abandoned ones, orders waiters by
priority (high, normal, low) then arrival, and pauses normal and low work for
up to 30s while a SASE code-swap writer (dev.update / install.dev /
install.pypi) is rebuilding. High bypasses that drain, and it is suspended
while the writer's own rebuild has a live ticket. Agents and monitors cannot
raise a request to high through SASE_RUSTC_PRIORITY. A running compiler is
never preempted.

A policy decides how much memory a compile needs and which lock files it must
hold. The compiler replaces this process and inherits only its slot locks, so
the kernel frees the slot however the compiler ends.

Stdlib only (python3 -I). Never creates, flocks or writes the code-swap lock.
Fails closed on unreadable memory, unsafe locks and parent loss (exit 1),
queue deadline (75) and compiler exec failure (127).
"""

from __future__ import annotations

import errno
import fcntl
import json
import os
import signal
import stat
import sys
import time

GIB = 1024 * 1024 * 1024
DEADLINE_SECS = 60 * 60.0
POLL_SECS = 2.0
HIGH_POLL_DEFAULT_SECS = 0.25
DIAG_SECS = 60.0
DRAIN_GRACE_SECS = 30.0
PRIORITY_HIGH = 0
PRIORITY_NORMAL = 1
PRIORITY_LOW = 2
PRIO_NAMES = {PRIORITY_HIGH: "high", PRIORITY_NORMAL: "normal", PRIORITY_LOW: "low"}
UPDATE_OPS = frozenset({"dev.update", "install.dev", "install.pypi"})
UV_TOOL_SUFFIXES = ("target/uv-tool-py", "target/uv-tool-lsp")
AGENT_MARKERS = ("SASE_AGENT", "SASE_AGENT_NAME", "SASE_MONITOR_ID")
CODE_LIKE_EMITS = frozenset(
    {"link", "obj", "asm", "llvm-ir", "llvm-bc", "mir", "exe", "bin"}
)
TICKET_MAX_BYTES = 65536
SWAP_MAX_BYTES = 65536
ANCESTRY_MAX_DEPTH = 64
DIR_LOCK_SPIN = 8
DIR_LOCK_SPIN_SECS = 0.01


def emit_kinds(args: list[str]) -> list[str] | None:
    found: list[str] = []
    seen = False
    i = 0
    while i < len(args):
        arg = args[i]
        if arg.startswith("--emit="):
            seen = True
            found.extend(arg.split("=", 1)[1].split(","))
        elif arg == "--emit" and i + 1 < len(args):
            seen = True
            found.extend(args[i + 1].split(","))
            i += 1
        i += 1
    if not seen:
        return None
    return [e.strip() for e in found if e.strip()]


def mem_available_bytes(path: str) -> int | None:
    try:
        with open(path, encoding="utf-8", errors="strict") as fh:
            for line in fh:
                if line.startswith("MemAvailable:"):
                    parts = line.split()
                    return int(parts[1]) * 1024
    except (OSError, ValueError, IndexError):
        return None
    return None


def parse_priority(raw: str | None) -> int | None:
    if raw is None:
        return None
    value = raw.strip().lower()
    if value == "high":
        return PRIORITY_HIGH
    if value == "normal":
        return PRIORITY_NORMAL
    if value == "low":
        return PRIORITY_LOW
    return None


def _agent_marked() -> bool:
    for name in AGENT_MARKERS:
        value = os.environ.get(name)
        if value is not None and value.strip():
            return True
    return False


def _rebuild_evidence() -> bool:
    profile = os.environ.get("SASE_RUST_DEV_PROFILE")
    if profile is None or not profile.strip():
        return False
    target = (os.environ.get("CARGO_TARGET_DIR") or "").rstrip("/")
    return any(target.endswith(suffix) for suffix in UV_TOOL_SUFFIXES)


def _current_nice() -> int | None:
    try:
        return os.nice(0)
    except OSError:
        return None


def _read_bounded(path: str, limit: int) -> bytes | None:
    try:
        st = os.lstat(path)
        if not stat.S_ISREG(st.st_mode):
            return None
        fd = os.open(path, os.O_RDONLY | os.O_NOFOLLOW | os.O_NONBLOCK)
    except OSError:
        return None
    try:
        fst = os.fstat(fd)
        if not stat.S_ISREG(fst.st_mode):
            return None
        chunks: list[bytes] = []
        got = 0
        while got < limit:
            try:
                buf = os.read(fd, min(4096, limit - got))
            except BlockingIOError:
                break
            if not buf:
                break
            chunks.append(buf)
            got += len(buf)
        return b"".join(chunks)
    finally:
        _close_quietly(fd)


def _proc_state_ppid(pid: int) -> tuple[str, int] | None:
    try:
        with open(f"/proc/{pid}/stat", "rb") as handle:
            raw = handle.read()
    except OSError:
        return None
    idx = raw.rfind(b")")
    if idx < 0:
        return None
    rest = raw[idx + 1 :].split()
    if len(rest) < 2:
        return None
    try:
        state = rest[0].decode("ascii", "replace")
        ppid = int(rest[1])
    except (UnicodeError, ValueError):
        return None
    return state, ppid


def pid_live(pid: int) -> bool:
    if pid <= 0:
        return False
    try:
        os.kill(pid, 0)
    except ProcessLookupError:
        return False
    except PermissionError:
        pass
    except OSError:
        return False
    info = _proc_state_ppid(pid)
    if info is None:
        return False
    state, _ppid = info
    return state not in {"Z", "X"}


def is_descendant_of(ancestor_pid: int) -> bool:
    if ancestor_pid <= 0:
        return False
    seen: set[int] = set()
    pid = os.getpid()
    for _ in range(ANCESTRY_MAX_DEPTH):
        if pid <= 1 or pid in seen:
            return False
        if pid == ancestor_pid:
            return True
        seen.add(pid)
        info = _proc_state_ppid(pid)
        if info is None:
            return False
        _state, pid = info
    return False


class Writer:
    __slots__ = ("op", "pid", "started_at")

    def __init__(self, pid: int, op: str, started_at: str | None) -> None:
        self.pid = pid
        self.op = op
        self.started_at = started_at

    def key(self) -> tuple[int, str | None]:
        return self.pid, self.started_at


def probe_writer(policy: Policy) -> Writer | None:
    path = policy.code_swap_lock_path()
    if not path:
        return None
    raw = _read_bounded(path, SWAP_MAX_BYTES)
    if not raw:
        return None
    try:
        payload = json.loads(raw.decode("utf-8"))
    except (UnicodeError, ValueError):
        return None
    if not isinstance(payload, dict):
        return None
    op = payload.get("op")
    if op not in UPDATE_OPS:
        return None
    try:
        pid = int(payload.get("pid", 0))
    except (TypeError, ValueError):
        return None
    if not pid_live(pid):
        return None
    started = payload.get("started_at")
    started_at = started if isinstance(started, str) and started else None
    return Writer(pid=pid, op=str(op), started_at=started_at)


def resolve_priority(policy: Policy, writer: Writer | None) -> int:
    host = parse_priority(policy.env("PRIORITY"))
    if host is not None:
        return host
    requested = parse_priority(os.environ.get("SASE_RUSTC_PRIORITY"))
    agent = _agent_marked()
    if requested is not None:
        if agent and requested == PRIORITY_HIGH:
            return PRIORITY_NORMAL
        return requested
    if agent:
        nice = _current_nice()
        if nice is not None and nice >= 10:
            return PRIORITY_LOW
        return PRIORITY_NORMAL
    if writer is not None and is_descendant_of(writer.pid) and _rebuild_evidence():
        return PRIORITY_HIGH
    nice = _current_nice()
    if nice is not None and nice >= 10:
        return PRIORITY_LOW
    return PRIORITY_NORMAL


def writer_identity(writer: Writer | None) -> tuple[int, str | None] | None:
    if writer is None:
        return None
    if not is_descendant_of(writer.pid) or not _rebuild_evidence():
        return None
    return writer.pid, writer.started_at


def ticket_matches_writer(ticket: Ticket, writer: Writer | None) -> bool:
    if writer is None or ticket.writer_pid is None:
        return False
    if ticket.writer_pid != writer.pid:
        return False
    if ticket.writer_started_at and writer.started_at:
        return ticket.writer_started_at == writer.started_at
    return True


class Ticket:
    __slots__ = (
        "crate",
        "name",
        "pid",
        "priority",
        "required_bytes",
        "writer_pid",
        "writer_started_at",
    )

    def __init__(
        self,
        *,
        name: str,
        required_bytes: int,
        priority: int,
        pid: int,
        crate: str,
        writer_pid: int | None,
        writer_started_at: str | None,
    ) -> None:
        self.name = name
        self.required_bytes = required_bytes
        self.priority = priority
        self.pid = pid
        self.crate = crate
        self.writer_pid = writer_pid
        self.writer_started_at = writer_started_at


def _close_quietly(fd: int | None) -> None:
    if fd is None:
        return
    try:
        os.close(fd)
    except OSError:
        pass


def _unlock_quietly(fd: int | None) -> None:
    if fd is None:
        return
    try:
        fcntl.flock(fd, fcntl.LOCK_UN)
    except OSError:
        pass


def _flock_nb(fd: int, flags: int) -> bool:
    while True:
        try:
            fcntl.flock(fd, flags)
            return True
        except InterruptedError:
            continue
        except BlockingIOError:
            return False


def _require_owner(fd: int) -> os.stat_result:
    st = os.fstat(fd)
    if st.st_uid != os.geteuid():
        raise OSError(errno.EPERM, "fd owned by another user")
    return st


def _require_private_dir(fd: int) -> None:
    st = _require_owner(fd)
    if not stat.S_ISDIR(st.st_mode):
        raise OSError(errno.ENOTDIR, "expected a directory")
    mode = stat.S_IMODE(st.st_mode)
    if mode != 0o700:
        try:
            os.fchmod(fd, 0o700)
        except OSError as exc:
            raise OSError(errno.EPERM, "cannot privatize directory") from exc
        st = os.fstat(fd)
        if stat.S_IMODE(st.st_mode) != 0o700:
            raise OSError(errno.EPERM, "directory remains shared")


def _require_private_file(fd: int) -> None:
    st = _require_owner(fd)
    if not stat.S_ISREG(st.st_mode):
        raise OSError(errno.EINVAL, "expected a regular file")
    if stat.S_IMODE(st.st_mode) != 0o600:
        try:
            os.fchmod(fd, 0o600)
        except OSError:
            pass


def open_lock(path: str, *, dir_fd: int | None = None) -> int:
    name = path if dir_fd is None else os.path.basename(path)
    flags = os.O_RDWR | os.O_CREAT | os.O_NOFOLLOW | os.O_NONBLOCK
    fd = os.open(name, flags, 0o600, dir_fd=dir_fd)
    try:
        os.set_inheritable(fd, False)
        _require_private_file(fd)
    except OSError:
        _close_quietly(fd)
        raise
    return fd


def _open_queue_dir(parent: str) -> int:
    try:
        os.makedirs(parent, mode=0o700, exist_ok=True)
    except OSError:
        pass
    flags = os.O_RDONLY | os.O_DIRECTORY | os.O_NOFOLLOW | os.O_NONBLOCK
    fd = os.open(parent, flags)
    try:
        os.set_inheritable(fd, False)
        _require_private_dir(fd)
    except OSError:
        _close_quietly(fd)
        raise
    return fd


def _open_waiters_dir(queue_fd: int) -> int:
    try:
        os.mkdir("waiters", 0o700, dir_fd=queue_fd)
    except FileExistsError:
        pass
    except OSError:
        pass
    flags = os.O_RDONLY | os.O_DIRECTORY | os.O_NOFOLLOW | os.O_NONBLOCK
    fd = os.open("waiters", flags, dir_fd=queue_fd)
    try:
        os.set_inheritable(fd, False)
        _require_private_dir(fd)
    except OSError:
        _close_quietly(fd)
        raise
    return fd


def _listdir_fd(fd: int) -> list[str]:
    return os.listdir(f"/proc/self/fd/{fd}")


def _same_inode(fd: int, dir_fd: int, name: str) -> bool:
    fst = os.fstat(fd)
    try:
        st = os.stat(name, dir_fd=dir_fd, follow_symlinks=False)
    except OSError:
        return False
    return (fst.st_dev, fst.st_ino) == (st.st_dev, st.st_ino)


def _read_fd_bounded(fd: int, limit: int) -> bytes:
    os.lseek(fd, 0, os.SEEK_SET)
    chunks: list[bytes] = []
    got = 0
    while got < limit:
        buf = os.read(fd, min(4096, limit - got))
        if not buf:
            break
        chunks.append(buf)
        got += len(buf)
    return b"".join(chunks)


def _parse_ticket(name: str, raw: bytes) -> Ticket | None:
    try:
        payload = json.loads(raw.decode("utf-8"))
    except (UnicodeError, ValueError):
        return None
    if not isinstance(payload, dict):
        return None
    try:
        need = int(payload["required_bytes"])
        prio = int(payload["priority"])
        pid = int(payload["pid"])
    except (KeyError, TypeError, ValueError):
        return None
    if prio not in PRIO_NAMES or need < 0 or pid <= 0:
        return None
    crate = payload.get("crate")
    crate_s = crate if isinstance(crate, str) else ""
    writer_pid_raw = payload.get("writer_pid")
    writer_pid: int | None
    try:
        writer_pid = int(writer_pid_raw) if writer_pid_raw is not None else None
    except (TypeError, ValueError):
        writer_pid = None
    if writer_pid is not None and writer_pid <= 0:
        writer_pid = None
    started = payload.get("writer_started_at")
    writer_started = started if isinstance(started, str) and started else None
    return Ticket(
        name=name,
        required_bytes=need,
        priority=prio,
        pid=pid,
        crate=crate_s,
        writer_pid=writer_pid,
        writer_started_at=writer_started,
    )


def publish_ticket(
    waiters_fd: int,
    *,
    crate: str,
    need: int,
    priority: int,
    identity: tuple[int, str | None] | None,
) -> tuple[int, str, Ticket]:
    pid = os.getpid()
    unique = f"{pid}-{time.monotonic_ns():020d}-{os.urandom(4).hex()}"
    tmp_name = f".tmp-{unique}"
    flags = os.O_RDWR | os.O_CREAT | os.O_EXCL | os.O_NOFOLLOW | os.O_NONBLOCK
    fd = os.open(tmp_name, flags, 0o600, dir_fd=waiters_fd)
    try:
        os.set_inheritable(fd, False)
        _require_private_file(fd)
        if not _flock_nb(fd, fcntl.LOCK_EX | fcntl.LOCK_NB):
            raise OSError(errno.EAGAIN, "cannot lock new ticket")
        writer_pid, writer_started = identity if identity else (None, None)
        record = {
            "crate": crate,
            "pid": pid,
            "priority": priority,
            "required_bytes": need,
            "writer_pid": writer_pid,
            "writer_started_at": writer_started,
        }
        payload = json.dumps(record, sort_keys=True).encode("utf-8")
        os.write(fd, payload)
        os.fsync(fd)
        reg_ns = time.monotonic_ns()
        final_name = f"{priority}-{reg_ns:020d}-{pid}-{unique}.waiter"
        os.rename(
            tmp_name,
            final_name,
            src_dir_fd=waiters_fd,
            dst_dir_fd=waiters_fd,
        )
    except OSError:
        _close_quietly(fd)
        try:
            os.unlink(tmp_name, dir_fd=waiters_fd)
        except OSError:
            pass
        raise
    ticket = Ticket(
        name=final_name,
        required_bytes=need,
        priority=priority,
        pid=pid,
        crate=crate,
        writer_pid=writer_pid,
        writer_started_at=writer_started,
    )
    return fd, final_name, ticket


def scan_waiters(
    waiters_fd: int,
    *,
    self_fd: int,
    self_ticket: Ticket,
) -> list[Ticket] | None:
    try:
        names = _listdir_fd(waiters_fd)
    except OSError:
        return None
    self_st = os.fstat(self_fd)
    self_key = (self_st.st_dev, self_st.st_ino)
    live: list[Ticket] = [self_ticket]
    for name in names:
        if name in {".", ".."}:
            continue
        if name == self_ticket.name:
            continue
        is_ticket = name.endswith(".waiter")
        is_tmp = name.startswith(".tmp-")
        if not is_ticket and not is_tmp:
            continue
        try:
            fd = os.open(
                name,
                os.O_RDWR | os.O_NOFOLLOW | os.O_NONBLOCK,
                dir_fd=waiters_fd,
            )
        except FileNotFoundError:
            continue
        except OSError:
            return None
        try:
            st = os.fstat(fd)
            if (st.st_dev, st.st_ino) == self_key:
                continue
            if st.st_uid != os.geteuid() or not stat.S_ISREG(st.st_mode):
                return None
            if not _same_inode(fd, waiters_fd, name):
                continue
            owned = _flock_nb(fd, fcntl.LOCK_EX | fcntl.LOCK_NB)
            if owned:
                try:
                    if _same_inode(fd, waiters_fd, name):
                        os.unlink(name, dir_fd=waiters_fd)
                except FileNotFoundError:
                    pass
                except OSError:
                    return None
                continue
            if is_tmp:
                continue
            raw = _read_fd_bounded(fd, TICKET_MAX_BYTES)
            parsed = _parse_ticket(name, raw)
            if parsed is None:
                return None
            live.append(parsed)
        finally:
            _close_quietly(fd)
    live.sort(key=lambda ticket: ticket.name)
    return live


def fifo_reason(live: list[Ticket], mine: Ticket, mem: int) -> str | None:
    if any(ticket.priority < mine.priority for ticket in live):
        return "priority"
    if mem < mine.required_bytes:
        return "memory"
    same = [ticket for ticket in live if ticket.priority == mine.priority]
    eligible = [ticket for ticket in same if mem >= ticket.required_bytes]
    if not eligible or eligible[0].name != mine.name:
        return "earlier"
    return None


class SlotHold:
    """Locks held for one admitted compile; only `inherit_fds` reach the compiler."""

    __slots__ = ("fds", "inherit_fds", "overlap")

    def __init__(
        self, *, fds: list[int], inherit_fds: list[int], overlap: bool
    ) -> None:
        self.fds = fds
        self.inherit_fds = inherit_fds
        self.overlap = overlap

    def release(self) -> None:
        for fd in self.fds:
            _unlock_quietly(fd)
            _close_quietly(fd)
        self.fds = []
        self.inherit_fds = []


class Policy:
    """One host's queue rules.

    Settings come from `<env_prefix><NAME>` variables, so an override for one
    host never reaches another. They exist for offline tests.
    """

    env_prefix = ""
    diag_prefix = ""
    queue_name = ""

    def env(self, name: str) -> str | None:
        return os.environ.get(self.env_prefix + name)

    def env_float(self, name: str, default: float) -> float:
        try:
            return float(os.environ.get(self.env_prefix + name, default))
        except (TypeError, ValueError):
            return default

    def env_int(self, name: str, default: int) -> int:
        try:
            return int(float(os.environ.get(self.env_prefix + name, default)))
        except (TypeError, ValueError):
            return default

    def queue_dir(self) -> str:
        base = os.environ.get("XDG_STATE_HOME") or os.path.join(
            os.path.expanduser("~"), ".local", "state"
        )
        return os.path.join(base, self.queue_name)

    def mem_available(self) -> int | None:
        path = self.env("MEMINFO")
        return mem_available_bytes("/proc/meminfo" if path is None else path)

    def deadline_secs(self) -> float:
        return self.env_float("DEADLINE_SECS", DEADLINE_SECS)

    def poll_secs(self) -> float:
        return max(0.01, self.env_float("POLL_SECS", POLL_SECS))

    def high_poll_secs(self) -> float:
        raw = self.env("HIGH_POLL_SECS")
        if raw is not None:
            try:
                return max(0.01, float(raw))
            except (TypeError, ValueError):
                pass
        return min(self.poll_secs(), HIGH_POLL_DEFAULT_SECS)

    def diag_secs(self) -> float:
        return max(1.0, self.env_float("DIAG_SECS", DIAG_SECS))

    def drain_grace_secs(self) -> float:
        return max(0.0, self.env_float("DRAIN_GRACE_SECS", DRAIN_GRACE_SECS))

    def code_swap_lock_path(self) -> str | None:
        if os.environ.get("SASE_DISABLE_CODE_SWAP_LOCK") == "1":
            return None
        raw = self.env("CODE_SWAP_LOCK_PATH")
        if raw is not None:
            return raw if raw else None
        home = os.environ.get("SASE_HOME") or os.path.join(
            os.path.expanduser("~"), ".sase"
        )
        return os.path.join(os.path.expanduser(home), "locks", "code-swap-v2.lock")

    def diag(self, msg: str) -> None:
        sys.stderr.write(f"{self.diag_prefix}: {msg}\n")
        sys.stderr.flush()

    def required_bytes(self, args: list[str]) -> int:
        """Return the MemAvailable a ticket needs before it is eligible."""
        raise NotImplementedError

    def try_slots(
        self, priority: int, need: int, queue_fd: int
    ) -> tuple[str, SlotHold | None]:
        """Try to take slot locks without blocking.

        Returns ("ok", hold) or (wait reason, None) with nothing left locked.
        Raises OSError with EIO for unreadable memory, or any other errno for
        an unsafe lock.
        """
        raise NotImplementedError

    def reports_admission(self, priority: int) -> bool:
        """Whether to print wait time and overlap when a compile starts."""
        raise NotImplementedError


class ApolloPolicy(Policy):
    """One ordinary compile at a time, plus one high overlap at 20 GiB.

    Every caller tries high.lock before compile.lock. A high caller takes
    high.lock exclusively. If compile.lock is free it takes that too and
    inherits both at the ordinary memory floor. Only actual compile.lock
    contention permits overlap, and then only with MemAvailable at least
    max(need, 20 GiB). In that case the high compiler inherits only high.lock.
    Normal and low callers take a shared high.lock probe and inherit exclusive
    compile.lock. A busy high.lock blocks every new start, so two high
    compilers never run together and a draining overlap still excludes further
    work.
    """

    env_prefix = "APOLLO_RUSTC_"
    diag_prefix = "apollo-rustc-wrapper"
    queue_name = "apollo-rustc-queue"
    codegen_min_bytes = 13 * GIB
    metadata_min_bytes = 7 * GIB
    high_overlap_min_bytes = 20 * GIB

    def lock_path(self) -> str:
        return self.env("LOCK_PATH") or os.path.join(
            super().queue_dir(), "compile.lock"
        )

    def queue_dir(self) -> str:
        return os.path.dirname(self.lock_path())

    def codegen_floor(self) -> int:
        return self.env_int("CODEGEN_MIN_BYTES", self.codegen_min_bytes)

    def metadata_floor(self) -> int:
        return self.env_int("METADATA_MIN_BYTES", self.metadata_min_bytes)

    def overlap_min_bytes(self) -> int:
        return self.env_int("HIGH_OVERLAP_MIN_BYTES", self.high_overlap_min_bytes)

    def reports_admission(self, priority: int) -> bool:
        return priority == PRIORITY_HIGH

    def required_bytes(self, args: list[str]) -> int:
        kinds = emit_kinds(args)
        if kinds is not None and "metadata" in kinds:
            rest = [k for k in kinds if k not in ("metadata", "dep-info")]
            if not rest:
                return self.metadata_floor()
            if not any(k in CODE_LIKE_EMITS for k in rest):
                return self.metadata_floor()
        return self.codegen_floor()

    def try_slots(
        self, priority: int, need: int, queue_fd: int
    ) -> tuple[str, SlotHold | None]:
        high_fd: int | None = None
        compile_fd: int | None = None
        try:
            high_fd = open_lock("high.lock", dir_fd=queue_fd)
            compile_fd = open_lock(os.path.basename(self.lock_path()), dir_fd=queue_fd)
        except OSError:
            _close_quietly(high_fd)
            _close_quietly(compile_fd)
            raise
        if priority == PRIORITY_HIGH:
            if not _flock_nb(high_fd, fcntl.LOCK_EX | fcntl.LOCK_NB):
                _close_quietly(high_fd)
                _close_quietly(compile_fd)
                return "slot", None
            if _flock_nb(compile_fd, fcntl.LOCK_EX | fcntl.LOCK_NB):
                mem = self.mem_available()
                if mem is None:
                    _unlock_quietly(high_fd)
                    _unlock_quietly(compile_fd)
                    _close_quietly(high_fd)
                    _close_quietly(compile_fd)
                    raise OSError(errno.EIO, "unreadable memory")
                if mem < need:
                    _unlock_quietly(high_fd)
                    _unlock_quietly(compile_fd)
                    _close_quietly(high_fd)
                    _close_quietly(compile_fd)
                    return "memory", None
                return "ok", SlotHold(
                    fds=[high_fd, compile_fd],
                    inherit_fds=[high_fd, compile_fd],
                    overlap=False,
                )
            mem = self.mem_available()
            if mem is None:
                _unlock_quietly(high_fd)
                _close_quietly(high_fd)
                _close_quietly(compile_fd)
                raise OSError(errno.EIO, "unreadable memory")
            if mem < max(need, self.overlap_min_bytes()):
                _unlock_quietly(high_fd)
                _close_quietly(high_fd)
                _close_quietly(compile_fd)
                return "memory", None
            _close_quietly(compile_fd)
            return "ok", SlotHold(
                fds=[high_fd],
                inherit_fds=[high_fd],
                overlap=True,
            )
        if not _flock_nb(high_fd, fcntl.LOCK_SH | fcntl.LOCK_NB):
            _close_quietly(high_fd)
            _close_quietly(compile_fd)
            return "slot", None
        if not _flock_nb(compile_fd, fcntl.LOCK_EX | fcntl.LOCK_NB):
            _unlock_quietly(high_fd)
            _close_quietly(high_fd)
            _close_quietly(compile_fd)
            return "slot", None
        mem = self.mem_available()
        if mem is None:
            _unlock_quietly(high_fd)
            _unlock_quietly(compile_fd)
            _close_quietly(high_fd)
            _close_quietly(compile_fd)
            raise OSError(errno.EIO, "unreadable memory")
        if mem < need:
            _unlock_quietly(high_fd)
            _unlock_quietly(compile_fd)
            _close_quietly(high_fd)
            _close_quietly(compile_fd)
            return "memory", None
        return "ok", SlotHold(
            fds=[high_fd, compile_fd],
            inherit_fds=[compile_fd],
            overlap=False,
        )


class AthenaPolicy(Policy):
    """Two interchangeable slots for compiles of any priority.

    Occupancy sets the memory floor: 14 GiB when both slots are free, 24 GiB
    when one is taken. A refill while the other slot is busy is still a second
    compile and needs 24 GiB. With both taken nothing starts.
    """

    env_prefix = "ATHENA_RUSTC_"
    diag_prefix = "athena-rustc-queue"
    queue_name = "athena-rustc-queue"
    slot_names = ("slot-1.lock", "slot-2.lock")
    min_bytes = 14 * GIB
    overlap_min_bytes = 24 * GIB

    def queue_dir(self) -> str:
        return self.env("QUEUE_DIR") or super().queue_dir()

    def required_bytes(self, args: list[str]) -> int:
        return self.env_int("MIN_BYTES", self.min_bytes)

    def reports_admission(self, priority: int) -> bool:
        return True

    def try_slots(
        self, priority: int, need: int, queue_fd: int
    ) -> tuple[str, SlotHold | None]:
        opened: list[int] = []
        kept: int | None = None
        try:
            for name in self.slot_names:
                opened.append(open_lock(name, dir_fd=queue_fd))
            free = [fd for fd in opened if _flock_nb(fd, fcntl.LOCK_EX | fcntl.LOCK_NB)]
            if not free:
                return "slot", None
            overlap = len(free) < len(opened)
            mem = self.mem_available()
            if mem is None:
                raise OSError(errno.EIO, "unreadable memory")
            if mem < need:
                return "memory", None
            if overlap and mem < self.env_int(
                "OVERLAP_MIN_BYTES", self.overlap_min_bytes
            ):
                return "overlap-memory", None
            kept = free[0]
            return "ok", SlotHold(fds=[kept], inherit_fds=[kept], overlap=overlap)
        finally:
            # Closing drops the lock: no other process shares these descriptors.
            for fd in opened:
                if fd != kept:
                    _close_quietly(fd)


def _term_handler(_signum: int, _frame: object) -> None:
    raise SystemExit(143)


def _sleep_poll(policy: Policy, priority: int) -> None:
    high = priority == PRIORITY_HIGH
    delay = policy.high_poll_secs() if high else policy.poll_secs()
    time.sleep(delay)


def run_queued(
    policy: Policy,
    compiler: str,
    rest: list[str],
    crate: str,
) -> int:
    need = policy.required_bytes(rest)
    limit = policy.deadline_secs()
    diag_interval = policy.diag_secs()
    grace = policy.drain_grace_secs()
    start = time.monotonic()
    parent = os.getppid()
    last_diag = 0.0
    first = True
    pending_reason = "slot"
    drain_key: tuple[int, str | None] | None = None
    drain_idle_start: float | None = None
    grace_logged = False
    ticket_fd: int | None = None
    ticket_name: str | None = None
    mine: Ticket | None = None
    queue_fd: int | None = None
    waiters_fd: int | None = None
    old_handler = signal.signal(signal.SIGTERM, _term_handler)
    try:
        try:
            queue_fd = _open_queue_dir(policy.queue_dir())
            waiters_fd = _open_waiters_dir(queue_fd)
        except OSError as exc:
            policy.diag(
                f"cannot open queue lock; failing {crate} build ({exc.strerror or exc})"
            )
            return 1

        def maybe_diag(reason: str) -> None:
            nonlocal last_diag, first
            now = time.monotonic()
            if first or now - last_diag >= diag_interval:
                elapsed = int(now - start)
                prio = PRIO_NAMES.get(mine.priority if mine else PRIORITY_NORMAL)
                extra = ""
                if reason.endswith("memory"):
                    mem = policy.mem_available()
                    if mem is not None:
                        extra = f" ({mem // GIB}GiB available)"
                policy.diag(
                    f"waiting for compile slot crate={crate} "
                    f"elapsed={elapsed}s prio={prio} reason={reason}{extra}"
                )
                last_diag = now
                first = False

        while True:
            now = time.monotonic()
            if now - start >= limit:
                policy.diag(f"queue deadline exceeded; failing {crate} build")
                return 75
            if os.getppid() != parent:
                policy.diag(f"cargo parent exited; aborting {crate} build")
                return 1
            hold: SlotHold | None = None
            exec_hold: SlotHold | None = None
            got_guard = False
            fail_rc: int | None = None
            fail_msg: str | None = None
            admitted_logs: list[str] = []
            try:
                spins = 0
                while not _flock_nb(waiters_fd, fcntl.LOCK_EX | fcntl.LOCK_NB):
                    spins += 1
                    if spins > DIR_LOCK_SPIN:
                        break
                    if time.monotonic() - start >= limit:
                        fail_rc, fail_msg = (
                            75,
                            f"queue deadline exceeded; failing {crate} build",
                        )
                        break
                    if os.getppid() != parent:
                        fail_rc, fail_msg = (
                            1,
                            f"cargo parent exited; aborting {crate} build",
                        )
                        break
                    time.sleep(DIR_LOCK_SPIN_SECS)
                else:
                    got_guard = True
                if fail_rc is not None:
                    pass
                elif not got_guard:
                    pending_reason = "slot"
                else:
                    writer = probe_writer(policy)
                    if ticket_fd is None:
                        priority = resolve_priority(policy, writer)
                        identity = writer_identity(writer)
                        try:
                            ticket_fd, ticket_name, mine = publish_ticket(
                                waiters_fd,
                                crate=crate,
                                need=need,
                                priority=priority,
                                identity=identity,
                            )
                        except OSError as exc:
                            fail_rc, fail_msg = (
                                1,
                                "cannot publish wait ticket; failing "
                                f"{crate} build ({exc.strerror or exc})",
                            )
                    if fail_rc is None and mine is not None:
                        live = scan_waiters(
                            waiters_fd, self_fd=ticket_fd, self_ticket=mine
                        )
                        if live is None:
                            fail_rc, fail_msg = (
                                1,
                                f"unsafe wait queue; failing {crate} build",
                            )
                    if fail_rc is None and mine is not None:
                        mem = policy.mem_available()
                        if mem is None:
                            fail_rc, fail_msg = (
                                1,
                                f"unreadable memory; failing {crate} build",
                            )
                    if fail_rc is None and mine is not None:
                        writer_now = probe_writer(policy)
                        if writer_now is None:
                            drain_key = None
                            drain_idle_start = None
                        elif drain_key != writer_now.key():
                            drain_key = writer_now.key()
                            drain_idle_start = None
                        if any(
                            ticket.priority == PRIORITY_HIGH
                            and ticket.name != mine.name
                            for ticket in live
                        ):
                            drain_idle_start = None
                        blocked = fifo_reason(live, mine, mem)
                        suspend_drain = any(
                            ticket_matches_writer(ticket, writer_now) for ticket in live
                        )
                        need_drain = (
                            mine.priority != PRIORITY_HIGH
                            and writer_now is not None
                            and not ticket_matches_writer(mine, writer_now)
                            and not suspend_drain
                        )
                        if blocked is not None:
                            pending_reason = blocked
                        elif os.getppid() != parent:
                            fail_rc, fail_msg = (
                                1,
                                f"cargo parent exited; aborting {crate} build",
                            )
                        elif time.monotonic() - start >= limit:
                            fail_rc, fail_msg = (
                                75,
                                f"queue deadline exceeded; failing {crate} build",
                            )
                        else:
                            try:
                                status, hold = policy.try_slots(
                                    mine.priority, need, queue_fd
                                )
                            except OSError as exc:
                                if exc.errno == errno.EIO:
                                    fail_rc, fail_msg = (
                                        1,
                                        f"unreadable memory; failing {crate} build",
                                    )
                                else:
                                    fail_rc, fail_msg = (
                                        1,
                                        f"unsafe queue lock; failing {crate} build",
                                    )
                                hold = None
                            if fail_rc is None and (status != "ok" or hold is None):
                                if need_drain and status == "slot":
                                    drain_idle_start = None
                                pending_reason = status
                                hold = None
                            elif fail_rc is None and hold is not None:
                                writer_final = probe_writer(policy)
                                suspend_final = any(
                                    ticket_matches_writer(ticket, writer_final)
                                    for ticket in live
                                )
                                still_drain = (
                                    mine.priority != PRIORITY_HIGH
                                    and writer_final is not None
                                    and not ticket_matches_writer(mine, writer_final)
                                    and not suspend_final
                                )
                                if still_drain:
                                    now_idle = time.monotonic()
                                    if drain_idle_start is None:
                                        drain_idle_start = now_idle
                                    if now_idle - drain_idle_start < grace:
                                        hold.release()
                                        hold = None
                                        pending_reason = "update"
                                    elif not grace_logged:
                                        admitted_logs.append(
                                            "update drain grace expired; "
                                            f"admitting {crate} under ordinary rules"
                                        )
                                        grace_logged = True
                                if hold is not None:
                                    if os.getppid() != parent:
                                        hold.release()
                                        hold = None
                                        fail_rc, fail_msg = (
                                            1,
                                            "cargo parent exited; "
                                            f"aborting {crate} build",
                                        )
                                    else:
                                        try:
                                            os.unlink(ticket_name, dir_fd=waiters_fd)
                                        except OSError:
                                            pass
                                        _close_quietly(ticket_fd)
                                        ticket_fd = None
                                        waited = time.monotonic() - start
                                        mem_now = policy.mem_available()
                                        mem_gib = (
                                            mem_now // GIB
                                            if mem_now is not None
                                            else -1
                                        )
                                        if policy.reports_admission(mine.priority):
                                            admitted_logs.append(
                                                f"admitted crate={crate} "
                                                f"prio={PRIO_NAMES[mine.priority]} "
                                                f"waited={waited:.1f}s "
                                                f"mem={mem_gib}GiB overlap="
                                                f"{'yes' if hold.overlap else 'no'}"
                                            )
                                        exec_hold = hold
                                        hold = None
            finally:
                if hold is not None:
                    hold.release()
                    hold = None
                if got_guard:
                    _unlock_quietly(waiters_fd)
                    got_guard = False
            if fail_rc is not None:
                if fail_msg:
                    policy.diag(fail_msg)
                return fail_rc
            if exec_hold is not None:
                for line in admitted_logs:
                    policy.diag(line)
                for fd in exec_hold.inherit_fds:
                    os.set_inheritable(fd, True)
                try:
                    os.execvpe(compiler, [compiler] + rest, os.environ)
                except OSError as exc:
                    exec_hold.release()
                    policy.diag(f"compiler exec failed ({exc.strerror or exc})")
                    return 127
            maybe_diag(pending_reason)
            first = False
            _sleep_poll(policy, mine.priority if mine else PRIORITY_NORMAL)
    finally:
        signal.signal(signal.SIGTERM, old_handler)
        if ticket_fd is not None:
            if ticket_name is not None and waiters_fd is not None:
                try:
                    if _same_inode(ticket_fd, waiters_fd, ticket_name):
                        os.unlink(ticket_name, dir_fd=waiters_fd)
                except OSError:
                    pass
            _close_quietly(ticket_fd)
        _unlock_quietly(waiters_fd)
        _close_quietly(waiters_fd)
        _close_quietly(queue_fd)
    return 1


POLICIES: dict[str, type[Policy]] = {"apollo": ApolloPolicy, "athena": AthenaPolicy}


def main(argv: list[str]) -> int:
    if len(argv) < 4 or argv[1] not in POLICIES:
        sys.stderr.write("usage: rustc_queue.py POLICY CRATE COMPILER [args...]\n")
        return 2
    return run_queued(POLICIES[argv[1]](), argv[3], argv[4:], argv[2])


if __name__ == "__main__":
    sys.exit(main(sys.argv))
