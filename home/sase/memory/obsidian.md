---
type: reference
parent: AGENTS.md
description: Bob vault note conventions, git sync, and recovery runbooks.
---

# Obsidian

`~/bob/` is Bryan's Obsidian vault ("my notes"); zorg is retired. New Markdown notes
must include a `parent` frontmatter field linking to another Markdown note in the vault.

Agents add notes to album records only through `bob records update -n`,
`bob records new`, or `bob capture`, never by editing record files directly: bob signs
an agent's note lead with its name (`agent.name_env` in the bob config), and a direct
edit bypasses that signature.

- **Sync:** `bob vault-sync` reconciles the vault with its Git remote across athena,
  apollo, and the MacBook. Inspect the last run with `bob vault-sync status --json`.
- **Automation:** athena/apollo use the user service `bob-vault-sync.service`; the
  MacBook uses LaunchAgent `com.bbugyi.bob-vault-sync`. athena's `bob nightly` syncs,
  runs `bob task archive`, then syncs again; both commands share `bob_sync.lock`.
- **Conflicts:** notes merge task by task, so edits to different tasks, or to different
  parts of one task, are all kept. What cannot be kept is set aside, with a copy under
  `_conflicts/`, and stays open in `bob conflicts` until Bryan answers it or the change
  is back in the vault. Agents may list conflicts but not answer them.
- **Note queue:** once a machine is enrolled, servers named in `notes.servers` queue
  dispatch and reading-task changes, and that machine writes them into the notes. See
  `note_queue` in `bob vault-sync status`.
- **Coverage:** `lit_review/` and `xlib/` are gitignored; git sync does not transfer
  them. Custom `bob-*` plugins are also gitignored; deploy from the `bob-plugins` source
  repo with `bob plugins sync`.

Obsidian Sync is retired. Keep exactly one sync engine active: before re-enabling Sync,
stop the git sync services/LaunchAgent and gate `bob nightly`. Bryan decides when to
unlink Sync and remove its retained files.

In the **bob-cli repo**, consult `docs/vault-git-sync.md` for operations, recovery, and
Highlights intake; use `docs/obsidian-sync-exclusions.md` only for historical Obsidian
Sync exclusion procedures.
