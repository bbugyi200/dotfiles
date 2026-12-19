---
name: sase_escalate
description:
  Voluntarily escalate this turn to the top rung. Use when the work needs a stronger
  model than this turn is running, with or without carrying questions or a plan draft to
  the successor.
---

Before doing anything else, run this command to record that you are using this skill:

```bash
sase skill use sase_escalate --reason "<one-line reason for using this skill>"
```

Use this skill when the work needs a stronger model than this turn is running. It stages
one escalation pipe to the top rung through the shared escalation conversion module. For
an automatic floor conversion you do not call this skill: `sase questions` and
`sase plan propose` already escalate below-floor boundaries on their own.

## Canonical Invocation

```bash
sase agent escalate -r 'need a stronger model'
```

Carry a boundary to the successor when one is already drafted:

```bash
sase agent escalate -r 'need review' -q '[{"question": "Ship it?"}]'
sase agent escalate -r 'carry this draft up' -p sase_plan_fix.md
```

## Options

- `-r, --reason TEXT` (required) — one-line reason, recorded on the successor and shown
  in agent lists.
- `-q, --questions JSON` — carry this questions JSON to the successor. It uses the same
  schema as `/sase_questions`.
- `-p, --plan FILE` — carry this plan draft to the successor. The successor reviews it
  and proposes it with `sase plan propose`.
- `-j, --json` — print a machine-readable hand-off summary instead of the rich one.

## Handoff And Continuation

Run `sase agent escalate` in the foreground and wait for the process to exit on its own.
Never invoke it with a yield window, a background flag, or any early-return timeout: an
early return means you stopped watching before the CLI finished, not that the handoff
happened. If a tool yields a live session anyway, keep polling that same session until
it reports an exit code; never end your turn while it is still running.

If the command reports **Staged**, it reserved the single handoff slot and staged the
escalation successor for host completion. Nothing starts until your turn ends: finish
through `/sase_final`, submitting only when its context says a declaration is required.
Stage before you declare, do not mutate files after a successful declaration, and never
wait for your own staged escalation. If it does not report **Staged**, nothing was
handed off — read the output and continue or retry.

At or above the top rung the command refuses with nothing staged: ask with
`/sase_questions` instead of escalating. There is no agent-settable `already_escalated`
escape hatch.

## Hazards

- `-q` and `-p` are mutually exclusive: carry questions or a plan draft, never both.
- The successor runs in the same workspace with the same uncommitted changes and the
  same Patch, so the reason needs no workspace reference.
- A non-zero exit means nothing was handed off — this agent is still running and should
  continue or retry, not assume a successor exists.
- Chains are bounded by the `max_agent_pipe_chain` config field; a successor that hands
  off again can eventually be refused once the bound is reached.
