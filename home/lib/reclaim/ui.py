"""Draw the screen and read the answer. Nothing here touches the disk."""

from __future__ import annotations

import os
import re
import textwrap
from dataclasses import dataclass, field

from reclaim.model import (
    GIB,
    SAFE,
    SLOW,
    SUDO,
    TIERS,
    YOUR_CALL,
    Host,
    Item,
    Kept,
    Row,
    clean,
    human_age,
    human_size,
)
from reclaim.rules import BY_ID
from reclaim.scanner import Report

WIDTH = 80
_HEADINGS = {
    SAFE: ("SAFE", "rebuilt when needed, or leftovers", "32"),
    YOUR_CALL: ("YOUR CALL", "gone for good", "33"),
    SUDO: ("NEEDS SUDO", "", "35"),
    SLOW: ("SLOW", "other tools' own cleaners", "36"),
}
_BAR = 67
_LEFT_ALONE = 6


@dataclass(frozen=True)
class Style:
    """Color and Unicode are only for terminals that show them."""

    color: bool = False
    fancy: bool = False

    def paint(self, text: str, code: str) -> str:
        return f"\033[{code}m{text}\033[0m" if self.color and text else text


@dataclass(frozen=True)
class Space:
    """Free and total bytes on the disk that holds the home folder."""

    free: int
    total: int

    @property
    def used_percent(self) -> int:
        return round(100 * (self.total - self.free) / self.total) if self.total else 0


def short_path(path: str, home: str = "") -> str:
    """Show paths under home with a tilde and no control characters."""
    if home and (path == home or path.startswith(home + "/")):
        path = "~" + path[len(home) :]
    return clean(path)


def fit(text: str, width: int) -> str:
    if len(text) <= width:
        return text
    return text[: max(0, width - 3)] + "..." if width > 3 else text[:width]


def fit_path(text: str, width: int) -> str:
    """Shorten the middle of a path, because both ends identify it."""
    if len(text) <= width:
        return text
    head = (width - 3) // 2
    return text[:head] + "..." + text[-(width - 3 - head) :]


def _ends(left: str, right: str) -> str:
    gap = WIDTH - 3 - len(left) - len(right)
    return left + " " * max(1, gap) + right


def header(host: Host, space: Space, last: str, style: Style) -> list[str]:
    """The machine, its free space, a usage bar and the last run."""
    right = f"{space.free // GIB} GiB free of {space.total // GIB} GiB"
    name = clean(host.name)
    first = _ends(name, right)
    percent = space.used_percent
    filled = round(_BAR * percent / 100)
    full, empty = ("█", "░") if style.fancy else ("#", "-")
    code = "31" if percent >= 90 else "33" if percent >= 80 else "32"
    bar = style.paint(full * filled, code) + empty * (_BAR - filled)
    lines = [
        " " + style.paint(name, "1") + first[len(name) :],
        f" {bar}  {percent}% used",
    ]
    if last:
        lines.append(" " + style.paint(fit(last, WIDTH - 2), "2"))
    return lines


def _heading(tier: str, style: Style) -> str:
    title, note, code = _HEADINGS[tier]
    line = _ends(title, note)
    painted = style.paint(title, f"1;{code}")
    return " " + painted + style.paint(line[len(title) :].rstrip(), "2")


def _row_line(row: Row, style: Style) -> str:
    summary = row.summary
    if row.leftovers:
        summary = "finishes an earlier run, " + summary
    if row.partial:
        summary = "partial scan, " + summary
    number = f"{row.number:>3}" if row.number else "  -"
    size = human_size(row.size)
    text = f"{fit(row.title, 26):<26}{size:>10}   "
    room = WIDTH - len(number) - 2 - len(text)
    return f"{style.paint(number, '1')}  {text}{fit(clean(summary), room)}".rstrip()


def _kept_order(entry: Kept) -> tuple[bool, bool, int]:
    return (not entry.notable, entry.size is None, -(entry.size or 0))


def _worth_showing(entry: Kept) -> bool:
    """Without -v, show only what might explain where the space went."""
    if entry.notable or (entry.size or 0) >= GIB:
        return True
    return entry.rule == "temp-files" and entry.recent


def _grouped(kept: list[Kept]) -> list[Kept]:
    """Merge entries that one rule kept for one reason. JSON still lists each."""
    groups: dict[tuple[str, str], list[Kept]] = {}
    for number, entry in enumerate(kept):
        # Entries without a rule are notes, which stand alone.
        key = (entry.rule or str(number), entry.reason)
        groups.setdefault(key, []).append(entry)
    merged = []
    for (rule, reason), group in groups.items():
        if len(group) == 1:
            merged += group
            continue
        folders = {os.path.dirname(entry.path) for entry in group}
        where = (
            f" in {folders.pop()}" if len(folders) == 1 and "" not in folders else ""
        )
        title = BY_ID[rule].title if rule in BY_ID else rule
        label = f"{title}: {len(group):,} items{where}"
        sizes = [entry.size for entry in group if entry.size is not None]
        size = sum(sizes) if sizes else None
        merged.append(Kept(rule, label, reason, size=size))
    return merged


def _left_alone(report: Report, host: Host, verbose: bool, style: Style) -> list[str]:
    shown = sorted(report.kept, key=_kept_order)
    if not verbose:
        shown = [entry for entry in shown if _worth_showing(entry)][:_LEFT_ALONE]
    if not shown:
        return []
    lines = ["", " " + style.paint("LEFT ALONE", "1;2")]
    for entry in _grouped(shown) if verbose else shown:
        label = short_path(entry.label, host.home).replace(
            f" in {host.home}/", " in ~/"
        )
        size = human_size(entry.size)
        if verbose:
            lines.append(f"{size:>13}  {label}")
            lines.append(f"{'':>17}{clean(entry.reason)}")
            continue
        reason = clean(entry.reason)
        if len(reason) <= WIDTH - 47:
            lines.append(f"{size:>13}  {fit_path(label, 30):<30}  {reason}")
            continue
        lines.append(f"{size:>13}  {fit_path(label, WIDTH - 15)}")
        lines.append(f"{'':>17}{fit(reason, WIDTH - 17)}")
    return lines


def _notes(report: Report, verbose: bool) -> list[str]:
    notes = []
    hidden = [row for row in report.rows if row.hidden]
    if hidden:
        total = human_size(sum(row.size or 0 for row in hidden))
        kinds = "1 small row" if len(hidden) == 1 else f"{len(hidden)} small rows"
        notes.append(f"{kinds} hidden ({total}). Use -v to include them.")
    if report.unfinished:
        names = ", ".join(report.unfinished)
        notes.append(
            f"The scan ran out of time, so this may be incomplete: {names}. "
            "Use --scan-seconds to allow more."
        )
    if verbose:
        notes.append(
            f"Scanned in {report.seconds:.0f} seconds. "
            f"{report.restricted} programs could only be partly inspected."
        )
    return [f" {line}" for note in notes for line in textwrap.wrap(note, WIDTH - 2)]


def screen(
    host: Host,
    space: Space,
    report: Report,
    style: Style,
    last: str = "",
    verbose: bool = False,
) -> str:
    """The whole report as text, at most 80 columns wide unless verbose."""
    lines = header(host, space, last, style)
    for tier in TIERS:
        rows = [row for row in report.numbered() if row.tier == tier]
        if rows:
            lines += ["", _heading(tier, style)]
            lines += [_row_line(row, style) for row in rows]
    if not report.numbered():
        lines += ["", " Nothing worth deleting."]
    lines += _left_alone(report, host, verbose, style)
    notes = _notes(report, verbose)
    if notes:
        lines += ["", *notes]
    return "\n".join(lines) + "\n"


def paths_listing(report: Report, host: Host) -> str:
    """Every path and command that could be chosen, for `-n -v`."""
    lines: list[str] = []
    for row in report.numbered():
        lines += ["", *details(row, host)]
    return "\n".join(lines) + "\n" if lines else ""


def details(row: Row, host: Host, limit: int | None = None) -> list[str]:
    """List what a row would delete, with sizes, ages and the rule's reasons."""
    rule = BY_ID[row.rule]
    number = f"{row.number}  " if row.number else ""
    lines = [
        f" {number}{row.title} ({rule.id})",
        f"    Where: {rule.where}",
        f"    Why:   {rule.reason}",
    ]
    if rule.loses:
        lines += _wrapped("    Lost:  ", rule.loses)
    for action in row.actions:
        command = clean(" ".join(action.argv))
        lines.append(f"{human_size(action.size):>12}  {clean(action.label)}: {command}")
    for left in row.leftovers:
        what = f"{len(left.names)} checked and moved by an earlier run, in"
        lines.append(f"{human_size(left.size):>12}  {what} {clean(left.folder)}")
    ordered = sorted(row.items, key=lambda item: -item.size)
    for item in ordered[:limit]:
        lines += _item_lines(item, host)
    if limit is not None and len(ordered) > limit:
        lines.append(f"{'':>14}and {len(ordered) - limit:,} more; -n -v lists them all")
    return lines


def _wrapped(prefix: str, text: str) -> list[str]:
    return textwrap.wrap(
        text, WIDTH - 1, initial_indent=prefix, subsequent_indent=" " * len(prefix)
    )


def _item_lines(item: Item, host: Host) -> list[str]:
    lines = []
    for path, fact in zip(item.paths, item.facts):
        idle = human_age(host.now() - fact.newest)
        shown = short_path(path, host.home)
        lines.append(f"{human_size(fact.size):>12}  {idle:<10}  {shown}")
    return lines


@dataclass
class Choice:
    """What the user typed at the prompt."""

    # "delete", "details", "quit" or "again".
    kind: str
    numbers: list[int] = field(default_factory=list)
    problem: str = ""


def parse_choice(text: str | None, report: Report) -> Choice:
    """Read one answer. End of input quits, and only an empty line means Enter."""
    if text is None:
        return Choice("quit")
    answer = text.rstrip("\r\n").strip(" \t").lower()
    if not answer:
        safe = [row.number for row in report.numbered() if row.tier == SAFE]
        if safe:
            return Choice("delete", safe)
        return Choice("again", problem="There are no Safe rows. Type a number or q.")
    if answer in ("q", "quit"):
        return Choice("quit")
    kind = "delete"
    if answer.startswith("?"):
        kind, answer = "details", answer[1:]
    known = {row.number for row in report.numbered()}
    numbers: list[int] = []
    for part in re.split(r"[ \t,]+", answer.strip(" \t")):
        match = re.fullmatch(r"([0-9]{1,3})(?:-([0-9]{1,3}))?", part)
        if not match:
            shown = clean(text.strip())
            return Choice("again", problem=f"I did not understand '{shown}'.")
        chosen = range(int(match[1]), int(match[2] or match[1]) + 1)
        if not chosen or not set(chosen) <= known:
            return Choice("again", problem=f"There is no row {part}.")
        numbers += [number for number in chosen if number not in numbers]
    return Choice(kind, sorted(numbers))


def prompt_text(report: Report) -> str:
    """The question under the screen."""
    rows = report.numbered()
    safe = [row for row in rows if row.tier == SAFE]
    first = ""
    if safe:
        numbers = _span([row.number for row in safe])
        size = human_size(sum(row.size or 0 for row in safe))
        first = f"Enter deletes {numbers} ({size}). "
    last = rows[-1].number
    example = f"1 3-{last}" if last > 3 else " ".join(map(str, range(1, last + 1)))
    return f" {first}Choose {example}, ?{last} for details, or q to quit."


def _span(numbers: list[int]) -> str:
    if len(numbers) == 1:
        return str(numbers[0])
    return f"{numbers[0]}-{numbers[-1]}"


def warning(rows: list[Row], allowed: bool) -> list[str]:
    """Say what choosing these rows loses, and show each privileged command."""
    lines = [""]
    for row in rows:
        rule = BY_ID[row.rule]
        lines += _wrapped(f" {row.number}  {row.title}: ", f"you lose {rule.loses}.")
        if row.tier == SUDO:
            word = "This runs" if allowed else "Run this yourself"
            for action in row.actions:
                lines.append(f"      {word}: {clean(' '.join(action.argv))}")
    return lines
