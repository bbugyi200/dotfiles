"""The --where report: areas, sizes, owners and running out of time."""

from __future__ import annotations

import json
import os
import time
from pathlib import Path

import pytest

from reclaim import agents, where
from reclaim.areas import NO_CLEANER, NO_OWNER, Area
from reclaim.model import DAY, EXIT_OK, HOUR, MIB, Kept
from reclaim.test.conftest import World
from reclaim.test.test_main import Screen, _run
from reclaim.where import Where, find_where, where_json, where_text


@pytest.fixture(autouse=True)
def inline(monkeypatch: pytest.MonkeyPatch) -> None:
    """Measure in this process. One test below uses the real pool."""

    class Pool:
        def __init__(self, processes: int, start: object) -> None:
            pass

        def __enter__(self) -> Pool:
            return self

        def __exit__(self, *args: object) -> None:
            pass

        def apply_async(self, work, args, callback, error_callback) -> None:  # type: ignore[no-untyped-def]
            callback(work(*args))

    class Context:
        pass

    Context.Pool = Pool  # type: ignore[attr-defined]
    monkeypatch.setattr(where.multiprocessing, "get_context", lambda name: Context)


def _areas(world: World, seconds: float = 60, kept: list[Kept] | None = None) -> dict:
    # Real time, because the walk compares with the real clock.
    world.now = time.time() + 1
    report = find_where(world.host, seconds, kept or [], processes=2)
    return {area.label: area for area in report.areas}


def _tree(top: Path) -> list[tuple[str, int, int]]:
    found = []
    for path in sorted(top.rglob("*")):
        info = os.lstat(path)
        found.append((str(path), info.st_mtime_ns, info.st_ctime_ns))
    return found


def test_known_and_unknown_owners(world: World) -> None:
    world.file(".sase/projects/app/artifacts/ace-run/x", size=MIB)
    world.file(".sase/projects/app/repos/plans/x")
    world.file(".sase/cache/rust-prebuild/sets/x")
    world.file("mystery/x")
    world.file(".cache/strange/x")
    found = _areas(world)
    runs = found["~/.sase/projects/app/artifacts"]
    assert (runs.owner, runs.clears) == ("SASE run history", "SASE keeps two months")
    assert runs.size >= MIB
    assert found["~/.sase/projects/app/repos"].owner == "SASE sidecar repos"
    assert "two sets" in found["~/.sase/cache/rust-prebuild"].clears
    for label in ("~/mystery", "~/.cache/strange"):
        assert found[label].owner == NO_OWNER
    assert next(iter(found)) == "~/.sase/projects/app/artifacts"


def test_every_file_is_in_exactly_one_area(world: World) -> None:
    world.file(".sase/projects/app/artifacts/x")
    world.file(".sase/state.sqlite")
    world.file("projects/github/me/app/.git/HEAD")
    world.file("projects/loose.txt")
    world.file(world.temp / "scratch/x")
    checkout = world.checkout()
    world.file(checkout / "x")
    link = Path(world.host.workspaces_root) / "old-owner"
    link.symlink_to(checkout.parent.parent)
    paths = [path for area in _areas(world).values() for path in area.paths]
    assert len(paths) == len({os.path.realpath(path) for path in paths})
    files = [path for path in world.top.rglob("*") if path.is_file()]
    for file in files:
        if world.bin in file.parents:
            continue
        holders = [p for p in paths if str(file) == p or str(file).startswith(p + "/")]
        assert len(holders) == 1, file


def test_hard_links_count_only_with_the_last_link(world: World) -> None:
    whole = world.file("one/a", size=MIB)
    os.link(whole, whole.with_name("b"))
    shared = world.file("two/a", size=MIB)
    (world.home / "three").mkdir()
    os.link(shared, world.home / "three/a")
    found = _areas(world)
    assert MIB <= found["~/one"].size < 2 * MIB
    assert found["~/two"].size < MIB
    assert found["~/three"].size < MIB


def test_hard_links_are_joined_across_jobs(
    world: World, monkeypatch: pytest.MonkeyPatch
) -> None:
    first = world.file("one/a/x", size=MIB)
    (world.home / "one/b").mkdir()
    os.link(first, world.home / "one/b/x")
    # No job gets past its first folder, so each link is seen by another job.
    monkeypatch.setattr(where, "_JOB_SECONDS", 0.0)
    real = where.measure_part

    def one_folder(job: where._Job) -> where._Part:
        if not job.folders:
            return real(job)
        part = real(job._replace(folders=job.folders[:1], seconds=60.0))
        return part

    monkeypatch.setattr(where, "measure_part", one_folder)
    area = _areas(world)["~/one"]
    assert MIB <= area.size < 2 * MIB
    assert not area.partial


def test_idle_time_ignores_link_changes_and_future_dates(world: World) -> None:
    path = world.file("one/a")
    old = time.time() - 9 * DAY
    for target in (path, path.parent):
        os.utime(target, (old, old))
    assert time.time() - _areas(world)["~/one"].newest < HOUR
    os.link(path, world.home / "other")
    for target in (path, path.parent):
        os.utime(target, (old, old))
    assert _areas(world)["~/one"].newest == pytest.approx(old, abs=1)
    os.utime(path, (old, time.time() + 9 * DAY))
    assert _areas(world)["~/one"].newest <= time.time()


def test_builds_are_grouped_by_what_they_wait_for(world: World) -> None:
    root = Path(agents.targets_root(world.host))
    for second in (1, 2, 3):
        key = f"gh_me__app-ws7-261224_10110{second}"
        world.file(root / key / "x")
        run = world.run_folder(f"2026122410110{second}", key, "completed")
        if second < 3:
            assert world.agents is not None
            world.agents.append({"name": "a", "artifacts_dir": str(run)})
    world.now = time.time() + 1
    report = find_where(world.host, 60, processes=2)
    builds = {a.clears: len(a.paths) for a in report.areas if "builds" in a.owner}
    assert builds == {
        "agent still running": 2,
        "cleared by reclaim finished-builds after 30 idle minutes": 1,
    }


def test_workspaces_say_why_they_stay(world: World) -> None:
    world.now = time.time()
    world.file(world.checkout(1) / "x")
    world.file(world.checkout(2, claimed=True) / "x")
    found = {os.path.basename(name): area for name, area in _areas(world).items()}
    assert "disk sweeper" in found["app_1"].clears
    assert "agent claimed or pinned" in found["app_2"].clears


def test_mac_workspaces_have_their_own_areas(world: World) -> None:
    world.host.system = "darwin"
    sase = "Library/Application Support/sase"
    root = f"{sase}/workspaces"
    listed = f"{root}/me/app/app_7"
    home = f"{root}/home-123/home_10"
    unlisted = f"{root}/me/app/app_8"
    for number, path in ((7, listed), (10, home)):
        target = world.checkout(
            number, checkout_dir=str(world.home / path), last_used_at=time.time() - DAY
        )
        world.file(target / "src/x")
    world.file(f"{unlisted}/x")
    world.file(f"{sase}/logs/x")

    found = _areas(world)
    assert {name for name in found if name.startswith(f"~/{root}")} == {
        f"~/{listed}",
        f"~/{home}",
        f"~/{unlisted}",
    }
    for path in (listed, home):
        area = found[f"~/{path}"]
        assert (area.owner, area.clears) == ("SASE workspace", NO_CLEANER)
    assert (
        found[f"~/{unlisted}"].clears == "kept: in a workspace that SASE does not list"
    )
    assert found[f"~/{sase}/logs"].owner == "SASE"


def test_temp_entries_and_what_a_cleanup_just_kept(world: World) -> None:
    world.file(world.temp / "clone/repo/.git/HEAD")
    world.file(world.temp / "pytest-1/x")
    world.file(world.temp / "tmux-1000/x")
    world.file(world.temp / "odd/x")
    path = str(world.temp / "clone")
    found = _areas(world)
    assert found[path].owner == "a Git clone"
    assert "temp-files" in found[str(world.temp / "pytest-1")].clears
    assert found[str(world.temp / "tmux-1000")].owner == "a running service"
    assert found[str(world.temp / "odd")].owner == NO_OWNER
    found = _areas(world, kept=[Kept("landed-clones", path, "has a stash", path)])
    assert found[path].clears == "reclaim kept it: has a stash"


def test_unreadable_folders_are_counted(world: World) -> None:
    if os.getuid() == 0:
        pytest.skip("root can read everything")
    shut = world.file("one/shut/x").parent
    shut.chmod(0)
    try:
        world.now = time.time()
        assert find_where(world.host, 60, processes=2).unread == 1
    finally:
        shut.chmod(0o700)


def test_out_of_time_says_so(world: World, monkeypatch: pytest.MonkeyPatch) -> None:
    world.file("one/a/b/x", size=MIB)
    monkeypatch.setattr(where, "_JOB_SECONDS", 0.0)
    clock = iter(range(0, 100000, 50))
    monkeypatch.setattr(where.time, "monotonic", lambda: float(next(clock)))
    world.now = time.time()
    report = find_where(world.host, 60, processes=2)
    assert report.partial
    assert any(area.partial for area in report.areas)
    assert "The time ran out" in where_text(report, world.host)
    assert where_json(report, world.host)["out_of_time"] is True


def test_out_of_time_before_the_areas_are_known(world: World) -> None:
    world.ticks = 0.0
    tick = iter([0.0, 100.0, 200.0, 300.0])
    world.host.clock = lambda: next(tick)
    assert find_where(world.host, 60).partial


def test_text_fits_and_shows_fifteen(world: World) -> None:
    areas = [
        Area(f"~/{'long/' * 20}{number}\x1b", "SASE", "why " * 30, ["/x"], 9 * MIB, 1.0)
        for number in range(20)
    ]
    text = where_text(Where(areas, 3.0, used=10 * MIB), world.host)
    assert max(map(len, text.splitlines())) <= 80
    assert text.count("9 MiB  ") == 15 and "\x1b" not in text
    assert len(where_json(Where(areas), world.host)["areas"]) == 15


@pytest.mark.parametrize("flags", [(), ("--json",), ("-n",), ("-v",)])
def test_command_changes_nothing(world: World, flags: tuple[str, ...]) -> None:
    world.file("mystery/x", size=MIB)
    world.file(world.temp / "pytest-1/x")
    before = _tree(world.top)
    screen = Screen("\n")
    # A held lock does not matter, and programs are not inspected.
    assert _run(world, screen, "--where", *flags) == EXIT_OK
    assert _tree(world.top) == before
    assert screen.asked == 0 and world.program_scans == 0
    if flags == ("--json",):
        data = json.loads(screen.out)
        assert data["machine"] == "testbox" and data["free_bytes"] > 0
        assert "~/mystery" in {area["label"] for area in data["where"]["areas"]}
    else:
        assert "~/mystery" in screen.out


def test_real_processes(world: World, monkeypatch: pytest.MonkeyPatch) -> None:
    monkeypatch.undo()
    world.file("one/a/b/x", size=MIB)
    world.now = time.time() + 1
    report = find_where(world.host, 60, processes=2)
    one = next(area for area in report.areas if area.label == "~/one")
    assert MIB <= one.size < 2 * MIB and not report.partial
