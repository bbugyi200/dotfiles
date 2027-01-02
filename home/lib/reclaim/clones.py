"""Find idle clones in /tmp whose Git work is already on GitHub.

A clone's own record of GitHub can be stale, so GitHub itself is asked for its
branches and tags. Everything the clone holds must be reachable from those.
Git reads the clone without its settings running anything, fetching anything
or writing to it. Anything unclear keeps the clone.
"""

from __future__ import annotations

import os
import re
import stat
from collections.abc import Iterator
from dataclasses import dataclass, field
from typing import Callable

from reclaim.agents import read_agents
from reclaim.borrowers import find_borrowers
from reclaim.finders import Found, temp_entries, temp_service
from reclaim.guards import Session, empty_marker
from reclaim.model import Ask, Candidate, Kept, Result, inside
from reclaim.workspaces import find_program

RULE = "landed-clones"
_STRAY = "holds files outside its clones"
_UNCLEAR = "Git could not check it"
_SHA = re.compile(r"[0-9a-f]{40}|[0-9a-f]{64}")
_ORIGIN = re.compile(
    r"(?:https://(?:[^/@\s]+@)?github\.com/|ssh://git@github\.com/|git@github\.com:)"
    r"([A-Za-z0-9-]+)/([A-Za-z0-9._-]+?)(?:\.git)?/?"
)
# Settings that cannot run a program or hide a change. Others keep the clone.
_SETTINGS = re.compile(
    r"core\.(?:repositoryformatversion|filemode|bare|logallrefupdates|ignorecase"
    r"|precomposeunicode|symlinks|hookspath|untrackedcache)"
    r"|remote\..+\.(?:url|fetch|pushurl|tagopt|prune|promisor|partialclonefilter)"
    r"|remote\.pushdefault"
    r"|extensions\.(?:objectformat|partialclone|refstorage)"
    r"|(?:branch|user|gc|maintenance|advice|color|push|pull|sase)\..+"
    r"|submodule\..+\.(?:url|active)|fetch\.writecommitgraph"
)
# What Git leaves in .git while a merge, rebase or similar is unfinished.
_UNFINISHED = frozenset(
    {
        "MERGE_HEAD",
        "MERGE_AUTOSTASH",
        "CHERRY_PICK_HEAD",
        "REVERT_HEAD",
        "REBASE_HEAD",
        "BISECT_LOG",
        "BISECT_START",
        "rebase-merge",
        "rebase-apply",
        "sequencer",
        "index.lock",
        "HEAD.lock",
    }
)
# These replace whatever the clone's own settings say.
_OVERRIDES = (
    "core.fsmonitor=false",
    "core.untrackedCache=false",
    "core.hooksPath=/dev/null",
    "core.trustctime=true",
    "core.checkStat=default",
    "core.fileMode=true",
    "core.symlinks=true",
    "core.commitGraph=false",
)
# Limits on how much one clone may ask of this machine.
_MOST_REFS = 12_000
_MOST_STAGED = 2_000
_MOST_COMMITS = 2_000


# ---- finding clones ----


def find_landed_clones(session: Session) -> Iterator[Found]:
    for root, name in temp_entries(session):
        if isinstance(name, Kept):
            yield Kept(RULE, name.label, name.reason)
            continue
        path = os.path.join(root, name)
        problem = temp_service(name)
        if problem:
            yield Kept(RULE, path, problem, path)
            continue
        clones, problem = clones_in(session, path)
        if problem:
            yield Kept(RULE, path, problem, path)
        elif clones:
            check = _clone_check(path, clones)
            yield Candidate(RULE, (path,), root, check=check, clones=clones)


def clones_in(session: Session, top: str) -> tuple[tuple[str, ...], str]:
    """Clones at or below `top`, as relative paths, and why they must stay.

    A folder without clones has neither, and is no concern of this rule.
    """
    try:
        if not stat.S_ISDIR(os.lstat(top).st_mode):
            return (), ""
    except OSError:
        return (), ""
    clones: list[str] = []
    problem = ""
    stack = [(".", False)]
    while stack:
        session.check_time()
        folder, within = stack.pop()
        try:
            with os.scandir(os.path.join(top, folder)) as scan:
                entries = {entry.name: entry for entry in scan}
            marker = entries.pop(".git", None)
            if marker and not empty_marker(marker.stat(follow_symlinks=False)):
                clones.append(os.path.normpath(folder))
                problem = problem or _layout_problem(marker.path)
                within = True
            folders = [
                name
                for name, entry in entries.items()
                if entry.is_dir(follow_symlinks=False)
            ]
        except OSError:
            problem = problem or "holds a folder that cannot be read"
            continue
        if not within and len(folders) < len(entries):
            # Nothing here can be offered, so do not search the rest of it.
            near = (os.path.join(top, folder, name, ".git") for name in folders)
            found = clones or any(map(_marks_repo, near))
            return (), _STRAY if found else ""
        # Visit siblings in name order even when scandir returns them differently.
        folders.sort(reverse=True)
        stack += [(os.path.join(folder, name), within) for name in folders]
    return (tuple(sorted(clones)), problem) if clones else ((), "")


def _marks_repo(marker: str) -> bool:
    try:
        return not empty_marker(os.lstat(marker))
    except OSError:
        return False


def _layout_problem(marker: str) -> str:
    """Require a whole repository that stores everything in its own .git folder."""
    if not stat.S_ISDIR(os.lstat(marker).st_mode):
        return "holds a linked checkout, not a whole clone"
    names = set(os.listdir(marker))
    for name, kind in (
        ("HEAD", stat.S_ISREG),
        ("config", stat.S_ISREG),
        ("objects", stat.S_ISDIR),
        ("refs", stat.S_ISDIR),
    ):
        if name not in names or not kind(os.lstat(os.path.join(marker, name)).st_mode):
            return "holds an incomplete Git repository"
    if names & {"commondir", "gitdir", "config.worktree"}:
        return "holds a linked checkout, not a whole clone"
    if names & _UNFINISHED:
        return "a Git operation in it is unfinished"
    if "worktrees" in names and os.listdir(os.path.join(marker, "worktrees")):
        return "other worktrees use its repository"
    if "modules" in names:
        return "holds Git submodules"
    if "lfs" in names:
        return "uses Git LFS, which was not checked"
    if os.path.lexists(os.path.join(marker, "info", "grafts")):
        return "its Git history was altered locally"
    return ""


def _clone_check(path: str, known: tuple[str, ...]) -> Callable[[Session], str]:
    def check(session: Session) -> str:
        problem = saved_problem(session, path, known)
        if problem:
            return problem
        # Borrowers take too long for a scan. `watch_clones` looks for them.
        return read_agents(session).names(_spellings(path))

    return check


def saved_problem(session: Session, path: str, known: tuple[str, ...]) -> str:
    """Why the clones in `path` may hold work that is not on GitHub, or ""."""
    clones, problem = clones_in(session, path)
    if problem:
        return problem
    if clones != known:
        return "its clones changed while being checked"
    for clone in clones:
        problem = _repo_problem(session, os.path.normpath(os.path.join(path, clone)))
        if problem:
            return problem if clone == "." else f"{clone}: {problem}"
    return ""


def watch_clones(session: Session) -> Ask:
    """Look again for users of the clones, just before and just after they move."""
    borrowers = find_borrowers(session)
    agents = read_agents(session, fresh=True)

    def ask(old: str, new: str) -> str:
        named = agents.names(_spellings(old) + _spellings(new))
        return named or borrowers.problem([old, new])

    return ask


def _spellings(path: str) -> list[str]:
    """macOS writes /private/tmp as /tmp too."""
    private = "/private"
    return [path[len(private) :] if inside(path, private) else path]


# ---- asking Git ----


@dataclass
class _Repo:
    """One clone, read by Git without trusting its settings."""

    session: Session
    git: str
    path: str
    # Another clone of the same repository on this machine, or "".
    helper: str = ""
    _env: dict[str, str] = field(default_factory=dict)

    def run(self, *words: str, limit: float = 60) -> Result:
        argv = [self.git, "--no-optional-locks", "--no-replace-objects"]
        argv += ["--literal-pathspecs", "-C", self.path]
        argv += [f"--git-dir={self.path}/.git", f"--work-tree={self.path}"]
        for setting in _OVERRIDES:
            argv += ["-c", setting]
        env = _clean_environment(self.session)
        # Older versions of Git know only the second way to stop lazy fetching.
        env.update(GIT_NO_LAZY_FETCH="1", GIT_ALLOW_PROTOCOL="none")
        if self.helper:
            env["GIT_ALTERNATE_OBJECT_DIRECTORIES"] = f"{self.helper}/.git/objects"
        timeout = self.session.time_left(limit)
        return self.session.host.run([*argv, *words], timeout=timeout, env=env)


def _clean_environment(session: Session) -> dict[str, str]:
    env = {
        key: value
        for key, value in session.host.environ.items()
        if not key.startswith("GIT_") and key != "SSH_ASKPASS"
    }
    env.update(GIT_OPTIONAL_LOCKS="0", GIT_TERMINAL_PROMPT="0", LC_ALL="C")
    return env


def _repo_problem(session: Session, path: str) -> str:
    """Why this one clone must stay, or ""."""
    git = find_program(session.host, "git")
    if not git:
        return "Git is not available to check it"
    origin, problem = _origin(session, git, path)
    if problem:
        return problem
    repo = _Repo(session, git, path)
    refs, problem = _local_refs(repo)
    if problem:
        return problem
    staged, problem = _staged_changes(repo)
    if problem:
        return problem
    github = _ask_github(session, git, origin)
    if github is None:
        return "GitHub could not be asked about it"
    repo.helper = _helper(session, git, origin, path)
    return _unsaved(repo, refs, staged, github)


def _origin(session: Session, git: str, path: str) -> tuple[str, str]:
    """The clone's GitHub "owner/name", and why its settings cannot be trusted."""
    config = os.path.join(path, ".git", "config")
    argv = [git, "-C", "/", "config", "--file", config, "--no-includes", "-z", "--list"]
    env = _clean_environment(session)
    result = session.host.run(argv, timeout=session.time_left(20), env=env)
    if not result.ok:
        return "", "its Git settings could not be read"
    urls = []
    for entry in result.out.split("\0"):
        key, _, value = entry.partition("\n")
        if not key:
            continue
        if not _SETTINGS.fullmatch(key.lower()):
            return "", f"has an unusual Git setting, {key}"
        if key.lower() == "core.bare" and value.lower() != "false":
            return "", "its Git settings say it has no files"
        if key == "remote.origin.url":
            urls.append(value)
    match = _ORIGIN.fullmatch(urls[0]) if len(urls) == 1 else None
    if not match or match[2] in (".", ".."):
        return "", "its origin is not one GitHub repository"
    return f"{match[1]}/{match[2]}", ""


@dataclass
class _Refs:
    """Everything that names history in a clone."""

    commits: set[str]
    # Tag objects and other things that only an identical ref can vouch for.
    objects: set[str]


def _local_refs(repo: _Repo) -> tuple[_Refs, str]:
    refs = _Refs(set(), set())
    head = repo.run("rev-parse", "--verify", "--quiet", "HEAD^{commit}")
    sha = head.out.strip()
    if not head.ok or not _SHA.fullmatch(sha):
        return refs, "has no current commit"
    refs.commits.add(sha)
    form = "--format=%(objectname) %(objecttype) %(refname)"
    listed = repo.run("for-each-ref", form)
    # Git only warns about a broken ref.
    if not listed.ok or listed.err.strip():
        return refs, "has a broken Git ref"
    for line in listed.out.splitlines():
        sha, kind, name = line.split(" ", 2)
        if name == "refs/stash":
            return refs, "has stashed changes"
        (refs.commits if kind == "commit" else refs.objects).add(sha)
    # Where the last reset, merge or rebase started.
    if os.path.lexists(os.path.join(repo.path, ".git", "ORIG_HEAD")):
        before = repo.run("rev-parse", "--verify", "--quiet", "ORIG_HEAD^{commit}")
        sha = before.out.strip()
        if not before.ok or not _SHA.fullmatch(sha):
            return refs, "has a broken Git ref"
        refs.commits.add(sha)
    return refs, ""


def _staged_changes(repo: _Repo) -> tuple[dict[str, str], str]:
    """Staged paths with their mode and content, "" for a deletion.

    Anything else that differs from the last commit is a reason to stay.
    """
    hidden = repo.run("ls-files", "-v", "-z")
    if not hidden.ok:
        return {}, _UNCLEAR
    if any(entry[0] not in "HM" for entry in hidden.out.split("\0") if entry):
        return {}, "its index hides some files from Git"
    status = repo.run(
        "status",
        "--porcelain=v2",
        "-z",
        "--no-renames",
        "--untracked-files=all",
        "--ignore-submodules=none",
        limit=120,
    )
    if not status.ok:
        return {}, _UNCLEAR
    staged = {}
    for entry in status.out.split("\0"):
        if not entry:
            continue
        if entry[0] == "?":
            return {}, "has files that Git does not track"
        if entry[0] == "u":
            return {}, "has an unresolved conflict"
        fields = entry.split(" ", 8)
        if entry[0] != "1" or len(fields) != 9:
            return {}, _UNCLEAR
        change, mode, sha, path = fields[1], fields[4], fields[7], fields[8]
        if change[1] != ".":
            return {}, "has changes that are not committed"
        staged[path] = "" if change[0] == "D" else f"{mode} {sha}"
    if len(staged) > _MOST_STAGED:
        return {}, "has too many staged changes to check"
    return staged, ""


@dataclass
class _GitHub:
    """What GitHub says right now."""

    # The commit or object that each branch and tag leads to.
    tips: set[str]
    # Every object a branch or tag names directly.
    named: set[str]
    default: str


def _ask_github(session: Session, git: str, origin: str) -> _GitHub | None:
    """List GitHub's branches and tags from outside the clone. None if unclear."""
    url = f"https://github.com/{origin}.git"
    argv = [git, "-C", "/", "ls-remote", "--symref", url]
    argv += ["HEAD", "refs/heads/*", "refs/tags/*"]
    env = _clean_environment(session)
    env.update(
        GIT_ALLOW_PROTOCOL="https:ssh",
        GIT_ASKPASS="/bin/false",
        GIT_SSH_COMMAND="ssh -oBatchMode=yes -oConnectTimeout=10",
    )
    result = session.host.run(argv, timeout=session.time_left(30), env=env)
    if not result.ok:
        return None
    found: dict[str, str] = {}
    branch = ""
    for line in result.out.splitlines():
        value, _, name = line.partition("\t")
        if value.startswith("ref: "):
            branch = value[5:] if name == "HEAD" else branch
        elif not _SHA.fullmatch(value):
            return None
        elif name == "HEAD" or name.startswith(("refs/heads/", "refs/tags/")):
            found[name] = value
    default = found.get(branch, "")
    if not default or found.pop("HEAD", "") != default or len(found) > _MOST_REFS:
        return None
    # "name^{}" is the commit that an annotated tag leads to.
    tips = {sha for name, sha in found.items() if name + "^{}" not in found}
    return _GitHub(tips, set(found.values()), default)


def _helper(session: Session, git: str, origin: str, path: str) -> str:
    """SASE's primary checkout of the same repository, which has newer history."""
    for row in session.workspaces.rows:
        folder = str(row.get("checkout_dir") or "")
        if "primary" not in (row.get("role"), row.get("materialization")):
            continue
        # Git splits this variable at colons and reads quotes specially.
        if not folder.startswith("/") or re.search(r'[:"\n]', folder):
            continue
        if folder == path or not os.path.isdir(os.path.join(folder, ".git")):
            continue
        name, problem = _origin(session, git, folder)
        if not problem and name.lower() == origin.lower():
            return folder
    return ""


def _unsaved(repo: _Repo, refs: _Refs, staged: dict[str, str], github: _GitHub) -> str:
    """What this clone holds that GitHub does not, or ""."""
    if refs.objects - github.named:
        return "has a tag that is not on GitHub"
    # GitHub can be ahead of every copy here. Only use commits that are present.
    present = repo.run(
        "rev-list", "--no-walk", "--ignore-missing", *sorted(github.tips)
    )
    tips = present.out.split()
    if not present.ok or not all(_SHA.fullmatch(sha) for sha in tips):
        return _UNCLEAR
    if not tips:
        return "no copy of GitHub's current commits is on this machine"
    wanted = sorted(refs.commits - set(tips))
    if wanted:
        argv = ["rev-list", "--max-count=1", *wanted, "--not", *tips]
        missing = repo.run(*argv)
        if not missing.ok:
            return _UNCLEAR
        if missing.out.strip():
            return "has commits that are not known to be on GitHub"
    return _unsaved_staged(repo, staged, tips, github.default) if staged else ""


def _unsaved_staged(
    repo: _Repo, staged: dict[str, str], tips: list[str], default: str
) -> str:
    """Look for one commit on GitHub that has every staged change at once."""
    if default not in tips:
        return "GitHub's default branch has commits this machine lacks"
    paths = sorted(staged)
    gone = [path for path in paths if not staged[path]]
    if gone:
        files = _files(repo, default, gone)
        if files is None:
            return _UNCLEAR
        if any(path in files for path in gone):
            return "stages a deletion that GitHub's default branch does not have"
    # Every state these paths ever had together starts at one of these commits.
    words = ["rev-list", "--full-history", f"--max-count={_MOST_COMMITS}", *tips]
    listed = repo.run(*words, "--", *paths, limit=120)
    if not listed.ok:
        return _UNCLEAR
    for commit in [default, *listed.out.split()]:
        files = _files(repo, commit, paths)
        if files is None:
            return _UNCLEAR
        if all(files.get(path, "") == staged[path] for path in paths):
            return ""
    return "has staged changes that no commit on GitHub holds together"


def _files(repo: _Repo, commit: str, paths: list[str]) -> dict[str, str] | None:
    """Mode and content of those paths in one commit. None when Git fails."""
    listed = repo.run("ls-tree", "-r", "-z", "--full-tree", commit, "--", *paths)
    if not listed.ok:
        return None
    files = {}
    for entry in listed.out.split("\0"):
        if entry:
            about, _, path = entry.partition("\t")
            mode, _, sha = about.split(" ")
            files[path] = f"{mode} {sha}"
    return files
