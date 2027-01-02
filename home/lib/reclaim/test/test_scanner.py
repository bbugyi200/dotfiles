"""The scan as a whole: deadlines, broken rules, small rows and leftovers."""

from __future__ import annotations

import os
import threading
from collections.abc import Iterator
from dataclasses import replace
from pathlib import Path

import pytest

from reclaim import scanner
from reclaim.finders import Found
from reclaim.guards import Session
from reclaim.model import DAY, MIB, Stopped
from reclaim.rules import BY_ID, RULES
from reclaim.scanner import Report
from reclaim.test.conftest import World, names, scan


def _crash(world: World, name: str, size: int = 5000) -> Path:
    return world.file(world.top / "crash" / f"{name}.crash", size=size)


def _shown(report: Report) -> list[str]:
    """Numbered rules, without the slow one that every fake machine has."""
    return [row.rule for row in report.numbered() if row.rule != "sase-cleanup"]


def _swap(monkeypatch: pytest.MonkeyPatch, rule: str, **changes: object) -> None:
    rules = tuple(
        replace(entry, **changes) if entry.id == rule else entry  # type: ignore[arg-type]
        for entry in RULES
    )
    monkeypatch.setattr(scanner, "RULES", rules)


def test_ids_are_unique_and_every_risky_rule_names_a_loss() -> None:
    assert len(BY_ID) == len(RULES) == 20
    for rule in RULES:
        assert rule.where and rule.reason
        assert rule.tier == "safe" or rule.loses, rule.id


def test_small_rows_hide_unless_named(world: World) -> None:
    _crash(world, "small")
    report = scan(world, named=False)
    assert _shown(report) == []
    assert names(report, "crash-reports") == ["small.crash"]
    assert scan(world, "crash-reports").numbered()[0].number == 1


def test_large_rows_are_numbered(world: World) -> None:
    _crash(world, "large", size=21 * MIB)
    assert _shown(scan(world, named=False)) == ["crash-reports"]


def test_broken_rule_does_not_hide_the_others(
    world: World, monkeypatch: pytest.MonkeyPatch
) -> None:
    def broken(session: Session) -> Iterator[Found]:
        raise RuntimeError("boom")
        yield

    _swap(monkeypatch, "temp-files", find=broken)
    _crash(world, "a")
    report = scan(world)
    assert names(report, "crash-reports") == ["a.crash"]
    assert "Temporary files" in report.unfinished
    assert any("RuntimeError: boom" in entry.reason for entry in report.kept)


def test_deadline_keeps_complete_results_and_names_the_rest(
    world: World, monkeypatch: pytest.MonkeyPatch
) -> None:
    def slow(session: Session) -> Iterator[Found]:
        world.ticks += 100
        session.check_time()
        yield from ()

    # `last` rules run after everything else, so the crash report is done by then.
    monkeypatch.setattr(scanner, "_THREADS", 1)
    _swap(monkeypatch, "bob-test-vaults", find=slow)
    _crash(world, "a")
    report = scan(world, "crash-reports", "bob-test-vaults", seconds=50)
    assert names(report, "crash-reports") == ["a.crash"]
    assert report.unfinished == ["Bob test vault caches"]


def test_stuck_thread_does_not_hold_up_the_scan(
    world: World, monkeypatch: pytest.MonkeyPatch
) -> None:
    release = threading.Event()

    def stuck(session: Session) -> Iterator[Found]:
        world.ticks += 100
        release.wait(5)
        yield from ()

    _swap(monkeypatch, "bob-test-vaults", find=stuck)
    try:
        report = scan(world, "bob-test-vaults", seconds=50)
        assert report.unfinished == ["Bob test vault caches"]
    finally:
        release.set()


def test_partial_npx_scan_offers_nothing(
    world: World, monkeypatch: pytest.MonkeyPatch
) -> None:
    real = BY_ID["npx-installs"].find
    assert real

    def partial(session: Session) -> Iterator[Found]:
        yield from real(session)
        world.ticks += 100
        session.check_time()

    monkeypatch.setattr(scanner, "_CHUNK", 1)
    monkeypatch.setattr(scanner, "_THREADS", 1)
    _swap(monkeypatch, "npx-installs", find=partial)
    for name in ("a" * 16, "b" * 16):
        base = f".npm/_npx/{name}"
        world.text(f"{base}/package.json", '{"dependencies": {}}')
        world.file(f"{base}/node_modules/x")
    report = scan(world, "npx-installs", seconds=50)
    assert report.rows == []


def _leave_ready_slot(world: World, rule: str, monkeypatch: pytest.MonkeyPatch) -> Path:
    def stop(path: str) -> list[str]:
        raise Stopped

    _crash(world, "old")
    items = scan(world, "crash-reports").rows[0].items
    with monkeypatch.context() as patch:
        patch.setattr("reclaim.trash._remove", stop)
        with pytest.raises(Stopped):
            deleter = world.deleter(world.session())
            deleter.run(rule, "your-call", BY_ID["crash-reports"].limits, items)
    root = Path(world.host.state_dir) / "trash"
    return root / os.listdir(root)[0]


def test_preview_shows_a_ready_leftover_and_never_deletes_it(
    world: World, monkeypatch: pytest.MonkeyPatch
) -> None:
    slot = _leave_ready_slot(world, "crash-reports", monkeypatch)
    row = scan(world, "crash-reports").rows[0]
    assert len(row.leftovers) == 1 and row.items == []
    assert (row.size or 0) > 0
    assert (slot / "0.0").exists()


def test_leftover_of_an_unknown_rule_is_reported(
    world: World, monkeypatch: pytest.MonkeyPatch
) -> None:
    slot = _leave_ready_slot(world, "retired-rule", monkeypatch)
    report = scan(world)
    assert _shown(report) == []
    assert [entry.label for entry in report.kept] == [str(slot)]


def test_leftover_in_use_stays(world: World, monkeypatch: pytest.MonkeyPatch) -> None:
    slot = _leave_ready_slot(world, "crash-reports", monkeypatch)
    world.used_paths = [str(slot / "0.0")]
    report = scan(world, "crash-reports")
    assert report.rows == []
    assert "in use" in report.kept[0].reason


def test_second_scan_after_ageing_sees_new_items(world: World) -> None:
    path = _crash(world, "a")
    world.age(path, 6 * DAY)
    assert scan(world, "crash-reports").rows == []
    world.now += DAY
    assert names(scan(world, "crash-reports"), "crash-reports") == ["a.crash"]
