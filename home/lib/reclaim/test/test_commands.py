"""Package tools, privileged commands and slow cleaners, all faked."""

from __future__ import annotations

import json
import os
import time
from pathlib import Path

import pytest

from reclaim import commands
from reclaim.model import MIB, Action, Host, Result, Stopped
from reclaim.test.conftest import World, ok, reasons, scan

RULE = commands.PACKAGE_CACHES


def _pip(world: World, folder: str = "") -> Path:
    world.program("pip3")
    cache = world.file(".cache/pip/http/x", size=100_000).parent.parent
    world.replies["pip3"] = lambda argv: ok(f"{folder or cache}\n")
    return cache


def test_pip_is_asked_where_its_cache_is(world: World) -> None:
    _pip(world)
    report = scan(world, RULE)
    action = report.rows[0].actions[0]
    assert action.argv == (str(world.bin / "pip3"), "cache", "purge")
    assert action.size and action.size >= 100_000


def test_unexpected_cache_folder_is_kept(world: World) -> None:
    _pip(world, folder=str(world.home))
    report = scan(world, RULE)
    assert report.rows == []
    assert reasons(report)["pip3 cache"] == "pip3 uses a different cache folder"


def test_redirected_cache_folder_is_kept(world: World) -> None:
    cache = _pip(world)
    cache.rename(world.home / "elsewhere")
    cache.symlink_to(world.home / "elsewhere")
    report = scan(world, RULE)
    assert reasons(report)["pip3 cache"] == "a link, not a real file or folder"


def test_busy_tool_is_kept_at_scan_and_at_apply(world: World) -> None:
    _pip(world)
    action = scan(world, RULE).rows[0].actions[0]
    world.program_names = ["pip3.12"]
    assert reasons(scan(world, RULE))["pip3 cache"] == "pip3 is running"
    done = commands.run_tool(world.session(), action)
    assert (done.ok, done.note) == (True, "kept: pip3 is running")
    assert not any("purge" in call for call in world.calls)


def test_tool_result_counts_what_went_away(world: World) -> None:
    cache = _pip(world)
    session = world.session()
    action = scan(world, RULE).rows[0].actions[0]

    def reply(argv: list[str]) -> Result:
        if "purge" in argv:
            (cache / "http/x").unlink()
        return ok(f"{cache}\n")

    world.replies["pip3"] = reply
    done = commands.run_tool(session, action)
    assert done.note == "cleaned" and done.freed >= 100_000


def test_tool_failure_is_reported(world: World) -> None:
    session = world.session()
    world.replies["x"] = lambda argv: Result(3, "", "first\nlast line\n")
    done = commands.run_tool(session, Action("x", ("/bin/x",)))
    assert (done.ok, done.note) == (False, "last line")


def test_mac_adds_uv_npm_and_homebrew_downloads(world: World) -> None:
    world.host.system = "darwin"
    world.mounts = "/dev/disk3s5 on / (apfs, local)\n"
    for name in ("uv", "npm", "brew"):
        world.program(name)
    world.file(".cache/uv/x")
    world.file(".npm/_cacache/x")
    world.file("Library/Caches/Homebrew/downloads/a.tar.gz")
    world.file("Library/Caches/Homebrew/api/keep.json")
    (world.home / "Library/Caches/Homebrew/link").symlink_to("downloads/a.tar.gz")
    world.replies["uv"] = lambda argv: ok(str(world.home / ".cache/uv"))
    world.replies["npm"] = lambda argv: ok(str(world.home / ".npm"))
    world.replies["brew"] = lambda argv: ok(str(world.home / "Library/Caches/Homebrew"))
    row = scan(world, RULE).rows[0]
    commands_offered = [action.argv[1:] for action in row.actions]
    assert commands_offered == [("cache", "clean", "--force"), ("cache", "prune")]
    assert [Path(item.paths[0]).name for item in row.items] == ["a.tar.gz"]
    assert row.summary == "npm, uv, Homebrew downloads"


# ---- privileged ----

_SNAPS = """Name  Version  Rev  Tracking  Publisher  Notes
core22  1  100  latest/stable  canonical  base,disabled
core22  2  200  latest/stable  canonical  base
bad;rm  2  200  latest/stable  canonical  disabled
"""


def test_only_disabled_snaps_with_plain_names(world: World) -> None:
    world.program("snap")
    world.replies["snap"] = lambda argv: ok(_SNAPS)
    actions = scan(world, "old-snaps").rows[0].actions
    assert [action.argv[1:] for action in actions] == [
        ("snap", "remove", "core22", "--revision=100")
    ]
    check = actions[0].check
    assert check and check(world.session()) == ""
    world.replies["snap"] = lambda argv: ok(_SNAPS.replace(",disabled", ""))
    assert check(world.session()) == "that revision is no longer disabled"


def test_apt_threshold(world: World, monkeypatch: pytest.MonkeyPatch) -> None:
    world.program("apt-get")
    package = world.file(world.top / "apt/x.deb", size=100_000)
    size = os.lstat(package).st_blocks * 512
    monkeypatch.setattr(commands, "_APT_LIMIT", size)
    assert scan(world, "apt-cache").rows == []
    monkeypatch.setattr(commands, "_APT_LIMIT", size - 1)
    assert scan(world, "apt-cache").rows[0].actions[0].argv[1:] == ("apt-get", "clean")


def test_journal_threshold(world: World) -> None:
    world.program("journalctl")
    text = "Archived and active journals take up {} in the file system.\n"
    world.replies["journalctl"] = lambda argv: ok(text.format("400.0M"))
    assert scan(world, "system-journal").rows == []
    world.replies["journalctl"] = lambda argv: ok(text.format("1.5G"))
    action = scan(world, "system-journal").rows[0].actions[0]
    assert action.argv[1:] == ("journalctl", "--vacuum-size=300M")
    assert action.size == (1536 - 300) * MIB


@pytest.mark.parametrize("marker", ["", "SASE_AGENT", "LC_SASE_AGENT", "CLAUDECODE"])
def test_only_a_person_at_a_terminal_may_use_privileges(
    world: World, marker: str
) -> None:
    if marker:
        world.host.environ[marker] = "1"
    allowed = commands.sudo_allowed(world.host, terminal=True, yes=False)
    assert allowed is (marker == "")
    assert not commands.sudo_allowed(world.host, terminal=False, yes=False)
    assert not commands.sudo_allowed(world.host, terminal=True, yes=True)


# ---- slow cleaners ----


def _sweeper(world: World) -> Path:
    name = "testbox-disk-sweep"
    return world.file(f".local/libexec/{name}/{name}")


def test_sweeper_arguments(world: World) -> None:
    script = str(_sweeper(world))
    world.program("python3")
    argv = scan(world, "disk-sweeper").rows[0].actions[0].argv
    assert argv[1:] == ("-I", script, "--pressure", "--apply", "--json")
    world.mounts += "2 1 0:2 / /tmp rw shared:2 - tmpfs tmpfs rw\n"
    argv = scan(world, "disk-sweeper").rows[0].actions[0].argv
    assert argv[-2:] == ("--tmp-root", "/var/tmp")


def test_mac_sweeper_leaves_home_tmp_alone(world: World) -> None:
    script = str(_sweeper(world))
    world.host.system = "darwin"
    world.mounts = "/dev/disk3s5 on / (apfs, local)\n"
    argv = scan(world, "disk-sweeper").rows[0].actions[0].argv
    projects = str(world.home / "projects")
    assert argv[0] == "/usr/bin/python3"
    assert argv[2:] == (
        script,
        "--pressure",
        "--apply",
        "--json",
        "--root",
        projects,
    )


def test_sweeper_summary_names_the_last_run(world: World) -> None:
    assert commands.sweeper_summary(world.host) == "about 4 min"
    state = ".local/state/testbox-disk-sweep/status.json"
    world.text(state, json.dumps({"finished_at": world.now - 7200}))
    assert commands.sweeper_summary(world.host) == "about 4 min, last ran 2 hours ago"


def _clean(world: World, rule: str, script: str) -> commands.ActionResult:
    action = Action("x", ("/bin/sh", "-c", script))
    # Output files are named after the second they were made in.
    world.now += 1
    return commands.run_cleaner(world.host, rule, action, lambda age: None, 0.02)


def test_sweeper_results(world: World) -> None:
    done = _clean(world, "disk-sweeper", "echo '{\"freed_bytes\": 2097152}'")
    assert (done.ok, done.note, done.freed) == (True, "deleted 2 MiB", 2097152)
    done = _clean(world, "disk-sweeper", "echo 'testbox: already_running'")
    assert (done.ok, done.freed) == (True, 0)
    failed = 'echo \'{"freed_bytes": 5, "failed": 2}\'; exit 1'
    done = _clean(world, "disk-sweeper", failed)
    assert (done.ok, done.note) == (False, "2 deletions failed")
    done = _clean(world, "disk-sweeper", "echo oops")
    assert not done.ok and "without a readable report" in done.note


def test_partial_reap_failure_is_a_failure(world: World) -> None:
    report = {
        "failed": 1,
        "reclaimed_bytes": 3 * MIB,
        "steps": [
            {"owner": "runs", "reclaimed_bytes": 3 * MIB},
            {"owner": "logs", "failed": 1, "owner_error": "locked"},
        ],
    }
    done = _clean(world, "sase-cleanup", f"echo '{json.dumps(report)}'")
    assert not done.ok
    assert done.freed == 3 * MIB
    assert done.details[:2] == ["runs: 3 MiB", "logs: locked"]


def test_stopping_the_wait_leaves_the_cleaner_running(world: World) -> None:
    done_file = world.home / "done"

    def stop(age: float) -> None:
        raise Stopped

    script = f"/bin/sleep 0.3; echo finished > '{done_file}'"
    action = Action("x", ("/bin/sh", "-c", script))
    result = commands.run_cleaner(world.host, "disk-sweeper", action, stop, 0.02)
    assert result.stopped and not result.ok
    assert "still running on its own" in result.note
    for _ in range(100):
        if done_file.exists():
            return
        time.sleep(0.03)
    raise AssertionError("the cleaner was killed")


def test_cleaner_that_cannot_start(world: World) -> None:
    action = Action("x", (str(world.home / "missing"),))
    done = commands.run_cleaner(world.host, "disk-sweeper", action, lambda age: None)
    assert not done.ok and "could not start" in done.note


# ---- things that are only mentioned ----


def test_stale_workspaces_and_large_tmp(
    world: World, monkeypatch: pytest.MonkeyPatch
) -> None:
    world.checkout(1, stale=True)
    listing = world.replies["sase"]

    def reply(argv: list[str]) -> Result:
        if argv[1:3] == ["workspace", "cleanup"]:
            assert argv[-1] == "-n"
            return ok("would remove #1: /spaces/app_1\n")
        return listing(argv)

    world.replies["sase"] = reply
    monkeypatch.setattr(commands.find_large_tmp, "__defaults__", (50_000,))
    world.file("tmp/old_tmp/big", size=100_000)
    world.file("tmp/small", size=10)
    report = scan(world, named=False)
    kept = {entry.label: entry for entry in report.kept if entry.notable}
    assert set(kept) == {"1 stale app workspace", "~/tmp/old_tmp"}
    assert kept["1 stale app workspace"].reason == (
        "review, then: sase workspace cleanup -p app -s"
    )
    assert (kept["~/tmp/old_tmp"].size or 0) >= 100_000


def test_program_lookup_uses_the_hosts_path(world: World) -> None:
    host: Host = world.host
    assert commands.find_program(host, "sase") == str(world.bin / "sase")
    assert commands.find_program(host, "missing-tool") == ""
