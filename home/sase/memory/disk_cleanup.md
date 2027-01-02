---
type: reference
parent: AGENTS.md
description:
  Read on low disk space, a clone refused for space, ENOSPC ("No space left on device")
  or a disk alert, before waiting or asking Bryan. Covers automatic `reclaim` and safe
  cleanup.
---

# Disk Cleanup

Bryan authorizes the cleanup below. Run it before opening a gate, asking Bryan or
starting a monitor that just waits for space.

## Clean up

`reclaim` cleans the disk that holds the home folder. If unsure, compare `df -h` for
home and the affected path. Skip cleanup on unrelated filesystems, such as a separate
home disk when only tmpfs is full.

Run one command through `/sase_monitor`, because it can take over 15 minutes. Use
`--next` to recheck space and resume your task. Name the host if it is not this one (see
[[tailnet.md]]).

```bash
reclaim apollo --need 30G
```

`30G` means 30 GiB free. It is the target for Apollo, where `sase repo open` refuses to
clone below 20 GiB (21,474,836,480 bytes). On another host, use what the blocked work
needs or the free space that clears the alert.

It never asks. It always deletes every Safe row, including finished runs' Cargo output,
plus the rules Bryan has authorized: `temp-files`, `landed-clones`, `browsers-models`
and `other-caches`. `landed-clones` deletes idle clones in `/tmp` and `/var/tmp`,
including ignored files, once GitHub has all their Git work. If space is still short, it
runs `disk-sweeper` and then `sase-cleanup`. They apply the host's retention rules,
including old SASE history and, on Linux, agent transcripts over 30 days old and scratch
idle for six hours.

| Exit | Meaning                                                                          |
| ---: | -------------------------------------------------------------------------------- |
|    0 | The target is met. Retry the blocked operation once it's safe to repeat.         |
|    3 | All of that ran and space is still short. The report lists what holds the space. |
|    1 | Another `reclaim` holds the lock, or the run was stopped. Retry once, later.     |
|    2 | A failed safety check, bad arguments or an SSH problem. Read the error.          |

A failed deletion is printed but does not change exit 0 or 3. Never force cleanup or
delete skipped files by hand. Report how much you freed.

## If it exits 3

- You may not need the full target. If there is enough space for your task, continue.
- If running builds hold the space, use one `/sase_monitor` to watch for completion or
  enough space for up to an hour. Use `--next` to run the command again. Never loop the
  failed command.
- If still blocked, ask Bryan once with the shortfall, specific paths, sizes and what
  would be lost. `reclaim --where` repeats the report, and `reclaim -n -v --only <rule>`
  lists one row's paths or exact `sudo` commands. Use `/sase_sudo` for "Needs sudo"
  rows.

## Never without asking

- Delete Muse chats, Bob plugin backups, crash reports, Trash or installers.
- Delete anything else by hand, including workspaces, `~/projects`, `~/tmp` or another
  run's `agent-tmp` folder.
- Run `sase workspace cleanup`. It does not check for unsaved Git work.
- Lower the 20 GiB limit or stop another agent's processes.
