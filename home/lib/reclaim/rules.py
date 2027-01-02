"""The table of everything reclaim knows how to clean.

To add a rule, write a finder that yields candidates, then add one entry here.
"""

from __future__ import annotations

import os
from collections.abc import Iterator
from dataclasses import dataclass
from typing import Callable

from reclaim import agents, clones, commands, finders, muse, projects
from reclaim.finders import Found
from reclaim.guards import Limits, Session
from reclaim.model import (
    DAY,
    MINUTE,
    SAFE,
    SLOW,
    SUDO,
    YOUR_CALL,
    Host,
    Item,
    Kept,
    Row,
    human_age,
)
from reclaim.trash import Verify, Watch

Finder = Callable[[Session], Iterator[Found]]
Chooser = Callable[
    [Session, list[Item], list[Kept], bool], tuple[list[Item], list[Kept]]
]


@dataclass(frozen=True)
class Rule:
    """One kind of thing that can be cleaned."""

    id: str
    title: str
    tier: str
    # Where it looks, for the README and the details view.
    where: str
    # Why these items are fine to offer, for the details view.
    reason: str
    summary: Callable[[Host, Row], str]
    limits: Limits = Limits()
    # None for build output, which one shared search of the projects finds.
    find: Finder | None = None
    # Decides about the rule's items as a group once all of them are known.
    choose: Chooser | None = None
    # Looks for remaining users of its items, just before and just after a move.
    watch: Watch | None = None
    # Checks clones again when an interrupted run is finished later.
    verify: Verify | None = None
    # What is lost, named before a Your Call, sudo or slow row runs.
    loses: str = ""
    # Bryan lets `--need` and agents run this rule without asking. Safe rules
    # never need to ask.
    authorized: bool = False
    # Many small entries, so scan it after everything else.
    last: bool = False


def _count(row: Row) -> str:
    return f"{len(row.items) + sum(len(left.names) for left in row.leftovers):,}"


def _counted(text: str) -> Callable[[Host, Row], str]:
    return lambda host, row: text.format(n=_count(row))


def _fixed(text: str) -> Callable[[Host, Row], str]:
    return lambda host, row: text


def _names(row: Row) -> str:
    names = [act.label for act in row.actions]
    names += [item.candidate.label for item in row.items if item.candidate.label]
    shown = list(dict.fromkeys(names))
    more = f" and {len(shown) - 2} more" if len(shown) > 2 else ""
    return ", ".join(shown[:2]) + more


def _idle(host: Host, item: Item) -> str:
    return human_age(host.now() - max(item.newest, item.used))


def _shortest_idle(host: Host, row: Row) -> str:
    if not row.items:
        return _count(row)
    newest = max(row.items, key=lambda item: max(item.newest, item.used))
    return _idle(host, newest)


def _swift_summary(host: Host, row: Row) -> str:
    return f"{_count(row)} idle for {_shortest_idle(host, row)}"


def _browser_summary(host: Host, row: Row) -> str:
    return f"{_names(row)}, idle {_shortest_idle(host, row)}"


def _cache_summary(host: Host, row: Row) -> str:
    names = [act.label.replace(" cache", "") for act in row.actions]
    if row.items:
        names.append("Homebrew downloads")
    return ", ".join(names)


def _trash_summary(host: Host, row: Row) -> str:
    downloads = host.path("Downloads")
    folders = [os.path.dirname(item.paths[0]) for item in row.items]
    installers = sum(1 for folder in folders if folder == downloads)
    return f"{len(folders) - installers} in the Trash, {installers} installers"


RULES = (
    Rule(
        "npx-installs",
        "Old npx installs",
        SAFE,
        "~/.npm/_npx",
        "npx installs these again when a command needs one",
        _counted("{n} not used for 30 days"),
        Limits(30 * DAY, unused=True),
        finders.find_npx,
        choose=finders.choose_npx,
    ),
    Rule(
        projects.PYTHON_CACHES,
        "Python tool caches",
        SAFE,
        "~/projects and idle SASE checkouts",
        "mypy, pytest, ruff and tox rebuild these, and Git ignores them",
        _counted("{n} in projects idle for a week"),
        Limits(7 * DAY, git=True),
    ),
    Rule(
        "old-versions",
        "Old coding agent versions",
        SAFE,
        "Claude Code, Codex and Grok version folders",
        "older than the version in use now",
        _counted("{n} older, keeping the current one"),
        find=finders.find_old_versions,
    ),
    Rule(
        commands.PACKAGE_CACHES,
        "Package manager caches",
        SAFE,
        "pip and Go build caches, plus uv, npm and Homebrew on a Mac",
        "each tool downloads or builds these again",
        _cache_summary,
        Limits(DAY),
        commands.find_package_caches,
    ),
    Rule(
        "bob-test-vaults",
        "Bob test vault caches",
        SAFE,
        "~/.cache/bob-cli/vault-cache",
        "the test vault each one describes no longer exists",
        _counted("{n} for vaults that are gone"),
        Limits(DAY),
        finders.find_test_vaults,
        last=True,
    ),
    Rule(
        projects.SWIFT_BUILDS,
        "Old SwiftPM builds",
        SAFE,
        "~/projects and idle SASE checkouts",
        "swift build creates these again, and Git ignores them",
        _swift_summary,
        Limits(7 * DAY, git=True),
    ),
    Rule(
        agents.RULE,
        "Finished agents' builds",
        SAFE,
        "~/.cache/sase/tmp/cargo-targets",
        "the agent run that built each one has ended, and nothing follows it",
        _counted("{n} from runs that ended"),
        Limits(30 * MINUTE),
        agents.find_finished_builds,
        watch=agents.watch_builds,
    ),
    Rule(
        "temp-files",
        "Temporary files",
        YOUR_CALL,
        "/tmp and /var/tmp, when they are on disk",
        "named like test or build scratch and untouched for a day",
        _counted("{n} test and build leftovers"),
        Limits(DAY, links=True),
        finders.find_temp_files,
        loses="scratch left by tests and builds",
        authorized=True,
    ),
    Rule(
        clones.RULE,
        "Landed clones",
        YOUR_CALL,
        "clones in /tmp and /var/tmp, when they are on disk",
        "untouched for a day, and GitHub has every commit and staged change",
        _counted("{n} with their Git work on GitHub"),
        Limits(DAY, links=True),
        clones.find_landed_clones,
        watch=clones.watch_clones,
        verify=clones.saved_problem,
        loses=(
            "files that Git ignores in those clones, such as builds and local "
            "settings, and old commits that only the reflog remembers"
        ),
        authorized=True,
    ),
    Rule(
        "crash-reports",
        "Crash reports",
        YOUR_CALL,
        "/var/crash, or DiagnosticReports on a Mac",
        "untouched for a week",
        _counted("{n} over 7 days old"),
        Limits(7 * DAY),
        finders.find_crash_reports,
        loses="the evidence of old crashes",
    ),
    Rule(
        muse.RULE,
        "Muse chats",
        YOUR_CALL,
        "~/.local/share/muse/sessions",
        "unused for 30 days, and no newer chat links to them",
        _counted("{n} not used for 30 days"),
        Limits(30 * DAY),
        muse.find_muse_chats,
        loses="those conversations; Muse search may still list them",
    ),
    Rule(
        "bob-plugin-backups",
        "Bob plugin backups",
        YOUR_CALL,
        "~/.local/state/bob-cli/plugin-backups",
        "over 14 days old and not one of the newest 20",
        _counted("{n} over 14 days old, newest 20 stay"),
        Limits(14 * DAY),
        finders.find_plugin_backups,
        loses="the option to restore plugins from those backups",
    ),
    Rule(
        "browsers-models",
        "Browsers and models",
        YOUR_CALL,
        "Hugging Face, Playwright and Puppeteer downloads",
        "unused for 30 days, and no installed tool asks for them",
        _browser_summary,
        Limits(30 * DAY, unused=True),
        finders.find_browsers_models,
        loses="large downloads that must be fetched again",
        authorized=True,
    ),
    Rule(
        "other-caches",
        "Other app caches",
        YOUR_CALL,
        "known cache folders in ~/.cache or ~/Library/Caches",
        "unused for 30 days",
        _browser_summary,
        Limits(30 * DAY, unused=True),
        finders.find_other_caches,
        loses="cached app data, so those apps start slowly once",
        authorized=True,
    ),
    Rule(
        "trash-installers",
        "Trash and installers",
        YOUR_CALL,
        "the Trash, and disk images and packages in ~/Downloads",
        "untouched for 30 days and not mounted",
        _trash_summary,
        Limits(30 * DAY),
        finders.find_trash_installers,
        loses="files that could still be restored from the Trash",
    ),
    Rule(
        "old-snaps",
        "Old snap versions",
        SUDO,
        "disabled snap revisions",
        "snap keeps these only to undo an update",
        lambda host, row: f"{len(row.actions)} disabled",
        find=commands.find_old_snaps,
        loses="the option to go back to the previous snap version",
    ),
    Rule(
        "apt-cache",
        "Downloaded packages",
        SUDO,
        "/var/cache/apt/archives",
        "apt downloads these again",
        _fixed("already installed"),
        find=commands.find_apt_cache,
        loses="nothing that apt cannot download again",
    ),
    Rule(
        "system-journal",
        "System journal",
        SUDO,
        "/var/log/journal",
        "over 400 MiB",
        _fixed("keeps the newest 300 MiB"),
        find=commands.find_journal,
        loses="the oldest system logs",
    ),
    Rule(
        "disk-sweeper",
        "Disk sweeper",
        SLOW,
        "this machine's scheduled sweeper",
        "runs now with its low-space limits",
        lambda host, row: commands.sweeper_summary(host),
        find=commands.find_sweeper,
        loses=(
            "build output, and on Linux also agent transcripts over 30 days old "
            "and scratch idle for 6 hours"
        ),
    ),
    Rule(
        "sase-cleanup",
        "SASE cleanup",
        SLOW,
        "everything SASE owns",
        "SASE decides what its own retention rules allow",
        _fixed("can take 10 minutes or more"),
        find=commands.find_sase_cleanup,
        loses="old SASE run history and artifacts",
    ),
)

BY_ID = {rule.id: rule for rule in RULES}


def authorized_rules() -> list[str]:
    """What `--need` always cleans: Safe rules and the ones Bryan authorized."""
    return [rule.id for rule in RULES if rule.tier == SAFE or rule.authorized]


def slow_cleaners() -> list[str]:
    """What `--need` runs next, one at a time, while space is still short."""
    return [rule.id for rule in RULES if rule.tier == SLOW]
