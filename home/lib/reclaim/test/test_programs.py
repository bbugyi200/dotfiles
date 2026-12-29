"""Reading running programs from a fake /proc and from fake lsof and ps."""

from __future__ import annotations

import os
from pathlib import Path

import pytest

from reclaim.model import Result, SafetyScanError
from reclaim.programs import node_bins, scan_programs
from reclaim.test.conftest import World, ok


def _process(world: World, number: int, **fields: str) -> Path:
    base = world.top / "proc" / str(number)
    (base / "fd").mkdir(parents=True)
    for name in ("cwd", "exe", "root"):
        os.symlink(fields.get(name, "/"), base / name)
    for name in ("cmdline", "environ", "maps"):
        (base / name).write_text(fields.get(name, ""))
    if "fd" in fields:
        os.symlink(fields["fd"], base / "fd" / "3")
    world.host.proc_root = str(world.top / "proc")
    return base


def test_linux_collects_every_kind_of_use(world: World) -> None:
    _process(
        world,
        10,
        cwd="/work/dir",
        exe="/opt/tool/bin/tool (deleted)",
        fd="/data/open.db",
        cmdline="tool\0--cache=/arg/one\0relative/file\0-x\0",
        environ="CACHE=/env/one:/env/two\0SECRET=hunter2\0",
        maps="0-1 r-xp 0 08:01 5 /lib/mapped file.so\n0-1 rw-p 0 00:00 0\n",
    )
    programs = scan_programs(world.host)
    for path in (
        "/work/dir",
        "/work",
        "/opt/tool/bin/tool",
        "/data/open.db",
        "/arg/one",
        "/work/dir/relative/file",
        "/env/one",
        "/env/two",
        "/lib/mapped file.so",
    ):
        assert programs.uses(path), path
    assert not programs.uses("/arg/one/deeper")
    assert not programs.uses("/other")
    assert programs.running("tool")
    assert not programs.running("too")
    assert "hunter2" not in repr(programs)


def test_paths_with_spaces_are_found_inside_longer_text(world: World) -> None:
    _process(world, 10, cmdline="sh\0-c\0cat '/my files/a b/c' > /dev/null\0")
    programs = scan_programs(world.host)
    assert programs.uses("/my files/a b")
    assert not programs.uses("/my files/other")


def test_restricted_process_keeps_its_readable_fields(world: World) -> None:
    base = _process(world, 10, cwd="/work", environ="X=/env/one\0")
    (base / "environ").chmod(0)
    if os.access(base / "environ", os.R_OK):
        pytest.skip("running as root")
    programs = scan_programs(world.host)
    assert programs.restricted == 1
    assert programs.uses("/work")


def test_process_that_exits_during_the_scan_is_fine(world: World) -> None:
    _process(world, 10, cwd="/work")
    gone = _process(world, 11)
    (gone / "exe").unlink()
    assert scan_programs(world.host).uses("/work")


def test_failed_or_empty_scans_stop_everything(world: World) -> None:
    world.host.proc_root = str(world.top / "missing")
    with pytest.raises(SafetyScanError):
        scan_programs(world.host)
    (world.top / "missing").mkdir()
    with pytest.raises(SafetyScanError, match="empty"):
        scan_programs(world.host)


def test_commands_on_path_protect_what_they_link_to(world: World) -> None:
    _process(world, 10)
    tool = world.file(".local/share/tool/bin/run")
    (world.home / "bin").mkdir()
    (world.home / "bin/run").symlink_to(tool)
    programs = scan_programs(world.host)
    assert programs.uses(str(world.home / ".local/share/tool"))


def _mac(world: World, lsof: Result, ps: Result) -> None:
    world.host.system = "darwin"
    world.replies["lsof"] = lambda argv: lsof
    world.replies["ps"] = lambda argv: ps


def test_mac_reads_lsof_and_ps(world: World) -> None:
    lsof = (
        "p10\nfcwd\nn/private/tmp/work\nftxt\nn/Applications/A.app/A\n"
        f"p{os.getpid()}\nfcwd\nn/mine\nf4\nn/scanned/folder\n"
    )
    ps = "10 501 /usr/bin/node /private/var/x/tool.js KEY=/tmp/env dir\n"
    _mac(world, ok(lsof), ok(ps))
    programs = scan_programs(world.host)
    assert programs.seen == 1
    for path in ("/private/tmp/work", "/private/var/x", "/private/tmp/env", "/mine"):
        assert programs.uses(path), path
    # Our own open folders are the ones being scanned.
    assert not programs.uses("/scanned/folder")
    assert programs.running("node") and programs.running(r"tool\.js")
    assert programs.uses("/private/tmp/env dir")


@pytest.mark.parametrize("broken", ["lsof", "ps"])
def test_mac_needs_both_tools(world: World, broken: str) -> None:
    good, bad = ok("p10\nfcwd\nn/x\n"), Result(1, "", "no")
    _mac(world, bad if broken == "lsof" else good, bad if broken == "ps" else good)
    with pytest.raises(SafetyScanError, match=broken):
        scan_programs(world.host)


def test_newest_node_comes_first(world: World) -> None:
    for version in ("v9.1.0", "v22.3.0", "v18.0.0"):
        (world.home / ".config/nvm/versions/node" / version / "bin").mkdir(parents=True)
    found = [path.split("/")[-2] for path in node_bins(world.host)]
    assert found == ["v22.3.0", "v18.0.0", "v9.1.0"]
