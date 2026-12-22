---
name: bob_claim
description:
  Use ONLY when the user explicitly assigns this agent one specific anchored Obsidian
  Bob task to deliver and `#bob(...)` was not used; attaches a tracking `bob` bead and
  Obsidian Agent Card via `sase bob claim`.
---

Before doing anything else, run this command to record that you are using this skill:

```bash
sase skill use bob_claim --reason "<one-line reason for using this skill>"
```

# Bob claim

Attach this run to the one Bob task the user assigned, through the guarded host-side
claim engine. The engine verifies a live root agent, routes the task to this run's SASE
project, pins the writer host, and drafts a tracking `bob` bead with an Obsidian Agent
Card — or refuses without mutating anything.

First, record the skill use (never include private vault text in `--reason`):

```sh
sase skill use bob_claim --reason "Attach assigned Bob task"
```

## Invoke ONLY on an explicit assigned task

Claim ONLY when every item holds:

- This agent is a root agent (not a native subagent helper).
- The user's prompt names one specific anchored Bob task: a `^block-id`, `[[note#^id]]`,
  `note:id`, or `"the ^id task in the <path> file"` locator.
- The prompt assigns that task as this run's deliverable: implement it, plan it, or
  deliver a requested research report for it.

Convert prose or a bare `^id` into a note-qualified locator when the note is known.
Never pass a bare ID, and never guess an ambiguous note. Examples:
`the ^x task in the ~/bob/sase.md file` → `sase:x`; a nested note becomes
`[[<vault-relative path without .md>#^x]]`. The claim command's `"<locator>"` must be
one of `note:id`, `[[note#^id]]`, or `path#^id`.

Never claim for background references, examples, dependency links, vault searches,
meta-prompts asking whether or how to build a task without delivering it, native
subagent helpers, or non-lead `#research_swarm` segments (only the `.final` lead claims;
other members keep working and the claim resolves for the swarm).

## Never create the tracking by hand

- NEVER run `sase bead create -T "task(bob)"`, `bob agents bind`, `bob agents update`,
  or edit `~/bob` Markdown files.
- NEVER edit vault files: `bob` writes every vault byte. Read-only `bob query` is fine.

## Claim, then follow the returned contract

```sh
sase bob claim "<locator>" --source skill --mode auto --if-writer -f json
```

Read the structured result (`status`, `reason`, `bead_id`, `mode`,
`delivery_instructions`) and act on it:

- `attached` / `already_attached`: this run owns `<bead_id>`. Follow the mode contract
  below using exactly that bead.
- `skipped` (`not_writer` or `research_swarm_non_lead`): continue the run normally
  without creating any bead. This host is not the task's writer, or another swarm member
  owns the claim.
- `conflict` / `refused`: do not retry, do not work around the refusal, and do not
  create a bead. Read `reason`/`message`, fix what it names if it names something
  fixable, and otherwise continue unbound or ask the user.

Mode contract for the returned `<bead_id>`:

- **Direct, code changes:** record the return and close through the finalizer:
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
- **Research swarm `.final` with `.linker` enabled:** record
  `sase bead return <bead_id> -o done -s "<summary>" -v "<verify>"`
  `-e <final_explicit_ref> -e <final_label>` and keep `<bead_id>` open
  (`bead_action: "keep"`); the `.linker` publishes the canonical report.
- **Research swarm `.final` with `linker=false`:** register the canonical `<name>.md`,
  record `sase bead return <bead_id> ... -e <file:explicit:<id>>`
  `-e research:<YYYYMM>/<name>/<name>.md`, and close `<bead_id>`.
