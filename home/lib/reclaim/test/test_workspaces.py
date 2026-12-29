"""What SASE's registry must say before a checkout may be touched."""

from __future__ import annotations

from typing import Any

import pytest

from reclaim.model import DAY, HOUR, Result
from reclaim.test.conftest import World


def _problem(world: World, **changes: Any) -> str:
    folder = world.checkout(7, **changes)
    return world.session().workspaces.problem(str(folder / "x"))


def test_idle_checkout_passes(world: World) -> None:
    assert _problem(world) == ""
    assert _problem(world, last_used_at=world.now - HOUR) == ""


@pytest.mark.parametrize(
    ("changes", "reason"),
    [
        ({"workspace_num": 0}, "primary checkout"),
        ({"workspace_num": None}, "primary checkout"),
        ({"materialization": "primary"}, "primary checkout"),
        ({"claimed": True}, "claimed or pinned"),
        ({"pinned": True}, "claimed or pinned"),
        ({"claim_pinned": None}, "claimed or pinned"),
        ({"cwd_occupant_agents": ["a"]}, "a program is using"),
        ({"cwd_occupant_pids": None}, "a program is using"),
        ({"last_used_at": None}, "no last-used time"),
        ({"last_used_at": True}, "no last-used time"),
    ],
)
def test_each_field_can_hold_it(
    world: World, changes: dict[str, Any], reason: str
) -> None:
    assert reason in _problem(world, **changes)


def test_recent_use_holds_it(world: World) -> None:
    reason = _problem(world, last_used_at=world.now - HOUR + 1)
    assert reason == "in a workspace used within the hour"


def test_unlisted_and_doubly_listed_checkouts_stay(world: World) -> None:
    folder = world.checkout()
    session = world.session()
    other = str(folder.parent / "app_99")
    expected = "in a workspace that SASE does not list"
    assert session.workspaces.problem(other) == expected
    session.workspaces.rows.append(dict(session.workspaces.rows[0]))
    assert session.workspaces.problem(str(folder)) == expected


@pytest.mark.parametrize(
    "reply",
    [
        Result(1, "", "broken"),
        Result(0, "not json", ""),
        Result(0, "[]", ""),
        Result(0, '{"projects": [], "workspaces": {}}', ""),
        Result(0, '{"projects": [{}], "workspaces": []}', ""),
    ],
)
def test_unreadable_registry_keeps_every_checkout(world: World, reply: Result) -> None:
    folder = world.checkout()
    world.replies["sase"] = lambda argv: reply
    session = world.session()
    assert "could not be read" in session.workspaces.problem(str(folder))
    assert session.workspaces.problem(str(world.home / "projects/x")) == ""


def test_missing_sase_keeps_every_checkout(world: World) -> None:
    folder = world.checkout()
    (world.bin / "sase").unlink()
    session = world.session()
    assert "could not be read" in session.workspaces.problem(str(folder))


def test_registry_can_name_more_roots(world: World) -> None:
    extra = world.home / "elsewhere"
    text = f'{{"projects": [{{"root_dir": "{extra}"}}], "workspaces": []}}'
    world.replies["sase"] = lambda argv: Result(0, text, "")
    reason = world.session().workspaces.problem(str(extra / "app_1/cache"))
    assert reason == "in a workspace that SASE does not list"


def test_old_use_is_fine(world: World) -> None:
    assert _problem(world, last_used_at=world.now - 90 * DAY) == ""
