"""Muse chats: families, views, the index and a Muse that is running."""

from __future__ import annotations

import sqlite3
from pathlib import Path

from reclaim import muse
from reclaim.model import DAY, YOUR_CALL
from reclaim.rules import BY_ID
from reclaim.scanner import Report
from reclaim.test.conftest import World, scan
from reclaim.trash import Outcome

RULE = muse.RULE
_COLUMNS = (
    "session_id, session_dir, msp_fork_source_session_id, msp_parent_session_id, "
    "msp_spawned_by_parent_session_id, created_at_us, updated_at_us, "
    "msp_created_at_us, msp_updated_at_us, msp_last_activity_at_us"
)


def _name(number: int) -> str:
    return f"{number:08x}-0000-0000-0000-000000000000"


def _root(world: World) -> Path:
    return Path(muse.sessions_root(world.host))


def _index(world: World) -> sqlite3.Connection:
    path = _root(world).parent / "session-index.db"
    new = not path.exists()
    path.parent.mkdir(parents=True, exist_ok=True)
    database = sqlite3.connect(path, isolation_level=None)
    if new:
        database.execute(f"CREATE TABLE sessions ({_COLUMNS})")
    return database


def _chat(world: World, number: int, age: float = 60 * DAY, parent: int = 0) -> Path:
    name = _name(number)
    folder = _root(world) / "2026/09/01" / name
    world.file(folder / "session.jsonl", age)
    world.file(_root(world) / "x.msp-view-1" / name / "view.json", age)
    when = int((world.now - age) * 1e6)
    link = _name(parent) if parent else None
    row = (name, str(folder), None, link, None, when, when, None, None, when)
    with _index(world) as database:
        database.execute(f"INSERT INTO sessions VALUES ({','.join('?' * 10)})", row)
    database.close()
    return folder


def _offered(report: Report) -> list[int]:
    found = []
    for row in report.rows:
        for item in row.items:
            found += [int(Path(path).name[:8], 16) for path in item.paths]
    return sorted(set(found))


def test_age_boundary(world: World) -> None:
    _chat(world, 1, 30 * DAY)
    _chat(world, 2, 30 * DAY - 60)
    report = scan(world, RULE)
    assert _offered(report) == [1]
    assert len(report.rows[0].items[0].paths) == 2


def test_old_chat_linked_to_a_new_one_stays(world: World) -> None:
    _chat(world, 1)
    _chat(world, 2, parent=1)
    _chat(world, 3, DAY, parent=2)
    _chat(world, 4)
    _chat(world, 5, parent=4)
    report = scan(world, RULE)
    assert _offered(report) == [4, 5]
    assert len(report.rows[0].items) == 1


def test_missing_row_keeps_everything(world: World) -> None:
    _chat(world, 1)
    world.file(_root(world) / "2026/09/02" / _name(9) / "session.jsonl")
    report = scan(world, RULE)
    assert report.rows == []
    assert [entry.reason for entry in report.kept] == ["incomplete session index"]


def test_missing_index_or_column_keeps_everything(world: World) -> None:
    _chat(world, 1)
    path = _root(world).parent / "session-index.db"
    with _index(world) as database:
        database.execute("ALTER TABLE sessions DROP COLUMN msp_parent_session_id")
    database.close()
    assert scan(world, RULE).rows == []
    path.unlink()
    assert scan(world, RULE).rows == []


def test_chat_known_only_to_the_index_can_hold_one(world: World) -> None:
    _chat(world, 1)
    ghost = _chat(world, 2, parent=1)
    for path in (ghost, _root(world) / "x.msp-view-1" / ghost.name):
        for file in path.iterdir():
            file.unlink()
        path.rmdir()
    assert scan(world, RULE).rows == []


def test_chat_without_a_log_stays(world: World) -> None:
    folder = _chat(world, 1)
    (folder / "session.jsonl").rename(folder / "other.jsonl")
    report = scan(world, RULE)
    assert [entry.reason for entry in report.kept] == ["has no session log"]


def _delete(world: World) -> Outcome:
    report = scan(world, RULE)
    rule = BY_ID[RULE]
    return world.deleter(world.session()).run(
        RULE,
        YOUR_CALL,
        rule.limits,
        report.rows[0].items,
        after_move=muse.muse_is_running,
        group=1,
    )


def test_deletes_the_folder_and_its_views(world: World) -> None:
    folder = _chat(world, 1)
    keep = _chat(world, 2, DAY)
    outcome = _delete(world)
    assert (outcome.deleted, outcome.errors) == (1, [])
    assert not folder.exists()
    assert not (_root(world) / "x.msp-view-1" / folder.name).exists()
    assert keep.exists()


def test_muse_that_starts_mid_move_stops_the_rule(world: World) -> None:
    first, second = _chat(world, 1), _chat(world, 2)
    report = scan(world, RULE)

    def start() -> None:
        if not first.exists():
            world.program_names = ["muse"]

    world.on_scan = start
    outcome = world.deleter(world.session()).run(
        RULE,
        YOUR_CALL,
        BY_ID[RULE].limits,
        report.rows[0].items,
        after_move=muse.muse_is_running,
        group=1,
    )
    assert outcome.halted == "Muse is running"
    assert outcome.deleted == 0
    assert first.exists() and second.exists()


def test_index_change_after_consent_keeps_the_chat(world: World) -> None:
    folder = _chat(world, 1)
    report = scan(world, RULE)
    _chat(world, 3, DAY, parent=1)
    outcome = world.deleter(world.session()).run(
        RULE, YOUR_CALL, BY_ID[RULE].limits, report.rows[0].items, group=1
    )
    assert outcome.kept[0].reason == "the Muse session index changed"
    assert folder.exists()


def test_waits_a_minute_for_muse(world: World) -> None:
    session = world.session()
    world.program_names = ["muse"]
    waits: list[float] = []

    def sleep(seconds: float) -> None:
        waits.append(seconds)
        world.ticks += seconds
        if len(waits) == 3:
            world.program_names = []

    assert muse.wait_for_muse(session, sleep) == ""
    assert len(waits) == 3
    world.program_names = ["muse"]
    assert muse.wait_for_muse(session, sleep) == "Muse is running"
    assert sum(waits) < 75
