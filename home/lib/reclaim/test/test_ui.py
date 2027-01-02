"""The exact screen, and how answers are read."""

from __future__ import annotations

import re

import pytest

from reclaim.model import (
    DAY,
    GIB,
    MIB,
    Action,
    Candidate,
    Facts,
    Host,
    Item,
    Kept,
    Row,
    clean,
    human_age,
    human_size,
)
from reclaim.scanner import Report
from reclaim.ui import (
    WIDTH,
    Space,
    Style,
    details,
    parse_choice,
    prompt_text,
    screen,
    warning,
)

NOW = 1_800_000_000.0
SPACE = Space(free=281 * GIB, total=875 * GIB)

PLAIN = """\
 athena                                                281 GiB free of 875 GiB
 ##############################################---------------------  68% used
 Last run 2 days ago deleted 3.1 GiB

 SAFE                                        rebuilt when needed, or leftovers
  1  Old npx installs             2.1 GiB   14 not used for 30 days
  2  Old Claude Code versions     630 MiB   partial scan, 2 older, keeping th...

 YOUR CALL                                                       gone for good
  3  Browsers and models          2.0 GiB   huggingface, idle 44 days

 NEEDS SUDO
  4  Old snap versions            420 MiB   7 disabled

 SLOW                                                other tools' own cleaners
  5  Disk sweeper                       ?   about 4 min, last ran 52 minutes ago

 LEFT ALONE
      8.7 GiB  ~/tmp/old_tmp                   yours to judge, idle 71 days
            ?  3 stale app workspaces
                 review, then: sase workspace cleanup -p app -s
            ?  /var/tmp/sase-f7d384d3          changed 9 hours ago

 1 small row hidden (4 MiB). Use -v to include them.
 The scan ran out of time, so this may be incomplete: Old Claude Code versions.
 Use --scan-seconds to allow more.
"""


def _host() -> Host:
    return Host("/home/me", 1000, "linux", "athena", {}, now=lambda: NOW)


def _item(path: str, size: int, label: str = "") -> Item:
    facts = Facts(1, 1, 0, 0, 0, size, NOW - 44 * DAY, 0.0, 1, 0, "")
    return Item(Candidate("x", (path,), "/", label=label), (facts,))


def _report() -> Report:
    npx = Row("npx-installs", "Old npx installs", "safe", "14 not used for 30 days")
    npx.items = [_item("/home/me/.npm/_npx/a", int(2.1 * GIB))]
    versions = Row("old-versions", "Old Claude Code versions", "safe", partial=True)
    versions.summary = "2 older, keeping the current one"
    versions.items = [_item("/home/me/.local/share/claude/versions/1", 630 * MIB)]
    models = Row("browsers-models", "Browsers and models", "your-call")
    models.summary = "huggingface, idle 44 days"
    models.items = [_item("/home/me/.cache/huggingface/hub", 2 * GIB)]
    snaps = Row("old-snaps", "Old snap versions", "sudo", "7 disabled")
    argv = ("sudo", "snap", "remove", "core22", "--revision=1")
    snaps.actions = [Action("core22 revision 1", argv, 420 * MIB)]
    sweeper = Row("disk-sweeper", "Disk sweeper", "slow")
    sweeper.summary = "about 4 min, last ran 52 minutes ago"
    sweeper.actions = [Action("Disk sweeper", ("sweep",))]
    small = Row("crash-reports", "Crash reports", "your-call", hidden=True)
    small.items = [_item("/var/crash/x", 4 * MIB)]
    rows = [npx, versions, small, models, snaps, sweeper]
    for number, row in enumerate((row for row in rows if not row.hidden), 1):
        row.number = number
    kept = [
        Kept(
            "temp-files", "/var/tmp/sase-f7d384d3", "changed 9 hours ago", recent=True
        ),
        Kept("npx-installs", "/home/me/.npm/_npx/b", "used 1 day ago", recent=True),
        Kept(
            "",
            "3 stale app workspaces",
            "review, then: sase workspace cleanup -p app -s",
            notable=True,
        ),
        Kept(
            "",
            "~/tmp/old_tmp",
            "yours to judge, idle 71 days",
            size=int(8.7 * GIB),
            notable=True,
        ),
    ]
    return Report(rows, kept, 12.0, ["Old Claude Code versions"], 3)


LAST = "Last run 2 days ago deleted 3.1 GiB"


def test_plain_screen_is_exact() -> None:
    assert screen(_host(), SPACE, _report(), Style(), LAST) == PLAIN


def test_color_screen_says_the_same_and_fits() -> None:
    text = screen(_host(), SPACE, _report(), Style(color=True, fancy=True), LAST)
    assert "\033[1;32mSAFE\033[0m" in text
    bare = re.sub(r"\033\[[0-9;]*m", "", text)
    assert bare == PLAIN.replace("#", "█").replace("-----", "░░░░░").replace("░-", "░░")
    assert max(map(len, bare.splitlines())) <= WIDTH


def test_verbose_shows_every_reason() -> None:
    text = screen(_host(), SPACE, _report(), Style(), verbose=True)
    assert "used 1 day ago" in text
    assert "3 programs could only be partly inspected" in text


def test_verbose_groups_what_one_rule_kept_for_one_reason() -> None:
    report = _report()
    folder = "/home/me/.local/state/bob-cli/plugin-backups"
    rule, reason = "bob-plugin-backups", "newer than 14 days"
    report.kept += [
        Kept(rule, f"{folder}/{number}", reason, f"{folder}/{number}", MIB)
        for number in range(74)
    ]
    report.kept.append(Kept(rule, f"{folder}/odd", "not named like a backup"))
    text = screen(_host(), SPACE, report, Style(), verbose=True)
    shown = "Bob plugin backups: 74 items in ~/.local/state/bob-cli/plugin-backups"
    assert f"       74 MiB  {shown}\n" in text
    assert text.count(reason) == 1
    assert "plugin-backups/odd" in text
    # Notes have no rule, so equal reasons do not merge them.
    report.kept = [Kept("", name, "yours to judge") for name in ("a", "b")]
    text = screen(_host(), SPACE, report, Style(), verbose=True)
    assert text.count("yours to judge") == 2


def test_empty_screen() -> None:
    text = screen(_host(), SPACE, Report(), Style())
    assert "Nothing worth deleting." in text
    assert "SAFE" not in text


def test_prompt_names_what_enter_deletes() -> None:
    assert prompt_text(_report()) == (
        " Enter deletes 1-2 (2.7 GiB). Choose 1 3-5, ?5 for details, or q to quit."
    )
    assert max(map(len, prompt_text(_report()).splitlines())) <= WIDTH


def test_enter_means_shown_safe_rows_only() -> None:
    choice = parse_choice("\n", _report())
    assert (choice.kind, choice.numbers) == ("delete", [1, 2])


def test_enter_without_safe_rows_asks_again() -> None:
    report = _report()
    report.rows = report.rows[2:]
    assert parse_choice("\n", report).kind == "again"


@pytest.mark.parametrize(
    ("text", "kind", "numbers"),
    [
        (None, "quit", []),
        ("q\n", "quit", []),
        ("3\n", "delete", [3]),
        (" 1-2, 5 \n", "delete", [1, 2, 5]),
        ("?3\n", "details", [3]),
        ("? 3\n", "details", [3]),
        ("6\n", "again", []),
        ("0\n", "again", []),
        ("3-1\n", "again", []),
        ("?\n", "again", []),
        ("y\n", "again", []),
        ("\x1b[A\n", "again", []),
        ("\x0c\n", "again", []),
        ("\u00a0\n", "again", []),
        ("1;2\n", "again", []),
        ("\u0661\n", "again", []),
    ],
)
def test_answers(text: str | None, kind: str, numbers: list[int]) -> None:
    choice = parse_choice(text, _report())
    assert (choice.kind, choice.numbers) == (kind, numbers)
    assert "\x1b" not in choice.problem


def test_details_escape_control_characters() -> None:
    row = _report().rows[0]
    row.items = [_item("/home/me/.npm/_npx/\x1b[2Jevil\n", 5 * MIB)]
    text = "\n".join(details(row, _host()))
    assert "\x1b" not in text
    assert "~/.npm/_npx/\\x1b[2Jevil\\n" in text
    assert "44 days" in text


def test_details_can_be_cut_short() -> None:
    row = _report().rows[0]
    row.items = [_item(f"/x/{number}", 1000) for number in range(5)]
    assert "and 3 more" in details(row, _host(), limit=2)[-1]


def test_warning_names_losses_and_commands() -> None:
    rows = [row for row in _report().rows if row.number in (3, 4)]
    text = "\n".join(warning(rows, allowed=True))
    assert "you lose large downloads" in text
    assert "This runs: sudo snap remove core22 --revision=1" in text
    assert "Run this yourself:" in "\n".join(warning(rows, allowed=False))


def test_formatting() -> None:
    assert human_size(None) == "?"
    assert human_size(20 * MIB) == "20 MiB"
    assert human_size(1536 * MIB) == "1.5 GiB"
    assert human_age(3600) == "1 hour"
    assert human_age(59) == "under a minute"
    assert clean("a\udcffb") == "a\\xffb"
    assert clean("\u202egnp") == "\\u202egnp"
