"""Clones in temporary folders: what GitHub must hold before they may go."""

from __future__ import annotations

import json
import os
import shutil
from collections.abc import Iterator
from contextlib import contextmanager
from pathlib import Path

import pytest

from reclaim import clones
from reclaim.borrowers import find_borrowers
from reclaim.guards import measure, same_tree
from reclaim.model import DAY, YOUR_CALL, Item, Result, Stopped
from reclaim.rules import BY_ID
from reclaim.scanner import Report
from reclaim.test.conftest import World, git, names, reasons, scan
from reclaim.trash import Outcome, Trash

RULE = clones.RULE
ORIGIN = "me/app"
NOT_LANDED = "has staged changes that no commit on GitHub holds together"


def _commit(folder: Path, message: str = "x", **files: str | None) -> str:
    """Commit files, named with "_" for ".", or delete those that are None."""
    for name, text in files.items():
        path = folder / name.replace("_", ".")
        if text is None:
            path.unlink()
        else:
            path.write_text(text)
    git(folder, "add", "-A")
    git(folder, "commit", "-q", "--allow-empty", "-m", message)
    return git(folder, "rev-parse", "HEAD").strip()


@pytest.fixture
def server(world: World) -> Path:
    """The repository that stands in for GitHub."""
    folder = world.top / "server"
    folder.mkdir()
    git(folder, "init", "-q", "-b", "main")
    _commit(folder, a_txt="one", b_txt="one", _gitignore="*.log\n")
    world.github[ORIGIN] = folder
    return folder


def _clone(server: Path, target: Path, origin: str = ORIGIN) -> Path:
    target.parent.mkdir(parents=True, exist_ok=True)
    git(server, "clone", "-q", "--no-hardlinks", str(server), str(target))
    url = f"https://github.com/{origin}.git"
    git(target, "remote", "set-url", "origin", url)
    return target


def _reason(world: World, name: str = "clone") -> str:
    return reasons(scan(world, RULE)).get(name, "")


def _items(world: World) -> list[Item]:
    rows = scan(world, RULE).rows
    return rows[0].items if rows else []


def _delete(world: World, items: list[Item] | None = None) -> Outcome:
    rule = BY_ID[RULE]
    return world.deleter(world.session()).run(
        RULE,
        YOUR_CALL,
        rule.limits,
        _items(world) if items is None else items,
        watch=rule.watch,
    )


# ---- what goes ----


def test_age_boundary(world: World, server: Path) -> None:
    _clone(server, world.temp / "old")
    young = _clone(server, world.temp / "young")
    world.age(young / "a.txt", DAY - 60)
    world.age(world.temp / "old" / "a.txt", DAY)
    report = scan(world, RULE)
    assert names(report, RULE) == ["old"]
    assert reasons(report)["young"] == "changed 23 hours ago"


def test_deletes_a_clone_with_nested_ones_and_ignored_files(
    world: World, server: Path
) -> None:
    top = world.temp / "work"
    clone = _clone(server, top / "deep" / "one")
    _clone(server, top / "two")
    (clone / "build.log").write_text("lost")
    shutil.move(str(_clone(server, world.top / "n")), str(clone / "n.log"))
    (item,) = _items(world)
    assert item.candidate.clones == ("deep/one", "deep/one/n.log", "two")
    outcome = _delete(world, [item])
    assert (outcome.deleted, outcome.kept, outcome.errors) == (1, [], [])
    assert not top.exists()
    assert "Git ignores" in BY_ID[RULE].loses


def test_checking_changes_nothing_in_the_clone(world: World, server: Path) -> None:
    clone = _clone(server, world.temp / "clone")
    before = measure(world.session(), str(clone), clones=(".",))
    assert len(_items(world)) == 1
    after = measure(world.session(), str(clone), clones=(".",))
    assert same_tree(before, after)


# ---- the two temporary rules together ----


def test_dev54_staged_work_that_landed_goes(world: World, server: Path) -> None:
    """Two stale clones, and only the primary checkout has the landed history."""
    _commit(server, c_txt="gone soon")
    folder = world.temp / "dev54-clone.045h"
    _clone(server, folder / "clean")
    clone = _clone(server, folder / "staged")
    (clone / "a.txt").write_text("two")
    (clone / "new.txt").write_text("new")
    (clone / "c.txt").unlink()
    git(clone, "add", "-A")
    _commit(server, "land", a_txt="two", new_txt="new", c_txt=None)
    _commit(server, "later", a_txt="three")
    world.file(world.temp / "pytest-of-me/x")
    # Nothing on this machine has those commits yet.
    assert not names(scan(world, RULE, "temp-files"), RULE)
    primary = _clone(server, world.home / "projects" / "app")
    world.checkout(
        0, checkout_dir=str(primary), role="primary", materialization="primary"
    )
    report = scan(world, "temp-files", RULE)
    assert names(report, RULE) == ["dev54-clone.045h"]
    assert names(report, "temp-files") == ["pytest-of-me"]
    assert "dev54-clone.045h" not in reasons(report)
    row = next(row for row in report.rows if row.rule == RULE)
    outcome = _delete(world, row.items)
    assert (outcome.deleted, outcome.kept, outcome.errors) == (1, [], [])
    assert not folder.exists()
    assert primary.exists()


def test_temp_files_never_takes_a_clone(world: World, server: Path) -> None:
    _clone(server, world.temp / "pytest-of-me" / "repo")
    alone = scan(world, "temp-files")
    assert alone.rows == []
    assert reasons(alone)["pytest-of-me"] == "holds a Git repository"
    both = scan(world, "temp-files", RULE)
    assert names(both, RULE) == ["pytest-of-me"]
    assert names(both, "temp-files") == []


def test_protected_names_and_programs_hold_clones(world: World, server: Path) -> None:
    for name in ("claude-1", "ssh-x", "supervisor"):
        _clone(server, world.temp / name)
    busy = _clone(server, world.temp / "busy")
    world.used_paths = [str(busy / "a.txt")]
    report = scan(world, "temp-files", RULE)
    assert report.rows == []
    found = reasons(report)
    assert found["claude-1"] == found["ssh-x"] == "belongs to a running service"
    assert found["busy"] == "in use by a running program"
    assert len(report.kept) == 4


def test_empty_git_marker_does_not_hide_scratch(world: World) -> None:
    world.file(world.temp / "pytest-of-me/x")
    world.file(world.temp / "pytest-of-me/cache/.git", size=0)
    report = scan(world, "temp-files", RULE)
    assert names(report, "temp-files") == ["pytest-of-me"]


# ---- the shape of the folder ----


def test_unrelated_siblings_hold_the_folder(world: World, server: Path) -> None:
    _clone(server, world.temp / "work" / "one")
    _clone(server, world.temp / "deep" / "a" / "one")
    world.file(world.temp / "work" / "notes.txt")
    world.file(world.temp / "deep" / "b" / "notes.txt")
    _clone(server, world.temp / "link" / "one")
    (world.temp / "link" / "elsewhere").symlink_to(world.home)
    report = scan(world, RULE)
    assert report.rows == []
    found = reasons(report)
    for name in ("work", "deep", "link"):
        assert found[name] == "holds files outside its clones"


def test_stray_file_reason_is_independent_of_scan_order(
    world: World, server: Path, monkeypatch: pytest.MonkeyPatch
) -> None:
    top = world.temp / "deep"
    _clone(server, top / "a/one")
    world.file(top / "b/notes.txt")
    session = world.session()
    scandir = os.scandir

    @contextmanager
    def ordered(path: str) -> Iterator[list[os.DirEntry[str]]]:
        with scandir(path) as entries:
            yield sorted(entries, key=lambda entry: entry.name, reverse=reverse)

    for reverse in (True, False):
        with monkeypatch.context() as patch:
            patch.setattr(os, "scandir", ordered)
            result = clones.clones_in(session, str(top))
        assert result == ((), "holds files outside its clones")


def test_only_whole_clones_count(world: World, server: Path) -> None:
    git(server, "clone", "-q", "--bare", str(server), str(world.temp / "bare"))
    source = _clone(server, world.temp / "source")
    git(source, "worktree", "add", "-q", str(world.temp / "tree"))
    inner = _clone(server, world.temp / "inner")
    (inner / "x.log").mkdir()
    git(inner, "clone", "-q", "--bare", str(server), str(inner / "x.log" / "bare"))
    linked = _clone(server, world.temp / "linked")
    shutil.move(str(linked / ".git"), str(world.home / "moved"))
    (linked / ".git").symlink_to(world.home / "moved")
    world.file(world.temp / "plain" / "x")
    report = scan(world, RULE)
    assert report.rows == []
    found = reasons(report)
    assert "bare" not in found and "plain" not in found
    assert found["source"] == "other worktrees use its repository"
    assert found["tree"] == "holds a linked checkout, not a whole clone"
    assert found["linked"] == "holds a linked checkout, not a whole clone"
    assert found["inner"] == "holds a Git repository"


def test_one_bad_nested_clone_holds_the_rest(world: World, server: Path) -> None:
    clone = _clone(server, world.temp / "clone")
    inner = _clone(server, clone / "inner.log")
    _commit(inner, a_txt="mine")
    assert _reason(world) == (
        "inner.log: has commits that are not known to be on GitHub"
    )


# ---- commits and refs ----


def test_stale_record_of_github_is_not_trusted(world: World, server: Path) -> None:
    """The clone saw a branch on GitHub that has since been deleted there."""
    git(server, "checkout", "-q", "-b", "side")
    _commit(server, side_txt="only here")
    git(server, "checkout", "-q", "main")
    clone = _clone(server, world.temp / "clone")
    assert "origin/side" in git(clone, "branch", "-r")
    assert len(_items(world)) == 1
    git(server, "branch", "-q", "-D", "side")
    assert _reason(world) == "has commits that are not known to be on GitHub"


def test_rewritten_branch_is_noticed_before_the_move(
    world: World, server: Path
) -> None:
    clone = _clone(server, world.temp / "clone")
    items = _items(world)
    git(server, "checkout", "-q", "--orphan", "fresh")
    _commit(server, a_txt="rewritten")
    git(server, "branch", "-q", "-M", "fresh", "main")
    outcome = _delete(world, items)
    assert outcome.deleted == 0 and clone.exists()
    assert "no copy of GitHub's current commits" in outcome.kept[0].reason


@pytest.mark.parametrize(
    ("words", "reason"),
    [
        (["branch", "keep"], "commits"),
        (["update-ref", "refs/rescue/1", "HEAD"], "commits"),
        (["update-ref", "ORIG_HEAD", "HEAD"], "commits"),
        (["tag", "v1"], "commits"),
    ],
)
def test_every_ref_must_be_on_github(
    world: World, server: Path, words: list[str], reason: str
) -> None:
    clone = _clone(server, world.temp / "clone")
    _commit(clone, a_txt="mine")
    git(clone, *words)
    git(clone, "reset", "-q", "--hard", "origin/main")
    if "ORIG_HEAD" not in words:
        (clone / ".git" / "ORIG_HEAD").unlink()
    assert _reason(world) == f"has {reason} that are not known to be on GitHub"


def test_annotated_tags_must_match_github(world: World, server: Path) -> None:
    git(server, "tag", "-a", "-m", "release", "v1")
    clone = _clone(server, world.temp / "clone")
    assert len(_items(world)) == 1
    git(clone, "tag", "-a", "-m", "my notes", "mine")
    assert _reason(world) == "has a tag that is not on GitHub"


def test_detached_head_and_unborn_head(world: World, server: Path) -> None:
    clone = _clone(server, world.temp / "clone")
    git(clone, "checkout", "-q", "--detach")
    assert len(_items(world)) == 1
    _commit(clone, a_txt="mine")
    assert _reason(world) == "has commits that are not known to be on GitHub"
    git(clone, "checkout", "-q", "--orphan", "empty")
    assert _reason(world) == "has no current commit"


def test_replaced_history_does_not_help(world: World, server: Path) -> None:
    clone = _clone(server, world.temp / "clone")
    mine = _commit(clone, a_txt="mine")
    git(clone, "replace", mine, "HEAD~1")
    assert "not known to be on GitHub" in _reason(world)
    git(clone, "replace", "-d", mine)
    (clone / ".git" / "info").mkdir(exist_ok=True)
    (clone / ".git" / "info" / "grafts").write_text("")
    assert _reason(world) == "its Git history was altered locally"


def test_broken_ref_is_kept(world: World, server: Path) -> None:
    clone = _clone(server, world.temp / "clone")
    (clone / ".git" / "refs" / "heads" / "bad").write_text("nonsense\n")
    assert _reason(world) == "has a broken Git ref"


# ---- files and the index ----


def test_uncommitted_work_is_kept(world: World, server: Path) -> None:
    clone = _clone(server, world.temp / "clone")
    (clone / "a.txt").write_text("edited")
    assert _reason(world) == "has changes that are not committed"
    git(clone, "stash")
    assert _reason(world) == "has stashed changes"
    git(clone, "stash", "drop")
    (clone / ".git" / "ORIG_HEAD").unlink(missing_ok=True)
    (clone / "sub").mkdir()
    (clone / "sub" / "new").write_text("x")
    git(clone, "config", "status.showUntrackedFiles", "no")
    assert _reason(world) == ("has an unusual Git setting, status.showuntrackedfiles")
    git(clone, "config", "--unset", "status.showUntrackedFiles")
    assert _reason(world) == "has files that Git does not track"


@pytest.mark.parametrize("flag", ["--assume-unchanged", "--skip-worktree"])
def test_hidden_index_entries_are_kept(world: World, server: Path, flag: str) -> None:
    clone = _clone(server, world.temp / "clone")
    git(clone, "update-index", flag, "a.txt")
    (clone / "a.txt").write_text("hidden edit")
    assert _reason(world) == "its index hides some files from Git"


def test_conflicts_and_unfinished_operations_are_kept(
    world: World, server: Path
) -> None:
    clone = _clone(server, world.temp / "clone")
    sha = git(clone, "rev-parse", "HEAD:a.txt").strip()
    lines = "".join(f"100644 {sha} {stage}\ta.txt\n" for stage in (1, 2, 3))
    git(clone, "update-index", "--force-remove", "a.txt")
    (world.top / "stages").write_text(lines)
    command = f"!git update-index --index-info < '{world.top / 'stages'}'"
    git(clone, "-c", f"alias.stages={command}", "stages")
    assert _reason(world) == "has an unresolved conflict"
    (clone / ".git" / "MERGE_HEAD").write_text("")
    assert _reason(world) == "a Git operation in it is unfinished"


def _stage(server: Path, clone: Path, **files: str | None) -> None:
    for name, text in files.items():
        path = clone / name.replace("_", ".")
        if text is None:
            path.unlink()
        else:
            path.write_text(text)
    git(clone, "add", "-A")
    git(server, "fetch", "-q", str(clone))


def test_separate_matches_are_not_enough(world: World, server: Path) -> None:
    """Each staged file is on GitHub, but never both at the same time."""
    _commit(server, a_txt="two", b_txt="one")
    _commit(server, a_txt="three", b_txt="two")
    _commit(server, a_txt="four", b_txt="four")
    clone = _clone(server, world.temp / "clone")
    _stage(server, clone, a_txt="two", b_txt="two")
    assert _reason(world) == NOT_LANDED
    _commit(server, a_txt="two", b_txt="two")
    _commit(server, a_txt="later")
    git(clone, "fetch", "-q", str(server), "main:refs/remotes/origin/main")
    assert len(_items(world)) == 1


def test_staged_rename_and_mode_must_match(world: World, server: Path) -> None:
    clone = _clone(server, world.temp / "clone")
    git(clone, "mv", "a.txt", "moved.txt")
    assert "stages a deletion" in _reason(world)
    git(clone, "reset", "-q", "--hard")
    (clone / ".git" / "ORIG_HEAD").unlink()
    (clone / "a.txt").chmod(0o755)
    git(clone, "add", "-A")
    assert _reason(world) == NOT_LANDED


def test_staged_deletion_must_hold_today(world: World, server: Path) -> None:
    """GitHub deleted the file once, but it is back on the default branch."""
    _commit(server, b_txt=None)
    _commit(server, b_txt="one")
    clone = _clone(server, world.temp / "clone")
    git(clone, "rm", "-q", "b.txt")
    assert _reason(world) == (
        "stages a deletion that GitHub's default branch does not have"
    )


def test_staged_change_on_another_branch_counts(world: World, server: Path) -> None:
    git(server, "checkout", "-q", "-b", "side")
    _commit(server, a_txt="side")
    git(server, "checkout", "-q", "main")
    clone = _clone(server, world.temp / "clone")
    _stage(server, clone, a_txt="side")
    assert len(_items(world)) == 1


# ---- asking GitHub ----


@pytest.mark.parametrize(
    "url",
    [
        "git@github.com:me/app.git",
        "ssh://git@github.com/me/app",
        "https://token@github.com/Me/App/",
    ],
)
def test_github_urls(world: World, server: Path, url: str) -> None:
    clone = _clone(server, world.temp / "clone")
    world.github["Me/App"] = server
    git(clone, "remote", "set-url", "origin", url)
    assert len(_items(world)) == 1
    asked = [call for call in world.calls if "ls-remote" in call]
    assert all("token" not in word for call in asked for word in call)


@pytest.mark.parametrize(
    "url",
    [
        "/srv/app.git",
        "https://gitlab.com/me/app.git",
        "https://github.com.evil.test/me/app.git",
        "https://github.com/me/..",
        "https://github.com/me/app/extra",
    ],
)
def test_other_origins_are_kept(world: World, server: Path, url: str) -> None:
    clone = _clone(server, world.temp / "clone")
    git(clone, "remote", "set-url", "origin", url)
    assert _reason(world) == "its origin is not one GitHub repository"
    assert not any("ls-remote" in call for call in world.calls)


def test_github_that_cannot_answer_keeps_the_clone(world: World, server: Path) -> None:
    _clone(server, world.temp / "clone")
    world.github.clear()
    assert _reason(world) == "GitHub could not be asked about it"


@pytest.mark.parametrize(
    "setting",
    ["core.fsmonitor", "filter.x.clean", "include.path", "url.x.insteadOf"],
)
def test_settings_that_could_run_or_hide_things(
    world: World, server: Path, setting: str
) -> None:
    clone = _clone(server, world.temp / "clone")
    git(clone, "config", setting, f"touch {world.top / 'ran'}")
    assert _reason(world) == f"has an unusual Git setting, {setting.lower()}"
    assert not (world.top / "ran").exists()


def test_missing_objects_are_never_fetched(world: World, server: Path) -> None:
    clone = _clone(server, world.temp / "clone")
    url = f"file://{server}"
    git(clone, "config", "remote.origin.promisor", "true")
    git(clone, "config", "extensions.partialClone", "origin")
    git(clone, "config", "core.repositoryformatversion", "1")
    git(clone, "remote", "set-url", "--push", "origin", url)
    newer = _commit(server, a_txt="newer")
    # GitHub is ahead of this clone, which is fine. Nothing may be downloaded.
    assert _reason(world) == "no copy of GitHub's current commits is on this machine"
    with pytest.raises(Exception, match="cat-file"):
        git(clone, "-c", "remote.origin.promisor=false", "cat-file", "-e", newer)


# ---- who still needs it ----


def _agent(world: World, text: str, **extra: object) -> Path:
    run = world.run_folder("20261225000000", "key")
    world.text(run / "raw_prompt.md", text)
    assert world.agents is not None
    world.agents.append({"artifacts_dir": str(run), **extra})
    return run


def test_waiting_agents_that_name_it(world: World, server: Path) -> None:
    clone = _clone(server, world.temp / "clone")
    run = _agent(world, f"look in {clone}/a.txt")
    assert _reason(world) == "named in an agent's instructions"
    world.text(run / "raw_prompt.md", "look elsewhere")
    assert len(_items(world)) == 1
    (run / "raw_prompt.md").unlink()
    assert _reason(world) == "an agent's prompt could not be read"
    world.agents = None
    assert _reason(world) == "SASE's agent list could not be read"


def test_monitors_continue_their_starters_prompt(world: World, server: Path) -> None:
    clone = _clone(server, world.temp / "clone")
    starter = world.run_folder("20261225000001", "")
    world.text(starter / "submitted_prompt.md", f"use {clone}")
    run = _agent(world, "", is_monitor=True)
    (run / "raw_prompt.md").unlink()
    meta = {"monitor_starter_artifacts_dir": str(starter)}
    world.text(run / "agent_meta.json", json.dumps(meta))
    assert _reason(world) == "named in an agent's instructions"
    world.text(starter / "submitted_prompt.md", "")
    escaped = str(clone).replace("/", "\\/")
    world.text(run / "continuation/intents/a.json", f'{{"next": "{escaped}"}}')
    assert _reason(world) == "named in an agent's instructions"


@pytest.mark.parametrize("moved", [False, True])
def test_new_agent_around_the_move(world: World, server: Path, moved: bool) -> None:
    clone = _clone(server, world.temp / "clone")
    items = _items(world)
    real = world.replies["sase"]
    reads = []

    def sase(argv: list[str]) -> object:
        if argv[1] == "agent":
            reads.append(argv)
            if len(reads) > 1 and clone.exists() is not moved and not world.agents:
                _agent(world, f"use {clone}")
        return real(argv)

    world.replies["sase"] = sase  # type: ignore[assignment]
    outcome = _delete(world, items)
    assert outcome.deleted == 0
    assert clone.exists()
    assert outcome.kept[0].reason == "named in an agent's instructions"


def _borrow(world: World, clone: Path, place: str = "stuff/borrower") -> Path:
    target = world.home / place
    target.parent.mkdir(parents=True, exist_ok=True)
    git(clone, "clone", "-q", "-s", str(clone), str(target))
    return target


def test_unlisted_borrower_keeps_the_clone(world: World, server: Path) -> None:
    clone = _clone(server, world.temp / "clone")
    target = _borrow(world, clone)
    outcome = _delete(world)
    assert outcome.deleted == 0 and clone.exists()
    source = target / ".git/objects/info/alternates"
    assert outcome.kept[0].reason == f"another repository borrows from it: {source}"
    source.write_text(f"{os.path.relpath(clone / '.git/objects', source.parents[1])}\n")
    assert _delete(world).deleted == 0
    source.write_text("# nothing\n/somewhere/else\n")
    assert _delete(world).deleted == 1


def test_borrower_that_appears_mid_move(world: World, server: Path) -> None:
    clone = _clone(server, world.temp / "clone")
    source = world.home / "late/.git/objects/info/alternates"

    def borrow() -> None:
        if not clone.exists() and not source.exists():
            world.text(source, f"{clone}/.git/objects\n")

    items = _items(world)
    session = world.session()
    rule = BY_ID[RULE]

    def watch(session: object) -> object:
        borrow()
        assert rule.watch
        return rule.watch(session)  # type: ignore[arg-type]

    outcome = world.deleter(session).run(
        RULE,
        YOUR_CALL,
        rule.limits,
        items,
        watch=watch,  # type: ignore[arg-type]
    )
    assert outcome.deleted == 0 and clone.exists()
    assert "borrows from it" in outcome.kept[0].reason


def test_clones_may_borrow_from_each_other(world: World, server: Path) -> None:
    one = _clone(server, world.temp / "work" / "one")
    two = world.temp / "work" / "two"
    git(one, "clone", "-q", "-s", str(one), str(two))
    git(two, "remote", "set-url", "origin", f"https://github.com/{ORIGIN}")
    assert _delete(world).deleted == 1


def test_incomplete_borrower_search_keeps_the_clone(world: World, server: Path) -> None:
    clone = _clone(server, world.temp / "clone")
    items = _items(world)
    closed = world.home / "closed"
    closed.mkdir()
    closed.chmod(0)
    try:
        outcome = _delete(world, items)
    finally:
        closed.chmod(0o700)
    assert outcome.deleted == 0 and clone.exists()
    assert outcome.kept[0].reason.startswith(f"cannot search {closed}")
    odd = world.text("odd/.git/objects/info/alternates", '"/a\\tb"\n')
    assert str(odd) in find_borrowers(world.session()).failure
    odd.unlink()
    (world.bin / "find").unlink()
    assert find_borrowers(world.session()).failure


def test_borrower_search_shares_out_big_trees(
    world: World, monkeypatch: pytest.MonkeyPatch
) -> None:
    monkeypatch.setattr("reclaim.borrowers._STARTS", 2)
    world.text("a/b/c/d/.git/objects/info/alternates", "/x\n")
    world.text("e/objects/ab/objects/info/alternates", "/loose\n")
    world.text("e/objects/abc/objects/info/alternates", "/y\n")
    found = find_borrowers(world.session())
    assert found.failure == ""
    assert sorted(lender for _, lender in found.loans) == ["/x", "/y"]


def test_folders_that_find_cannot_open(
    world: World, monkeypatch: pytest.MonkeyPatch
) -> None:
    """Ours hold the clone, because a repository could be inside. Others do not."""
    monkeypatch.setattr("reclaim.borrowers._STARTS", 1)
    closed = world.home / "a" / "b" / "closed"
    closed.mkdir(parents=True)
    closed.chmod(0)
    try:
        session = world.session()
        assert str(closed) in find_borrowers(session).failure
        session.host.uid += 1
        assert find_borrowers(session).failure == ""
    finally:
        closed.chmod(0o700)


@pytest.mark.parametrize(
    ("message", "harmless"),
    [
        ("/usr/bin/find: '/x/y': No such file or directory", True),
        ("find: /x/y: Not a directory", True),
        ("find: '/x/y': Input/output error", False),
        ("", False),
    ],
)
def test_what_find_may_complain_about(
    world: World, monkeypatch: pytest.MonkeyPatch, message: str, harmless: bool
) -> None:
    monkeypatch.setattr("reclaim.borrowers._STARTS", 1)
    session = world.session()
    world.host.run = lambda argv, **rest: Result(1, "", message)
    assert (find_borrowers(session).failure == "") is harmless


# ---- interrupted runs ----


def _interrupt(world: World, monkeypatch: pytest.MonkeyPatch) -> Report:
    def stop(path: str) -> list[str]:
        raise Stopped

    with monkeypatch.context() as patch:
        patch.setattr("reclaim.trash._remove", stop)
        with pytest.raises(Stopped):
            _delete(world)
    return scan(world, RULE)


def test_interrupted_clone_is_checked_again(
    world: World, server: Path, monkeypatch: pytest.MonkeyPatch
) -> None:
    clone = _clone(server, world.temp / "clone")
    (left,) = _interrupt(world, monkeypatch).rows[0].leftovers
    assert not clone.exists() and left.size > 0
    rule = BY_ID[RULE]
    saved = dict(world.github)
    world.github.clear()
    outcome = world.deleter(world.session()).finish(left, rule.watch, rule.verify)
    assert outcome.kept[0].reason == "GitHub could not be asked about it"
    world.github.update(saved)
    _agent(world, f"use {clone}")
    outcome = world.deleter(world.session()).finish(left, rule.watch, rule.verify)
    assert outcome.kept[0].reason == "named in an agent's instructions"
    world.agents = []
    outcome = world.deleter(world.session()).finish(left, rule.watch, rule.verify)
    assert (outcome.deleted, outcome.errors) == (1, [])
    assert Trash(world.host).interrupted() == ([], [])
