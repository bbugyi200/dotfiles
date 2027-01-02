"""Work out which downloaded browsers the installed tools still expect."""

from __future__ import annotations

import json
import os
import re
from dataclasses import dataclass, field

from reclaim.guards import Session, read_quietly
from reclaim.model import OutOfTime
from reclaim.programs import node_bins

# Folders that never hold a project's node_modules, or are too big to be worth it.
_SKIP = frozenset({".git", "target", ".venv", "venv", ".build", "__pycache__", "repos"})
_SEARCH_DEPTH = 5


@dataclass
class Pins:
    """Browser versions that must stay. `failure` set means keep them all."""

    playwright: set[str] = field(default_factory=set)
    puppeteer: set[str] = field(default_factory=set)
    failure: str = ""


def browser_pins(session: Session) -> Pins:
    """Collect the pins, reusing an answer from the last few minutes."""
    with session.lock:
        return _cached_pins(session)


def _cached_pins(session: Session) -> Pins:
    now = session.host.clock()
    saved = session.memo.get("pins")
    if saved and now - saved[0] < 120:
        return saved[1]
    pins = Pins()
    try:
        _playwright_pins(session, pins)
        _puppeteer_pins(session, pins)
    except OutOfTime:
        raise
    except (OSError, ValueError, KeyError, TypeError):
        pins.failure = "cannot tell which browser versions tools need"
    session.memo["pins"] = (now, pins)
    return pins


def _playwright_pins(session: Session, pins: Pins) -> None:
    """Playwright links every installation that shares its browser folder."""
    folder = os.path.join(session.host.cache_dir, "ms-playwright", ".links")
    try:
        names = os.listdir(folder)
    except FileNotFoundError:
        return
    for name in names:
        package = read_quietly(os.path.join(folder, name)).decode().strip()
        try:
            data = read_quietly(os.path.join(package, "browsers.json"))
        except FileNotFoundError:
            # That installation is gone, so it needs nothing.
            continue
        for browser in json.loads(data)["browsers"]:
            kind = str(browser["name"]).replace("-", "_")
            revisions = {str(browser["revision"])}
            revisions.update(map(str, browser.get("revisionOverrides", {}).values()))
            pins.playwright.update(f"{kind}-{revision}" for revision in revisions)


def _puppeteer_pins(session: Session, pins: Pins) -> None:
    """Puppeteer names its browser versions in a source file of each install."""
    for modules in _node_modules(session):
        for package in ("puppeteer-core", "puppeteer"):
            lib = os.path.join(modules, package, "lib")
            for layout in ("cjs/puppeteer", "esm/puppeteer", "puppeteer"):
                path = os.path.join(lib, layout, "revisions.js")
                try:
                    text = read_quietly(path).decode()
                except (FileNotFoundError, NotADirectoryError):
                    continue
                pins.puppeteer.update(re.findall(r"['\"](\d+(?:\.\d+)+)['\"]", text))


def _node_modules(session: Session) -> list[str]:
    """Every node_modules folder that could hold an installed tool."""
    host = session.host
    tops = [host.path("node_modules"), *host.system_node_modules]
    for folder in node_bins(host):
        tops.append(os.path.join(os.path.dirname(folder), "lib", "node_modules"))
    installs = host.path(".npm", "_npx")
    if os.path.isdir(installs):
        for name in os.listdir(installs):
            tops.append(os.path.join(installs, name, "node_modules"))
    for root in (host.path("projects"), *host.workspaces_roots):
        tops += _search(session, root)
    found = []
    stack = [top for top in tops if os.path.isdir(top)]
    while stack:
        session.check_time()
        modules = stack.pop()
        found.append(modules)
        for name in os.listdir(modules):
            package = os.path.join(modules, name)
            packages = [package]
            if name.startswith("@") and os.path.isdir(package):
                packages = [os.path.join(package, sub) for sub in os.listdir(package)]
            for entry in packages:
                nested = os.path.join(entry, "node_modules")
                if not os.path.islink(entry) and os.path.isdir(nested):
                    stack.append(nested)
    return found


def _search(session: Session, root: str) -> list[str]:
    """Top-level node_modules folders of the projects below `root`."""
    found = []
    stack = [(root, 0)]
    while stack:
        session.check_time()
        folder, depth = stack.pop()
        try:
            with os.scandir(folder) as scan:
                entries = list(scan)
        except (FileNotFoundError, NotADirectoryError):
            continue
        for entry in entries:
            if not entry.is_dir(follow_symlinks=False):
                continue
            if entry.name == "node_modules":
                found.append(entry.path)
            elif depth < _SEARCH_DEPTH and entry.name not in _SKIP:
                stack.append((entry.path, depth + 1))
    return found
