"""Where the program reads and writes."""

from __future__ import annotations

import sys
import time
from dataclasses import dataclass, field
from typing import Callable

from reclaim.model import Host, clean
from reclaim.ui import Style


@dataclass
class Terminal:
    """Input and output for one run. Tests replace it."""

    interactive: bool
    write: Callable[[str], None]
    # Returns None at the end of input.
    ask: Callable[[str], str | None]
    # One line that is replaced each time, or nothing when there is no terminal.
    progress: Callable[[str], None]
    style: Style = field(default_factory=Style)


def real_terminal(host: Host, quiet: bool) -> Terminal:
    """The terminal, pipe or file this process was started with."""
    interactive = sys.stdin.isatty() and sys.stdout.isatty()
    screen_out = sys.stdout.isatty() and host.environ.get("TERM", "dumb") != "dumb"
    encoding = (sys.stdout.encoding or "").lower().replace("-", "")
    style = Style(
        color=screen_out and "NO_COLOR" not in host.environ,
        fancy=screen_out and encoding == "utf8",
    )
    lively = sys.stderr.isatty() and not quiet

    def write(text: str) -> None:
        data = text.encode(sys.stdout.encoding or "utf-8", "backslashreplace")
        sys.stdout.buffer.write(data)
        sys.stdout.flush()

    def ask(prompt: str) -> str | None:
        write(prompt)
        try:
            line = sys.stdin.readline()
        except (OSError, ValueError):
            return None
        return line if line.endswith("\n") else None

    shown = ""
    drawn = 0.0

    def progress(text: str) -> None:
        nonlocal shown, drawn
        now = time.monotonic()
        if not lively or text == shown or (text and now - drawn < 0.1):
            return
        shown, drawn = text, now
        sys.stderr.write("\r\033[K" + (f" {clean(text)[:76]}" if text else ""))
        sys.stderr.flush()

    return Terminal(interactive, write, ask, progress, style)
