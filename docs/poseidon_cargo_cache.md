# Poseidon Cargo cache (Athena)

Athena keeps disposable compiler results on `/mnt/poseidon` and ordinary Cargo
intermediates in SASE's managed temp tree. The 40 GiB sccache size is an LRU budget, not
a filesystem quota. SASE's managed-temp reaper is a **soft** retention policy: it is not
a hard cap and does not prove a build is idle.

The four largest workspace crates do not use this cache. They compile directly through
the [compile queue](#compile-queue-for-the-largest-crates). Everything else on this page
about sccache applies to the remaining, ordinary units.

Exceeding that managed-temp soft target is not independently alertable. SASE owns age-
and liveness-safe cleanup of `~/.cache/sase/tmp`. The Poseidon watcher reports actual
root-filesystem free-space pressure instead of treating a large scratch tree as a stuck
reaper.

## Effective paths

| Output                       | Location                                                                          |
| ---------------------------- | --------------------------------------------------------------------------------- |
| Compiler cache               | `/mnt/poseidon/sccache` (sccache disk backend, 40 GiB LRU)                        |
| sccache server temp          | `/mnt/poseidon/sccache/tmp` (wrapper-pinned `TMPDIR`)                             |
| sccache socket               | `/mnt/poseidon/sccache/sccache.sock`                                              |
| Compile queue state          | `~/.local/state/athena-rustc-queue/`                                              |
| Ordinary Cargo intermediates | `~/.cache/sase/tmp/build-targets/cargo-{workspace-path-hash}`                     |
| Ordinary Cargo finals        | workspace-local `target/`                                                         |
| SASE launch outputs          | per-launch `~/.cache/sase/tmp/cargo-targets/<launch>`                             |
| Isolated dev-update/prebuild | `sase-core/target/uv-tool-py` and `uv-tool-lsp` (plus a `build/` dir beside each) |
| Retired shared target        | `/mnt/poseidon/cargo-target` (root-owned, mode 0555, empty)                       |

Identify Poseidon by mount `/mnt/poseidon` and UUID
`e0d96fde-be60-4f3b-bed7-3e9700060fdb`. Device names such as `/dev/sdc1` can change.

## Commands

sccache can cache `rlib` compilations. Linked bins, cdylibs, and proc macros stay
uncached. See
[What makes two builds share a result](#what-makes-two-builds-share-a-result).

The Athena rustc wrapper pins `TMPDIR` to `/mnt/poseidon/sccache/tmp` before invoking
sccache, so the shared server cannot inherit a short-lived agent temp. It also sets
`SCCACHE_IGNORE_SERVER_IO_ERROR=1`. If sccache still exits non-zero with a stderr line
that begins with `sccache: error:` or `sccache: encountered fatal error`, the wrapper
runs the real compiler once and discards the sccache output. A genuine compiler failure
is returned unchanged. If that durable temp directory cannot be created on Poseidon, the
wrapper skips sccache rather than caching on `/`.

sccache cannot cache incremental compilation, so the wrapper splits incremental units by
emit kind. A unit carrying `-C incremental` (either `-C incremental=X` or
`-Cincremental=X`) with a metadata-only `--emit=` list (no `link`, as `cargo check` and
`cargo clippy` produce) runs incrementally straight through the real compiler, bypassing
sccache; this covers `clippy-driver` invocations too. Any other incremental unit has the
flag stripped and continues through the Poseidon/sccache path, so incremental test
builds never poison the cache. Units without an incremental flag are unchanged. Cargo no
longer sets `incremental = false`; incremental is controlled by `CARGO_INCREMENTAL`
(sase launches set it from `managed_tmp.agent_cargo_incremental`). Queued crates follow
the same split but always run the real compiler.

```bash
# sccache stats (same config/socket as builds). Counts restart with the server.
# sccache refuses to run when CARGO_INCREMENTAL=1, which agents export.
CARGO_INCREMENTAL=0 \
  SCCACHE_CONF="$HOME/.config/sccache/config" \
  SCCACHE_DIR=/mnt/poseidon/sccache \
  SCCACHE_SERVER_UDS=/mnt/poseidon/sccache/sccache.sock \
  sccache --show-stats

# server
systemctl --user status poseidon-sccache.service
journalctl --user -u poseidon-sccache.service -n 50

# watcher
systemctl --user status poseidon-cache-watch.timer
journalctl --user -u poseidon-cache-watch.service -n 50

# TRIM / SMART (existing jobs; do not replace them)
systemctl status fstrim.timer
systemctl status prometheus-node-exporter-smartmon.timer
```

## What makes two builds share a result

sccache 0.10.0 builds its key from the compiler, the arguments, the contents of the
sources and dependencies, the working directory, and nearly every `CARGO_*` variable. It
ignores `--out-dir`, `-L` and the paths given to `--extern`.

Each agent has its own `CARGO_TARGET_DIR` and `CARGO_BUILD_BUILD_DIR`. Until December
2026 those two values were part of the key, so no agent could reuse another's result:
the cache had 0 hits in 1,375 misses. The wrapper now removes both, for the sccache call
only. Cargo, direct compiles and the uncached fallback still see them.

These still miss:

- Workspace crates in another checkout, because the working directory differs.
- Crates that read `OUT_DIR` with `env!`, because that path is inside the build
  directory, and possibly the crates that depend on them.
- Builds with different `CARGO_PROFILE_*` or other `CARGO_*` values.

## The cache server

`poseidon-sccache.service` is a user service that runs the one shared sccache server in
`sase.slice`, with no idle timeout. The compilers it starts run there too. Its script,
`~/bin/poseidon-sccache-server`, takes the directory, size, socket and temp settings
from `~/lib/poseidon_cache.sh`, the same file the wrapper reads.

- **Start:** the unit skips its start when the cache is switched off, or the drive is
  missing or too full. It first asks any server an agent left on the socket to stop.
- **Crash:** systemd restarts it after 5 seconds. A compile that was in progress runs
  again locally.
- **Down:** the wrapper compiles without the cache when nothing is listening on the
  socket. It also stops the sccache client from starting its own server, which would
  live inside one agent and die with it.
- **Recovery:** `poseidon-cache-watch` starts the service again within 5 minutes once
  the cache is usable, and notifies once if it stays down.

## Switching the cache off

`POSEIDON_SCCACHE_ENABLED` in `~/lib/poseidon_cache.sh` is the only switch. `0` makes
the wrapper skip the cache. The compile queue keeps working.

- **One build:** `POSEIDON_SCCACHE_ENABLED=0 cargo build`
- **The whole host:** change its default from `1` to `0` in chezmoi's
  `home/lib/poseidon_cache.sh`, push, and run `chezmoi update -a --force` on Athena.
  Applying it also stops the service. The files on the drive stay.

**Exit rule.** Switch the cache off for the whole host if either is true:

- Hits stay under 20% after a day of normal work (`Cache hits rate` in the stats above).
- The drive's reallocated-sector count rises above **43**, the value on December 23,
  2026 (Samsung 840 EVO, serial `S1DBNSADA75939E`). The watcher notifies when this
  happens; the baseline is `POSEIDON_SMART_BASELINE_REALLOC` in the same file.

## Compile queue for the largest crates

`bob_cli`, `sase_core`, `sase_core_rs` and `sase_gateway` each need many gigabytes to
compile. The wrapper matches those exact `--crate-name` values and admits them through
one queue per user, shared by every checkout, target directory and agent. This covers
`cargo check`, Clippy and code-generating units. Other crates, build scripts and
compiler probes skip it.

| Large compiles already running | Available memory needed to start another |
| ------------------------------ | ---------------------------------------- |
| None                           | 14 GiB                                   |
| One                            | 24 GiB                                   |
| Two                            | Never starts; waits for one to end       |

Waiters start in priority order (`SASE_RUSTC_PRIORITY`: `high`, `normal`, `low`), then
in arrival order. Priority never relaxes the limits above. Agents cannot raise
themselves to `high`, and other work pauses for up to 30 seconds while a SASE update is
rebuilding.

The wrapper reports on stderr, once when it starts waiting, about once a minute after
that, and once when the compile starts:

```text
athena-rustc-queue: waiting for compile slot crate=bob_cli elapsed=0s prio=normal reason=slot
athena-rustc-queue: admitted crate=bob_cli prio=normal waited=41.8s mem=31GiB overlap=yes
```

`overlap=yes` means another large compile was already running. The wait reasons are:

| Reason           | Waiting for                                                        |
| ---------------- | ------------------------------------------------------------------ |
| `slot`           | One of two running compiles to end                                 |
| `memory`         | 14 GiB to be available                                             |
| `overlap-memory` | 24 GiB to be available, or the one running compile to end          |
| `priority`       | A waiter with higher priority                                      |
| `earlier`        | A waiter with the same priority that arrived first                 |
| `update`         | A running SASE update, for up to 30 seconds of otherwise free time |

The compiler replaces the wrapper and holds its slot lock itself, so the slot frees when
it ends, even if it crashes. Never delete the `slot-*.lock` files: a running compiler
would keep its lock on the deleted file while a new one starts beside it.

A build fails without compiling when its wait reaches 60 minutes (exit 75), or when
Cargo exits, memory cannot be read or the queue files are unsafe (exit 1). A compiler
that cannot be started exits 127.

To skip the queue for one build, set `ATHENA_RUSTC_QUEUE=0`. Those crates still compile
directly, without sccache:

```bash
ATHENA_RUSTC_QUEUE=0 cargo check
```

bob-cli's `just install` sets `RUSTC_WRAPPER=` and so skips both the queue and the
cache. That is Bryan's own command, and it is meant to stay that way.

The queue engine is `~/lib/rustc_queue.py`, shared with Apollo's
`~/bin/apollo-rustc-wrapper`. Each host has its own limits and lock files there.

## Overrides

Uncached compile, full debug, incremental on:

```bash
CARGO_INCREMENTAL=1 \
  CARGO_PROFILE_DEV_DEBUG=2 CARGO_PROFILE_TEST_DEBUG=2 \
  cargo test
```

`CARGO_INCREMENTAL=1` stays on through the wrapper for metadata-only units, which run
incrementally direct. Codegen units are stripped before sccache and the wrapper forces
`CARGO_INCREMENTAL=0` on the sccache leg, because sccache refuses every invocation (even
`rustc -vV` probes) when it is `1`. Set `RUSTC_WRAPPER=''` as well only to bypass the
wrapper entirely, including the compile queue.

A `CARGO_TARGET_DIR` override relocates final artifacts only. Intermediates still follow
`build.build-dir` unless you also set `CARGO_BUILD_BUILD_DIR`. To move a whole tree:

```bash
CARGO_TARGET_DIR=/tmp/demo-target CARGO_BUILD_BUILD_DIR=/tmp/demo-build cargo build
cargo clean   # honors the selected pair
```

SASE launches always assign a fresh target and a matching build-dir. An explicit empty
`CARGO_BUILD_BUILD_DIR` keeps Cargo's own meaning of that override.

## Unexpected usage

1. Confirm Poseidon UUID and `df` available bytes (ordinary-user view).
2. Check whether `/mnt/poseidon/cargo-target` is writable or nonempty.
3. Check sccache dir/size/socket against the managed config.
4. Check managed scratch under `$SASE_TMPDIR` (`~/.cache/sase/tmp`) separately if you
   are investigating disk use. Growth there is a SASE soft-retention issue, not an
   independent watcher alert and not something sccache can purge. The watcher notifies
   when root-filesystem free space falls below 32 GiB, with recovery only after it
   climbs back above 48 GiB.

## Rollback

To stop only the cache, use [the switch](#switching-the-cache-off) instead. Rollback
restores the recorded Cargo config and disables the watcher, server and wrapper. It must
**not** automatically restore the unbounded global Poseidon target.

1. `systemctl --user disable --now poseidon-cache-watch.timer poseidon-sccache.service`
2. Comment out or remove `build.rustc-wrapper` from `~/.cargo/config.toml`.
3. Restore the dated backup under
   `~/.local/share/sase-host-backups/20260913-poseidon-cargo/cargo-config.toml` **after
   deleting `target-dir = "/mnt/poseidon/cargo-target"`** unless you are intentionally
   performing the migration below.
4. `chezmoi apply` from a tree that no longer contains the Athena Cargo files, or ignore
   those paths.

Reopening `/mnt/poseidon/cargo-target` as a writable shared target is an explicit
migration (`chown`/`chmod` plus a `target-dir` line), not routine rollback. Do not
delete source, installed tools, or final artifacts.

To remove only the compile queue, revert its commit in chezmoi and run
`chezmoi update -a --force` on both Athena and Apollo. Both wrappers must be restored
before `~/lib/rustc_queue.py` is deleted, because large crates fail without it. Leave
running compilers and the lock files alone.

Pre-change backup: `~/.local/share/sase-host-backups/20260913-poseidon-cargo/`.
