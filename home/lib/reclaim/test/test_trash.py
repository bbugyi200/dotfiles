"""Staging, races, interrupted runs and a full disk."""

from __future__ import annotations

import errno
import json
import os
import stat
from pathlib import Path
from typing import Any

import pytest

from reclaim import trash as trash_module
from reclaim.guards import Limits, Session, examine
from reclaim.model import DAY, SAFE, YOUR_CALL, Candidate, Item, Stopped
from reclaim.test.conftest import World
from reclaim.trash import Deleter, Outcome, Trash, leftover_size, rename_new

LIMITS = Limits(DAY)


def _items(world: World, session: Session, *names: str, **extra: Any) -> list[Item]:
    items = []
    for name in names:
        path = world.file(f"caches/{name}/data") if "." not in name else None
        target = path.parent if path else world.file(f"caches/{name}")
        candidate = Candidate(
            "npx-installs", (str(target),), str(world.home / "caches"), **extra
        )
        item = examine(session, candidate, LIMITS)
        assert isinstance(item, Item)
        items.append(item)
    return items


def _slots(world: World) -> list[str]:
    root = Path(world.host.state_dir) / "trash"
    return sorted(os.listdir(root)) if root.exists() else []


def _run(world: World, session: Session, items: list[Item], **extra: Any) -> Outcome:
    return world.deleter(session).run("npx-installs", SAFE, LIMITS, items, **extra)


def test_rename_never_replaces(tmp_path: Path) -> None:
    (tmp_path / "a").write_text("a")
    (tmp_path / "b").write_text("b")
    with pytest.raises(FileExistsError):
        rename_new(str(tmp_path / "a"), str(tmp_path / "b"))
    assert (tmp_path / "b").read_text() == "b"
    rename_new(str(tmp_path / "a"), str(tmp_path / "c"))
    assert (tmp_path / "c").read_text() == "a"


def test_deletes_and_leaves_nothing_behind(world: World) -> None:
    session = world.session()
    items = _items(world, session, "one", "two")
    outcome = _run(world, session, items)
    assert (outcome.deleted, outcome.errors, outcome.kept) == (2, [], [])
    assert outcome.freed == sum(item.size for item in items)
    assert os.listdir(world.home / "caches") == []
    assert _slots(world) == []
    root = Path(world.host.state_dir) / "trash"
    assert stat.S_IMODE(root.stat().st_mode) == 0o700


def test_item_that_changed_after_consent_stays(world: World) -> None:
    session = world.session()
    items = _items(world, session, "one", "two")
    world.file("caches/one/extra")
    outcome = _run(world, session, items)
    assert outcome.deleted == 1
    assert [entry.reason for entry in outcome.kept] == [
        "changed since the list was made"
    ]
    assert (world.home / "caches" / "one" / "extra").exists()


def test_program_that_starts_mid_move_gets_its_folder_back(world: World) -> None:
    session = world.session()
    items = _items(world, session, "one", "two")
    path = world.home / "caches" / "one"

    def start_using() -> None:
        # The second fresh list is the one taken after the move.
        if not path.exists():
            world.used_paths = [str(path / "data")]

    world.on_scan = start_using
    outcome = _run(world, session, items)
    assert outcome.deleted == 1
    assert (path / "data").exists()
    assert outcome.kept[0].reason == "a program started using it"
    assert _slots(world) == []


def test_replacement_is_never_overwritten(world: World) -> None:
    session = world.session()
    items = _items(world, session, "one")
    path = world.home / "caches" / "one"

    def recreate() -> None:
        if not path.exists():
            path.mkdir()
            (path / "new work").write_text("keep me")

    world.on_scan = recreate
    outcome = _run(world, session, items)
    assert outcome.deleted == 0
    assert (path / "new work").read_text() == "keep me"
    assert "its old place is taken" in outcome.errors[0]
    # The old copy is still there too, and the next run reports it untouched.
    ready, other = Trash(world.host).interrupted()
    assert ready == []
    assert other[0].reason == "an interrupted move, left as it was"


def test_stop_during_the_move_restores_everything(world: World) -> None:
    session = world.session()
    items = _items(world, session, "one", "two")

    def stop() -> None:
        if not (world.home / "caches" / "two").exists():
            raise Stopped

    world.on_scan = stop
    with pytest.raises(Stopped):
        _run(world, session, items)
    assert sorted(os.listdir(world.home / "caches")) == ["one", "two"]
    assert _slots(world) == []


def test_changes_inside_the_staged_copy_are_noticed(world: World) -> None:
    session = world.session()
    items = _items(world, session, "one")
    root = Path(world.host.state_dir) / "trash"

    def scribble() -> None:
        for slot in root.glob("*/0.0"):
            (slot / "late").write_text("still open")

    world.on_scan = scribble
    outcome = _run(world, session, items)
    assert outcome.deleted == 0
    assert outcome.kept[0].reason == "changed while it was being moved"
    assert (world.home / "caches" / "one" / "late").exists()


def _interrupt_after_ready(
    world: World, session: Session, monkeypatch: pytest.MonkeyPatch
) -> None:
    def stop(path: str) -> list[str]:
        raise Stopped

    monkeypatch.setattr(trash_module, "_remove", stop)
    with pytest.raises(Stopped):
        _run(world, session, _items(world, session, "one", "two"))
    monkeypatch.undo()


def test_ready_slot_is_finished_by_a_later_run(
    world: World, monkeypatch: pytest.MonkeyPatch
) -> None:
    session = world.session()
    _interrupt_after_ready(world, session, monkeypatch)
    trash = Trash(world.host)
    ready, other = trash.interrupted()
    assert other == []
    assert ready[0].names == ["0.0", "1.0"]
    assert leftover_size(session, ready[0]) == ""
    assert ready[0].size > 0
    outcome = Deleter(session, trash, lambda text: None).finish(ready[0])
    assert (outcome.deleted, outcome.errors) == (2, [])
    assert _slots(world) == []


def test_slot_with_a_stranger_in_it_is_left_alone(
    world: World, monkeypatch: pytest.MonkeyPatch
) -> None:
    session = world.session()
    _interrupt_after_ready(world, session, monkeypatch)
    trash = Trash(world.host)
    slot = Path(trash.interrupted()[0][0].folder)
    left = trash.interrupted()[0][0]
    (slot / "stranger").write_text("?")
    ready, other = trash.interrupted()
    assert ready == [] and len(other) == 1
    outcome = Deleter(session, trash, lambda text: None).finish(left)
    assert outcome.deleted == 0
    assert (slot / "0.0").exists()


def test_swapped_inode_is_left_alone(
    world: World, monkeypatch: pytest.MonkeyPatch
) -> None:
    session = world.session()
    _interrupt_after_ready(world, session, monkeypatch)
    trash = Trash(world.host)
    slot = Path(trash.interrupted()[0][0].folder)
    os.rename(slot / "0.0", world.home / "moved")
    (slot / "0.0").mkdir()
    assert trash.interrupted()[0] == []


def test_half_moved_slot_is_only_reported(world: World) -> None:
    trash = Trash(world.host)
    folder = Path(trash.new_folder())
    (folder / "0.0").mkdir()
    record = {"version": 1, "state": "moving", "rule": "npx-installs", "items": []}
    (folder / "manifest.json").write_text(json.dumps(record))
    ready, other = trash.interrupted()
    assert ready == []
    assert other[0].path == str(folder)
    assert (folder / "0.0").exists()


def test_open_trash_folder_is_refused(world: World) -> None:
    root = Path(world.host.state_dir) / "trash"
    root.mkdir(parents=True)
    root.chmod(0o755)
    session = world.session()
    outcome = _run(world, session, _items(world, session, "one"))
    assert "is not private" in outcome.errors[0]
    assert (world.home / "caches" / "one").exists()
    root.chmod(0o700)
    other = world.home / "elsewhere"
    root.rename(other)
    root.symlink_to(other)
    assert "not a real folder" in Trash(world.host).problem()


def _fill_disk(monkeypatch: pytest.MonkeyPatch) -> None:
    def full(self: Trash) -> str:
        raise OSError(errno.ENOSPC, "No space left on device")

    monkeypatch.setattr(Trash, "new_folder", full)


def test_full_disk_unlinks_only_plain_rebuildable_files(
    world: World, monkeypatch: pytest.MonkeyPatch
) -> None:
    session = world.session()
    plain = _items(world, session, "v1.0", direct=True)
    folder = _items(world, session, "folder", direct=True)
    normal = _items(world, session, "v2.0")
    _fill_disk(monkeypatch)
    outcome = _run(world, session, plain + folder + normal)
    assert outcome.deleted == 1
    assert sorted(os.listdir(world.home / "caches")) == ["folder", "v2.0"]
    reasons = {entry.reason for entry in outcome.kept}
    assert reasons == {"the disk is too full to move it safely"}


def test_full_disk_keeps_everything_that_is_not_safe(
    world: World, monkeypatch: pytest.MonkeyPatch
) -> None:
    session = world.session()
    items = _items(world, session, "v1.0", direct=True)
    _fill_disk(monkeypatch)
    outcome = world.deleter(session).run("x", YOUR_CALL, LIMITS, items)
    assert outcome.deleted == 0
    assert "too full" in outcome.halted
    assert (world.home / "caches" / "v1.0").exists()


def test_disk_that_fills_mid_move_restores_first(
    world: World, monkeypatch: pytest.MonkeyPatch
) -> None:
    session = world.session()
    items = _items(world, session, "one", "two")
    real = Trash.write_manifest

    def fill(self: Trash, folder: str, record: dict[str, Any]) -> None:
        if record["state"] == "ready":
            raise OSError(errno.ENOSPC, "No space left on device")
        real(self, folder, record)

    monkeypatch.setattr(Trash, "write_manifest", fill)
    outcome = _run(world, session, items)
    assert outcome.deleted == 0
    assert sorted(os.listdir(world.home / "caches")) == ["one", "two"]


def test_multi_part_item_moves_together_or_not_at_all(
    world: World, monkeypatch: pytest.MonkeyPatch
) -> None:
    session = world.session()
    first = world.file("caches/one/data").parent
    second = world.file("caches/two/data").parent
    pair = Candidate("x", (str(first), str(second)), str(world.home / "caches"))
    item = examine(session, pair, LIMITS)
    assert isinstance(item, Item)
    real = trash_module.rename_new

    def fail_second(source: str, target: str) -> None:
        if source == str(second):
            raise OSError(errno.EBUSY, "busy")
        real(source, target)

    monkeypatch.setattr(trash_module, "rename_new", fail_second)
    outcome = _run(world, session, [item])
    assert outcome.deleted == 0
    assert (first / "data").exists() and (second / "data").exists()


def test_claim_made_during_the_move_restores(world: World) -> None:
    space = world.checkout()
    folder = space / "cache"
    folder.mkdir()
    (folder / "data").write_text("x")
    session = world.session()
    candidate = Candidate("x", (str(folder),), str(space))
    item = examine(session, candidate, LIMITS)
    assert isinstance(item, Item)

    def claim() -> None:
        if not folder.exists():
            world.checkout(claimed=True)

    world.on_scan = claim
    outcome = _run(world, session, [item])
    assert outcome.kept[0].reason == "in a workspace that an agent claimed or pinned"
    assert (folder / "data").exists()


def test_after_move_check_halts_the_rule(world: World) -> None:
    session = world.session()
    items = _items(world, session, "one", "two")
    outcome = _run(
        world, session, items, after_move=lambda session: "Muse is running", group=1
    )
    assert outcome.halted == "Muse is running"
    assert sorted(os.listdir(world.home / "caches")) == ["one", "two"]


def test_relinked_scratch_survives_both_rechecks(world: World) -> None:
    """uv links the same file elsewhere during the scan and during the move."""
    limits = Limits(DAY, links=True)
    path = world.file("caches/env/lib.py")
    os.link(path, world.home / "first")
    session = world.session()
    candidate = Candidate("temp-files", (str(path.parent),), str(world.home / "caches"))
    item = examine(session, candidate, limits)
    assert isinstance(item, Item)
    os.link(world.home / "first", world.home / "second")

    def relink() -> None:
        name = "third" if path.exists() else "fourth"
        if not (world.home / name).exists():
            os.link(world.home / "first", world.home / name)

    world.on_scan = relink
    outcome = world.deleter(session).run("temp-files", YOUR_CALL, limits, [item])
    assert (outcome.deleted, outcome.kept) == (1, [])
    assert (world.home / "fourth").exists()
