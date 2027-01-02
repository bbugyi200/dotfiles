"""The --need cleanup: what it may delete, when it stops and its exit codes."""

from __future__ import annotations

import fcntl
import json
import os
from dataclasses import replace
from pathlib import Path
from typing import Any, Callable

import pytest

from reclaim import commands, rules
from reclaim import main as main_module
from reclaim.main import parse_args, parse_target, ssh_command
from reclaim.model import (
    DAY,
    EXIT_FAILED,
    EXIT_OK,
    EXIT_REFUSED,
    EXIT_SHORT,
    GIB,
    MIB,
    Host,
    Result,
    SafetyScanError,
    Stopped,
)
from reclaim.rules import authorized_rules, slow_cleaners
from reclaim.test.conftest import World, ok
from reclaim.test.test_main import Screen, _risky, _run, _safe, _snap
from reclaim.ui import Space
from reclaim.where import Where


class Disk:
    """A fake disk, with cleaners that each free some of it."""

    def __init__(self, free: float) -> None:
        self.free = free
        self.gains = {"disk-sweeper": 0.0, "sase-cleanup": 0.0}
        self.ran: list[str] = []
        self.reports = 0
        self.on_run: Callable[[str], None] | None = None
        self.works = True

    def space(self, host: Host) -> Space:
        return Space(int(self.free * GIB), 100 * GIB)

    def clean(self, host: Host, rule: str, *rest: Any) -> commands.ActionResult:
        self.ran.append(rule)
        if self.on_run:
            self.on_run(rule)
        self.free += self.gains[rule]
        return commands.ActionResult(self.works, "deleted some", 5)

    def where(self, host: Host, seconds: float, kept: Any = ()) -> Where:
        self.reports += 1
        return Where()


@pytest.fixture
def disk(world: World, monkeypatch: pytest.MonkeyPatch) -> Disk:
    fake = Disk(20)
    monkeypatch.setattr(main_module, "_space", fake.space)
    monkeypatch.setattr(main_module, "find_where", fake.where)
    monkeypatch.setattr(commands, "run_cleaner", fake.clean)
    name = "testbox-disk-sweep"
    world.file(f".local/libexec/{name}/{name}")
    return fake


def _need(world: World, *argv: str) -> tuple[int, str]:
    screen = Screen(interactive=False)
    return _run(world, screen, "--need", "30G", *argv), screen.out


def test_authorized_rules_are_safe_or_marked() -> None:
    chosen = authorized_rules()
    risky = [name for name in chosen if rules.BY_ID[name].tier != "safe"]
    assert risky == ["temp-files", "landed-clones", "browsers-models", "other-caches"]
    assert {rule.id for rule in rules.RULES if rule.tier == "safe"} <= set(chosen)
    assert slow_cleaners() == ["disk-sweeper", "sase-cleanup"]


@pytest.mark.parametrize("allowed", [True, False])
def test_the_mark_alone_decides(
    world: World, disk: Disk, monkeypatch: pytest.MonkeyPatch, allowed: bool
) -> None:
    marked = tuple(
        replace(rule, authorized=allowed) if rule.id == "temp-files" else rule
        for rule in rules.RULES
    )
    monkeypatch.setattr(rules, "RULES", marked)
    scratch = world.file(world.temp / "pytest-1/x", age=2 * DAY)
    assert _need(world)[0] == EXIT_SHORT
    assert scratch.exists() is not allowed


def test_deletes_only_what_is_authorized(world: World, disk: Disk) -> None:
    disk.free = 50
    old, crash = _safe(world), _risky(world)
    _snap(world)
    small = world.file(world.temp / "pytest-1/x", age=2 * DAY)
    chat = world.file(".local/share/muse/sessions/a/session.jsonl")
    code, out = _need(world)
    assert code == EXIT_OK
    # The small row goes too, although nobody passed -v.
    assert not old.exists() and not small.exists()
    assert crash.exists() and chat.exists()
    assert "sudo" not in out
    assert disk.ran == [] and disk.reports == 0
    assert "50.0 GiB is free, which meets the 30G target." in out


@pytest.mark.parametrize(
    ("sweeper", "sase", "ran", "code"),
    [
        (10, 0, ["disk-sweeper"], EXIT_OK),
        (9.99, 0, ["disk-sweeper", "sase-cleanup"], EXIT_SHORT),
        (5, 5, ["disk-sweeper", "sase-cleanup"], EXIT_OK),
    ],
)
def test_checks_the_target_between_cleaners(
    world: World, disk: Disk, sweeper: float, sase: float, ran: list[str], code: int
) -> None:
    disk.gains = {"disk-sweeper": sweeper, "sase-cleanup": sase}
    result, out = _need(world)
    assert (result, disk.ran) == (code, ran)
    assert disk.reports == (code == EXIT_SHORT)
    assert ("WHAT HOLDS THE SPACE" in out) == (code == EXIT_SHORT)
    if code == EXIT_SHORT:
        assert "29.9 GiB is free, 10 MiB short of the 30G target." in out


def test_quick_cleanup_finishes_even_when_space_is_ample(
    world: World, disk: Disk
) -> None:
    disk.free = 90
    old = _safe(world)
    assert _need(world)[0] == EXIT_OK
    assert not old.exists() and disk.ran == []


@pytest.mark.parametrize(("free", "code"), [(40, EXIT_OK), (20, EXIT_SHORT)])
def test_failures_do_not_hide_the_verdict(
    world: World, disk: Disk, free: float, code: int
) -> None:
    disk.free, disk.works = free, False
    world.program("go")
    cache = world.file(".cache/go-build/x").parent

    def reply(argv: list[str]) -> Result:
        return Result(1, "", "disk error") if "clean" in argv else ok(str(cache))

    world.replies["go"] = reply
    result, out = _need(world)
    assert result == code
    assert "Failed: go cache: disk error" in out


def test_a_report_that_fails_keeps_the_exit_code(
    world: World, disk: Disk, monkeypatch: pytest.MonkeyPatch
) -> None:
    def broken(*args: Any) -> Where:
        raise OSError("no more processes")

    monkeypatch.setattr(main_module, "find_where", broken)
    code, out = _need(world, "--json")
    assert code == EXIT_SHORT
    data = json.loads(out)
    assert data["where"] is None
    assert "no more processes" in data["result"]["errors"][0]


def test_stopping_the_report_keeps_the_result(
    world: World, disk: Disk, monkeypatch: pytest.MonkeyPatch
) -> None:
    def stopped(*args: Any) -> Where:
        raise Stopped

    monkeypatch.setattr(main_module, "find_where", stopped)
    _safe(world)
    code, out = _need(world, "--json")
    assert code == EXIT_FAILED
    assert json.loads(out)["result"]["freed_bytes"] >= 21 * MIB


def test_held_lock_and_failed_first_check(world: World, disk: Disk) -> None:
    old = _safe(world)
    handle = os.open(world.home, os.O_RDONLY)
    try:
        fcntl.flock(handle, fcntl.LOCK_EX)
        assert _need(world)[0] == EXIT_FAILED
    finally:
        os.close(handle)
    world.scan_error = SafetyScanError("no list")
    assert _need(world)[0] == EXIT_REFUSED
    assert old.exists() and disk.ran == []


def test_later_failed_check_stops_everything(world: World, disk: Disk) -> None:
    old = _safe(world)

    def fail_later() -> None:
        if world.program_scans > 1:
            raise SafetyScanError("no list")

    world.on_scan = fail_later
    code, out = _need(world)
    assert code == EXIT_REFUSED and disk.ran == [] and disk.reports == 0
    assert "stopped early, because no list" in out and old.exists()


@pytest.mark.parametrize("stop_at", ["disk-sweeper", "sase-cleanup"])
def test_stopping_keeps_the_record_of_what_went(
    world: World, disk: Disk, stop_at: str
) -> None:
    def stop(rule: str) -> None:
        if rule == stop_at:
            raise Stopped

    disk.on_run = stop
    _safe(world)
    code, out = _need(world)
    assert code == EXIT_FAILED and disk.ran[-1] == stop_at
    assert "Deleted an estimated 21 MiB" in out and disk.reports == 0
    history = Path(world.host.state_dir) / "history.jsonl"
    assert json.loads(history.read_text())["freed_bytes"] >= 21 * MIB


@pytest.mark.parametrize("met", [True, False])
def test_json_says_the_same(world: World, disk: Disk, met: bool) -> None:
    disk.gains["disk-sweeper"] = 10 if met else 1
    _safe(world)
    code, out = _need(world, "--json")
    data = json.loads(out)
    assert code == (EXIT_OK if met else EXIT_SHORT)
    assert data["need"] == {"target_bytes": 30 * GIB, "met": met}
    assert (data["where"] is None) == met
    assert data["free_bytes"] == 20 * GIB
    assert data["result"]["free_bytes_after"] == (30 if met else 21) * GIB
    shown = [row["rule"] for row in data["rows"]]
    assert shown[:2] == ["old-versions", "disk-sweeper"]
    assert [row["number"] for row in data["rows"]] == list(range(1, len(shown) + 1))


@pytest.mark.parametrize(
    ("text", "size"),
    [("30G", 30 * GIB), ("1.5g", GIB * 3 // 2), ("2TiB", 2048 * GIB), ("5M", 5 * MIB)],
)
def test_targets(text: str, size: int) -> None:
    assert parse_target(text).size == size


@pytest.mark.parametrize(
    "argv",
    [
        ("--need", ""),
        ("--need", "0G"),
        ("--need=-5G",),
        ("--need", "30"),
        ("--need", "30GB"),
        ("--need", "lots"),
        ("--need", "nanG"),
        ("--need", "\u0663G"),
        ("--need",),
        ("--need", "30G", "--where"),
        ("--need", "30G", "--only", "temp-files"),
        ("--need", "30G", "-n"),
        ("--where", "--yes"),
        ("--where", "--only", "temp-files"),
    ],
)
def test_bad_combinations(argv: tuple[str, ...]) -> None:
    with pytest.raises(SystemExit) as caught:
        parse_args(argv)
    assert caught.value.code == EXIT_REFUSED


@pytest.mark.parametrize(
    ("argv", "words"),
    [
        (["--need", "30G", "--yes", "--json"], "--yes --json --need 30G"),
        (["--where", "-v"], "-v --where"),
    ],
)
def test_ssh_forwards_them(world: World, argv: list[str], words: str) -> None:
    command = ssh_command(parse_args(["apollo", *argv]), world.host, True)
    assert command[1] == "-T"
    assert command[-1] == f"~/bin/reclaim {words} --scan-seconds 60"


def test_ssh_returns_exit_code_three(
    world: World, monkeypatch: pytest.MonkeyPatch
) -> None:
    class Done:
        returncode = EXIT_SHORT

    monkeypatch.setattr(main_module.subprocess, "run", lambda argv, check: Done())
    monkeypatch.setattr(main_module, "real_host", lambda: world.host)
    assert main_module.main(["athena", "--need", "30G"]) == EXIT_SHORT


def test_nothing_faked_but_the_machine(world: World) -> None:
    old = _safe(world)
    screen = Screen(interactive=False)
    assert _run(world, screen, "--need", "1M") == EXIT_OK
    assert not old.exists()
    screen = Screen(interactive=False)
    assert _run(world, screen, "--need", "900000T") == EXIT_SHORT
    assert "WHAT HOLDS THE SPACE" in screen.out and "~/.local" in screen.out


def test_a_crowded_disk_points_to_the_report(world: World, disk: Disk) -> None:
    disk.free = 19
    screen = Screen(interactive=False)
    assert _run(world, screen) == EXIT_OK
    assert "To see what holds the space: reclaim --where" in screen.out
