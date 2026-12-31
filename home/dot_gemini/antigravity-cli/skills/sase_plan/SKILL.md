---
name: sase_plan
description:
  Create an implementation plan. Use instead of plan mode (which is disabled).
---

Use this skill when you need to plan before implementing. This replaces Antigravity's
native plan mode, which is disabled.

If a report shaped the plan, name it in the plan's `research:` frontmatter. SASE shows
the reason to the reviewer and links the plan to the report:

```yaml
research:
  - ref: research:202612/held_launch_unproven.md
    why: Sets the takeover rules and the two refusals
```

`why` says what this plan takes from the report. "Sets the takeover rules and the two
refusals" is a good reason; "Lead research report" is not. Leave `research:` out if no
report shaped the plan. Reading one to check a fact doesn't count.

## Instructions

1. **Explore and understand** the problem thoroughly. Before choosing a plan or phase
   size, read the canonical SASE size guidance:

   ```bash
   sase memory read sase_sizes.md --reason "Need SASE size guidance before authoring a plan"
   ```

   If your instructions' Memory Webs section says a web's roster MUST be read before
   writing a plan, add those `roster:<web>` selectors to that same `sase memory read`
   command, and follow any citation rule the pointer states.

2. **Choose the plan tier** before writing:
   - Use `tale` for work that one follow-up coding agent can implement as a single plan.
   - Use `epic` when the work should be split into phases that distinct agents can
     complete. Declare every phase dependency explicitly (so we can support parallel
     work if needed/desirable). Every phase in an epic plan file MUST have a unique slug
     ID.
   - Use `legend` only when an upfront, pre-existing research artifact already justifies
     coordinating `>= 2` child epics (`size: xlarge` phases) under one shared goal.
     Choose the smallest tier that fits; if one epic suffices or no fitting pre-existing
     research exists, write `tier: epic`. Legends cannot be nested under a `phase` or
     `plan` bead and always require human review.
   - Authoring a tale plan is `large` work; authoring an epic or legend plan is `xlarge`
     work.

3. **Write a self-contained plan** to `sase_plan_<name>.md` (descriptive underscore
   name).
   - The file must start at byte 0 with valid YAML frontmatter that contains a single
     `tier: <tier>` property, where `<tier>` is `tale`, `epic`, or `legend`.
   - Tale frontmatter must declare `size: xsmall | small | medium`.
   - When the user asks for a `large`/`xlarge` tale or a specific coder model or pool,
     keep `size: xsmall | small | medium` and set top-level `model:` (for example
     `model: "@xlarge"` or `model: claude/opus@xhigh`). Never copy the planner's own
     model onto `model:` unasked.
   - Epic and legend frontmatter must omit top-level `size`; each phase declares its own
     `size`.
   - Legend frontmatter must also omit top-level `expect_commit`, declare `research:` (a
     non-empty string or list of 1–5 unique non-plan artifact refs or clean
     repo-relative file paths; never create or modify the research file during the
     planning turn, and read any artifact ref via `sase artifact read <ref> "<reason>"`
     before proposing), include `>= 2` `xlarge` phases (child-epic seeds), and give
     every phase a non-empty `description:` starting with `<id>: `.
   - Tale coders and `xsmall`, `small`, and `medium` epic phase agents are expected to
     land a commit. `large` and `xlarge` phases launch with `#plan` to propose a tale or
     child epic and are not stamped for commits; proposed work carries its own
     expectation. Set `expect_commit: false` on the tale, or on an `xsmall`, `small`, or
     `medium` phase, only when that work just runs commands or verifies state, so ending
     without a commit is the intended outcome, and say why in the tale body or the phase
     `description`. Never use it for work that might turn out to be unnecessary: an
     agent that finds nothing to change reports that itself with a typed
     `NO_COMMIT_REASON`.

4. **Plan Decisions**: embed reviewer choices instead of asking now when you can. Ask
   now with `/sase_questions` only when the answer changes the tier, size, phase graph,
   or architecture. Embed a `decisions:` frontmatter entry when you can write one
   complete plan that covers every answer, the difference each answer makes is local,
   and you would defend your default. Never embed a decision you should make yourself.
   Prefer decisions over questions whenever that does not degrade the plan.

   ```yaml
   decisions:
     grouping:
       ask: How should the overlay group bindings?
       choices:
         pane: By pane, matching the footer hints
         mode: By leader mode; denser, but splits pane actions
       default: pane
       why: pane keeps the footer's order
   ```

   Use readable ids. Phrase `ask` as a question where yes means do the work. State
   consequences in choice labels. Do not restate the choice key, or a `Yes:`/`No:`
   prefix, at the start of its label; the label states the consequence. Add a one-line
   `why` for the default. Order decisions by importance with memory decisions last. If
   the planned work would leave a memory note stating something false, plan that
   correction too, under a memory decision authored with your `/sase_memory_write`
   skill. Add `> [!decision] <id> = <key>` callouts when branches differ by more than a
   sentence. Inside an epic phase, do not re-ask the epic's DECISIONS; `sase bead read`
   shows them as final.

5. **Validate (with `--explain`), edit, and revalidate (without `--explain`)**:

   The first validation run with `--explain` prints the expected schema and all
   diagnostics. Use that information to edit the plan file. Then rerun validation
   without `--explain` to check that the file is now valid. Continue until validation
   exits successfully. Do not propose a plan that has not passed validation.

   ```bash
   sase plan validate sase_plan_<name>.md --explain
   # ... edit the file to fix all reported issues ...
   sase plan validate sase_plan_<name>.md
   # ... repeat until validation exits successfully ...
   ```

6. **Submit the validated plan**:

   ```bash
   sase plan propose sase_plan_<name>.md
   ```

   To escalate without proposing a plan now — handing the turn to a stronger model with
   an optional carried draft — use `/sase_escalate` instead.

   If the command reports **Staged**, it archived the proposal and staged approval for
   host completion. Nothing starts until your turn ends: finish through `/sase_final`,
   submitting only when its context says a declaration is required. Stage before you
   declare, do not mutate files after a successful declaration, and never wait for your
   own staged proposal. If it does not report **Staged**, the proposal was not handed
   off — read the output and continue or retry. After the host adopts the handoff, the
   tier-specific `PlanApproval` or `EpicApproval` gate turn owns review settlement and
   launches the feedback replanner or approved tale coder. Do not poll response files
   yourself.
