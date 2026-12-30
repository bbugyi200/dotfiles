---
name: sase_memory_read
description:
  Guide audited SASE memory reads through `sase memory read` for the current project,
  home memory, and other SASE projects or opened repos. Use when instructions require
  reading SASE reference memory, when answering questions about another project's rules
  or memory (even without opening its repo), or when reading an opened repo's
  `AGENTS.md` view.
---

Use this skill whenever you need to read SASE reference memory, another project's rules
or memory (whether opened with `sase repo open` or queried without opening it), or an
opened repository's `AGENTS.md`.

A memory's **kind** — note, web, or strand — decides how it reaches an agent. A flat
note declares `type: core` (inlined into generated agent instructions, always loaded for
its own project) or `type: reference` (named with its description only, read on demand
through this command); legacy `type: short` and `type: long` still parse and mean the
same two things. A web is a keyword-addressed collection of small strand files (the
bundled `glossary` web is one): its descriptor declares no `type:` and always inlines
into the generated Memory Webs section (its roster too, unless the web loads its roster
on demand — then a generated pointer names `sase memory read roster:<web>` instead),
while a strand's body never inlines and is always read on demand.

Your own project's `type: core` notes and `AGENTS.md` are already in your instructions,
so `sase memory read` refuses them. Another project's core notes and `AGENTS.md` are not
in your context, so `sase memory read -p <project>` accepts both:

- `AGENTS.md` prints an audited, trimmed view of that project's own rules — its linked
  repos, core notes in full, reference-note index, memory webs as its own agents receive
  them, and custom task types — omitting the shared SASE boilerplate you already have.
  For a repository without `sase/memory/` (such as `sase-core`), it prints its
  `AGENTS.md` unchanged. `AGENTS.md` batches with any other selector.
- Foreign `type: core` notes can also be read directly by filename with `-p <project>`.

`sase memory read` and `sase memory show` accept five selector shapes in one variadic
batch, resolved together before anything is printed or logged:

- `AGENTS.md` (with `-p <project>`), which prints another project's trimmed rules view
  (or raw `AGENTS.md` when the repo has no `sase/memory/`)
- a flat note name, e.g. `generated_skills.md` (including `type: core` notes when
  reading another project with `-p`)
- a bare web name, e.g. `glossary`, which reads every strand in that web
- a `web:keyword` strand reference, e.g. `glossary:stitch`, resolved by canonical
  keyword, alias, or an unambiguous prefix
- a `roster:<web>` catalog read, e.g. `roster:glossary`, which reads the web's titles
  and summaries with no bodies — one audited event, batchable with strand selectors

A web whose roster loads on demand (its instruction pointer says so) refuses a bare web
read: the command fails before printing and names the `roster:<web>` read, a single
`web:<keyword>` read, and `-a/--all-strands` to force every body. `-a` is CLI only and
never needed for `always` webs.

A note or strand can link other memory as `[[target]]`, listed under a numbered
`## Linked References` section, or `![[target]]`, rendered inline in the body. A web
whose descriptor sets `link_reference: implicit` (`glossary` is one) additionally treats
every strand its body mentions as such a link. `-d/--depth N` caps how far inline links
recurse (`-d 0` prints only the requested selectors and lists every link as a reference;
the default is unlimited).

## Rules

- Read canonical memory only through `sase memory read`; without `-p` it checks your own
  project's memory first and then home memory.
- For another project (opened with `sase repo open` or queried without opening) or an
  opened linked or external repository, pass `-p <project>` (with or without a leading
  `+`). `-p` resolves a checkout this run opened first, then any other enabled project's
  registered checkout, and never falls back to home memory — read home notes without
  `-p`.
- Start with `sase memory read -p <project> AGENTS.md -r "<why>"` when you need another
  project's or opened repo's core rules and reference index; batch `AGENTS.md` with
  specific notes, rosters, or strands when you already know what you need.
- Pass a flat note path relative to `memory/` (`generated_skills.md`), `AGENTS.md` (with
  `-p`), a bare web name (`glossary`), a `roster:<web>` catalog read, or a `web:keyword`
  strand reference (`glossary:stitch`).
- Pass every selector needed in one command: the whole batch resolves before anything
  prints, so one unknown selector fails the entire request with no partial output.
- Include a specific, non-empty reason with `--reason` or `-r`.
- Do not read canonical memory files or another project's `AGENTS.md` directly with
  shell commands or file-reading tools.
- When the note has nested reference child notes, `sase memory read` appends a
  `## Children` section listing them.
- `sase memory show` prints the same content but records no audit event, so it is for
  humans and tooling — never use it in place of `sase memory read` when consulting
  memory to do work.

## Command

```bash
sase memory read [-p <project>] <selector> [<selector> ...] --reason "<why this context is needed>"
```

Examples:

```bash
sase memory read generated_skills.md --reason "Need generated skill workflow before editing bundled skill sources"
sase memory read tui_perf.md -r "Need TUI performance gotchas before changing TUI navigation"
sase memory read glossary:stitch glossary:patch -r "Need the stitch/patch vocabulary"
sase memory read roster:glossary glossary:stitch -r "Need the glossary catalog plus the stitch term"
sase memory read glossary -r "Need the whole glossary"
sase memory read -p bob-cli AGENTS.md -r "Need bob-cli project rules before changing the capture queue"
sase memory read -p +bob-cli AGENTS.md roster:decisions -r "Need bob-cli rules and decisions roster"
sase memory read -p fleet fleet_alerting.md -r "Need the alert routing rules before changing the opened fleet repo"
```
