---
name: sase_run
description:
  Request a SASE agent launch through LaunchApproval instead of spawning directly.
---

Before doing anything else, run this command to record that you are using this skill:

```bash
sase skill use sase_run --reason "<one-line reason for using this skill>"
```

Use this skill when you need to start another SASE agent from inside a running agent.
Agent-initiated launches must be requested through `LaunchApproval`.

Do not run `sase run` or `sase run -d` directly from an agent. Those paths are for
user-initiated launches.

## Request A Launch

Write a JSON request file:

```json
{
  "schema_version": 1,
  "prompt": "+sase\n%i(reviewer)\nReview the proposed implementation and report issues.",
  "reason": "Need a reviewer helper before continuing.",
  "approval": "required",
  "max_slots": 1,
  "requester_continuation": {
    "mode": "resume_requester",
    "checkpoint": "Inspect the launch result, then continue the current assignment.",
    "required": true
  }
}
```

Then submit it:

```bash
sase launch request -f launch_request.json -o json
```

Run this command in the foreground and wait for the process to exit on its own. Never
invoke it with a yield window, a background flag, or any early-return timeout: an early
return with no descriptor does not mean the request was created, it means you stopped
watching before the CLI made its first durable write, and nothing was created. Never
wrap the command in `timeout`, a pipe, or a background job.

Read the descriptor and check its `status` before deciding what happens next.

When the descriptor says `"status": "staged"`, the LaunchApproval gate has not been
published yet. Nothing starts until this turn ends: finish through `/sase_final` so host
finalizers can settle before publication. Do not wait for your own staged launch
request. Print the descriptor, then stop. The host publishes the gate after this turn
completes; it does not spawn an agent unless the approver accepts the request and host
dispatch succeeds.

If the descriptor has no staged status, the request was not handed off — read the output
and continue or retry. An error, unexpected output, or empty result does not mean the
request was created. It does not spawn an agent unless the approver accepts the request
and host dispatch succeeds.

The pending request lives in SASE's neutral `interaction_requests/launch/<request-id>/`
layout. Every terminal option uses the bundle's hash-verified command; do not write the
legacy launch-request tree or execute a command from the request bundle yourself.

Set `max_slots` to at least the number of agents the prompt starts; otherwise the
request fails with `max_slots_exceeded`, whose message gives the real count. Each `---`
segment outside fenced code starts one agent, and macro swarms, `%repeat`, and
`%{a | b}` alternations multiply that.

## Compose The Requested Prompt

The requested prompt is a full sase prompt: `%` directives and `#` macro references all
work. Before submitting, think hard about the workspace and wait choices below; they
determine where the agent runs and which changes it sees.

### VCS Workspace macro

Prompts that are not agent-session attachments should normally start with a VCS
workspace reference:

- `+<project>` (a project tag, e.g. `+sase`), `#gh:<ref>` (GitHub), `#git:<ref>` (bare
  git), or another ref registered by an installed workspace plugin.
- `<project>` is a project name, key, or alias, matched case-insensitively. Use a Patch
  name (`#gh:my_change`) only when the agent must continue that existing PR branch, or
  `#gh:@agent` to target the Patch created by the named agent. Patches, `owner/repo`,
  `@agent`, and new projects keep their `#gh:`/`#git:` spelling.
- Put the reference at the start of its `---` segment or `%{a | b}` branch. Only
  whitespace, directives, and macro references may come before it. A reference after
  other text would still pick the workspace, so the request is refused.
- A prompt with no workspace reference defaults to `#git:home`, which is usually wrong
  for repo work.
- Session-attach launches (`%i(suffix, session=parent)`) inherit the parent's workspace
  and Patch; do not add a workspace reference to them.

### Wait Directive

`%w(<agent>)` parks the launch until the named agent completes successfully. The
workspace is checked out only after the wait resolves, so the new agent sees the awaited
agent's landed changes. `%w(@<tribe>)` instead binds to the next agent or clan launched
into that tribe after the waiting launch. Think hard about whether you need it:

- Wait on your own agent name (from `$SASE_AGENT_NAME`) when the new agent must build on
  changes this run has not landed yet; wait on another agent's name when it depends on
  that agent instead.
- Omit `%w` when the work is independent, so the agent starts immediately.
- Failed or killed runs never satisfy `%w`; the launch stays parked until a successful
  run of that name exists.
- `%w(time=10m)` defers by time instead; arguments compose: `%w(planner, time=5m)`.
- A tribe wait binds to the earliest qualifying successful entity launched after the
  waiter. For a clan, every member must complete successfully.
- In sase's TUI, tribe waits use their own `[tribes]` lane: a known entity appears as
  `@tribe → name` with its status badge, while a wait with no qualifying launch yet
  appears as `@tribe (next launch)`.

### Other macros

`#name` / `#name(args)` references expand reusable templates and multi-step workflows:
they can inject prompt text, run python/bash steps, set environment variables, and split
work across multiple agents. Rollover workflows `#commit`, `#propose`, and `#pr(<name>)`
control how the launched agent's changes land. Discover what is available with
`sase macro list`; read one with `sase macro show <name>`.

`#fork:<agent>` continues from one agent's chat. `#fork:<clan>` injects every clan
member's sanitized prompts plus reply outcome, model, launch time, size statistics, and
transcript path; full member replies are intentionally omitted so the child can open
only the transcripts it needs. `#fork:@<tribe>` implies the matching tribe wait and then
forks the same next entity, using the lean clan block when that entity is a clan. For an
agent parent, `#fork(parent, target=turn)` pins the current turn, waits for it to
finish, and limits history to that turn and earlier session turns. Omit `target` for the
whole session when `parent` is bare, or for that one member when `parent` is an exact
`--<suffix>` name.

### Literal Directive Text

The requested prompt is parsed again at dispatch: every `+<project>` tag, `%` directive,
and `#` reference in it is live, even mid-sentence. A stray `%m` mention fails the
launch after approval. To mention prompt syntax without using it:

- Put the token in backticks: `` `+<project>` ``, `` `#commit` ``, `` `%model` ``.
  Inline code is never parsed.
- Put longer examples in a fenced code block, which is never parsed either.
- Or enclose a prose region between `%macros_enabled:false` and `%macros_enabled:true`
  marker lines; the markers are stripped before the launched agent sees the prompt.
- Otherwise name the syntax in words ("the model directive") instead of writing the
  token.

Do not preflight with `sase macro expand`: it can run workflow setup steps, including
`#gh` ones that change a workspace. `sase launch request` checks the prompt without
running anything.

## Requester Continuation

Agent-origin launch requests default to
`requester_continuation.mode = "resume_requester"`. The gate turn resumes this requester
after `approve`, `reject`, `timeout`, or gate `failed` settlements and passes along the
gate decision, reviewer feedback, dispatch status, typed launch results, assignment
bead, workspace identity, agent session identity, and checkpoint. A user stop
(`stopped`) is terminal and must not resurrect the agent session.

Set `checkpoint` to the exact point the resumed requester should pick up from. On
rejection, timeout, or approval dispatch failure, the resumed requester should report or
revise deliberately; it must not silently re-request the same refused launch.

Use an explicit terminal handoff only when the requested launch is meant to take over:

```json
{
  "requester_continuation": {
    "mode": "terminal_handoff",
    "checkpoint": "The approved helper owns the next action.",
    "required": false
  }
}
```

If the requested prompt itself targets the requester's session lane, for example
`%i(reviewer, session=parent)`, either choose `terminal_handoff` or target a different
agent session. A default requester continuation and a requested same-session successor
are two different owners for one sequential session lane, so the launch request is
rejected before approval.

## Sequential Session Members

To attach the approved launch to an existing agent session, put the session directive in
the requested prompt:

```text
%i(reviewer, session=parent)
Review the current result and report whether it is ready.
```

Use `%i(@, session=parent)` only when the next free feedback suffix is acceptable. Use a
concrete suffix such as `%i(tester, session=parent)` when the role matters.

## Parallel Clan Members

To launch parallel agents as one rootless clan, declare it in one segment and use the
`clan=` join form for every other member:

```text
%i:review.security %clan:review
Audit the security boundary.
---
%i(performance, clan=review)
Audit the performance boundary.
```

The clan name is reserved and is never an agent. `%clan` is create-only and errors if
the clan already exists or a second prompt declares it. `%id(<id>, clan=<clan>)` joins
an existing clan or creates it implicitly without a tribe. Clan membership does not add
ordering; use `%wait` explicitly. Set `max_slots` to at least the number of agents the
request starts.

Use `%clan(review, tribe=quality)` (or `%c(review, tribe=quality)`) when the clan should
appear in a tribe. Use `%id(worker, tribe=quality)` for an explicitly named standalone
agent or `#tribe:quality` for an auto-named one. The `clan=`, `session=`, and `tribe=`
identity keywords are mutually exclusive; move a clan's tribe into its `%clan`
declaration instead.

## Handle The Outcome

Inside a running agent, `sase launch request` does not return a terminal approval
outcome. The gate turn owns the pending decision while this requester is gone.

A staged creation descriptor looks like:

```json
{
  "schema_version": 1,
  "status": "staged",
  "kind": "launch",
  "request_id": "launch-123",
  "staged_id": "aaaaaaaa-bbbb-4ccc-8ddd-eeeeeeeeeeee",
  "workspace_mode": "inherit",
  "instruction": "Nothing starts until this turn ends; finish through `/sase_final`. Do not wait for your own staged gate."
}
```

If approved, the gate's approved command dispatches the requested launch. If rejected,
timed out, or dispatch fails, the gate turn records that terminal state and resumes the
requester according to the durable requester-continuation contract. If cancelled, the
gate turn records the stop without launching a follow-up requester.
