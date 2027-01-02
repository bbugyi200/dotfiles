"""Cargo output of finished runs, and what counts as still needing it."""

from __future__ import annotations

import json
import os
from pathlib import Path

import pytest

from reclaim import agents
from reclaim.guards import path_problem
from reclaim.model import MINUTE, SAFE
from reclaim.rules import BY_ID
from reclaim.test.conftest import World, names, reasons, scan
from reclaim.trash import Outcome

RULE = agents.RULE
OLD = 30 * MINUTE


def _build(
    world: World, second: int, age: float = OLD, outcome: str = "completed"
) -> tuple[str, Path]:
    """One run and its build output. Returns the folder's name and the run."""
    key = f"gh_me__app-ws7-261224_1011{second:02d}"
    world.file(Path(agents.targets_root(world.host)) / key / "debug/deps/x.o", age)
    return key, world.run_folder(f"202612241011{second:02d}", key, outcome)


def _list(world: World, run: Path, **extra: object) -> None:
    assert world.agents is not None
    world.agents.append({"name": "a", "artifacts_dir": str(run), **extra})


def _delete(world: World) -> Outcome:
    items = scan(world, RULE).rows[0].items
    rule = BY_ID[RULE]
    deleter = world.deleter(world.session())
    return deleter.run(RULE, SAFE, rule.limits, items, watch=rule.watch)


def _exists(world: World, key: str) -> bool:
    return (Path(agents.targets_root(world.host)) / key).is_dir()


def test_age_boundary(world: World) -> None:
    young, _ = _build(world, 1, OLD - 1)
    old, _ = _build(world, 2, OLD)
    failed, _ = _build(world, 3, OLD, "failed")
    report = scan(world, RULE)
    assert names(report, RULE) == [old, failed]
    assert reasons(report)[young] == "changed 29 minutes ago"
    assert report.rows[0].tier == SAFE


def test_hard_linked_files_still_count_by_ctime(
    world: World, monkeypatch: pytest.MonkeyPatch
) -> None:
    key, _ = _build(world, 1)
    path = Path(agents.targets_root(world.host)) / key / "debug/deps/x.o"
    # Now is real time, so everything just made has a fresh ctime.
    world.now = os.lstat(path).st_ctime + 1
    world.age(path, 90 * MINUTE)
    os.link(path, path.with_name("y.o"))
    assert names(scan(world, RULE), RULE) == []


@pytest.mark.parametrize("outcome", ["", "running", "killed"])
def test_unfinished_run_stays(world: World, outcome: str) -> None:
    key, _ = _build(world, 1, outcome=outcome)
    assert reasons(scan(world, RULE))[key] == "no finished run matches it"


def test_run_must_name_this_folder(world: World) -> None:
    key, run = _build(world, 1)
    world.text(run / "agent_meta.json", '{"launch_scratch_key": "other"}')
    assert reasons(scan(world, RULE))[key] == "no finished run matches it"


def test_listed_agents_keep_their_builds(world: World) -> None:
    owned, _ = _build(world, 1)
    followed, run = _build(world, 2)
    itself, done = _build(world, 3)
    free, _ = _build(world, 4)
    _list(world, world.run_folder("20261225000000", owned))
    monitor = world.run_folder("20261225000001", "")
    meta = {"monitor_starter_artifacts_dir": str(run)}
    world.text(monitor / "agent_meta.json", json.dumps(meta))
    _list(world, monitor, is_monitor=True)
    _list(world, done)
    world.text(done / "agent_meta.json", json.dumps({"launch_scratch_key": itself}))
    report = scan(world, RULE)
    assert names(report, RULE) == [free]
    found = reasons(report)
    assert found[owned] == "its agent has not finished"
    assert found[followed] == "an agent still follows its run"
    assert found[itself] == "its agent has not finished"


def test_unreadable_agents_keep_everything(world: World) -> None:
    _, run = _build(world, 1)
    for listed in (None, [1], [{"artifacts_dir": 5}]):
        world.agents = listed  # type: ignore[assignment]
        report = scan(world, RULE)
        assert report.rows == []
        assert report.kept[0].reason == "SASE's agent list could not be read"
    world.agents = []
    other = world.run_folder("20261225000000", "x")
    _list(world, other)
    world.text(other / "agent_meta.json", "{")
    assert scan(world, RULE).rows == []
    # An agent that is only starting has no record yet.
    (other / "agent_meta.json").unlink()
    assert len(scan(world, RULE).rows) == 1


def test_programs_odd_names_links_and_own_output_stay(world: World) -> None:
    used, _ = _build(world, 1)
    own, _ = _build(world, 2)
    root = Path(agents.targets_root(world.host))
    world.file(root / "notes/x")
    (root / "gh_me__app-ws7-261224_101109").symlink_to(root / used)
    world.run_folder("20261224101109", "gh_me__app-ws7-261224_101109", "completed")
    world.used_paths = [str(root / used / "debug")]
    world.host.environ["CARGO_TARGET_DIR"] = f"{root / own}/"
    report = scan(world, RULE)
    assert report.rows == []
    found = reasons(report)
    assert found[used] == "in use by a running program"
    assert found[own] == "this run's own build output"
    assert found["notes"] == "not named after an agent run"
    assert found["gh_me__app-ws7-261224_101109"].startswith("a link")


def test_macs_are_left_out(world: World) -> None:
    _build(world, 1)
    world.host.system = "darwin"
    world.mounts = "/dev/disk3s5 on / (apfs, local)\n"
    assert scan(world, RULE).rows == []


def test_only_this_rule_may_enter_only_this_folder(world: World) -> None:
    key, _ = _build(world, 1)
    session = world.session()
    root = agents.targets_root(world.host)
    path = f"{root}/{key}"
    assert path_problem(session, path, root, RULE) == ""
    assert path_problem(session, path, root, "temp-files") == "a protected folder"
    assert path_problem(session, path, root) == "a protected folder"
    above = os.path.dirname(root)
    world.file(f"{above}/other/x")
    for target, top in (
        (root, above),
        (f"{above}/other", above),
        (f"{path}/debug", root),
    ):
        assert path_problem(session, target, top, RULE) == "a protected folder"


def test_deletes_finished_builds(world: World) -> None:
    key, _ = _build(world, 1)
    outcome = _delete(world)
    assert (outcome.deleted, outcome.kept, outcome.errors) == (1, [], [])
    assert not _exists(world, key)


@pytest.mark.parametrize("moved", [False, True])
@pytest.mark.parametrize("fails", [False, True])
def test_agents_are_read_again_around_the_move(
    world: World, moved: bool, fails: bool
) -> None:
    key, _ = _build(world, 1)
    items = scan(world, RULE).rows[0].items
    live = world.run_folder("20261225000000", key)
    real = world.replies["sase"]
    reads = []

    def sase(argv: list[str]) -> object:
        if argv[1] == "agent":
            reads.append(_exists(world, key))
            # The session's first read is for the checks before the move.
            if len(reads) > 1 and _exists(world, key) is not moved:
                world.agents = None if fails else [{"artifacts_dir": str(live)}]
        return real(argv)

    world.replies["sase"] = sase  # type: ignore[assignment]
    rule = BY_ID[RULE]
    outcome = world.deleter(world.session()).run(
        RULE, SAFE, rule.limits, items, watch=rule.watch
    )
    assert reads == ([True, True, False] if moved else [True, True])
    assert outcome.deleted == 0
    assert _exists(world, key)
    wanted = (
        "SASE's agent list could not be read" if fails else "its agent has not finished"
    )
    assert [entry.reason for entry in outcome.kept] == [wanted]
