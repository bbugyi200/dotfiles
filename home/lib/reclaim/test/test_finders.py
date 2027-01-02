"""The oldest item each quick rule keeps, the youngest it deletes, and oddities."""

from __future__ import annotations

import json
import os
import plistlib
import time
from pathlib import Path

import pytest

from reclaim.model import DAY, Result
from reclaim.test.conftest import World, names, ok, reasons, scan

# ---- npx installs ----


def _npx(world: World, name: str, read: float, changed: float = 95 * DAY) -> Path:
    base = f".npm/_npx/{name}"
    package = world.text(f"{base}/package.json", '{"dependencies": {"x": "1"}}')
    module = world.file(f"{base}/node_modules/x/index.js")
    for path in (package, module):
        world.age(path, changed, read=read)
    return world.home / base


def test_npx_boundary_and_newest_stays(world: World) -> None:
    _npx(world, "a" * 16, read=30 * DAY - 60)
    _npx(world, "b" * 16, read=30 * DAY)
    _npx(world, "c" * 16, read=60 * DAY)
    report = scan(world, "npx-installs")
    assert names(report, "npx-installs") == ["b" * 16, "c" * 16]
    assert reasons(report)["a" * 16] == "used 29 days ago"


def test_npx_keeps_the_newest_when_all_are_old(world: World) -> None:
    _npx(world, "a" * 16, read=50 * DAY)
    _npx(world, "b" * 16, read=40 * DAY)
    report = scan(world, "npx-installs")
    assert names(report, "npx-installs") == ["a" * 16]
    assert reasons(report)["b" * 16] == "the most recently used install"


def test_npx_keeps_what_is_not_an_install(world: World) -> None:
    _npx(world, "a" * 16, read=DAY)
    world.file(".npm/_npx/notes/file")
    odd = _npx(world, "b" * 16, read=60 * DAY)
    world.file(odd / "my-script.js")
    broken = _npx(world, "c" * 16, read=60 * DAY)
    world.text(broken / "package.json", "{")
    report = scan(world, "npx-installs")
    assert names(report, "npx-installs") == []
    found = reasons(report)
    assert found["notes"] == "not an npx install"
    assert found["b" * 16] == "not a complete npx install"
    assert found["c" * 16] == "its package.json cannot be read"


def test_scanning_does_not_count_as_use(world: World) -> None:
    _npx(world, "a" * 16, read=DAY)
    old = _npx(world, "b" * 16, read=60 * DAY)
    revisions = old / "node_modules/puppeteer-core/lib/puppeteer/revisions.js"
    world.text(revisions, "chrome: '1.2.3.4'")
    world.file(".cache/puppeteer/chrome/linux-9.9.9.9/chrome")
    for _ in range(2):
        report = scan(world, "npx-installs", "browsers-models")
        assert names(report, "npx-installs") == ["b" * 16]


# ---- old versions ----


def _claude(world: World, *versions: str, current: str) -> Path:
    folder = world.home / ".local/share/claude/versions"
    for version in versions:
        world.file(folder / version, age=0)
    link = world.home / ".local/bin/claude"
    link.parent.mkdir(parents=True, exist_ok=True)
    link.symlink_to(folder / current)
    return folder


def test_only_older_claude_versions_go(world: World) -> None:
    _claude(world, "2.1.9", "2.1.10", "2.1.11", "2.1.10.0", "beta", current="2.1.10")
    report = scan(world, "old-versions")
    assert names(report, "old-versions") == ["2.1.9"]
    assert report.rows[0].title == "Old Claude Code versions"
    found = reasons(report)
    assert found["2.1.10"] == "the current version"
    assert found["2.1.10.0"] == "not older than the current version"
    assert found["2.1.11"] == "not older than the current version"
    assert found["beta"] == "not a version that can be compared"


def test_unclear_launcher_keeps_every_version(world: World) -> None:
    folder = _claude(world, "2.1.9", "2.1.10", current="2.1.10")
    link = world.home / ".local/bin/claude"
    link.unlink()
    assert names(scan(world, "old-versions"), "old-versions") == []
    link.symlink_to(world.file("opt/claude"))
    assert names(scan(world, "old-versions"), "old-versions") == []
    link.unlink()
    link.symlink_to(folder / "2.1.99")
    assert names(scan(world, "old-versions"), "old-versions") == []


def test_running_old_version_stays(world: World) -> None:
    folder = _claude(world, "2.1.9", "2.1.10", current="2.1.10")
    world.used_paths = [str(folder / "2.1.9")]
    report = scan(world, "old-versions")
    assert names(report, "old-versions") == []
    assert "in use by a running program" in reasons(report).values()


def test_grok_versions_need_agreeing_links(world: World) -> None:
    folder = world.home / ".grok/downloads"
    for name in ("grok-1.0.9-linux-x86_64", "grok-1.0.10-linux-x86_64", "grok-linux"):
        world.file(folder / name)
    (world.home / ".grok/bin").mkdir()
    link = world.home / ".grok/bin/grok"
    link.symlink_to(folder / "grok-1.0.10-linux-x86_64")
    assert names(scan(world, "old-versions"), "old-versions") == [
        "grok-1.0.9-linux-x86_64"
    ]
    (world.home / ".grok/bin/agent").symlink_to(folder / "grok-1.0.9-linux-x86_64")
    assert names(scan(world, "old-versions"), "old-versions") == []


def test_codex_protects_the_chosen_update_too(world: World) -> None:
    base = world.home / ".codex/packages/daemon"
    for version in ("0.1.0", "0.2.0", "0.3.0"):
        world.file(base / f"releases/{version}-mac/bin")
    (base / "current").symlink_to(base / "releases/0.3.0-mac")
    chosen = world.text(base / "auto-update-version", "0.2.0-mac\n")
    assert names(scan(world, "old-versions"), "old-versions") == ["0.1.0-mac"]
    chosen.write_text("")
    assert names(scan(world, "old-versions"), "old-versions") == []
    chosen.unlink()
    assert names(scan(world, "old-versions"), "old-versions") == [
        "0.1.0-mac",
        "0.2.0-mac",
    ]


# ---- Bob test vaults ----


def _vault(world: World, digit: str, vault: str, age: float = 2 * DAY) -> Path:
    record = json.dumps({"vault_identity": vault})
    folder = f".cache/bob-cli/vault-cache/{digit * 64}"
    world.text(f"{folder}/a.json", record, age)
    world.text(f"{folder}/b.json", record, age)
    # The folder's own mtime counts too, and it is always 100 days old here.
    return world.home / folder


def test_vault_boundary_and_missing_vault(world: World) -> None:
    gone = "/tmp/reclaim-no-such-folder/vault"
    _vault(world, "a", gone, age=DAY)
    _vault(world, "b", gone, age=DAY - 60)
    # A fixed path: CI keeps the fake home below /tmp, which is test scratch.
    _vault(world, "c", "/srv/reclaim-no-such-folder/vault")
    _vault(world, "d", "/tmp")
    report = scan(world, "bob-test-vaults")
    assert names(report, "bob-test-vaults") == ["a" * 64]
    found = reasons(report)
    assert found["b" * 64] == "changed 23 hours ago"
    assert found["c" * 64] == "its vault is not in known test scratch"
    assert found["d" * 64] == "its vault is not in known test scratch"


def test_vault_that_still_exists_stays(world: World, tmp_path: Path) -> None:
    scratch = world.home / ".cache/sase/tmp/agent-tmp/run/vault"
    _vault(world, "a", str(scratch))
    assert names(scan(world, "bob-test-vaults"), "bob-test-vaults") == ["a" * 64]
    scratch.mkdir(parents=True)
    report = scan(world, "bob-test-vaults")
    assert reasons(report)["a" * 64] == "its vault still exists"


def test_malformed_vault_entries_stay(world: World) -> None:
    gone = "/tmp/reclaim-no-such-folder/vault"
    two = _vault(world, "a", gone)
    world.text(two / "b.json", json.dumps({"vault_identity": gone + "2"}), 2 * DAY)
    bad = _vault(world, "b", gone)
    world.text(bad / "b.json", "{", 2 * DAY)
    odd = _vault(world, "c", gone)
    world.text(odd / "notes.txt", "hi", 2 * DAY)
    _vault(world, "d", "/tmp/reclaim-no-such-folder/../vault")
    world.file(".cache/bob-cli/vault-cache/readme/x")
    report = scan(world, "bob-test-vaults")
    assert names(report, "bob-test-vaults") == []
    found = reasons(report)
    assert found["a" * 64] == "does not name exactly one vault"
    assert found["b" * 64] == "a cache record cannot be read"
    assert found["c" * 64] == "holds a file that is not a cache record"
    assert found["d" * 64] == "its vault path is unusual"
    assert found["readme"] == "not a cache entry"


# ---- Bob plugin backups ----


def _backup(world: World, age: float, suffix: str = "") -> str:
    name = time.strftime("%Y%m%d-%H%M%S", time.localtime(world.now - age)) + suffix
    world.file(f".local/state/bob-cli/plugin-backups/{name}/main.js", age)
    return name


def test_plugin_backups_keep_the_newest_twenty(world: World) -> None:
    for number in range(19):
        _backup(world, 30 * DAY + number * 60)
    twentieth = _backup(world, 40 * DAY)
    second = _backup(world, 41 * DAY, "-1")
    first = _backup(world, 41 * DAY)
    report = scan(world, "bob-plugin-backups")
    assert names(report, "bob-plugin-backups") == sorted([first, second])
    assert reasons(report)[twentieth] == "one of the newest 20"


def test_plugin_backup_age_boundary(world: World) -> None:
    for number in range(20):
        _backup(world, number * 60)
    old = _backup(world, 14 * DAY)
    young = _backup(world, 14 * DAY - 60)
    world.file(".local/state/bob-cli/plugin-backups/mine/main.js")
    report = scan(world, "bob-plugin-backups")
    assert names(report, "bob-plugin-backups") == [old]
    assert reasons(report)[young] == "newer than 14 days"
    assert reasons(report)["mine"] == "not named like a backup"


# ---- temporary files ----


def test_temp_files_need_a_known_name_and_a_quiet_day(world: World) -> None:
    for name, age in {
        "pytest-of-me/x": DAY,
        "npm-12-ab/x": DAY - 60,
        "sase-0123abcd/pytest-1/x": 2 * DAY,
        "sase-0123abce/notes/x": 2 * DAY,
        "my-notes/x": 50 * DAY,
        "tmux-1000/x": 50 * DAY,
        "claude-1/x": 50 * DAY,
        "ssh-abc/x": 50 * DAY,
        "supervisor/x": 50 * DAY,
    }.items():
        world.file(world.temp / name, age)
    report = scan(world, "temp-files")
    assert names(report, "temp-files") == ["pytest-of-me", "sase-0123abcd"]
    found = reasons(report)
    assert found["npm-12-ab"] == "changed 23 hours ago"
    assert found["my-notes"] == "not a recognized test or build leftover"
    assert found["sase-0123abce"] == "not a recognized test or build leftover"
    for name in ("tmux-1000", "claude-1", "ssh-abc", "supervisor"):
        assert found[name] == "belongs to a running service"


def test_memory_backed_tmp_is_skipped(
    world: World, monkeypatch: pytest.MonkeyPatch
) -> None:
    world.file(world.temp / "pytest-of-me/x")
    world.mounts += f"2 1 0:2 / {world.temp} rw shared:2 - tmpfs tmpfs rw\n"
    real = os.lstat

    def lstat(path: str) -> os.stat_result:
        info = real(path)
        if str(path) != str(world.temp):
            return info
        fields = list(info)
        fields[2] += 1
        return os.stat_result(fields)

    monkeypatch.setattr(os, "lstat", lstat)
    report = scan(world, "temp-files")
    assert names(report, "temp-files") == []
    assert reasons(report)["tmp"] == "in memory, not on disk"


# ---- crash reports ----


def test_crash_reports(world: World) -> None:
    crash = world.top / "crash"
    world.file(crash / "_usr_bin_x.1000.crash", 7 * DAY)
    world.file(crash / "new.ips", 7 * DAY - 60)
    world.file(crash / "readme.txt")
    world.file(crash / "Retired/x.ips")
    report = scan(world, "crash-reports")
    assert names(report, "crash-reports") == ["_usr_bin_x.1000.crash"]
    assert reasons(report)["readme.txt"] == "not a crash report"
    assert reasons(report)["Retired"] == "not a crash report"


# ---- browsers and models ----


def test_browser_pins_and_age(world: World) -> None:
    cache = world.home / ".cache"
    package = world.home / "tool/node_modules/playwright-core"
    browsers = [
        {
            "name": "chromium-headless-shell",
            "revision": "10",
            "revisionOverrides": {"mac12": "9"},
        }
    ]
    world.text(package / "browsers.json", json.dumps({"browsers": browsers}))
    world.text(cache / "ms-playwright/.links/abc", str(package))
    for name in (
        "chromium_headless_shell-10",
        "chromium_headless_shell-9",
        "chromium_headless_shell-8",
    ):
        world.file(cache / "ms-playwright" / name / "chrome", 30 * DAY)
    revisions = "app/node_modules/puppeteer-core/lib/cjs/puppeteer/revisions.js"
    world.text(world.home / "projects" / revisions, "chrome: '5.0.0.1'")
    world.file(cache / "puppeteer/chrome/linux-5.0.0.1/chrome")
    world.file(cache / "puppeteer/chrome/linux-4.0.0.1/chrome")
    world.file(cache / "huggingface/hub/model", 30 * DAY - 60)
    world.file(cache / "huggingface/token")
    report = scan(world, "browsers-models")
    assert names(report, "browsers-models") == [
        "chromium_headless_shell-8",
        "linux-4.0.0.1",
    ]
    assert reasons(report)["huggingface"] == "changed 29 days ago"


def test_mac_workspace_tool_keeps_its_browser(world: World) -> None:
    world.host.system = "darwin"
    world.mounts = "/dev/disk3s5 on /System/Volumes/Data (apfs, local, strictatime)\n"
    checkout = world.home / "Library/Application Support/sase/workspaces/me/app/app_7"
    revisions = checkout / "node_modules/puppeteer-core/lib/cjs/puppeteer/revisions.js"
    world.text(revisions, "chrome: '5.0.0.1'")
    world.file(".cache/puppeteer/chrome/mac-5.0.0.1/chrome")
    world.file(".cache/puppeteer/chrome/mac-4.0.0.1/chrome")
    report = scan(world, "browsers-models")
    assert names(report, "browsers-models") == ["mac-4.0.0.1"]
    assert (
        reasons(report)["chrome mac-5.0.0.1"] == "an installed tool needs this version"
    )


def test_unreadable_pins_keep_every_browser(world: World) -> None:
    cache = world.home / ".cache/ms-playwright"
    world.text(world.home / "tool/browsers.json", "{")
    world.text(cache / ".links/abc", str(world.home / "tool"))
    world.file(cache / "firefox-1/firefox")
    report = scan(world, "browsers-models")
    assert names(report, "browsers-models") == []
    assert "cannot tell which browser versions tools need" in reasons(report).values()


# ---- other caches ----


def test_other_caches_use_an_allowlist(world: World) -> None:
    world.file(".cache/google-chrome/Default/Cache/x", 30 * DAY)
    world.file(".cache/google-chrome/Default/Cookies")
    world.file(".cache/yarn/v6/x", 30 * DAY - 60)
    world.file(".cache/unknown-app/x")
    report = scan(world, "other-caches")
    assert names(report, "other-caches") == ["Cache"]
    assert reasons(report)["v6"] == "changed 29 days ago"


# ---- trash and installers ----


def test_trash_and_installers(world: World) -> None:
    trash = world.home / ".local/share/Trash"
    world.file(trash / "files/old", 30 * DAY)
    world.file(trash / "info/old.trashinfo", 30 * DAY)
    world.file(trash / "files/new", 30 * DAY - 60)
    world.file("Downloads/app.DEB")
    world.file("Downloads/thesis.pdf")
    image = world.file("Downloads/disk.iso")
    loop = world.top / "block/loop0/loop/backing_file"
    loop.parent.mkdir(parents=True)
    loop.write_text(f"{image}\n")
    report = scan(world, "trash-installers")
    assert names(report, "trash-installers") == ["app.DEB", "old"]
    assert report.rows[0].summary == "1 in the Trash, 1 installers"
    old = next(item for item in report.rows[0].items if len(item.paths) == 2)
    assert old.paths[1].endswith("info/old.trashinfo")
    assert reasons(report)["disk.iso"] == "a mounted disk image"


def test_mac_images_need_a_clear_answer(world: World) -> None:
    world.host.system = "darwin"
    world.mounts = "/dev/disk3s5 on / (apfs, local)\n"
    image = world.file("Downloads/a.dmg")
    world.file("Downloads/b.dmg")
    world.file(".Trash/.DS_Store")
    world.file(".Trash/old folder/x")
    listing = plistlib.dumps({"images": [{"image-path": str(image)}]}).decode()
    world.replies["hdiutil"] = lambda argv: ok(listing)
    report = scan(world, "trash-installers")
    assert names(report, "trash-installers") == ["b.dmg", "old folder"]
    world.replies["hdiutil"] = lambda argv: Result(1, "", "no")
    report = scan(world, "trash-installers")
    assert names(report, "trash-installers") == []
