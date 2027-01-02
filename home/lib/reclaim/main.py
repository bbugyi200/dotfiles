"""The reclaim command: arguments, the lock, the prompt and exit codes."""

from __future__ import annotations

import argparse
import fcntl
import json
import os
import re
import shlex
import signal
import subprocess
import sys
import time
from collections.abc import Sequence
from dataclasses import dataclass, field
from typing import Any, Callable, NamedTuple

from reclaim import commands, muse
from reclaim.guards import Session
from reclaim.model import (
    EXIT_FAILED,
    EXIT_OK,
    EXIT_REFUSED,
    EXIT_SHORT,
    GIB,
    MIB,
    SAFE,
    SLOW,
    SUDO,
    VERSION,
    Host,
    Kept,
    Row,
    SafetyScanError,
    Stopped,
    clean,
    human_age,
    human_size,
    real_host,
)
from reclaim.programs import node_bins
from reclaim.rules import BY_ID, RULES, authorized_rules, slow_cleaners
from reclaim.scanner import Report, lower_priority, run_scan
from reclaim.terminal import Terminal, real_terminal
from reclaim.trash import Deleter, Outcome, Trash
from reclaim.ui import (
    Choice,
    Space,
    details,
    header,
    parse_choice,
    paths_listing,
    prompt_text,
    screen,
    warning,
)
from reclaim.where import Where, find_where, where_json, where_text

_REMOTE = ("apollo", "athena", "hypnos")
_CROWDED = 80


def _parser() -> argparse.ArgumentParser:
    parser = argparse.ArgumentParser(
        prog="reclaim",
        allow_abbrev=False,
        description="Free disk space safely. Shows what can go, then asks.",
        epilog="Rules for --only: " + ", ".join(rule.id for rule in RULES),
    )
    parser.add_argument(
        "machine", nargs="?", choices=_REMOTE, help="run there through ssh"
    )
    parser.add_argument(
        "-n", "--dry-run", action="store_true", help="only show what could be deleted"
    )
    parser.add_argument(
        "-v",
        "--verbose",
        action="store_true",
        help="include small rows, every path and every reason for keeping one",
    )
    parser.add_argument(
        "--yes",
        action="store_true",
        help="delete the Safe rows, or exactly the --only rules, without asking",
    )
    parser.add_argument(
        "--only",
        action="append",
        metavar="RULE",
        choices=[rule.id for rule in RULES],
        help="look at this rule only (repeatable)",
    )
    parser.add_argument(
        "--need",
        type=parse_target,
        metavar="SIZE",
        help="delete everything Bryan has authorized, without asking, and run the "
        "slow cleaners until SIZE is free, such as 30G (GiB). Exits with 3 if "
        "that is not enough",
    )
    parser.add_argument(
        "--where",
        action="store_true",
        help="only show what holds the most space, who owns it and what clears it",
    )
    parser.add_argument("--json", action="store_true", help="print JSON")
    parser.add_argument(
        "--scan-seconds",
        type=_seconds,
        default=60.0,
        metavar="N",
        help="stop each scan, and --where, after N seconds (default 60)",
    )
    parser.add_argument("--version", action="version", version=f"reclaim {VERSION}")
    return parser


def _seconds(text: str) -> float:
    value = float(text)
    if not 1 <= value <= 3600:
        raise argparse.ArgumentTypeError("must be from 1 to 3600")
    return value


class Target(NamedTuple):
    """The free space that --need asks for."""

    text: str
    size: int


def parse_target(text: str) -> Target:
    """Read a size such as 30G. Units are powers of 1024."""
    match = re.fullmatch(r"([0-9]{1,6}(?:\.[0-9]{1,3})?)([MGT])(?:iB)?", text, re.I)
    size = (
        int(float(match[1]) * MIB * 1024 ** "MGT".index(match[2].upper()))
        if match
        else 0
    )
    if size <= 0:
        raise argparse.ArgumentTypeError("must be a size above zero, such as 30G")
    return Target(text, size)


def parse_args(argv: Sequence[str]) -> argparse.Namespace:
    """Parse arguments. Unknown, shortened or conflicting ones exit with 2."""
    parser = _parser()
    args = parser.parse_args(argv)
    if args.dry_run and args.yes:
        parser.error("-n and --yes cannot be used together")
    if args.need and (args.where or args.only or args.dry_run):
        parser.error("--need cannot be used with --where, --only or -n")
    if args.where and (args.yes or args.only):
        parser.error("--where only reports, so it takes neither --yes nor --only")
    return args


# ---- other machines ----


def ssh_command(args: argparse.Namespace, host: Host, interactive: bool) -> list[str]:
    """Build the ssh call. Agent runs stay marked as agent runs over there."""
    names = {"dry_run": "-n", "verbose": "-v", "yes": "--yes", "json": "--json"}
    names["where"] = "--where"
    words = [word for option, word in names.items() if getattr(args, option)]
    for rule in args.only or []:
        words += ["--only", rule]
    if args.need:
        words += ["--need", args.need.text]
    words += ["--scan-seconds", f"{args.scan_seconds:g}"]
    command = "~/bin/reclaim " + " ".join(shlex.quote(word) for word in words)
    if host.agent_shell:
        command = "LC_SASE_AGENT=1 " + command
    if "NO_COLOR" in host.environ:
        command = "NO_COLOR=1 " + command
    asks = not (args.yes or args.json or args.need or args.where)
    terminal = "-t" if interactive and asks else "-T"
    options = ["-o", "ConnectTimeout=10"]
    return ["ssh", terminal, *options, args.machine, command]


def _run_remote(args: argparse.Namespace, host: Host, interactive: bool) -> int:
    command = ssh_command(args, host, interactive)
    try:
        code = subprocess.run(command, check=False).returncode
    except KeyboardInterrupt:
        return EXIT_FAILED
    if code == 255:
        print(f"reclaim: could not reach {args.machine}", file=sys.stderr)
        return EXIT_REFUSED
    if code == 127:
        print(f"reclaim: not installed on {args.machine}", file=sys.stderr)
        return EXIT_REFUSED
    return code


# ---- environment ----


def set_up_path(host: Host) -> None:
    """Find tools from cron and ssh too, keeping an agent's guard folder first."""
    parts = [part for part in host.environ.get("PATH", "").split(":") if part]
    extra = [host.path("bin"), host.path(".local", "bin")]
    extra += ["/opt/homebrew/bin", "/usr/local/bin", "/usr/bin", "/bin", "/snap/bin"]
    extra += node_bins(host)[:1]
    parts += [folder for folder in extra if os.path.isdir(folder)]
    guard = host.path(".local", "libexec", "sase-agent-guard")
    if host.agent_shell and os.path.isdir(guard):
        parts.insert(0, guard)
    host.environ["PATH"] = ":".join(dict.fromkeys(parts))


def _space(host: Host) -> Space:
    info = os.statvfs(host.home)
    return Space(info.f_bavail * info.f_frsize, info.f_blocks * info.f_frsize)


def _lock(host: Host) -> int | None:
    """Lock the home folder itself, which works even on a full disk."""
    handle = os.open(host.home, os.O_RDONLY | os.O_DIRECTORY)
    try:
        fcntl.flock(handle, fcntl.LOCK_EX | fcntl.LOCK_NB)
    except OSError:
        os.close(handle)
        return None
    return handle


def _on_signal(number: int, frame: object) -> None:
    """Stop once. Later signals are ignored while staged files go back."""
    for name in (signal.SIGINT, signal.SIGTERM, signal.SIGHUP):
        signal.signal(name, signal.SIG_IGN)
    raise Stopped


# ---- history ----


def _history_path(host: Host) -> str:
    return os.path.join(host.state_dir, "history.jsonl")


def _last_run(host: Host) -> str:
    """One line about the previous run, for the header."""
    try:
        with open(_history_path(host), "rb") as file:
            file.seek(0, os.SEEK_END)
            file.seek(max(0, file.tell() - 65536))
            entry = json.loads(file.read().splitlines()[-1])
        ago = human_age(host.now() - float(entry["at"]))
        return f"Last run {ago} ago deleted {human_size(int(entry['freed_bytes']))}"
    except (OSError, ValueError, KeyError, TypeError, IndexError):
        return ""


def _remember(host: Host, result: Result, before: Space, after: Space) -> None:
    """Append this run to the history. Failing to write only loses the entry."""
    entry = {
        "at": host.now(),
        "version": VERSION,
        "freed_bytes": result.freed,
        "free_before": before.free,
        "free_after": after.free,
        "rules": result.rules,
        "errors": result.errors,
    }
    try:
        os.makedirs(host.state_dir, mode=0o700, exist_ok=True)
        with open(_history_path(host), "a", encoding="utf-8") as file:
            file.write(json.dumps(entry) + "\n")
    except OSError:
        pass


# ---- deleting ----


@dataclass
class Result:
    """Totals for one run."""

    freed: int = 0
    rules: dict[str, dict[str, int]] = field(default_factory=dict)
    kept: list[Kept] = field(default_factory=list)
    errors: list[str] = field(default_factory=list)
    # Commands that this run was not allowed to run.
    printed: list[str] = field(default_factory=list)

    def add(self, rule: str, freed: int, deleted: int) -> None:
        self.freed += freed
        totals = self.rules.setdefault(rule, {"freed_bytes": 0, "deleted": 0})
        totals["freed_bytes"] += freed
        totals["deleted"] += deleted


@dataclass
class App:
    """One run on this machine."""

    host: Host
    terminal: Terminal
    args: argparse.Namespace
    sleep: Callable[[float], None] = time.sleep
    # The row being deleted, for progress messages.
    _title: str = ""

    def run(self) -> int:
        if self.args.where:
            return self._run_where()
        lock = _lock(self.host)
        if lock is None:
            message = "another reclaim is already running on this machine"
            print(f"reclaim: {message}", file=sys.stderr)
            return EXIT_FAILED
        try:
            return self._run()
        except SafetyScanError as exc:
            message = f"nothing was deleted, because {exc}"
            if self.args.json:
                self.terminal.write(json.dumps({"error": message}) + "\n")
            print(f"reclaim: {message}", file=sys.stderr)
            return EXIT_REFUSED
        except Stopped:
            print("\nreclaim: stopped", file=sys.stderr)
            return EXIT_FAILED
        finally:
            os.close(lock)

    def _scan(
        self, session: Session, trash: Trash, wanted: list[str], named: bool
    ) -> Report:
        report = run_scan(
            session,
            trash,
            wanted,
            named,
            self.args.verbose,
            self.args.scan_seconds,
            lambda age: self.terminal.progress(f"Scanning, {age:.0f} seconds"),
        )
        self.terminal.progress("")
        return report

    def _run(self) -> int:
        named = bool(self.args.only)
        self.terminal.progress("Looking at running programs")
        session = Session.start(self.host)
        trash = Trash(self.host)
        if self.args.need:
            return self._run_need(session, trash, self.args.need)
        wanted = self.args.only or [rule.id for rule in RULES]
        report = self._scan(session, trash, wanted, named)
        before = _space(self.host)
        asks = self.terminal.interactive and not self.args.json
        if self.args.yes:
            rows = [row for row in report.numbered() if named or row.tier == SAFE]
        else:
            if self.args.json:
                self._print_json(report, before, None, before)
                return EXIT_OK
            self._show(report, before)
            if self.args.dry_run or not asks or not report.numbered():
                self._point_elsewhere(before)
                return EXIT_OK
            rows = self._choose(report)
        if not rows:
            if self.args.json:
                self._print_json(report, before, Result(), before)
            elif self.args.yes:
                self.terminal.write("Nothing to delete.\n")
            return EXIT_OK
        return self._apply(session, trash, report, rows, before)

    def _show(self, report: Report, space: Space) -> None:
        host, style = self.host, self.terminal.style
        verbose = self.args.verbose
        text = screen(host, space, report, style, _last_run(host), verbose)
        self.terminal.write(text)
        if verbose:
            self.terminal.write(paths_listing(report, host))

    def _choose(self, report: Report) -> list[Row]:
        """Ask until the answer is clear. No answer deletes nothing."""
        write = self.terminal.write
        write("\n" + prompt_text(report) + "\n")
        while True:
            choice = parse_choice(self.terminal.ask(" > "), report)
            if choice.kind == "quit":
                write(" Nothing was deleted.\n")
                return []
            if choice.kind == "again":
                write(f" {choice.problem}\n")
                continue
            rows = [row for row in report.numbered() if row.number in choice.numbers]
            if choice.kind == "details":
                for row in rows:
                    lines = details(row, self.host, limit=40)
                    write("\n".join(["", *lines, ""]) + "\n")
                continue
            if self._confirm(rows, choice):
                return rows
            write(" Nothing was deleted.\n")
            return []

    def _confirm(self, rows: list[Row], choice: Choice) -> bool:
        """Name the losses once for anything that is not Safe."""
        risky = [row for row in rows if row.tier != SAFE]
        if not risky:
            return True
        allowed = commands.sudo_allowed(self.host, self.terminal.interactive, False)
        self.terminal.write("\n".join(warning(risky, allowed)) + "\n")
        numbers = ", ".join(str(number) for number in choice.numbers)
        answer = self.terminal.ask(f"\n Go ahead with {numbers}? [y/N] ")
        return (answer or "").strip().lower() in ("y", "yes")

    def _run_where(self) -> int:
        """Measure and show. This needs no lock, because it changes nothing."""
        try:
            where = self._measure([])
        except Stopped:
            print("\nreclaim: stopped", file=sys.stderr)
            return EXIT_FAILED
        space = _space(self.host)
        if self.args.json:
            data = {**self._json_header(space), "where": where_json(where, self.host)}
            self.terminal.write(json.dumps(data, indent=2) + "\n")
            return EXIT_OK
        lines = header(self.host, space, "", self.terminal.style)
        self.terminal.write("\n".join([*lines, "", ""]))
        self.terminal.write(where_text(where, self.host))
        return EXIT_OK

    def _measure(self, kept: list[Kept]) -> Where:
        self.terminal.progress("Measuring what holds the space")
        where = find_where(self.host, self.args.scan_seconds, kept)
        self.terminal.progress("")
        return where

    def _run_need(self, session: Session, trash: Trash, target: Target) -> int:
        """Delete all that is authorized, then run slow cleaners while short."""
        host, result = self.host, Result()
        report = self._scan(session, trash, authorized_rules(), named=True)
        before = _space(host)
        code = EXIT_OK
        where = None
        try:
            # Other agents share the disk, so this part always runs in full.
            code = self._delete(session, trash, report.numbered(), result)
            for rule in slow_cleaners():
                if code != EXIT_OK or _space(host).free >= target.size:
                    break
                rows = self._scan(session, trash, [rule], named=True).rows
                report.rows += rows
                code = self._delete(session, trash, rows, result)
        except (Stopped, SafetyScanError) as exc:
            code = _early(exc, result)
        after = _space(host)
        _remember(host, result, before, after)
        met = after.free >= target.size
        if not self.args.json:
            self._summarize(result, before, after)
            self.terminal.write(_verdict(after, target) + "\n")
        if code == EXIT_OK and not met:
            try:
                where = self._measure(report.kept + result.kept)
            except OSError as exc:
                result.errors.append(f"could not measure the disk: {exc}")
            except Stopped as exc:
                code = _early(exc, result)
        if self.args.json:
            for number, row in enumerate(report.numbered(), 1):
                row.number = number
            need = {"target_bytes": target.size, "met": met}
            shown = where_json(where, host) if where else None
            extra = {"need": need, "where": shown}
            self._print_json(report, before, result, after, extra)
        elif where:
            self.terminal.write("\n" + where_text(where, host))
        if code != EXIT_OK:
            return code
        return EXIT_OK if met else EXIT_SHORT

    def _apply(
        self,
        session: Session,
        trash: Trash,
        report: Report,
        rows: list[Row],
        before: Space,
    ) -> int:
        result = Result()
        self._delete(session, trash, rows, result)
        after = _space(self.host)
        _remember(self.host, result, before, after)
        if self.args.json:
            self._print_json(report, before, result, after)
        else:
            self._summarize(result, before, after)
            self._point_elsewhere(after)
        return EXIT_FAILED if result.errors else EXIT_OK

    def _delete(
        self, session: Session, trash: Trash, rows: list[Row], result: Result
    ) -> int:
        """Delete these rows. Returns an exit code if it had to stop early."""
        deleter = Deleter(session, trash, self._row_progress)
        order = {SAFE: 0, SUDO: 2, SLOW: 3}
        code = EXIT_OK
        try:
            for row in sorted(rows, key=lambda row: order.get(row.tier, 1)):
                self._title = row.title
                if row.tier == SUDO:
                    self._sudo_row(session, row, result)
                elif row.tier == SLOW:
                    self._slow_row(row, result)
                else:
                    self._quick_row(session, deleter, row, result)
        except (Stopped, SafetyScanError) as exc:
            code = _early(exc, result)
        self.terminal.progress("")
        return code

    def _row_progress(self, text: str) -> None:
        self.terminal.progress(f"{self._title}: {text}")

    def _quick_row(
        self, session: Session, deleter: Deleter, row: Row, result: Result
    ) -> None:
        rule = BY_ID[row.rule]
        outcomes = []
        for left in row.leftovers:
            outcomes.append(deleter.finish(left, rule.watch, rule.verify))
        if row.rule == muse.RULE and row.items:
            self._row_progress("waiting for Muse to exit")
            problem = muse.wait_for_muse(session, self.sleep)
            if problem:
                outcomes.append(Outcome(halted=problem))
            else:
                outcomes.append(
                    deleter.run(
                        rule.id,
                        rule.tier,
                        rule.limits,
                        row.items,
                        after_move=muse.muse_is_running,
                        group=1,
                    )
                )
        elif row.items:
            outcomes.append(
                deleter.run(
                    rule.id, rule.tier, rule.limits, row.items, watch=rule.watch
                )
            )
        for outcome in outcomes:
            result.add(rule.id, outcome.freed, outcome.deleted)
            result.kept += outcome.kept
            result.errors += [f"{rule.id}: {error}" for error in outcome.errors]
            if outcome.halted:
                result.kept.append(
                    Kept(rule.id, row.title, f"stopped early: {outcome.halted}")
                )
        for action in row.actions:
            self._row_progress(action.label)
            done = commands.run_tool(session, action)
            result.add(rule.id, done.freed, int(done.note == "cleaned"))
            if not done.ok:
                result.errors.append(f"{action.label}: {done.note}")
            elif done.note != "cleaned":
                result.kept.append(Kept(rule.id, action.label, done.note))

    def _sudo_row(self, session: Session, row: Row, result: Result) -> None:
        """Run privileged commands for a person, or print them for anyone else."""
        interactive = self.terminal.interactive
        allowed = commands.sudo_allowed(self.host, interactive, self.args.yes)
        self.terminal.progress("")
        for action in row.actions:
            text = shlex.join(action.argv)
            if not allowed:
                result.printed.append(text)
                continue
            self.terminal.write(f" {clean(text)}\n")
            done = commands.run_sudo(session, action)
            result.add(row.rule, done.freed, int(done.note == "done"))
            if not done.ok:
                result.errors.append(f"{action.label}: {done.note}")

    def _slow_row(self, row: Row, result: Result) -> None:
        for action in row.actions:

            def waiting(seconds: float) -> None:
                self._row_progress(f"running for {human_age(seconds)}")

            done = commands.run_cleaner(self.host, row.rule, action, waiting)
            result.add(row.rule, done.freed, int(done.ok))
            self.terminal.progress("")
            if not self.args.json:
                lines = [f" {row.title}: {done.note}"]
                lines += [f"   {detail}" for detail in done.details]
                self.terminal.write(clean_lines(lines))
            if not done.ok:
                result.errors.append(f"{row.title}: {done.note}")
            if done.stopped:
                raise Stopped

    def _summarize(self, result: Result, before: Space, after: Space) -> None:
        write = self.terminal.write
        kept = [entry for entry in result.kept if entry.reason]
        for entry in kept[:20]:
            label = entry.label.replace(self.host.home + "/", "~/", 1)
            write(clean_lines([f" Kept {label}: {entry.reason}"]))
        if len(kept) > 20:
            write(f" Kept {len(kept) - 20:,} more that changed or are in use.\n")
        for error in result.errors:
            write(clean_lines([f" Failed: {error}"]))
        if result.printed:
            write(" Run these yourself; this run may not use sudo:\n")
            write(clean_lines([f"   {command}" for command in result.printed]))
        gib = 1024**3
        write(
            f"Deleted an estimated {human_size(result.freed)}. Free space went "
            f"from {before.free / gib:.0f} to {after.free / gib:.0f} GiB.\n"
        )

    def _point_elsewhere(self, space: Space) -> None:
        if space.used_percent > _CROWDED:
            self.terminal.write(
                f"\n Still {space.used_percent}% used. "
                "To see what holds the space: reclaim --where\n"
            )

    def _json_header(self, space: Space) -> dict[str, Any]:
        return {
            "version": VERSION,
            "machine": self.host.name,
            "free_bytes": space.free,
            "total_bytes": space.total,
        }

    def _print_json(
        self,
        report: Report,
        before: Space,
        result: Result | None,
        after: Space,
        extra: dict[str, Any] | None = None,
    ) -> None:
        verbose = self.args.verbose
        data: dict[str, Any] = {
            **self._json_header(before),
            "unfinished": report.unfinished,
            "scan_seconds": round(report.seconds, 1),
            "rows": [_row_json(row, verbose) for row in report.rows],
            "kept": [
                {
                    "rule": entry.rule,
                    "label": entry.label,
                    "reason": entry.reason,
                    "size_bytes": entry.size,
                }
                for entry in report.kept
                if verbose or entry.notable
            ],
        }
        if result is not None:
            data["result"] = {
                "freed_bytes": result.freed,
                "free_bytes_after": after.free,
                "rules": result.rules,
                "kept": [[entry.label, entry.reason] for entry in result.kept],
                "errors": result.errors,
                "commands_to_run": result.printed,
            }
        data.update(extra or {})
        self.terminal.write(json.dumps(data, indent=2) + "\n")


def _early(exc: BaseException, result: Result) -> int:
    """Note why deleting stopped early, and return the exit code for it."""
    if isinstance(exc, Stopped):
        result.errors.append("stopped before finishing")
        return EXIT_FAILED
    result.errors.append(f"stopped early, because {exc}")
    return EXIT_REFUSED


def _verdict(space: Space, target: Target) -> str:
    """Whether the target is met. Rounds down, so a near miss never looks met."""
    free = f"{space.free * 10 // GIB / 10:.1f} GiB is free"
    if space.free >= target.size:
        return f"{free}, which meets the {target.text} target."
    short = human_size(target.size - space.free)
    return f"{free}, {short} short of the {target.text} target."


def _row_json(row: Row, verbose: bool) -> dict[str, Any]:
    """Describe a row. Long item lists are cut to 200 without -v."""
    items = row.items if verbose else row.items[:200]
    return {
        "rule": row.rule,
        "title": row.title,
        "tier": row.tier,
        "number": row.number or None,
        "hidden": row.hidden,
        "partial": row.partial,
        "size_bytes": row.size,
        "summary": row.summary,
        "item_count": len(row.items),
        "items": [
            {"paths": list(item.paths), "size_bytes": item.size, "newest": item.newest}
            for item in items
        ],
        "commands": [list(action.argv) for action in row.actions],
        "interrupted": [left.folder for left in row.leftovers],
    }


def clean_lines(lines: list[str]) -> str:
    return "".join(clean(line) + "\n" for line in lines)


def main(argv: Sequence[str]) -> int:
    """Run the command and return its exit code."""
    args = parse_args(argv)
    if os.getuid() == 0:
        print("reclaim: refusing to run as root", file=sys.stderr)
        return EXIT_REFUSED
    host = real_host()
    terminal = real_terminal(host, args.json)
    if args.machine and args.machine != host.name:
        return _run_remote(args, host, terminal.interactive)
    set_up_path(host)
    # Tools such as npm look up their own interpreter on PATH.
    os.environ["PATH"] = host.environ["PATH"]
    lower_priority()
    for number in (signal.SIGINT, signal.SIGTERM, signal.SIGHUP):
        signal.signal(number, _on_signal)
    try:
        return App(host, terminal, args).run()
    except BrokenPipeError:
        # The reader went away. Point stdout elsewhere so Python exits quietly.
        os.dup2(os.open(os.devnull, os.O_WRONLY), sys.stdout.fileno())
        return EXIT_FAILED
