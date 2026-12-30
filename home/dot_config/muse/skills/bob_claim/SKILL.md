---
name: bob_claim
description:
  Use ONLY when the user explicitly assigns this agent one specific anchored Obsidian
  Bob task to deliver (and `#bob(...)` was not used), OR asks in plain words to finish
  an existing Bob bead or its plan; attaches or takes over the tracking `bob` bead and
  Obsidian Agent Card via `sase bob claim`. Never use when only reading, inspecting, or
  referencing a task, bead, or plan.
---

Before doing anything else, run this command to record that you are using this skill:

```bash
sase skill use bob_claim --reason "<one-line reason for using this skill>"
```

# Bob claim

Attach this run to the one Bob task, existing Bob bead, or plan the user assigned to
deliver, through the guarded host-side claim engine. For a fresh task locator, the
engine verifies a live root agent, routes the task to this run's SASE project, pins the
writer host, and drafts a tracking `bob` bead with an Obsidian Agent Card. For an
existing Bob bead ID or a plan, it applies SASE's takeover rule, binds this turn to the
bead, resumes a Failed card and ledger row, and prints the return instructions — or
refuses without mutating anything.

First, record the skill use (never include private vault text in `--reason`):

```sh
sase skill use bob_claim --reason "Attach assigned Bob task or finish Bob bead"
```

## Invoke ONLY on an explicit assigned task, Bob bead, or plan to finish

Claim ONLY when every item holds:

- This agent is a root agent (not a native subagent helper) and is not already bound to
  a different bead.
- The user's prompt names ONE of:
  - one specific anchored Bob task: a `^block-id`, `[[note#^id]]`, `note:id`, or
    `"the ^id task in the <path> file"` locator;
  - one specific Bob bead ID (e.g. `bob-cli-1`, `fleet-4l`); or
  - a plan file or plan ref (e.g. `plan:202612/my_plan.md`, `/path/to/plan.md`,
    `202612/my_plan`, or its name) that belongs to a Bob bead.
- The prompt assigns that task, Bob bead, or plan as this run's deliverable: implement
  or finish it, plan it, or deliver a requested research report for it.

When claiming a task locator, convert prose or a bare `^id` into a note-qualified
locator when the note is known. Never pass a bare block ID, and never guess an ambiguous
note. Examples: `the ^x task in the ~/bob/sase.md file` → `sase:x`; a nested note
becomes `[[<vault-relative path without .md>#^x]]`. When claiming an existing Bob bead
or its plan, pass the full bead ID or the plan ref/path directly.

NEVER claim when only reading, inspecting, explaining, summarizing, or checking the
status of a Bob task, Bob bead, or plan. Never claim for background references,
examples, dependency links, vault searches, non-Bob beads, meta-prompts asking whether
or how to build a task without delivering it, native subagent helpers, or
`#research_swarm` segments that do not own the bead. The `.plan` planner owns it when
the swarm has one, else the `.final` lead. Only the owner claims; other members keep
working and the claim resolves for the swarm.

## Never create or take over the tracking by hand

- NEVER run `sase bead create -T "task(bob)"`, `sase bead update ... -a ...`,
  `bob agents bind`, `bob agents update`, or edit `~/bob` Markdown files.
- NEVER edit vault files: `bob` writes every vault byte. Read-only `bob query` is fine.
  The one exception is a question task's answer, which `sase bob answer` writes through
  `bob`.

## Claim, then follow the returned contract

```sh
sase bob claim "<target>" --source skill --mode auto --if-writer -f json
```

`<target>` is a note-qualified task locator (`note:id`, `[[note#^id]]`, or `path#^id`),
a full Bob bead ID (`bob-cli-1`), or a plan (`plan:202612/name.md`, path, or name).

Read the structured result (`status`, `reason`, `bead_id`, `mode`, `notice`,
`delivery_instructions`) and act on it:

- `attached` / `already_attached`: this run owns `<bead_id>`. If `notice` is present,
  read what the earlier agent did and inspect any saved work it names before repeating
  anything. Follow `delivery_instructions` and the mode contract below using exactly
  `<bead_id>`.
- `skipped` (`not_writer` or `research_swarm_non_lead`): continue the run normally
  without creating any bead. This host is not the task's writer, or another swarm
  member, named in `message`, owns the claim.
- `conflict` / `refused`: do not retry, do not work around the refusal, and do not
  create or reassign a bead by hand. Read `reason`, `message`, and `hint` (for example,
  another live agent still owns the bead, the bead is closed or declined, it is not a
  Bob task, or this agent is already bound to another bead), and stop or report the
  refusal to the user.

**Question tasks.** When `delivery_instructions` gives a `sase bob answer` command, the
task is a question, and its answer belongs on the Bob task. Run that command wherever
the contract below says `sase bead return … -o done`:

```sh
sase bob answer <bead_id> '<the answer, in one line>' -n '<detail>' -e <evidence>
```

It writes the answer, signs it, and records the bead's return. If it fails, fix what it
reports and run it again. Keep the answer out of the bead and its close note. sase
refuses a `done` close without the answer. If you cannot find it, or Bryan already
answered, record a `partial` or `declined` return instead.

Mode contract for the returned `<bead_id>`:

- **Direct, code changes (or finishing an approved plan):** record the return and close
  through the finalizer:
  `sase bead return <bead_id> -o done -s "<summary>" -v "<verify>"` `-e <evidence>` plus
  `/sase_final` with `bead_action: "close"`.
- **Direct, no-code turn:** `sase bead return <bead_id> ...` then
  `sase bead close <bead_id> --note "<summary>"`.
- **Plan escalation (`/sase_plan`):** propose the plan normally; the child epic or tale
  links to `<bead_id>` automatically through `agent_meta.json["bead_id"]`. Keep
  `<bead_id>` open (`bead_action: "keep"`) while proposing. Make the plan's final step
  record `sase bead return <bead_id> -o … -s … -v … -e …` and close `<bead_id>` through
  the coder's `/sase_final` with `bead_action: "close"` (the approved coder inherits the
  bead).
- **Research swarm `.plan` (planning swarm):** follow the plan escalation contract
  above; the lead and linker never touch `<bead_id>`. If the report recommends not
  building, propose no plan: record
  `sase bead return <bead_id> -o done -s "<summary>" -v "<verify>"`
  `-e <report file:explicit ref> -e <report research: label>`, then
  `sase bead close <bead_id> --note "<summary>"`. Keep `<bead_id>` open while handing
  off a question. With a missing or ambiguous report, record no `done` return and leave
  it open.
- **Research swarm `.final` with `.linker` enabled, no planner:** record
  `sase bead return <bead_id> -o done -s "<summary>" -v "<verify>"`
  `-e <final_explicit_ref> -e <final_label>` and keep `<bead_id>` open
  (`bead_action: "keep"`); the `.linker` publishes the canonical report.
- **Research swarm `.final` with `linker=false`, no planner:** register the canonical
  `<name>.md`, record `sase bead return <bead_id> ... -e <file:explicit:<id>>`
  `-e research:<YYYYMM>/<name>/<name>.md`, and close `<bead_id>`.
