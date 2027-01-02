"""The command: arguments, consent, exit codes, SSH and a second run."""

from __future__ import annotations

import fcntl
import json
import os
from pathlib import Path
from typing import Any

import pytest

from reclaim import commands
from reclaim import main as main_module
from reclaim.main import App, parse_args, set_up_path, ssh_command
from reclaim.model import (
    DAY,
    EXIT_FAILED,
    EXIT_OK,
    EXIT_REFUSED,
    MIB,
    Host,
    Result,
    SafetyScanError,
    Stopped,
)
from reclaim.terminal import Terminal
from reclaim.test.conftest import World, ok


class Screen:
    """Records output and plays back answers. No answers left means EOF."""

    def __init__(self, *answers: str, interactive: bool = True) -> None:
        self.out = ""
        self.answers = list(answers)
        self.asked = 0
        self.terminal = Terminal(interactive, self._write, self._ask, lambda text: None)

    def _write(self, text: str) -> None:
        self.out += text

    def _ask(self, prompt: str) -> str | None:
        self.out += prompt
        self.asked += 1
        return self.answers.pop(0) if self.answers else None


def _run(world: World, screen: Screen, *argv: str) -> int:
    app = App(world.host, screen.terminal, parse_args(argv), sleep=lambda age: None)
    return app.run()


def _safe(world: World) -> Path:
    """A 21 MiB Safe row: an old Claude Code version."""
    folder = world.home / ".local/share/claude/versions"
    old = world.file(folder / "1.0.0", size=21 * MIB)
    world.file(folder / "1.0.1")
    link = world.home / ".local/bin/claude"
    link.parent.mkdir(parents=True, exist_ok=True)
    if not link.is_symlink():
        link.symlink_to(folder / "1.0.1")
    return old


def _risky(world: World) -> Path:
    """A 21 MiB Your Call row: a crash report."""
    return world.file(world.top / "crash/a.crash", size=21 * MIB)


def _snap(world: World) -> None:
    world.program("snap")
    line = "core22  1  100  latest/stable  canonical  base,disabled\n"
    world.replies["snap"] = lambda argv: ok(line)
    world.file(world.top / "snaps/core22_100.snap", size=21 * MIB)


def test_enter_deletes_only_the_safe_rows(world: World) -> None:
    old, crash = _safe(world), _risky(world)
    screen = Screen("\n")
    assert _run(world, screen) == EXIT_OK
    assert not old.exists() and crash.exists()
    assert screen.asked == 1
    assert "Deleted an estimated 21 MiB. Free space went from " in screen.out


def test_enter_ignores_hidden_rows(world: World) -> None:
    _safe(world)
    cache = world.home / ".cache/go-build"
    world.program("go")
    world.file(cache / "x")
    world.replies["go"] = lambda argv: ok(str(cache))
    screen = Screen("\n")
    assert _run(world, screen) == EXIT_OK
    assert "1 small row hidden" in screen.out
    assert not any("-cache" in call for call in world.calls)


@pytest.mark.parametrize("answers", [(), ("q\n",), ("what\n",), ("\x1b\n", "9\n")])
def test_no_clear_answer_deletes_nothing(world: World, answers: tuple[str]) -> None:
    old = _safe(world)
    screen = Screen(*answers)
    assert _run(world, screen) == EXIT_OK
    assert old.exists()
    assert "Nothing was deleted." in screen.out


@pytest.mark.parametrize("answer", ["\n", "n\n", "yess\n", ""])
def test_your_call_defaults_to_no(world: World, answer: str) -> None:
    old, crash = _safe(world), _risky(world)
    screen = Screen("1-2\n", *([answer] if answer else []))
    assert _run(world, screen) == EXIT_OK
    assert old.exists() and crash.exists()
    assert "you lose the evidence of old crashes" in screen.out


def test_your_call_needs_one_yes(world: World) -> None:
    old, crash = _safe(world), _risky(world)
    screen = Screen("2\n", "y\n")
    assert _run(world, screen) == EXIT_OK
    assert old.exists() and not crash.exists()
    assert screen.asked == 2


def test_details_then_choose(world: World) -> None:
    old = _safe(world)
    screen = Screen("?1\n", "1\n")
    assert _run(world, screen) == EXIT_OK
    assert "~/.local/share/claude/versions/1.0.0" in screen.out
    assert not old.exists()


@pytest.mark.parametrize("argv", [(), ("-n",), ("--json",), ("-n", "-v")])
def test_previews_never_ask_or_delete(world: World, argv: tuple[str, ...]) -> None:
    old = _safe(world)
    screen = Screen("\n", interactive="-n" in argv)
    assert _run(world, screen, *argv) == EXIT_OK
    assert old.exists() and screen.asked == 0
    assert not os.path.exists(world.host.state_dir)


def test_preview_with_an_interrupted_run_deletes_nothing(
    world: World, monkeypatch: pytest.MonkeyPatch
) -> None:
    _safe(world)

    def stop(path: str) -> list[str]:
        raise Stopped

    with monkeypatch.context() as patch:
        patch.setattr("reclaim.trash._remove", stop)
        assert _run(world, Screen(), "--yes") == EXIT_FAILED
    root = Path(world.host.state_dir) / "trash"
    before = sorted(root.rglob("*"))
    screen = Screen(interactive=False)
    assert _run(world, screen) == EXIT_OK
    assert "finishes an earlier run, 1 older" in screen.out
    assert sorted(root.rglob("*")) == before
    assert _run(world, Screen(), "--yes") == EXIT_OK
    assert list(root.iterdir()) == []


def test_yes_deletes_safe_rows_without_asking(world: World) -> None:
    old, crash = _safe(world), _risky(world)
    _snap(world)
    name = "testbox-disk-sweep"
    world.file(f".local/libexec/{name}/{name}")
    screen = Screen(interactive=False)
    assert _run(world, screen, "--yes") == EXIT_OK
    assert not old.exists() and crash.exists()
    assert "sudo" not in screen.out
    assert not (Path(world.host.state_dir) / "runs").exists()


def test_yes_with_only_consents_to_exactly_that(world: World) -> None:
    old, crash = _safe(world), _risky(world)
    screen = Screen(interactive=False)
    assert _run(world, screen, "--yes", "--only", "crash-reports") == EXIT_OK
    assert old.exists() and not crash.exists()


@pytest.mark.parametrize("interactive", [True, False])
def test_yes_only_prints_privileged_commands(
    world: World, monkeypatch: pytest.MonkeyPatch, interactive: bool
) -> None:
    def refuse(*args: Any) -> None:
        raise AssertionError("a privileged command ran")

    monkeypatch.setattr(commands, "run_sudo", refuse)
    _snap(world)
    screen = Screen(interactive=interactive)
    assert _run(world, screen, "--yes", "--only", "old-snaps") == EXIT_OK
    assert "   sudo snap remove core22 --revision=100\n" in screen.out


def test_agent_shell_only_prints_privileged_commands(
    world: World, monkeypatch: pytest.MonkeyPatch
) -> None:
    ran: list[str] = []

    def record(session: object, action: Any) -> commands.ActionResult:
        ran.append(action.label)
        return commands.ActionResult(True, "done", 1)

    monkeypatch.setattr(commands, "run_sudo", record)
    _snap(world)
    world.host.environ["LC_SASE_AGENT"] = "1"
    screen = Screen("1\n", "y\n")
    assert _run(world, screen) == EXIT_OK
    assert ran == [] and "Run these yourself" in screen.out
    del world.host.environ["LC_SASE_AGENT"]
    assert _run(world, Screen("1\n", "y\n")) == EXIT_OK
    assert ran == ["core22 revision 100"]


def test_json_result(world: World) -> None:
    _safe(world)
    screen = Screen(interactive=False)
    assert _run(world, screen, "--json", "--yes") == EXIT_OK
    data = json.loads(screen.out)
    assert data["rows"][0]["rule"] == "old-versions"
    assert data["result"]["rules"]["old-versions"]["deleted"] == 1
    assert data["result"]["errors"] == []
    screen = Screen(interactive=False)
    assert _run(world, screen, "--json", "--yes") == EXIT_OK
    assert json.loads(screen.out)["result"]["freed_bytes"] == 0


def test_history_shows_up_in_the_next_header(world: World) -> None:
    _safe(world)
    assert _run(world, Screen(), "--yes") == EXIT_OK
    world.now += 2 * DAY
    screen = Screen(interactive=False)
    assert _run(world, screen) == EXIT_OK
    assert "Last run 2 days ago deleted 21 MiB" in screen.out


def test_unwritable_history_only_loses_the_entry(world: World) -> None:
    old = _safe(world)
    history = Path(world.host.state_dir) / "history.jsonl"
    history.mkdir(parents=True)
    assert _run(world, Screen(), "--yes") == EXIT_OK
    assert not old.exists()


def test_second_run_is_refused(world: World, capsys: pytest.CaptureFixture) -> None:
    old = _safe(world)
    handle = os.open(world.home, os.O_RDONLY)
    try:
        fcntl.flock(handle, fcntl.LOCK_EX)
        assert _run(world, Screen(), "--yes") == EXIT_FAILED
    finally:
        os.close(handle)
    assert "already running" in capsys.readouterr().err
    assert old.exists()


def test_failed_safety_scan(world: World, capsys: pytest.CaptureFixture) -> None:
    old = _safe(world)
    world.scan_error = SafetyScanError("lsof could not list open files")
    assert _run(world, Screen(), "--yes") == EXIT_REFUSED
    assert "nothing was deleted, because lsof" in capsys.readouterr().err
    assert old.exists()


def test_safety_scan_that_fails_while_deleting(world: World) -> None:
    old = _safe(world)

    def fail_later() -> None:
        if world.program_scans > 1:
            raise SafetyScanError("lsof could not list open files")

    world.on_scan = fail_later
    screen = Screen(interactive=False)
    assert _run(world, screen, "--yes") == EXIT_FAILED
    assert "stopped early, because lsof" in screen.out
    assert old.exists()


def test_failed_tool_sets_the_exit_code(world: World) -> None:
    world.program("go")
    cache = world.file(".cache/go-build/x", size=21 * MIB).parent

    def reply(argv: list[str]) -> Result:
        return Result(1, "", "disk error") if "clean" in argv else ok(str(cache))

    world.replies["go"] = reply
    screen = Screen(interactive=False)
    assert _run(world, screen, "--yes") == EXIT_FAILED
    assert "Failed: go cache: disk error" in screen.out


def _slow(world: World, script: str) -> None:
    name = "testbox-disk-sweep"
    world.file(f".local/libexec/{name}/{name}")
    python = world.bin / "python3"
    python.write_text(f"#!/bin/sh\n{script}\n")
    python.chmod(0o755)
    world.host.environ["PATH"] += ":/usr/bin:/bin"


def test_slow_row_runs_after_a_yes(world: World) -> None:
    _slow(world, "echo '{\"freed_bytes\": 1048576}'")
    screen = Screen("1\n", "y\n")
    assert _run(world, screen) == EXIT_OK
    assert "Disk sweeper: deleted 1 MiB" in screen.out
    assert "agent transcripts over 30 days old" in " ".join(screen.out.split())


def test_stopping_one_slow_cleaner_starts_no_other(
    world: World, monkeypatch: pytest.MonkeyPatch
) -> None:
    started: list[str] = []

    def stopped(host: Host, rule: str, *rest: Any) -> commands.ActionResult:
        started.append(rule)
        return commands.ActionResult(False, "still running", stopped=True)

    monkeypatch.setattr(commands, "run_cleaner", stopped)
    _slow(world, "exit 1")
    screen = Screen("1-2\n", "y\n")
    assert _run(world, screen) == EXIT_FAILED
    assert started == ["disk-sweeper"]


@pytest.mark.parametrize(
    "argv",
    [
        ("-n", "--yes"),
        ("--ye",),
        ("--only", "nope"),
        ("elsewhere",),
        ("--scan-seconds", "0"),
        ("--scan-seconds", "nan"),
        ("--scan-seconds", "soon"),
    ],
)
def test_bad_arguments(argv: tuple[str, ...]) -> None:
    with pytest.raises(SystemExit) as caught:
        parse_args(argv)
    assert caught.value.code == EXIT_REFUSED


def test_ssh_command(world: World) -> None:
    args = parse_args(["apollo", "-v"])
    command = ssh_command(args, world.host, interactive=True)
    assert command == [
        "ssh",
        "-t",
        "-o",
        "ConnectTimeout=10",
        "apollo",
        "~/bin/reclaim -v --scan-seconds 60",
    ]
    args = parse_args(["hypnos", "--yes", "--only", "muse-chats"])
    world.host.environ["SASE_AGENT"] = "1"
    command = ssh_command(args, world.host, interactive=True)
    assert command[1] == "-T"
    assert command[-1] == (
        "LC_SASE_AGENT=1 ~/bin/reclaim --yes --only muse-chats --scan-seconds 60"
    )


@pytest.mark.parametrize(
    ("code", "expected"), [(0, 0), (1, 1), (2, 2), (127, 2), (255, 2)]
)
def test_ssh_exit_codes(
    world: World, monkeypatch: pytest.MonkeyPatch, code: int, expected: int
) -> None:
    class Done:
        returncode = code

    calls: list[list[str]] = []

    def fake(argv: list[str], check: bool) -> Done:
        calls.append(argv)
        return Done()

    monkeypatch.setattr(main_module.subprocess, "run", fake)
    monkeypatch.setattr(main_module, "real_host", lambda: world.host)
    assert main_module.main(["athena", "-n"]) == expected
    assert calls[0][0] == "ssh"


def test_root_is_refused(monkeypatch: pytest.MonkeyPatch) -> None:
    monkeypatch.setattr(os, "getuid", lambda: 0)
    assert main_module.main(["-n"]) == EXIT_REFUSED


def test_path_keeps_the_agent_guard_first(world: World) -> None:
    guard = world.home / ".local/libexec/sase-agent-guard"
    node = world.home / ".nvm/versions/node/v22.0.0/bin"
    for folder in (guard, node, world.home / "bin"):
        folder.mkdir(parents=True)
    set_up_path(world.host)
    assert str(guard) not in world.host.environ["PATH"]
    parts = world.host.environ["PATH"].split(":")
    assert parts[0] == str(world.bin)
    assert str(node) in parts and str(world.home / "bin") in parts
    world.host.environ["CLAUDECODE"] = "1"
    set_up_path(world.host)
    assert world.host.environ["PATH"].split(":")[0] == str(guard)


def test_real_host_uses_short_hostname_on_darwin(
    monkeypatch: pytest.MonkeyPatch,
) -> None:
    from reclaim import model as model_module

    monkeypatch.setattr(model_module.sys, "platform", "darwin")
    monkeypatch.setattr(model_module.socket, "gethostname", lambda: "hypnos.local")
    host = model_module.real_host()
    assert host.mac is True
    assert host.name == "hypnos"
