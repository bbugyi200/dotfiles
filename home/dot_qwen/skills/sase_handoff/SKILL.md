---
name: sase_handoff
description: >-
  Hand this agent's turn to a fresh successor in the same agent session: this turn ends
  and the next session member starts immediately with the prompt you write, in the same
  workspace, optionally on a different model or with a clean context window. Use ONLY
  when the user explicitly asks you to hand off (or pipe) work to another agent. Not for
  running or waiting on a command (`/sase_monitor`), and not for launching helper agents
  (`/sase_run`).
---

## Core Rule

Use this skill only when the user explicitly asks you to hand off (or pipe) work to
another agent. That user-ask rule governs your choice to hand off; it does not govern
host-configured escalation, which is policy rather than an agent choice: floor
conversions staged by `sase questions` and `sase plan propose`, and explicit
`/sase_escalate` requests, need no user ask. Run `sase pipe` in the foreground until it
exits. If your tool yields or backgrounds its session, keep polling that same session;
never end your turn while it is still running. Write everything the successor needs
inside the handoff prompt itself.

If the command reports **Staged**, it wrote the handoff and staged the successor for
host completion. Nothing starts until your turn ends: finish through `/sase_final`,
submitting only when its context says a declaration is required. Stage before you
declare, do not mutate files after a successful declaration, and never wait for your own
staged pipe. If it does not report **Staged**, the pipe was not handed off — read the
output and continue or retry.

## Canonical Invocation

```bash
sase pipe 'implement the approved plan' --reason 'hand off to a coding pass' --model opus
```

## When To Hand Off

- The remaining work needs a different model or effort than this turn is running.
- This context window is spent, and the rest of the work is fully self-contained in the
  prompt you write.
- The next step is a distinct role that deserves its own agent row and its own reply,
  not more of this turn.

Do not hand off for:

- A long-running or blocking command — use `/sase_monitor` instead.
- Parallel helpers or reviewers running alongside this agent — use `/sase_run` instead.
- Work this agent can simply do now.

## Options

- `-f, --fresh` — successor starts with a clean context window. Default: prefix
  `#fork:<this agent>` so the successor inherits this chat.
- `-j, --json` — print a machine-readable hand-off summary instead of the rich one.
- `-m, --model MODEL` — model or alias for the successor (`opus`, `opus@high`, `sonnet`,
  `codex/gpt-5`). Default: inherit this agent's model.
- `-n, --name TOKEN` — successor role token: `review` yields `<session>--review`. A
  taken name is numbered (`<session>--review_2`) and keeps the role `review`, so you can
  reuse a role. The summary previews the name; the host settles it after your turn ends.
  Default: the next free numbered session member.
- `-r, --reason TEXT` — one-line reason, recorded on the successor and shown in agent
  lists.

## Hazards

- The handoff prompt reaches the successor literally. Text like `+sase`, `#commit ...`,
  or `%model:opus ...` will not route or expand anything, so mentioning a project,
  `#412`, or a directive in it is safe. Route with `--model`, `--name`, and `--fresh`.
- `@path` is not inlined either. Name the file and tell the successor to read it.
- A prompt that opens with a project tag, macro, or directive is refused. Write the
  instructions out, or put the token in backticks to mention it.
- The successor runs in the same workspace with the same uncommitted changes and the
  same Patch, so the handoff prompt needs no workspace reference.
- A non-zero exit means nothing was handed off — this agent is still running and should
  continue or retry, not assume a successor exists.
- Chains are bounded by the `max_agent_pipe_chain` config field; a successor that hands
  off again can eventually be refused once the bound is reached.
- After a successful staged handoff, finish through `/sase_final` and then stop. After a
  successful handoff, do not keep working, poll, or wait. If your tool yielded before
  that handoff completed, follow the Core Rule and keep polling the same session.
