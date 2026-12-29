---
type: reference
parent: AGENTS.md
description:
  Read on low disk space, a clone refused for space, ENOSPC ("No space left on device")
  or a disk alert, before waiting or asking Bryan. Covers automatic `reclaim` and safe
  cleanup.
---

# Disk Cleanup

Bryan authorizes the steps below. Other agents share the disk, so finish the whole quick
cleanup even if the first command frees enough. Do this before opening a gate, asking
Bryan or starting a monitor that just waits for space.

## Quick cleanup

1. **Check the host and filesystem.** For a remote host, use its name in every `reclaim`
   command (e.g. `reclaim athena --yes -v`) and run the other checks and cleanup there
   over SSH (see [[tailnet.md]]). If unsure, compare `df -h` for home and the affected
   path. Skip cleanup on unrelated filesystems such as a separate home disk when only
   tmpfs is full.

2. **Clear all Safe rows.** `-v` includes rows under 20 MiB that would be skipped.

   ```bash
   reclaim --yes -v
   ```

3. **Clear rebuildable scratch and downloads.** `--only` selects exactly these rules.

   ```bash
   reclaim --yes --only temp-files --only browsers-models --only other-caches
   ```

4. **Clear finished runs' Cargo output on Linux.** SASE can miss it (`bob-cli-1a8`). Use
   this exact check. It requires a finished run, 30 minutes without changes anywhere in
   the tree and a fresh check for live references. If a check fails, leave the folder
   alone.

```bash
python3 -IB - <<'PY'
import json, os, re, shutil, subprocess, sys
from pathlib import Path
sys.path.insert(0, str(Path.home() / "lib"))
from reclaim.guards import Session, measure
from reclaim.model import real_host

root = Path.home() / ".cache/sase/tmp/cargo-targets"
if sys.platform != "linux" or root.resolve() != root or not root.is_dir():
    sys.exit()
sase = shutil.which("sase") or str(Path.home() / ".local/bin/sase")
live_dirs, live_keys = set(), set()
for a in json.loads(subprocess.check_output([sase, "agent", "list", "-j"])):
    ad = a.get("artifacts_dir")
    if not ad:
        continue
    live_dirs.add(ad)
    try:
        m = json.loads((Path(ad) / "agent_meta.json").read_text())
    except (OSError, ValueError):
        continue
    if m.get("launch_scratch_key"):
        live_keys.add(m["launch_scratch_key"])
    if m.get("monitor_starter_artifacts_dir"):
        live_dirs.add(m["monitor_starter_artifacts_dir"])
s = Session.start(real_host())
pat = re.compile(r".+-ws\d+-(\d{2})(\d{2})(\d{2})_(\d{6})")
own = os.path.normpath(os.getenv("CARGO_TARGET_DIR") or "")
for d in root.iterdir():
    p, m = str(d), pat.fullmatch(d.name)
    if not m or d.name in live_keys or d.is_symlink() or not d.is_dir():
        continue
    if p == own or s.mounts.within(p):
        continue
    yy, mm, dd, hms = m.groups()
    done = False
    for art in Path.home().glob(
        f".sase/projects/*/artifacts/ace-run/20{yy}{mm}/{dd}/20{yy}{mm}{dd}{hms}"
    ):
        try:
            meta = json.loads((art / "agent_meta.json").read_text())
            rec = json.loads((art / "done.json").read_text())
        except (OSError, ValueError):
            continue
        if (
            meta.get("launch_scratch_key") == d.name
            and str(art) not in live_dirs
            and rec.get("outcome") in ("completed", "failed")
        ):
            done = True
            break
    if not done:
        continue
    try:
        info = measure(s, p, age=1800)
        if info.problem or s.programs(fresh=True).uses(p):
            continue
        shutil.rmtree(d)
    except OSError:
        continue
    print(info.size, d)
PY
```

## Check the result

Recheck the affected filesystem. On Apollo, `sase repo open` needs 20 GiB
(21,474,836,480 bytes) free to clone. Check with `df -B1 --output=avail /`. Retry the
blocked operation once it's safe to repeat. Report how much you freed.

**Still short?** Run the slow cleaners once through `/sase_monitor` with `--next` to
recheck space and resume your task. They apply the host's retention rules, including old
SASE history and, on Linux, agent transcripts over 30 days old and scratch idle for six
hours.

```bash
reclaim --yes --only disk-sweeper --only sase-cleanup
```

If another `reclaim` holds the lock (exit 1), run independent steps first, then retry
that step once. Other failures can leave partial results. Read the error and try
independent steps. Exit 2 can mean a failed safety check, bad arguments or an SSH
problem. Never force cleanup or delete skipped files by hand.

## If it is still not enough

- If running builds hold the space, use one `/sase_monitor` to watch for completion or
  enough space for up to an hour. Use `--next` to repeat quick cleanup and recheck.
  Never loop the failed command.
- If still blocked, run `reclaim -n` and `sase disk list` (add `-v --only <rule>` to
  inspect one row's paths or exact `sudo` commands). Ask Bryan once with the shortfall,
  specific paths, sizes and what would be lost. Use `/sase_sudo` for "Needs sudo" rows.

## Never without asking

- Delete Muse chats, Bob plugin backups, crash reports, Trash or installers.
- Delete anything else by hand, including workspaces, `~/projects`, `~/tmp` or another
  run's `agent-tmp` folder.
- Run `sase workspace cleanup`. It does not check for unsaved Git work.
- Lower the 20 GiB limit or stop another agent's processes.
