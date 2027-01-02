"""Each guard on its own, and the order in which rules claim paths."""

from __future__ import annotations

import os
import socket
import time
from pathlib import Path

import pytest

from reclaim.guards import (
    Limits,
    Session,
    access_times_work,
    drop_conflicts,
    examine,
    measure,
    path_problem,
    read_mounts,
    same_tree,
)
from reclaim.model import DAY, Candidate, Item, Kept, OutOfTime, SafetyScanError
from reclaim.test.conftest import World, git


def _candidate(world: World, path: Path, **extra: object) -> Candidate:
    return Candidate("npx-installs", (str(path),), str(path.parent), **extra)  # type: ignore[arg-type]


def _verdict(
    world: World, path: Path, limits: Limits | None = None, **extra: object
) -> str:
    candidate = _candidate(world, path, **extra)
    result = examine(world.session(), candidate, limits or Limits(DAY))
    return result.reason if isinstance(result, Kept) else ""


def _tree(world: World, age: float = 90 * DAY) -> Path:
    folder = world.home / "caches" / "thing"
    world.file("caches/thing/a/b", age)
    return folder


def test_passes_an_old_plain_tree(world: World) -> None:
    folder = _tree(world)
    result = examine(world.session(), _candidate(world, folder), Limits(DAY))
    assert isinstance(result, Item)
    # Three entries: the folder, a and a/b.
    assert result.facts[0].entries == 3
    assert result.size >= 8192


def test_age_boundary_counts_the_newest_file(world: World) -> None:
    folder = _tree(world, age=DAY)
    assert _verdict(world, folder) == ""
    world.age(folder / "a" / "b", DAY - 1)
    assert _verdict(world, folder) == "changed 23 hours ago"


def test_unused_also_counts_reads(world: World) -> None:
    folder = _tree(world)
    limits = Limits(30 * DAY, unused=True)
    world.age(folder / "a" / "b", 90 * DAY, read=30 * DAY)
    assert _verdict(world, folder, limits) == ""
    world.age(folder / "a" / "b", 90 * DAY, read=30 * DAY - 60)
    assert _verdict(world, folder, limits) == "used 29 days ago"


def test_unused_keeps_everything_without_access_times(world: World) -> None:
    folder = _tree(world)
    world.mounts = "1 1 0:1 / / rw,noatime shared:1 - ext4 /dev/root rw\n"
    reason = _verdict(world, folder, Limits(DAY, unused=True))
    assert reason == "this disk does not record when files were last read"


def test_mac_access_times_need_strictatime(world: World) -> None:
    world.host.system = "darwin"
    line = "/dev/disk3s5 on /System/Volumes/Data (apfs, local, journaled{})\n"
    world.mounts = line.format("")
    assert not access_times_work(world.host, read_mounts(world.host))
    world.mounts = line.format(", strictatime")
    assert access_times_work(world.host, read_mounts(world.host))


def test_future_mtime_falls_back_to_ctime(world: World) -> None:
    folder = _tree(world)
    world.age(folder / "a" / "b", -400 * DAY)
    assert _verdict(world, folder) == ""


def test_future_ctime_is_kept(world: World) -> None:
    folder = _tree(world)
    world.now -= 200 * DAY
    assert _verdict(world, folder) == "holds a file dated in the future"


def test_symlink_target_is_kept(world: World) -> None:
    folder = _tree(world)
    link = folder.parent / "link"
    link.symlink_to(folder)
    assert _verdict(world, link) == "a link, not a real file or folder"


def test_links_inside_are_not_followed(world: World) -> None:
    folder = _tree(world)
    precious = world.file("precious", size=900_000)
    (folder / "link").symlink_to(precious)
    fact = measure(world.session(), str(folder))
    assert fact.problem == ""
    assert fact.size < 100_000


def test_redirected_parent_is_kept(world: World) -> None:
    folder = _tree(world)
    fake = world.home / "redirected"
    fake.symlink_to(folder.parent)
    assert _verdict(world, fake / "thing") == "its folder is redirected by a link"


def test_target_must_be_inside_its_root(world: World) -> None:
    folder = _tree(world)
    session = world.session()
    outside = path_problem(session, str(folder), str(world.home / "other"))
    assert outside == "outside its rule's folder"
    same = path_problem(session, str(folder), str(folder))
    assert same == "outside its rule's folder"
    dots = path_problem(session, f"{folder}/../thing", str(folder.parent))
    assert dots == "unusual path"


@pytest.mark.parametrize(
    "name",
    ["bob/x", "org/x", "tmp/x", ".sase/x", ".cache/sase/x", ".cache", ".claude/x"],
)
def test_protected_folders(world: World, name: str) -> None:
    path = world.home / name
    path.mkdir(parents=True, exist_ok=True)
    (world.home / ".cache" / "sase").mkdir(parents=True, exist_ok=True)
    reason = path_problem(world.session(), str(path), str(world.home))
    assert reason == "a protected folder"


def test_someone_elses_file_is_kept(world: World) -> None:
    folder = _tree(world)
    session = world.session()
    session.host.uid += 1
    fact = measure(session, str(folder))
    assert fact.problem == "holds files that belong to someone else"


def test_mixed_ownership_holds_the_tree(
    world: World, monkeypatch: pytest.MonkeyPatch
) -> None:
    folder = _tree(world)
    foreign = folder / "a" / "b"
    real = os.DirEntry.stat

    class _Entry:
        def __init__(self, entry: os.DirEntry[str]) -> None:
            self.entry, self.name, self.path = entry, entry.name, entry.path

        def stat(self, follow_symlinks: bool = True) -> object:
            info = real(self.entry, follow_symlinks=follow_symlinks)
            if self.path != str(foreign):
                return info
            fields = list(info)
            fields[4] = info.st_uid + 1
            return os.stat_result(fields, {"st_ctime": 0.0, "st_mtime": 0.0})

    scandir = os.scandir

    class _Scan:
        def __init__(self, path: str) -> None:
            self.scan = scandir(path)

        def __enter__(self) -> _Scan:
            return self

        def __exit__(self, *rest: object) -> None:
            self.scan.close()

        def __iter__(self) -> object:
            return (_Entry(entry) for entry in self.scan)

    session = world.session()
    monkeypatch.setattr(os, "scandir", _Scan)
    fact = measure(session, str(folder))
    assert fact.problem == "holds files that belong to someone else"


def test_other_disk_is_kept(world: World) -> None:
    folder = _tree(world)
    session = world.session()
    session.home_dev += 1
    assert measure(session, str(folder)).problem == "on another disk"


def test_nested_mount_is_kept(world: World) -> None:
    folder = _tree(world)
    point = str(folder / "a").replace(" ", "\\040")
    world.mounts += f"2 1 0:2 / {point} rw shared:2 - tmpfs none rw\n"
    assert _verdict(world, folder) == "a disk is mounted inside"


def test_special_files_are_kept(world: World) -> None:
    folder = _tree(world)
    os.mkfifo(folder / "pipe")
    assert _verdict(world, folder) == "holds a socket, pipe or device"
    (folder / "pipe").unlink()
    here = os.getcwd()
    with socket.socket(socket.AF_UNIX) as server:
        os.chdir(folder)
        try:
            server.bind("sock")
        finally:
            os.chdir(here)
        assert _verdict(world, folder) == "holds a socket, pipe or device"


def test_unreadable_folder_is_kept(world: World) -> None:
    folder = _tree(world)
    (folder / "a").chmod(0o000)
    try:
        assert _verdict(world, folder) == "holds a folder that cannot be changed"
    finally:
        (folder / "a").chmod(0o700)


def test_programs_in_use(world: World) -> None:
    folder = _tree(world)
    world.used_paths = [str(folder / "a" / "b")]
    assert _verdict(world, folder) == "in use by a running program"
    world.used_paths = [str(folder.parent / "thing-else")]
    assert _verdict(world, folder) == ""


def test_repositories_inside_are_kept(world: World) -> None:
    folder = _tree(world)
    (folder / "a" / ".git").mkdir()
    assert _verdict(world, folder) == "holds a Git repository"


def test_bare_repository_is_kept(world: World) -> None:
    folder = _tree(world)
    bare = folder / "backup"
    bare.mkdir()
    git(bare, "init", "-q", "--bare", ".")
    assert _verdict(world, folder) == "holds a Git repository"


def test_empty_git_marker_is_not_a_repository(world: World) -> None:
    folder = _tree(world)
    (folder / ".git").write_bytes(b"")
    assert _verdict(world, folder) == ""


def test_rule_check_runs_last(world: World) -> None:
    folder = _tree(world)
    assert _verdict(world, folder, check=lambda session: "no") == "no"


def test_anything_that_changed_after_the_scan_is_kept(world: World) -> None:
    folder = _tree(world)
    session = world.session()
    candidate = _candidate(world, folder)
    first = examine(session, candidate, Limits(DAY))
    assert isinstance(first, Item)
    assert isinstance(examine(session, candidate, Limits(DAY), first), Item)
    # Still old enough by age, but no longer the tree that was shown.
    world.file("caches/thing/a/new")
    again = examine(session, candidate, Limits(DAY), first)
    assert isinstance(again, Kept)
    assert again.reason == "changed since the list was made"


def test_same_tree_notices_a_swapped_file(world: World) -> None:
    folder = _tree(world)
    session = world.session()
    before = measure(session, str(folder))
    os.rename(folder / "a" / "b", folder / "a" / "c")
    assert not same_tree(before, measure(session, str(folder)), moved=True)


def test_hard_links_only_count_once_and_only_when_freed(world: World) -> None:
    folder = _tree(world)
    big = world.file("caches/thing/big", size=400_000)
    alone = measure(world.session(), str(folder)).size
    os.link(big, folder / "twin")
    assert measure(world.session(), str(folder)).size == pytest.approx(alone, abs=8192)
    os.link(big, world.home / "elsewhere")
    assert measure(world.session(), str(folder)).size < alone - 300_000


def _linked(world: World) -> Path:
    """A tree with one old file that has a second link and, like all, a new ctime."""
    folder = _tree(world)
    os.link(folder / "a" / "b", world.home / "elsewhere")
    # Real time, so that ctimes are recent. Age alone is a day for folders too.
    world.now = os.lstat(folder / "a" / "b").st_ctime + 1
    world.age(folder / "a" / "b", DAY)
    return folder


def test_links_age_by_mtime_only_when_asked(world: World) -> None:
    folder = _linked(world)
    path = str(folder / "a" / "b")
    session = world.session()
    assert measure(session, path, DAY).problem.startswith("changed ")
    assert measure(session, path, DAY, links=True).problem == ""
    world.age(Path(path), DAY - 60)
    fact = measure(session, path, DAY, links=True)
    assert fact.problem == "changed 23 hours ago"
    world.age(Path(path), -DAY)
    # A future mtime says nothing, so its ctime counts even with two links.
    assert measure(session, path, DAY, links=True).problem.startswith("changed ")
    world.age(Path(path), DAY)
    (world.home / "elsewhere").unlink()
    assert measure(session, path, DAY, links=True).problem.startswith("changed ")


def test_relinking_elsewhere_does_not_change_the_digest(world: World) -> None:
    folder = _linked(world)
    session = world.session()
    before = measure(session, str(folder), links=True)
    strict = measure(session, str(folder))
    time.sleep(0.05)  # The kernel's clock for ctimes is coarse.
    os.link(world.home / "elsewhere", world.home / "third")
    assert same_tree(before, measure(session, str(folder), links=True))
    assert not same_tree(strict, measure(session, str(folder)))
    # A file with one link, or a future mtime, still counts by ctime.
    (folder / "single").write_text("x")
    before = measure(session, str(folder), links=True)
    time.sleep(0.05)
    os.chmod(folder / "single", 0o600)
    os.chmod(folder / "single", 0o644)
    after = measure(session, str(folder), links=True)
    assert before.digest != after.digest


def test_clones_are_measured_only_where_verified(world: World) -> None:
    folder = _tree(world)
    for name in ("one", "two"):
        (folder / name).mkdir()
        git(folder / name, "init", "-q")
    session = world.session()
    path = str(folder)
    assert measure(session, path, clones=("one", "two")).problem == ""
    assert measure(session, path, clones=("one",)).problem == "holds a Git repository"
    bare = folder / "one" / ".git" / "extra"
    bare.mkdir()
    git(bare, "init", "-q", "--bare", ".")
    both = measure(session, path, clones=("one", "two"))
    assert both.problem == "holds a Git repository"


def test_deadline_stops_a_walk(world: World) -> None:
    folder = _tree(world)
    session = world.session()
    session.deadline = world.ticks
    with pytest.raises(OutOfTime):
        measure(session, str(folder))
    with pytest.raises(OutOfTime):
        session.time_left(5)


def test_unreadable_mount_table_stops_everything(world: World) -> None:
    world.mounts = ""
    with pytest.raises(SafetyScanError):
        Session.start(world.host)


def test_program_list_expires(world: World) -> None:
    session = world.session()
    session.programs()
    assert world.program_scans == 1
    world.ticks += 21
    session.programs()
    assert world.program_scans == 2


def _item(world: World, rule: str, path: Path) -> Item:
    candidate = Candidate(rule, (str(path),), str(path.parent))
    return Item(candidate, (measure(world.session(), str(path)),))


def test_rules_never_overlap(world: World) -> None:
    world.file("caches/one/inner/file")
    world.file("caches/two/file")
    world.file("caches/three/file")
    base = world.home / "caches"
    found = {
        "first": [_item(world, "first", base / "one" / "inner")],
        "second": [
            _item(world, "second", base / "one"),
            _item(world, "second", base / "one" / "inner" / "file"),
            _item(world, "second", base / "two"),
            _item(world, "second", base / "three"),
            _item(world, "second", base / "three"),
        ],
    }
    held = [Kept("other", "x", "busy", str(base / "two" / "file"))]
    drop_conflicts(found, held, held.append)
    assert [item.paths[0] for item in found["first"]] == [str(base / "one" / "inner")]
    assert [item.paths[0] for item in found["second"]] == [str(base / "three")]
    reasons = [entry.reason for entry in held[1:]]
    assert reasons == [
        "already part of another row",
        "already part of another row",
        "touches something another rule kept",
        "already part of another row",
    ]
