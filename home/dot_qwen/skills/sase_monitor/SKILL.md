---
name: sase_monitor
description:
  Run a long command without blocking your turn. Use this INSTEAD of any built-in
  monitor, provider-native background-execution, or scheduled wake-up tool - those do
  not work in SASE, which runs agents for a single turn. Also use it to sleep/wait (for
  a CI job, a deploy, a rate limit) by monitoring a `sleep` command.
---

Use this skill when a command may take long enough that waiting inline would block the
agent turn, or when you need a timed sleep/wait before more work can happen.

## Core Rule

Never wait for the **monitored command** yourself. Put any continuation work in `--next`
so a follow-up agent can resume from the same workspace and conversation.

The `sase monitor start` command itself must run to completion. If your command tool
yields or backgrounds that start command before it exits, keep waiting on the same
session until it reports an exit code. Never end your turn while `sase monitor start` is
still running; an early or empty result means only that you stopped observing before the
handoff happened.

When `sase monitor start` reports `Staged`, nothing has started yet: the request is
frozen, any ToolRun or prepared intent is only reserved, and the command, bind, claim
move, and proc launch all wait until after host finalization. Finish through
`/sase_final`. If it does not report `Staged`, the monitor was not handed off — read the
output and continue or retry.

Do not wait for your own staged monitor. `sase tool wait RUN` on the reserved run from
your own staged start returns promptly with a `/sase_final` message instead of blocking.
Reservation is not binding: `-f` reserves the prepared intent at stage time and binds it
once at adoption, while `-J` reserves the existing run at stage time and activates the
join at adoption. An unprepared staged monitor may use host-synthesized carry when it
inherits unfinished repository work and you leave without a declaration. When the
monitor must wait for CI on committed changes, submit an explicit commit decision for
those repositories through `/sase_final` before starting it. Prepared `-f` completion
keeps its explicit green/red host-completion path.

Provider-native monitor, background-execution, and scheduled wake-up tools do not work
in SASE's single-turn agent model. Use `sase monitor start` instead.

## Decide Before You Start

Choose a command's place before starting it. Run it inline when it fits within your
provider's synchronous limit (as your SASE provider instructions state it) and waits on
nothing external. Start it with a monitor when it can outlast that limit, or when it
waits on CI, a deploy, a release, or a rate limit. A pure wait takes `-w 0`; see Sleep
Or Wait. For final verification, prefer prepared monitor completion; see `/sase_final`.
Prepared completion needs a stage-reporting check (`stages: run_silent`), and an
unchanged tree whose passing verification was already refused is refused again — use the
inline fallback instead of re-running the same check.

Never cancel, kill, or rerun an in-flight command to move it to a monitor. Let it
finish, read its result, and only then decide what runs next.

`sase tool run` handles the ceiling itself: start it inline, and when it escalates (exit
`124` with an escalation block naming the still-running run), join the printed run with
`sase monitor start -J RUN ...` and end the turn — never wrap it in `timeout` and never
route it to a monitor up front. `sase tool run` also enforces the ceiling for catalog
tools declared `long` or `unbounded`: when the provider's ceiling cannot fit the tool,
it refuses before starting and prints the monitor command to use, while short tools such
as this repo's `check` still run inline.

## Canonical Invocation

Run a long verification command and hand the result to a follow-up agent:

```bash
sase monitor start \
  --profile verify \
  --reason 'Verify the refactor before replying to the user' \
  --timeout 45m \
  --model '@small' \
  --next 'Fix anything just check reported, then reply to the user.' \
  -- sase tool run check
```

`sase tool run check` runs the same `just check` and also records a ToolRun (compact
output for agents; the follow-up can read it with `sase tool show RUN`). Under
`-p verify`, plain `-- just check` is upgraded to that named run automatically, so
agents need not remember the wrapper — spelling it out works identically. The start
reserves that run up front and prints its id (`Tool run`, also in the `--json` envelope
as `tool_run_id`) before the turn ends, so the id is usable even though the command is
still starting. If `sase tool` itself is unavailable, run
`SASE_TOOL_BYPASS='<why>' just check` raw instead.

When the current prompt, the user, or the assigned bead explicitly names
`just check-full` (typically to repair a CI failure), use the same `verify` profile and
`TESTING` / `TESTED` pair with `-- just check-full` (upgraded automatically) or
`-- sase tool run check-full` — never run it inline.

When a `sase tool run` you started inline escalates instead of settling, hand the same
run to a monitor and end the turn (nothing reruns):

```bash
sase monitor start -J <run-id> -p verify -n '<what the follow-up should do with the result>'
```

Use the exact run id and join command from the escalation block. The run keeps going
under that id; the follow-up reads it with `sase tool show RUN` or `sase tool wait RUN`.
If `-J` is refused, do not retry the same join; follow the recovery the refusal prints.

A `verify` monitor bound to a prepared intent with `accept: no-new` may complete host
finalization even when the named verification exits nonzero, but only when every failure
item is KNOWN or FLAKY and a covering, unexpired verdict receipt for that exact ToolRun
still holds at the host's precommit recheck. Anything else — NEW/UNKNOWN items, drift,
expiry, invalidation, or the wrong run — withholds all commits and launches ordinary
recovery. Default `pass` monitors are unchanged.

## Status Labels

Use `-p/--profile verify` for verification commands; it supplies `TESTING` / `TESTED`
and `--next-output auto`. Profile selection alone never authorizes host completion.

When no profile supplies labels, both `-s/--start-status` and `-S/--stop-status` are
required. Use present tense while the command runs and past tense when it finishes
(`TESTING` → `TESTED`, `SLEEPING` → `SLEPT`, `DEPLOYING` → `DEPLOYED`). Each label is at
most 20 characters; longer values are truncated with a trailing `…`. The pair determines
the row color, so reusing one pair across related monitors makes them read as one lane.
`TESTING` / `TESTED` is the pair for `just check` and `just check-full`.

Name a wait for what it is waiting on, in terms a reader outside your epic would
recognize. Never use your plan's internal codename, such as `CUTOVER`. When the blocker
is a SASE bead or agent, put its ID in the status label: `WAITING <id>` → `WAITED <id>`.
Use the full ID when the status label fits within 20 characters; otherwise use the
shorthand after the final dash. Always put the full ID in `--label`. For common external
waits, reuse these pairs so related monitors read as one lane:

| Wait                            | Start → stop                           |
| ------------------------------- | -------------------------------------- |
| GitHub Actions run or PR checks | `WATCHING CI` → `WATCHED CI`           |
| Release                         | `WATCHING RELEASE` → `WATCHED RELEASE` |
| Timed sleep                     | `SLEEPING FOR <n>s` → `SLEPT FOR <n>s` |

Name any other external system directly, for example `WAITING PYPI`.

## Hazards

- Never pass `-w 0` for a command that does heavy local work (`just check`, builds,
  installs, screenshot regeneration, renders) or that polls and then builds. A
  zero-weight monitor is invisible to the capacity budget, so the host overcommits.
  Waiting on a human is not a monitor at all: use `/sase_gate` or `/sase_questions`.
- A non-zero exit means nothing was staged — you are still running and no monitor will
  start. Read the error and either retry or run the command inline instead of assuming a
  monitor exists.
- The command after `--` is preserved argument-for-argument. Pass one quoted string
  (`-- 'just install-venv && just check'`) and it runs verbatim as the shell command
  under the host's `/bin/sh -c`; pass several bare words (`-- just check`) and they are
  rejoined for you. Do not wrap the command in `bash -c '...'` or `sh -c '...'` — the
  host already runs it under a shell, so the wrapper is redundant and is the leading
  cause of monitor command misquoting (`sase monitor start` warns if you do it anyway).
- Only one monitor can be active per agent. An identical replay returns the existing
  monitor; a different request errors until the active monitor settles.
- Do not monitor interactive or TTY-requiring commands. Use monitors for batch commands,
  sleeps, deploy checks, and other noninteractive waits.
- Output is bounded and can rotate. Use `sase monitor show <id> --all-lines` or the log
  path from the follow-up prompt for retained output, not an assumption that every byte
  is preserved forever.
- `--reason` and `--next` text reaches the follow-up literally. A next action like
  `--next '#commit ...'` or `--next '%model:opus ...'` will not route or expand
  anything, but writing `#412` or a directive name in prose is safe. Use `-m/--model` to
  select the follow-up agent's model; `%model` text inside `--next` stays literal.
- When the follow-up should finish by committing, write
  `submit /sase_final with a commit decision for <repo>: <message>`. Never write
  `commit <repo>`: a follow-up on another model may run raw `git commit`.
- Do not poll, sleep, or wait for the monitored command after `sase monitor start` exits
  with `Staged`; finish through `/sase_final`. Until the start command exits, keep
  polling that same command session if your tool yielded it.

## Sleep Or Wait

Use `sleep` as the monitored command when you need to wait for CI, a deploy, a rate
limit, or a scheduled time. A pure wait uses no host resources, so pass `-w 0`: the
monitor then holds no runner capacity while it waits, and the follow-up queues for
capacity at your normal weight when the wait ends. The same applies to `gh run watch`,
`gh pr checks --watch`, and scripts that only poll something external (a release tag,
PyPI, another bead). Pair the wait with labels that name what is being waited on:

### Waiting On Another Bead

First record the prerequisite on your own bead with
`sase bead dep add <your-bead> <blocker>`. Skip this when your bead already depends on
the blocker. Epic phase workers may add this edge to their own phase bead; it is not a
new bead. Then start the monitor.

Poll the bead's own `status` field, not nested child or dependency statuses in the JSON
envelope. A canceled blocker is not success, so the follow-up reads its resolution
before deciding what to do. Set the row label to `--label '<id> prerequisite'` with the
full ID:

```bash
sase monitor start \
  --reason 'Wait for prerequisite sase-1oe.4 to close' \
  --timeout 7d \
  -w 0 \
  --start-status 'WAITING 1oe.4' \
  --stop-status 'WAITED 1oe.4' \
  --label 'sase-1oe.4 prerequisite' \
  --next 'Read the resolution of sase-1oe.4; a canceled blocker is not success.' \
  -- 'until [ "$(sase bead read sase-1oe.4 -N -f json -r "Poll prerequisite status" | jq -r .issue.status)" = closed ]; do sleep 300; done'
```

Use your full bead ID in `--label`, even when the status label needs its shorthand to
fit within 20 characters.

```bash
sase monitor start \
  --reason 'Wait for the CI run on PR #412 to finish' \
  --timeout 6m \
  --weight 0 \
  --start-status 'SLEEPING FOR 300s' \
  --stop-status 'SLEPT FOR 300s' \
  --next 'Check the CI status for PR #412 with `gh pr checks 412`.' \
  -- sleep 300
```

Do not add `--idle-timeout` to an intentional quiet wait unless the sleep itself should
be treated as stalled.

## Fire And Forget

Omit `--next` when no follow-up agent should launch. The monitor still records the
command, reason, runtime, exit state, and retained output for later inspection:

```bash
sase monitor start \
  --reason 'Collect diagnostics for later inspection' \
  --timeout 20m \
  --start-status COLLECTING \
  --stop-status COLLECTED \
  -- ./collect-diagnostics.sh
```

## Useful Flags

- `-w, --weight 0` frees this monitor's runner capacity for a pure wait (sleep, CI
  watch, external poll). The follow-up queues again at your normal weight. Only `0` is
  accepted, and it cannot be combined with `-p verify`, `-f`, `-J`, or a `sase tool run`
  command.
- `--cwd DIR` runs the command from a specific directory. The default is the current
  directory when it is inside a repo opened with `sase repo open`, else the agent's
  workspace, else the current directory.
- `-p, --profile verify` supplies `TESTING` / `TESTED` labels and `--next-output auto`
  for verification commands. It does not authorize host completion by itself.
- `--agent NAME` targets a specific agent. Inside an agent, the current agent is the
  default -- including inside an epic phase lane and inside a promoted agent session, so
  no `--agent` is needed there either; outside an agent, pass it explicitly. (`--lane`
  still works as a deprecated alias.)
- `--label TEXT` controls the short row label shown in monitor lists.
- `-m, --model MODEL` — model or alias for the follow-up agent (`opus`, `opus@high`,
  `sonnet`, `codex/gpt-5`). Requires `--next`. Default: inherit the starter's model and
  reasoning effort. `%model` text inside `--next` stays literal; `--model` controls
  routing.
- `--tail-lines N` controls how many output lines are included when `--next-output tail`
  is used for the follow-up prompt, and caps raw output selected by `auto`.
- `-k, --checkpoint FILE` binds an authored YAML/JSON checkpoint by content digest. Use
  it for objective, constraints, findings, unresolved decisions, remaining work, source
  refs, or coverage; keep the next action in `--next`.
- `-P, --policy FILE` freezes a per-outcome policy before the monitor is created. It is
  mutually exclusive with `--profile`.
- `-f, --completion REF` binds a prepared host-completion intent from
  `sase final prepare`. The `verify` profile only supplies labels and evidence defaults;
  the completion ref is what authorizes successful host completion.
- `--idle-timeout DURATION` kills a command that produces no bytes for that duration.
  Omit it for valid quiet commands such as `sleep`.
- `-o, --next-output auto|tail|file|none` controls output handed to the follow-up.
  `auto` is the default and selects outcome-aware evidence, `tail` embeds the retained
  tail as fenced untrusted output, `file` names refs and log locators, and `none`
  includes only the outcome summary plus a `sase monitor show --all-lines` pointer.

## Inspect Or Stop

- `sase monitor list` shows active monitors by default; add `--all` to include history.
  An agent whose `--next` action did not launch (or launched degraded) is flagged with
  an amber `⚑` next to its state, so it is visible without `--json`.
- `sase monitor show <id>` shows details and the output tail; add `--follow` to stream
  until the monitor reaches a terminal state. A dropped follow-up prints a
  `Follow-up error` line; a degraded one prints a `Follow-up degraded` line.
- `sase monitor show <id> --diagnostics` prints selected failed-stage diagnostics;
  `--range START:END` prints a bounded retained raw-output byte range. Use
  `--format json` for machine-readable show output.
- `sase monitor resume <id> [-k FILE] [-m MODEL]` resumes an eligible terminal monitor's
  requested follow-up from the frozen result without rerunning the command. A checkpoint
  or model creates a manual-recovery branch only if delivery has not already been
  acknowledged.
- `sase monitor stop <id>` stops a running monitor. Stopped monitors do not launch their
  recorded follow-up agent.
- The reserved ToolRun id is an equivalent handle: `sase tool show RUN -F` streams the
  run live until it settles, `sase tool wait RUN` blocks for its exit code, and
  `sase tool stop RUN` stops it through the monitor (suppressing the follow-up by
  design). These work from any shell, including after the starting turn ended.

## Follow-Up Context

When `--next` is set, the follow-up agent receives the previous conversation through
`#fork:<agent session>` — the whole agent session's transcript, not just the monitor's
own turn, the same shared turn substrate that gate turns fork through — plus the
original reason, the requested next action, and a command-run breakdown: outcome, exit
code, elapsed time, selected output policy, and the path to the retained captured log.
Use `#fork(<agent session>, target=turn)` when a follow-up should wait for and include
only the current turn's bounded session history. The reason, next action, table fields,
and embedded output are wrapped as literal prompt text; only the follow-up's routing
prefix remains live. Omit `--model` to inherit the starter's model and reasoning effort;
pass `--model` to replace that inherited routing.

With `--next-output auto`, completed runs use facts and refs, failed runs prefer
diagnostic refs, and timeouts include a bounded raw tail. With `--next-output tail`, the
retained tail is fenced and labeled as untrusted command output. With
`--next-output file`, the follow-up gets refs and log locators instead of embedded
output. With `--next-output none`, it gets only the outcome summary and a
`sase monitor show --all-lines` pointer.

If the command fails or times out, the follow-up still launches. Its breakdown says
whether the total timeout or idle timeout fired. If the monitor is stopped manually, the
recorded follow-up does not launch.

If the machine restarts while the command runs, the monitor is `lost` and the follow-up
still launches once. It is told that the result is unknown and that the command may have
run in part, so check what it already changed before you run it again. A prepared
`--completion` never commits on an unknown result: it waits until a person runs
`sase monitor resume <id>`. If only the supervisor dies, the follow-up does not launch.

The follow-up launch does not depend on the monitor's original workspace claim
transferring cleanly: if that claim is gone, the follow-up still launches (into a fresh
claim on the same workspace, or workspace `0` if that was taken), and the prompt says
which happened so the follow-up does not assume the command's artifacts are present.
Only when a follow-up genuinely cannot be launched is it dropped, and even then the
composed prompt is saved as a durable artifact rather than lost.
