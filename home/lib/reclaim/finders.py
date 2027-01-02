"""Find what each quick rule might delete.

A finder only proposes. It names candidates and gives each one a check that
runs again just before the move. The guards decide.
"""

from __future__ import annotations

import json
import os
import plistlib
import re
import stat
import time
from collections.abc import Iterator
from typing import Any, Callable, NamedTuple, Union
from xml.parsers.expat import ExpatError

from reclaim.guards import Session, read_quietly
from reclaim.model import DAY, Action, Candidate, Host, Item, Kept, inside
from reclaim.pins import browser_pins

Found = Union[Candidate, Kept, Action]


def _names(folder: str) -> list[str]:
    """Sorted names in a folder. A missing or unreadable folder has none."""
    try:
        return sorted(os.listdir(folder))
    except OSError:
        return []


# ---- npx installs ----


def npx_root(host: Host) -> str:
    return host.path(".npm", "_npx")


def find_npx(session: Session) -> Iterator[Found]:
    root = npx_root(session.host)
    for name in _names(root):
        path = os.path.join(root, name)
        if not re.fullmatch(r"[0-9a-f]{16}", name):
            yield Kept("npx-installs", path, "not an npx install", path)
            continue
        yield Candidate("npx-installs", (path,), root, check=_npx_check(path))


def _npx_check(path: str) -> Callable[[Session], str]:
    def check(session: Session) -> str:
        names = set(_names(path))
        extra = names - {"node_modules", "package.json", "package-lock.json"}
        if extra or not {"node_modules", "package.json"} <= names:
            return "not a complete npx install"
        try:
            data = json.loads(read_quietly(os.path.join(path, "package.json")))
        except (OSError, ValueError):
            return "its package.json cannot be read"
        if not isinstance(data, dict) or not isinstance(data.get("dependencies"), dict):
            return "not a complete npx install"
        return ""

    return check


def choose_npx(
    session: Session, items: list[Item], kept: list[Kept], partial: bool
) -> tuple[list[Item], list[Kept]]:
    """Always leave the install that was used most recently."""
    if any(entry.recent for entry in kept) or not items:
        return items, []
    if partial:
        reason = "not every install was checked, so the newest is unknown"
        return [], [_keep_item(item, reason) for item in items]
    newest = max(items, key=lambda item: max(item.used, item.newest))
    for item in items:
        if item is not newest:
            check = item.candidate.check
            item.candidate.check = _while_exists(newest.paths[0], check)
    others = [item for item in items if item is not newest]
    return others, [_keep_item(newest, "the most recently used install")]


def _while_exists(
    path: str, check: Callable[[Any], str] | None
) -> Callable[[Session], str]:
    def both(session: Session) -> str:
        if not os.path.isdir(path):
            return "the install that was to stay is gone"
        return check(session) if check else ""

    return both


def _keep_item(item: Item, reason: str) -> Kept:
    path = item.paths[0]
    return Kept(item.candidate.rule, path, reason, path, item.size)


# ---- old versions ----


class _Family(NamedTuple):
    """One tool that keeps several versions side by side."""

    title: str
    folder: str
    pattern: str
    # Names inside `folder` that must stay. Empty when the current one is unclear.
    current: str
    protected: frozenset[str]


def _linked_name(links: list[str], folder: str) -> str:
    """The one entry of `folder` that every launcher link points to, or ""."""
    found = set()
    for link in links:
        if not os.path.islink(link):
            continue
        real = os.path.realpath(link)
        if os.path.dirname(real) != folder or not os.path.lexists(real):
            return ""
        found.add(os.path.basename(real))
    return found.pop() if len(found) == 1 else ""


def _families(host: Host) -> Iterator[_Family]:
    folder = host.path(".local", "share", "claude", "versions")
    current = _linked_name([host.path(".local", "bin", "claude")], folder)
    yield _Family(
        "Claude Code", folder, r"(\d+(?:\.\d+)+)()", current, frozenset({current})
    )
    folder = host.path(".grok", "downloads")
    links = [host.path(".grok", "bin", name) for name in ("grok", "agent")]
    links.append(host.path(".local", "bin", "grok"))
    current = _linked_name(links, folder)
    pattern = r"grok-(\d+(?:\.\d+)+)-(.+)"
    yield _Family("Grok", folder, pattern, current, frozenset({current}))
    packages = host.path(".codex", "packages")
    for name in _names(packages):
        base = os.path.join(packages, name)
        folder = os.path.join(base, "releases")
        if not os.path.isdir(folder):
            continue
        current = _linked_name([os.path.join(base, "current")], folder)
        try:
            data = read_quietly(os.path.join(base, "auto-update-version"), 256)
            chosen = data.decode("ascii").strip()
        except FileNotFoundError:
            chosen = current
        except (OSError, ValueError):
            current = chosen = ""
        if not chosen:
            current = ""
        protected = frozenset({current, chosen})
        yield _Family("Codex", folder, r"(\d+(?:\.\d+)+)-(.+)", current, protected)


def _version_problem(family: _Family, name: str) -> str:
    """Why this version must stay, or "" when it is clearly older."""
    now = re.fullmatch(family.pattern, family.current)
    if not now:
        return "the current version is unclear"
    if name in family.protected:
        return "the current version"
    this = re.fullmatch(family.pattern, name)
    if not this or this[2] != now[2]:
        return "not a version that can be compared"
    if _numbers(this[1]) >= _numbers(now[1]):
        return "not older than the current version"
    return ""


def _numbers(version: str) -> tuple[int, ...]:
    parts = [int(part) for part in version.split(".")]
    while parts and parts[-1] == 0:
        parts.pop()
    return tuple(parts)


def find_old_versions(session: Session) -> Iterator[Found]:
    for family in _families(session.host):
        for name in _names(family.folder):
            path = os.path.join(family.folder, name)
            problem = _version_problem(family, name)
            if problem:
                yield Kept("old-versions", path, problem, path)
                continue
            yield Candidate(
                "old-versions",
                (path,),
                family.folder,
                check=_version_check(family.folder, name),
                label=f"{family.title} {name}",
                direct=True,
            )


def _version_check(folder: str, name: str) -> Callable[[Session], str]:
    def check(session: Session) -> str:
        for family in _families(session.host):
            if family.folder == folder:
                return _version_problem(family, name)
        return "the current version is unclear"

    return check


# ---- Bob test vaults ----


def vault_cache_root(host: Host) -> str:
    return host.path(".cache", "bob-cli", "vault-cache")


def find_test_vaults(session: Session) -> Iterator[Found]:
    root = vault_cache_root(session.host)
    for name in _names(root):
        path = os.path.join(root, name)
        if not re.fullmatch(r"[0-9a-f]{64}", name):
            yield Kept("bob-test-vaults", path, "not a cache entry", path)
            continue
        yield Candidate("bob-test-vaults", (path,), root, check=_vault_check(path))


def _scratch_path(host: Host) -> re.Pattern[str]:
    """Paths where only tests keep a vault."""
    agent = re.escape(host.path(".cache", "sase", "tmp", "agent-tmp"))
    spaces = "|".join(map(re.escape, host.workspaces_roots))
    return re.compile(
        rf"{agent}/[^/]+/.+"
        r"|(?:/private)?(?:/var)?/tmp/.+"
        r"|(?:/private)?/var/folders/[^/]+/[^/]+/T/.+"
        rf"|(?:{spaces})/.+/(?:tests/fixtures/.+|tmp[a-z0-9_]{{8}})"
    )


def _vault_check(path: str) -> Callable[[Session], str]:
    def check(session: Session) -> str:
        vaults = set()
        try:
            names = os.listdir(path)
            for name in names:
                if not name.endswith(".json"):
                    return "holds a file that is not a cache record"
                data = json.loads(read_quietly(os.path.join(path, name)))
                vaults.add(data["vault_identity"])
        except (OSError, ValueError, KeyError, TypeError):
            return "a cache record cannot be read"
        if len(vaults) != 1:
            return "does not name exactly one vault"
        vault = vaults.pop()
        if not isinstance(vault, str) or os.path.normpath(vault) != vault:
            return "its vault path is unusual"
        if not _scratch_path(session.host).fullmatch(vault):
            return "its vault is not in known test scratch"
        try:
            os.lstat(vault)
        except FileNotFoundError:
            return ""
        except OSError:
            return "its vault cannot be checked"
        return "its vault still exists"

    return check


# ---- Bob plugin backups ----


_BACKUP = re.compile(r"(\d{8}-\d{6})(?:-(\d+))?")
_BACKUPS_KEPT = 20
_BACKUP_AGE = 14 * DAY


def backups_root(host: Host) -> str:
    return host.path(".local", "state", "bob-cli", "plugin-backups")


def _newest_backups(root: str) -> list[str]:
    dated = []
    for name in _names(root):
        match = _BACKUP.fullmatch(name)
        if match:
            dated.append((match[1], int(match[2] or 0), name))
    return [name for _, _, name in sorted(dated, reverse=True)[:_BACKUPS_KEPT]]


def find_plugin_backups(session: Session) -> Iterator[Found]:
    root = backups_root(session.host)
    newest = set(_newest_backups(root))
    for name in _names(root):
        path = os.path.join(root, name)
        match = _BACKUP.fullmatch(name)
        reason = ""
        recent = False
        if not match:
            reason = "not named like a backup"
        elif name in newest:
            reason, recent = f"one of the newest {_BACKUPS_KEPT}", True
        else:
            try:
                made = time.mktime(time.strptime(match[1], "%Y%m%d-%H%M%S"))
            except (ValueError, OverflowError):
                reason = "not named like a backup"
            else:
                if session.host.now() - made < _BACKUP_AGE:
                    reason, recent = "newer than 14 days", True
        if reason:
            yield Kept("bob-plugin-backups", path, reason, path, recent=recent)
            continue
        check = _backup_check(root, name)
        yield Candidate("bob-plugin-backups", (path,), root, check=check)


def _backup_check(root: str, name: str) -> Callable[[Session], str]:
    def check(session: Session) -> str:
        if name in _newest_backups(root):
            return f"one of the newest {_BACKUPS_KEPT}"
        return ""

    return check


# ---- temporary files ----


# The Linux disk sweeper protects the same names.
_TEMP_PROTECTED = frozenset(
    {
        "snap-private-tmp",
        ".X11-unix",
        ".ICE-unix",
        ".XIM-unix",
        ".font-unix",
        "supervisor",
    }
)
_TEMP_PROTECTED_PREFIXES = ("claude-", "tmux-", "ssh-", "systemd-private-")
# Names that test runners and build tools give their own scratch. Age alone
# cannot show that a file is disposable, so nothing else is ever offered.
_TEMP_LEFTOVERS = re.compile(
    r"pytest-of-[\w.-]+"
    r"|pytest-\d+"
    r"|pip-(?:install|build-env|req-build|ephem-wheel-cache|unpack|wheel"
    r"|modern-metadata|metadata|uninstall|target|download)-\w+"
    r"|npm-\d+-[0-9a-f]+"
    r"|yarn--\d+-[\d.]+"
    r"|jest_\w+"
    r"|v8-compile-cache-\d+"
    r"|node-compile-cache"
    r"|go-build\d+"
    r"|go-link-\d+"
    r"|cargo-install\w{6}"
    r"|rustc\w{6}"
    r"|rustdoctest\w{6}"
    r"|cc\w{6}\.(?:s|o|c|ld|le|res|cdtor\.[co])"
    r"|puppeteer_dev_(?:chrome|firefox)_profile-\w+"
    r"|playwright_\w+dev_profile-\w+"
    r"|playwright-artifacts-\w+"
    r"|\.?(?:org\.chromium\.Chromium|com\.google\.Chrome)\.\w{6}"
)
_NOT_LEFTOVER = "not a recognized test or build leftover"
_SASE_TESTS = re.compile(r"sase-[0-9a-f]{8}")


def temp_entries(session: Session) -> Iterator[tuple[str, str | Kept]]:
    """Each temporary folder with the name of everything in it that is ours.

    A folder that is not on this disk comes with the reason instead.
    """
    for root in session.host.temp_roots:
        try:
            info = os.lstat(root)
        except OSError:
            continue
        if info.st_dev != session.home_dev:
            kind, _ = session.mounts.holding(root)
            reason = "in memory, not on disk" if kind == "tmpfs" else "on another disk"
            yield root, Kept("temp-files", root, reason)
            continue
        for name in _names(root):
            try:
                if os.lstat(os.path.join(root, name)).st_uid == session.host.uid:
                    yield root, name
            except OSError:
                continue


def temp_service(name: str) -> str:
    """Why nothing may ever delete this temporary name, or ""."""
    if name in _TEMP_PROTECTED or name.startswith(_TEMP_PROTECTED_PREFIXES):
        return "belongs to a running service"
    return ""


def find_temp_files(session: Session) -> Iterator[Found]:
    for root, name in temp_entries(session):
        if isinstance(name, Kept):
            yield name
            continue
        path = os.path.join(root, name)
        problem = temp_problem(root, name)
        if problem:
            unfit = problem == _NOT_LEFTOVER
            yield Kept("temp-files", path, problem, path, unfit=unfit)
            continue
        check = _temp_check(root, name)
        yield Candidate("temp-files", (path,), root, check=check)


def temp_problem(root: str, name: str) -> str:
    """Why this is not scratch that `temp-files` may take, or ""."""
    service = temp_service(name)
    if service:
        return service
    if _TEMP_LEFTOVERS.fullmatch(name):
        return ""
    if _SASE_TESTS.fullmatch(name):
        inner = _names(os.path.join(root, name))
        if inner and all(_TEMP_LEFTOVERS.fullmatch(child) for child in inner):
            return ""
    return _NOT_LEFTOVER


def _temp_check(root: str, name: str) -> Callable[[Session], str]:
    return lambda session: temp_problem(root, name)


# ---- crash reports ----


_CRASH = re.compile(r".+\.(?:crash|upload|uploaded|ips|diag|spin|hang|panic)")


def find_crash_reports(session: Session) -> Iterator[Found]:
    root = session.host.crash_root
    for name in _names(root):
        path = os.path.join(root, name)
        try:
            info = os.lstat(path)
        except OSError:
            continue
        if info.st_uid != session.host.uid:
            continue
        if not stat.S_ISREG(info.st_mode) or not _CRASH.fullmatch(name):
            yield Kept("crash-reports", path, "not a crash report", path)
            continue
        yield Candidate("crash-reports", (path,), root)


# ---- downloaded browsers and models ----


def find_browsers_models(session: Session) -> Iterator[Found]:
    host = session.host
    for name in ("hub", "xet"):
        root = host.path(".cache", "huggingface")
        path = os.path.join(root, name)
        if os.path.lexists(path):
            label = "huggingface" if name == "hub" else "huggingface xet"
            yield Candidate("browsers-models", (path,), root, label=label)
    folders = [(host.path(".cache", "puppeteer", kind), kind) for kind in _PUPPETEER]
    folders += [(os.path.join(host.cache_dir, "ms-playwright"), "playwright")]
    for root, kind in folders:
        for name in _names(root):
            path = os.path.join(root, name)
            if name.startswith((".", "_")):
                continue
            check = _browser_check(kind, name)
            label = f"{kind} {name}"
            yield Candidate("browsers-models", (path,), root, check=check, label=label)


_PUPPETEER = ("chrome", "chrome-headless-shell", "chromedriver", "firefox")


def _browser_check(kind: str, name: str) -> Callable[[Session], str]:
    def check(session: Session) -> str:
        pins = browser_pins(session)
        if pins.failure:
            return pins.failure
        if kind == "playwright":
            pinned = name in pins.playwright
        else:
            pinned = any(name.endswith(f"-{pin}") for pin in pins.puppeteer)
        return "an installed tool needs this version" if pinned else ""

    return check


# ---- other app caches ----


# Folders that hold only downloads or rebuilt data. "*" matches one name.
_LINUX_CACHES = (
    "google-chrome/*/Cache",
    "google-chrome/*/Code Cache",
    "chromium/*/Cache",
    "chromium/*/Code Cache",
    "mozilla/firefox/*/cache2",
    "yarn/v6",
    "virtualenv/wheel",
    "clang/ModuleCache",
    "org.swift.swiftpm/repositories",
    "org.swift.swiftpm/manifests",
    "selenium/chromedriver",
    "mesa_shader_cache",
    "mesa_shader_cache_db",
    "node-gyp",
    "typescript",
    "electron",
)
_MAC_CACHES = (
    "Google/Chrome/*/Cache",
    "Google/Chrome/*/Code Cache",
    "Firefox/Profiles/*/cache2",
    "Yarn/v6",
    "org.swift.swiftpm/repositories",
    "org.swift.swiftpm/manifests",
    "node-gyp",
    "typescript",
    "electron",
)


def find_other_caches(session: Session) -> Iterator[Found]:
    root = session.host.cache_dir
    for pattern in _MAC_CACHES if session.host.mac else _LINUX_CACHES:
        for path in _expand(root, pattern.split("/")):
            label = os.path.relpath(path, root)
            yield Candidate("other-caches", (path,), root, label=label)


def _expand(folder: str, parts: list[str]) -> Iterator[str]:
    if not parts:
        yield folder
        return
    for name in _names(folder) if parts[0] == "*" else [parts[0]]:
        path = os.path.join(folder, name)
        if os.path.isdir(path):
            yield from _expand(path, parts[1:])


# ---- trash and installers ----


_IMAGES = (".dmg", ".iso")
_INSTALLERS = (*_IMAGES, ".pkg", ".deb")


def find_trash_installers(session: Session) -> Iterator[Found]:
    host = session.host
    downloads = host.path("Downloads")
    for name in _names(downloads):
        path = os.path.join(downloads, name)
        if name.lower().endswith(_INSTALLERS) and os.path.isfile(path):
            check = _unmounted(path)
            yield Candidate("trash-installers", (path,), downloads, check=check)
    if host.mac:
        root = host.path(".Trash")
        for name in _names(root):
            path = os.path.join(root, name)
            if name != ".DS_Store":
                check = _unmounted(path)
                yield Candidate("trash-installers", (path,), root, check=check)
        return
    root = host.path(".local", "share", "Trash")
    for name in _names(os.path.join(root, "files")):
        path = os.path.join(root, "files", name)
        record = os.path.join(root, "info", name + ".trashinfo")
        paths = (path, record) if os.path.lexists(record) else (path,)
        yield Candidate("trash-installers", paths, root, check=_unmounted(path))


def _unmounted(path: str) -> Callable[[Session], str]:
    """Keep disk images unless the system confirms they are not attached."""

    def check(session: Session) -> str:
        images = mounted_images(session)
        if images is None:
            return "cannot tell whether a disk image is mounted"
        if any(image == path or inside(image, path) for image in images):
            return "a mounted disk image"
        return ""

    return check


def mounted_images(session: Session) -> list[str] | None:
    """Files that are attached as disks right now, or None when unknown."""
    host = session.host
    with session.lock:
        now = host.clock()
        saved = session.memo.get("images")
        if saved and now - saved[0] < 20:
            return saved[1]
        images = _mac_images(session) if host.mac else _linux_images(host)
        session.memo["images"] = (now, images)
        return images


def _mac_images(session: Session) -> list[str] | None:
    result = session.host.run(
        ["/usr/bin/hdiutil", "info", "-plist"], timeout=session.time_left(20)
    )
    if not result.ok:
        return None
    try:
        data = plistlib.loads(result.out.encode("utf-8", "surrogateescape"))
        return [os.path.realpath(image["image-path"]) for image in data["images"]]
    except (ValueError, KeyError, TypeError, ExpatError):
        return None


def _linux_images(host: Host) -> list[str] | None:
    images = []
    try:
        devices = os.listdir(host.loop_root)
    except OSError:
        return None
    for device in devices:
        source = os.path.join(host.loop_root, device, "loop", "backing_file")
        try:
            with open(source, encoding="utf-8", errors="surrogateescape") as file:
                images.append(file.read().rstrip("\n"))
        except FileNotFoundError:
            continue
        except OSError:
            return None
    return images
