"""Find every path that a running program could be using.

Linux is read through /proc, macOS through lsof and ps. Arguments and
environments are only searched for paths. They are never logged or printed.
"""

from __future__ import annotations

import errno
import os
import re

from reclaim.model import Host, SafetyScanError, add_with_parents

_GONE = (errno.ENOENT, errno.ESRCH)
_DENIED = (errno.EACCES, errno.EPERM)
_DELETED = " (deleted)"
# Characters that end a path inside a longer string.
_ENDS = r"\s\0:;,=\"'<>|()\[\]{}`"
_PATH = re.compile(rf"/[^{_ENDS}]+")
_ODD_NAME = re.compile(rf"[{_ENDS}]")


class Programs:
    """Paths, program names and raw text collected from running programs."""

    def __init__(self, taken_at: float, mac: bool = False) -> None:
        self.taken_at = taken_at
        self.mac = mac
        self.tree: set[str] = set()
        self.names: set[str] = set()
        self.seen = 0
        self.restricted = 0
        self._texts: list[str] = []

    def __repr__(self) -> str:
        return f"<Programs seen={self.seen} restricted={self.restricted}>"

    def add_path(self, path: str) -> None:
        if path.endswith(_DELETED):
            path = path[: -len(_DELETED)]
        if not path.startswith("/"):
            return
        path = os.path.normpath(path)
        # normpath keeps a leading double slash.
        path = "/" + path.lstrip("/")
        add_with_parents(self.tree, path)
        if self.mac:
            data = "/System/Volumes/Data"
            if path.startswith(data + "/"):
                add_with_parents(self.tree, path[len(data) :])
            elif path.startswith(("/tmp/", "/var/", "/etc/")):
                add_with_parents(self.tree, "/private" + path)

    def add_text(self, text: str) -> None:
        """Collect every absolute path named anywhere in an argument or variable."""
        if "/" not in text:
            return
        self._texts.append(text)
        for match in _PATH.finditer(text):
            self.add_path(match[0])

    def add_argument(self, text: str, folder: str) -> None:
        """Collect an argument, which may name a path relative to `folder`."""
        self.add_text(text)
        value = text.split("=", 1)[-1] if text.startswith("-") else text
        if value and value[0] not in "/-" and len(value) < 1024 and folder:
            self.add_path(os.path.join(folder, value))

    def add_name(self, path: str) -> None:
        name = os.path.basename(path)
        if name.endswith(_DELETED):
            name = name[: -len(_DELETED)]
        if name:
            self.names.add(name)

    def uses(self, path: str) -> bool:
        """True when a program names, opened or runs from `path` or inside it."""
        if path in self.tree:
            return True
        if not _ODD_NAME.search(path):
            return False
        # A path with a space cannot be cut out of a longer string reliably.
        spellings = [path]
        if self.mac and path.startswith("/private/"):
            spellings.append(path[len("/private") :])
        return any(name in text for text in self._texts for name in spellings)

    def running(self, pattern: str) -> bool:
        """True when a program whose name matches `pattern` is running."""
        return any(re.fullmatch(pattern, name) for name in self.names)


def scan_programs(host: Host) -> Programs:
    """List what running programs use, or fail the safety scan."""
    programs = Programs(host.clock(), host.mac)
    if host.mac:
        _scan_mac(host, programs)
    else:
        _scan_linux(host, programs)
    if programs.seen == 0:
        raise SafetyScanError("the list of running programs came back empty")
    _add_bin_links(host, programs)
    return programs


def _scan_linux(host: Host, programs: Programs) -> None:
    try:
        names = [name for name in os.listdir(host.proc_root) if name.isdigit()]
    except OSError as exc:
        raise SafetyScanError(f"cannot list running programs: {exc}") from exc
    for name in names:
        base = os.path.join(host.proc_root, name)
        try:
            _read_process(host, programs, base, own=int(name) == os.getpid())
        except OSError as exc:
            if exc.errno not in _GONE:
                raise SafetyScanError(f"cannot inspect a program: {exc}") from exc


def _read_process(host: Host, programs: Programs, base: str, own: bool) -> None:
    """Read one process. A field we may not read is skipped, not fatal."""
    mine = os.stat(base).st_uid == host.uid
    denied = False

    def link(name: str) -> str:
        nonlocal denied
        try:
            return os.readlink(os.path.join(base, name))
        except OSError as exc:
            if exc.errno not in _DENIED:
                raise
            denied = True
            return ""

    def read(name: str) -> str:
        nonlocal denied
        try:
            with open(os.path.join(base, name), "rb") as file:
                return file.read().decode("utf-8", "surrogateescape")
        except OSError as exc:
            if exc.errno not in _DENIED:
                raise
            denied = True
            return ""

    arguments = [arg for arg in read("cmdline").split("\0") if arg]
    if not mine:
        for arg in arguments:
            programs.add_text(arg)
        return
    folder = link("cwd")
    programs.add_path(folder)
    if own:
        # Our own open files are the folders being scanned.
        return
    programs.seen += 1
    exe = link("exe")
    programs.add_path(exe)
    programs.add_path(link("root"))
    for name in [exe, *arguments[:2]]:
        programs.add_name(name)
    for arg in arguments:
        programs.add_argument(arg, folder)
    for value in read("environ").split("\0"):
        programs.add_text(value)
    for line in read("maps").splitlines():
        fields = line.split(None, 5)
        if len(fields) == 6:
            programs.add_path(fields[5])
    try:
        files = os.listdir(os.path.join(base, "fd"))
    except OSError as exc:
        if exc.errno not in _DENIED:
            raise
        denied = True
        files = []
    for file in files:
        try:
            programs.add_path(link(os.path.join("fd", file)))
        except OSError as exc:
            # The file was closed between the listing and the read.
            if exc.errno not in _GONE:
                raise
    programs.restricted += denied


def _scan_mac(host: Host, programs: Programs) -> None:
    lsof = ["/usr/sbin/lsof", "-n", "-P", "-w", "-F", "pfn", "-u", str(host.uid)]
    opened = host.run(lsof, timeout=60)
    if not opened.ok or not opened.out:
        raise SafetyScanError("lsof could not list open files")
    own = False
    kind = ""
    for line in opened.out.splitlines():
        tag, value = line[:1], line[1:]
        if tag == "p":
            own = value == str(os.getpid())
            programs.seen += not own
        elif tag == "f":
            kind = value
        elif tag == "n" and value.startswith("/") and (kind == "cwd" or not own):
            programs.add_path(value)
            if kind == "txt":
                programs.add_name(value)
    ps = ["/bin/ps", "-axww", "-E", "-o", "pid=,uid=,command="]
    listed = host.run(ps, timeout=30)
    if not listed.ok or not listed.out:
        raise SafetyScanError("ps could not list running programs")
    for line in listed.out.splitlines():
        programs.add_text(line)
        words = line.split(None, 4)
        for word in words[2:4]:
            programs.add_name(word)


def _add_bin_links(host: Host, programs: Programs) -> None:
    """Protect whatever the commands on PATH point to."""
    folders = [
        (host.path("bin"), 2),
        (host.path(".local", "bin"), 2),
        (host.path(".cargo", "bin"), 1),
        (host.path(".grok", "bin"), 1),
        (host.path(".local", "share", "uv", "tools"), 3),
        *((folder, 1) for folder in host.system_bins),
        *((folder, 1) for folder in node_bins(host)),
    ]
    for top, depth in folders:
        stack = [(top, 1)]
        while stack:
            folder, level = stack.pop()
            try:
                with os.scandir(folder) as scan:
                    entries = list(scan)
            except OSError:
                continue
            for entry in entries:
                if entry.is_symlink():
                    programs.add_path(os.path.realpath(entry.path))
                elif level < depth and entry.is_dir(follow_symlinks=False):
                    stack.append((entry.path, level + 1))


def node_bins(host: Host) -> list[str]:
    """The bin folder of every Node version that nvm installed, newest first."""
    found = []
    for base in (host.path(".config", "nvm"), host.path(".nvm")):
        versions = os.path.join(base, "versions", "node")
        try:
            names = os.listdir(versions)
        except OSError:
            continue
        for name in names:
            numbers = tuple(int(part) for part in re.findall(r"\d+", name))
            found.append((numbers, os.path.join(versions, name, "bin")))
    return [folder for _, folder in sorted(found, reverse=True)]
