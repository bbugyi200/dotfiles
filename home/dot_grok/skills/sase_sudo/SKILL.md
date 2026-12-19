---
name: sase_sudo
description:
  Request reviewed privileged execution through a typed sudo gate instead of running raw
  sudo.
---

Before doing anything else, run this command to record that you are using this skill:

```bash
sase skill use sase_sudo --reason "<one-line reason for using this skill>"
```

Use this skill when a task truly needs a privileged command: package installs,
system-service changes, edits under root-owned paths, sysctl/sudoers changes, or the
same operations on a remote machine.

## Rules

- Never ask Bryan for a password, passphrase, OTP, or other PAM answer anywhere. Do not
  put credential material or its length, digest, timing, or attempt count in prompts,
  files, gate inputs, command args, stdin, environment, logs, or notes.
- Never run raw `sudo`, `doas`, `pkexec`, `su`, or a nested privilege helper from Bash.
  The reviewed `sase sudo request` flow is the only agent path for privileged execution.
- Do every non-root step first. Inspect state, build files, render configs, and compute
  exact argv arrays before asking for privilege.
- Prefer a non-root alternative whenever it will solve the problem. If root is
  unavoidable, say why in the request.
- Batch the privileged work into one request. Give every command a stable `id`, exact
  `argv`, and a one-line `why`.
- Set the top-level `"output_to_agent": "none"` for secret-adjacent commands or any
  command whose output should not enter the next model context. Use `tail` for ordinary
  diagnostics; use `full` only when the complete output is necessary and safe. `full` is
  still bounded by a shared ~60 KiB settlement budget across every selected command, so
  prefer targeted commands (for example `nft list chain ...` or filtered `ss`) over
  whole-system dumps.
- Set `machine` for remote targets. Leave it out for the local host.
- argv[0] must be an absolute path the requesting user cannot modify or replace on the
  target. That means not writable, not owned by that user, and not reached through a
  directory that user can write or owns. In practice, a root-owned system binary.
  Scripts or binaries you wrote in a workspace, `/tmp`, or your home directory are
  always rejected, even after `chmod a-w`, because host finalizers rewrite workspace
  files after your turn and the guard runs again when the gate is published. SASE
  snapshots and guards argv[0] on the host that will run it, so name paths that exist on
  that target; do not wrap a target-only binary in an interpreter script.
- A `sase sudo request` rejection is policy, not an obstacle. Change the approach. Never
  change file modes, ownership, or locations, and never read SASE's validator source, to
  get a request past validation.
- Prefer direct system commands batched with `stop_on_failure` (for example `/bin/cp -a`
  for backups, `/usr/bin/install -o root -g root -m ...` for files, `/usr/bin/systemctl`
  for units). Do verification, and any rollback request, in the `next` successor turn
  that reads the ledger.
- When root genuinely needs an agent-authored program, install it root-owned into a
  fresh root-owned directory in one request (for example under
  `/usr/local/libexec/<name>-<short-digest>/`), verify the install in the `next`
  successor turn, then create a second request whose argv[0] is the installed path.
  Bryan reviews and approves twice.
- The target must be reachable over SSH, with sase upgraded far enough to advertise
  `executable_snapshot`, when the request is created. An unreachable or outdated target
  fails `sase sudo request`; retry when the host is online.
- On macOS targets, `Operation not permitted` from a root command is TCC (the SSH
  session lacks Full Disk Access), not SIP. Stop and ask Bryan to enable System Settings
  → General → Sharing → Remote Login ⓘ → "Allow full disk access for remote users". Do
  not work around the denial. Pre-flight with
  `ssh -o BatchMode=yes <host> head -c1 '/Library/Application Support/com.apple.TCC/TCC.db'`;
  `Operation not permitted` means Full Disk Access is missing.
- The request stays reviewable for `gate_timeout_seconds` (default one day). If nobody
  approves in that window, the gate times out, no successor runs, and the session ends.
  Set a shorter window only when the batch would be unsafe to run later. Top-level
  `timeout_seconds` is only the default per-command timeout; it never shortens the
  review window.
- If `sase sudo request` is unavailable or disabled, report that blocker. Do not fall
  back to raw sudo.

## Request

Write one JSON object to `sase sudo request` on stdin:

```bash
sase sudo request <<'JSON'
{
  "reason": "Install the reviewed package update on apollo",
  "machine": "apollo",
  "run_as": "root",
  "cwd": "/",
  "commands": [
    {
      "id": "apt-update",
      "argv": ["/usr/bin/apt-get", "update"],
      "why": "refresh the package index before installing the update"
    },
    {
      "id": "apt-install",
      "argv": ["/usr/bin/apt-get", "install", "-y", "tailscale"],
      "why": "install the reviewed package update",
      "timeout_seconds": 600
    }
  ],
  "stop_on_failure": true,
  "output_to_agent": "tail",
  "next": {
    "prompt": "Read the sudo ledger, verify the installed tailscale version, and continue."
  }
}
JSON
```

Run `sase sudo request` in the foreground and wait for it to exit on its own. Never
invoke it with a yield window, a background flag, or an early-return timeout. Never wrap
the command in `timeout`, a pipe, or a background job. Read the JSON descriptor and
check its `status` before deciding what happens next.

When the descriptor says `"status": "staged"`, nothing starts until this turn ends.
Finish through `/sase_final` so host finalizers settle before the sudo gate is
published. Do not wait for your own staged gate; it starts after the turn ends. Other
gates may still be waited on.

When the descriptor has no staged status and `auto_resolution.state` is `resolved`, the
gate resolved automatically and this process continues. If it does not report staged and
did not auto-resolve, the gate was not created — read the output and continue or retry.
An error, unexpected output, timeout, or empty result does not mean the gate was
created.

Bryan authenticates only on a real terminal handed to `/usr/bin/sudo`/PAM. A successor
agent receives the structured ledger with the authentication outcome, per-command
statuses, exit codes, durations, and bounded output allowed by `output_to_agent`.
