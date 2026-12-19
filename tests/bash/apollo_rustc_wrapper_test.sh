#!/bin/bash

#################################################################################
# Offline tests for the Apollo rustc queue. Fake compilers record argv and      #
# barrier files; memory and timing come from temp fixtures, never the host.     #
#################################################################################

WRAPPER="${PWD}/home/bin/executable_apollo-rustc-wrapper"
GIB_BYTES=$((1024 * 1024 * 1024))

function set_up() {
  TEST_TMP="$(mktemp -d)"
  FAKE_BIN="${TEST_TMP}/bin"
  mkdir -p "${FAKE_BIN}" "${TEST_TMP}/sase-home/locks"
  LOCK_PATH="${TEST_TMP}/queue/compile.lock"
  MEMINFO="${TEST_TMP}/meminfo"
  export APOLLO_RUSTC_LOCK_PATH="${LOCK_PATH}"
  export APOLLO_RUSTC_MEMINFO="${MEMINFO}"
  export APOLLO_RUSTC_POLL_SECS="0.05"
  export APOLLO_RUSTC_DIAG_SECS="3600"
  export APOLLO_RUSTC_DEADLINE_SECS="10"
  export SASE_HOME="${TEST_TMP}/sase-home"
  export APOLLO_RUSTC_CODE_SWAP_LOCK_PATH="${TEST_TMP}/code-swap.lock"
  unset APOLLO_RUSTC_QUEUE APOLLO_RUSTC_WRAPPER_BYPASS
  unset APOLLO_RUSTC_PRIORITY SASE_RUSTC_PRIORITY
  unset SASE_AGENT SASE_AGENT_NAME SASE_MONITOR_ID
  unset SASE_DISABLE_CODE_SWAP_LOCK SASE_RUST_DEV_PROFILE CARGO_TARGET_DIR
  unset APOLLO_RUSTC_HIGH_OVERLAP_MIN_BYTES APOLLO_RUSTC_DRAIN_GRACE_SECS
  unset APOLLO_RUSTC_HIGH_POLL_SECS APOLLO_RUSTC_CODEGEN_MIN_BYTES
  unset APOLLO_RUSTC_METADATA_MIN_BYTES
  TEST_PIDS=""
  WRITER_STOP=""
  FLOCK_PID=""
  write_mem_gib 16
  write_fake_rustc
  write_fake_clippy
  write_writer_helper
}

function tear_down() {
  if [[ -n "${WRITER_STOP:-}" ]]; then
    touch "${WRITER_STOP}" 2>/dev/null || true
  fi
  kill_test_pids
  rm -rf "${TEST_TMP}"
  unset APOLLO_RUSTC_LOCK_PATH APOLLO_RUSTC_MEMINFO
  unset APOLLO_RUSTC_POLL_SECS APOLLO_RUSTC_DIAG_SECS APOLLO_RUSTC_DEADLINE_SECS
  unset APOLLO_RUSTC_CODE_SWAP_LOCK_PATH APOLLO_RUSTC_PRIORITY SASE_RUSTC_PRIORITY
  unset SASE_HOME SASE_AGENT SASE_AGENT_NAME SASE_MONITOR_ID
  unset SASE_DISABLE_CODE_SWAP_LOCK SASE_RUST_DEV_PROFILE CARGO_TARGET_DIR
  unset APOLLO_RUSTC_HIGH_OVERLAP_MIN_BYTES APOLLO_RUSTC_DRAIN_GRACE_SECS
  unset APOLLO_RUSTC_QUEUE APOLLO_RUSTC_WRAPPER_BYPASS
}

function kill_test_pids() {
  for pid in ${TEST_PIDS:-}; do
    if kill -0 "${pid}" 2>/dev/null; then
      kill -TERM "${pid}" 2>/dev/null || true
    fi
  done
  for pid in ${TEST_PIDS:-}; do
    if kill -0 "${pid}" 2>/dev/null; then
      sleep 0.1
      if kill -0 "${pid}" 2>/dev/null; then
        kill -KILL "${pid}" 2>/dev/null || true
      fi
    fi
  done
  wait 2>/dev/null || true
  TEST_PIDS=""
}

function track_pid() {
  TEST_PIDS="${TEST_PIDS:-} $1"
}

function write_mem_kb() {
  local kb="$1"
  local tmp="${MEMINFO}.tmp.$$"
  printf 'MemTotal:       32768 kB\nMemAvailable:   %s kB\n' "${kb}" >"${tmp}"
  mv -f "${tmp}" "${MEMINFO}"
}

function write_mem_gib() {
  local gib="$1"
  write_mem_kb $((gib * 1024 * 1024))
}

function write_fake_rustc() {
  cat >"${FAKE_BIN}/rustc" <<EOF
#!/bin/bash
echo "\$@" >>"${TEST_TMP}/rustc_args.txt"
printf '%s\n' "\$@" >"${TEST_TMP}/rustc_last.txt"
echo "FOO_BAR=\${FOO_BAR-unset}" >>"${TEST_TMP}/rustc_env.txt"
crate=""
prev=""
for arg in "\$@"; do
  if [[ "\$prev" == "--crate-name" ]]; then
    crate="\$arg"
  fi
  case "\$arg" in
    --crate-name=*) crate="\${arg#--crate-name=}" ;;
  esac
  prev="\$arg"
done
{
  flock 9
  if [[ -n "\$crate" ]]; then
    printf '%s\n' "\$crate" >>"${TEST_TMP}/start_order.txt"
  fi
} 9>"${TEST_TMP}/start_order.lock"
if [[ -n "\${APOLLO_TEST_BARRIER_START:-}" ]]; then
  touch "\${APOLLO_TEST_BARRIER_START}"
fi
if [[ -n "\${APOLLO_TEST_BARRIER_WAIT:-}" ]]; then
  for _i in \$(seq 1 400); do
    [[ -e "\${APOLLO_TEST_BARRIER_WAIT}" ]] && break
    sleep 0.05
  done
fi
if [[ -n "\${APOLLO_TEST_FD:-}" ]]; then
  echo "fd-ok" >"/proc/self/fd/\${APOLLO_TEST_FD}" || true
fi
if [[ -n "\${APOLLO_TEST_STDOUT:-}" ]]; then
  printf '%s' "\${APOLLO_TEST_STDOUT}"
fi
if [[ -n "\${APOLLO_TEST_SLEEP:-}" ]]; then
  exec sleep "\${APOLLO_TEST_SLEEP}"
fi
exit "\${FAKE_COMPILER_EXIT:-0}"
EOF
  chmod +x "${FAKE_BIN}/rustc"
  rm -f "${TEST_TMP}/rustc_args.txt" "${TEST_TMP}/rustc_last.txt" "${TEST_TMP}/start_order.txt"
}

function write_fake_clippy() {
  cat >"${FAKE_BIN}/clippy-driver" <<EOF
#!/bin/bash
printf '%s\n' "\$@" >"${TEST_TMP}/clippy_last.txt"
if [[ "\$1" == */* && -x "\$1" ]]; then
  compiler="\$1"
  shift
  exec "\$compiler" "\$@"
fi
exit "\${FAKE_COMPILER_EXIT:-0}"
EOF
  chmod +x "${FAKE_BIN}/clippy-driver"
}

function write_writer_helper() {
  cat >"${TEST_TMP}/writer_helper.py" <<'PY'
#!/usr/bin/env python3
from __future__ import annotations

import json
import os
import subprocess
import sys
import time


def main() -> int:
    lock = os.environ["APOLLO_RUSTC_CODE_SWAP_LOCK_PATH"]
    ready = os.environ["WRITER_READY"]
    stop = os.environ["WRITER_STOP"]
    op = os.environ.get("WRITER_OP", "dev.update")
    started = os.environ.get("WRITER_STARTED_AT", "t0")
    spawn_path = os.environ.get("WRITER_SPAWN_PATH", "")
    child_pid_path = os.environ.get("WRITER_CHILD_PID", "")
    hold_flock = os.environ.get("WRITER_HOLD_FLOCK") == "1"
    os.makedirs(os.path.dirname(lock) or ".", exist_ok=True)
    payload = json.dumps(
        {"op": op, "pid": os.getpid(), "started_at": started}
    ).encode()
    fd = os.open(lock, os.O_RDWR | os.O_CREAT | os.O_TRUNC, 0o600)
    os.write(fd, payload)
    os.fsync(fd)
    if hold_flock:
        import fcntl

        fcntl.flock(fd, fcntl.LOCK_EX)
    with open(ready, "w", encoding="utf-8") as handle:
        handle.write(str(os.getpid()))
    child = None
    while not os.path.exists(stop):
        if child is None and spawn_path and os.path.exists(spawn_path):
            spec = json.loads(open(spawn_path, encoding="utf-8").read())
            try:
                os.unlink(spawn_path)
            except FileNotFoundError:
                pass
            env = os.environ.copy()
            env.update(spec.get("env") or {})
            for name in spec.get("unset") or []:
                env.pop(name, None)
            stdout = (
                open(spec["stdout"], "wb")
                if spec.get("stdout")
                else subprocess.DEVNULL
            )
            stderr = (
                open(spec["stderr"], "wb")
                if spec.get("stderr")
                else subprocess.DEVNULL
            )
            child = subprocess.Popen(
                spec["argv"], env=env, stdout=stdout, stderr=stderr
            )
            if child_pid_path:
                with open(child_pid_path, "w", encoding="utf-8") as handle:
                    handle.write(str(child.pid))
        time.sleep(0.05)
    if child is not None and child.poll() is None:
        child.terminate()
        try:
            child.wait(timeout=2)
        except subprocess.TimeoutExpired:
            child.kill()
            child.wait()
    os.close(fd)
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
PY
}

function waiters_dir() {
  printf '%s/waiters' "$(dirname "${LOCK_PATH}")"
}

function wait_file() {
  local path="$1"
  local attempts="${2:-100}"
  python3 -I -c "
import os, sys, time
path, attempts = sys.argv[1], int(sys.argv[2])
for _ in range(attempts):
    if os.path.exists(path):
        sys.exit(0)
    time.sleep(0.05)
sys.stderr.write('timeout waiting for %s\n' % path)
sys.exit(1)
" "${path}" "${attempts}"
}

function wait_n_tickets() {
  local want="$1"
  local attempts="${2:-100}"
  python3 -I -c "
import os, sys, time
d, want, attempts = sys.argv[1], int(sys.argv[2]), int(sys.argv[3])
names = []
for _ in range(attempts):
    try:
        names = [n for n in os.listdir(d) if n.endswith('.waiter')]
    except FileNotFoundError:
        names = []
    if len(names) >= want:
        sys.exit(0)
    time.sleep(0.05)
sys.stderr.write(
    'timeout waiting for %s tickets in %s, have %s %s\n'
    % (want, d, len(names), ' '.join(names))
)
sys.exit(1)
" "$(waiters_dir)" "${want}" "${attempts}"
}

function wait_pid_exit() {
  local pid="$1"
  local attempts="${2:-100}"
  python3 -I -c "
import os, sys, time
pid, attempts = int(sys.argv[1]), int(sys.argv[2])
for _ in range(attempts):
    try:
        os.kill(pid, 0)
    except ProcessLookupError:
        sys.exit(0)
    except PermissionError:
        sys.exit(0)
    time.sleep(0.05)
sys.stderr.write('timeout waiting for pid %s to exit\n' % pid)
sys.exit(1)
" "${pid}" "${attempts}"
}

function ticket_prefixes() {
  python3 -I -c "
import os, sys
d = sys.argv[1]
try:
    names = [n for n in os.listdir(d) if n.endswith('.waiter')]
except FileNotFoundError:
    names = []
print(' '.join(sorted(n.split('-', 1)[0] for n in names)))
" "$(waiters_dir)"
}

function start_heavy() {
  local tag="$1"
  local crate="$2"
  local emit="${3:-link}"
  python3 -I "${WRAPPER}" "${FAKE_BIN}/rustc" --crate-name "${crate}" \
    --emit="${emit}" "src/${tag}.rs" \
    >"${TEST_TMP}/${tag}.out" 2>"${TEST_TMP}/${tag}.err" &
  local pid=$!
  track_pid "${pid}"
  printf '%s\n' "${pid}"
}

function hold_compile_lock() {
  mkdir -p "$(dirname "${LOCK_PATH}")"
  touch "${LOCK_PATH}"
  flock -x "${LOCK_PATH}" sleep 60 &
  FLOCK_PID=$!
  track_pid "${FLOCK_PID}"
  python3 -I -c "
import fcntl, os, sys, time
path = sys.argv[1]
for _ in range(100):
    fd = os.open(path, os.O_RDWR)
    try:
        fcntl.flock(fd, fcntl.LOCK_EX | fcntl.LOCK_NB)
    except BlockingIOError:
        os.close(fd)
        sys.exit(0)
    os.close(fd)
    time.sleep(0.05)
sys.stderr.write('timeout waiting for compile.lock hold\n')
sys.exit(1)
" "${LOCK_PATH}"
  printf '%s\n' "${FLOCK_PID}"
}

function release_compile_lock() {
  if [[ -n "${FLOCK_PID:-}" ]]; then
    pkill -TERM -P "${FLOCK_PID}" 2>/dev/null || true
    kill -TERM "${FLOCK_PID}" 2>/dev/null || true
    sleep 0.05
    kill -KILL "${FLOCK_PID}" 2>/dev/null || true
    pkill -KILL -P "${FLOCK_PID}" 2>/dev/null || true
    wait_pid_exit "${FLOCK_PID}" 40 || true
    FLOCK_PID=""
  fi
}

function start_held_compiler() {
  local tag="${1:-hold}"
  local crate="${2:-sase_core_rs}"
  APOLLO_RUSTC_PRIORITY=normal \
    APOLLO_TEST_BARRIER_START="${TEST_TMP}/${tag}.start" \
    APOLLO_TEST_BARRIER_WAIT="${TEST_TMP}/${tag}.release" \
    start_heavy "${tag}" "${crate}"
}

function wait_start_order() {
  python3 -I -c "
import time, sys
path = sys.argv[1]
want = sys.argv[2].split(',')
lines = []
for _ in range(120):
    try:
        lines = open(path).read().splitlines()
    except FileNotFoundError:
        lines = []
    if lines == want:
        sys.exit(0)
    time.sleep(0.05)
sys.stderr.write('start order %r want %r\n' % (lines, want))
sys.exit(1)
" "$1" "$2"
}

function start_live_writer() {
  WRITER_STOP="${TEST_TMP}/writer.stop"
  rm -f "${WRITER_STOP}" "${TEST_TMP}/writer.ready"
  WRITER_READY="${TEST_TMP}/writer.ready" WRITER_STOP="${WRITER_STOP}" \
    WRITER_OP="${1:-dev.update}" WRITER_STARTED_AT="${2:-t0}" \
    WRITER_HOLD_FLOCK="${3:-}" WRITER_SPAWN_PATH="${TEST_TMP}/writer.spawn" \
    WRITER_CHILD_PID="${TEST_TMP}/writer.child" \
    python3 -I "${TEST_TMP}/writer_helper.py" &
  track_pid $!
  wait_file "${TEST_TMP}/writer.ready"
}

function spawn_writer_child() {
  python3 -I -c "
import json, os, sys
open(sys.argv[1], 'w', encoding='utf-8').write(sys.argv[2])
" "${TEST_TMP}/writer.spawn" "$1"
}

function lock_state() {
  python3 -I -c "
import fcntl, os, sys
compile_path = sys.argv[1]
high_path = os.path.join(os.path.dirname(compile_path), 'high.lock')

def probe(path, exclusive):
    if not os.path.exists(path):
        return 'missing'
    fd = os.open(path, os.O_RDWR)
    try:
        flags = fcntl.LOCK_EX | fcntl.LOCK_NB if exclusive else fcntl.LOCK_SH | fcntl.LOCK_NB
        try:
            fcntl.flock(fd, flags)
            fcntl.flock(fd, fcntl.LOCK_UN)
            return 'free'
        except BlockingIOError:
            return 'busy'
    finally:
        os.close(fd)

print('compile=' + probe(compile_path, True))
print('high=' + probe(high_path, True))
print('high_sh=' + probe(high_path, False))
" "${LOCK_PATH}"
}

function fd_targets() {
  python3 -I -c "
import os, sys
pid = sys.argv[1]
base = '/proc/%s/fd' % pid
for name in os.listdir(base):
    try:
        print(os.readlink(os.path.join(base, name)))
    except OSError:
        pass
" "$1"
}

function run_gated() {
  WRAPPER_RC=0
  WRAPPER_OUT="${TEST_TMP}/wrapper_out.txt"
  WRAPPER_ERR="${TEST_TMP}/wrapper_err.txt"
  python3 -I "${WRAPPER}" "$@" >"${WRAPPER_OUT}" 2>"${WRAPPER_ERR}" || WRAPPER_RC=$?
}

function test_heavy_crate_is_gated_but_unrelated_passes_through() {
  run_gated "${FAKE_BIN}/rustc" --crate-name bob_cli --emit=link src/lib.rs
  assert_same "0" "${WRAPPER_RC}"
  assert_file_exists "${TEST_TMP}/rustc_last.txt"
  rm -f "${TEST_TMP}/rustc_last.txt"
  run_gated "${FAKE_BIN}/rustc" --crate-name some_other_crate --emit=link src/lib.rs
  assert_same "0" "${WRAPPER_RC}"
  assert_contains "some_other_crate" "$(cat "${TEST_TMP}/rustc_last.txt")"
}

function test_probes_and_missing_crate_pass_through() {
  run_gated "${FAKE_BIN}/rustc" --version
  assert_same "0" "${WRAPPER_RC}"
  run_gated "${FAKE_BIN}/rustc" --crate-name bob_cli --print sysroot
  assert_same "0" "${WRAPPER_RC}"
  run_gated "${FAKE_BIN}/rustc" --emit=link src/lib.rs
  assert_same "0" "${WRAPPER_RC}"
}

function test_explicit_bypass_env_passes_through() {
  APOLLO_RUSTC_QUEUE=0 run_gated "${FAKE_BIN}/rustc" --crate-name bob_cli --emit=link src/lib.rs
  assert_same "0" "${WRAPPER_RC}"
  APOLLO_RUSTC_WRAPPER_BYPASS=1 run_gated "${FAKE_BIN}/rustc" --crate-name bob_cli --emit=link src/lib.rs
  assert_same "0" "${WRAPPER_RC}"
}

function test_two_word_crate_name_and_emit_are_gated() {
  run_gated "${FAKE_BIN}/rustc" --crate-name bob_cli --emit metadata src/lib.rs
  assert_same "0" "${WRAPPER_RC}"
  assert_contains "bob_cli" "$(cat "${TEST_TMP}/rustc_last.txt")"
  rm -f "${TEST_TMP}/rustc_last.txt"
  run_gated "${FAKE_BIN}/rustc" --crate-name=sase_core --emit=link src/lib.rs
  assert_same "0" "${WRAPPER_RC}"
  assert_contains "sase_core" "$(cat "${TEST_TMP}/rustc_last.txt")"
}

function test_build_script_and_substring_never_match() {
  run_gated "${FAKE_BIN}/rustc" --crate-name build_script_build --emit=link src/lib.rs
  assert_same "0" "${WRAPPER_RC}"
  run_gated "${FAKE_BIN}/rustc" --crate-name my_bob_cli_wrapper --emit=link src/lib.rs
  assert_same "0" "${WRAPPER_RC}"
  assert_contains "my_bob_cli_wrapper" "$(cat "${TEST_TMP}/rustc_last.txt")"
}

function test_exact_argv_with_spaces_is_preserved() {
  run_gated "${FAKE_BIN}/rustc" --crate-name bob_cli --emit=link --cfg 'feature="foo bar"' src/lib.rs
  assert_same "0" "${WRAPPER_RC}"
  assert_contains 'feature="foo bar"' "$(cat "${TEST_TMP}/rustc_last.txt")"
}

function test_nested_clippy_chain_is_gated() {
  run_gated "${FAKE_BIN}/clippy-driver" "${FAKE_BIN}/rustc" --crate-name bob_cli --emit=link src/lib.rs
  assert_same "0" "${WRAPPER_RC}"
  assert_file_exists "${TEST_TMP}/clippy_last.txt"
  assert_file_exists "${TEST_TMP}/rustc_last.txt"
  assert_contains "bob_cli" "$(cat "${TEST_TMP}/rustc_last.txt")"
}

function test_nonzero_exit_and_stdout_are_preserved() {
  FAKE_COMPILER_EXIT=3 APOLLO_TEST_STDOUT='{"ok":true}' run_gated "${FAKE_BIN}/rustc" --crate-name bob_cli --emit=link src/lib.rs
  assert_same "3" "${WRAPPER_RC}"
  assert_same '{"ok":true}' "$(cat "${TEST_TMP}/wrapper_out.txt")"
  assert_not_contains "src/lib.rs" "$(cat "${TEST_TMP}/wrapper_err.txt")"
}

function test_metadata_threshold_boundaries() {
  write_mem_kb $((7 * 1024 * 1024))
  run_gated "${FAKE_BIN}/rustc" --crate-name bob_cli --emit=metadata src/lib.rs
  assert_same "0" "${WRAPPER_RC}"
  rm -f "${TEST_TMP}/rustc_last.txt"
  write_mem_kb $(((7 * 1024 * 1024) - 1024))
  APOLLO_RUSTC_DEADLINE_SECS=1 run_gated "${FAKE_BIN}/rustc" --crate-name bob_cli --emit=metadata src/lib.rs
  assert_same "75" "${WRAPPER_RC}"
  assert_file_not_exists "${TEST_TMP}/rustc_last.txt"
}

function test_codegen_threshold_boundaries() {
  write_mem_kb $((13 * 1024 * 1024))
  run_gated "${FAKE_BIN}/rustc" --crate-name bob_cli --emit=link src/lib.rs
  assert_same "0" "${WRAPPER_RC}"
  rm -f "${TEST_TMP}/rustc_last.txt"
  write_mem_kb $(((13 * 1024 * 1024) - 1024))
  APOLLO_RUSTC_DEADLINE_SECS=1 run_gated "${FAKE_BIN}/rustc" --crate-name bob_cli --emit=link src/lib.rs
  assert_same "75" "${WRAPPER_RC}"
  assert_file_not_exists "${TEST_TMP}/rustc_last.txt"
}

function test_unknown_emit_uses_codegen_floor() {
  write_mem_kb $((8 * 1024 * 1024))
  APOLLO_RUSTC_DEADLINE_SECS=1 run_gated "${FAKE_BIN}/rustc" --crate-name bob_cli src/lib.rs
  assert_same "75" "${WRAPPER_RC}"
  assert_file_not_exists "${TEST_TMP}/rustc_last.txt"
  write_mem_kb $((14 * 1024 * 1024))
  run_gated "${FAKE_BIN}/rustc" --crate-name bob_cli src/lib.rs
  assert_same "0" "${WRAPPER_RC}"
}

function test_timeout_without_memory_fails_cleanly() {
  write_mem_kb $((1 * 1024 * 1024))
  APOLLO_RUSTC_DEADLINE_SECS=1 run_gated "${FAKE_BIN}/rustc" --crate-name bob_cli --emit=link src/lib.rs
  assert_same "75" "${WRAPPER_RC}"
  assert_file_not_exists "${TEST_TMP}/rustc_last.txt"
  assert_contains "deadline" "$(cat "${TEST_TMP}/wrapper_err.txt")"
}

function test_unreadable_memory_fails_without_compile() {
  export APOLLO_RUSTC_MEMINFO="${TEST_TMP}/does-not-exist"
  run_gated "${FAKE_BIN}/rustc" --crate-name bob_cli --emit=link src/lib.rs
  assert_same "1" "${WRAPPER_RC}"
  assert_file_not_exists "${TEST_TMP}/rustc_last.txt"
}

function test_lock_failure_fails_without_compile() {
  ln -s "${TEST_TMP}/other" "${TEST_TMP}/bad.lock"
  APOLLO_RUSTC_LOCK_PATH="${TEST_TMP}/bad.lock" run_gated "${FAKE_BIN}/rustc" --crate-name bob_cli --emit=link src/lib.rs
  assert_same "1" "${WRAPPER_RC}"
  assert_file_not_exists "${TEST_TMP}/rustc_last.txt"
}

function test_different_heavy_crates_never_overlap() {
  APOLLO_TEST_SLEEP=1 APOLLO_TEST_BARRIER_START="${TEST_TMP}/a.start" \
    python3 -I "${WRAPPER}" "${FAKE_BIN}/rustc" --crate-name bob_cli --emit=link src/a.rs \
    >"${TEST_TMP}/a.out" 2>"${TEST_TMP}/a.err" &
  pid_a=$!
  track_pid "${pid_a}"
  wait_file "${TEST_TMP}/a.start"
  start_b=$(date +%s%N)
  run_gated "${FAKE_BIN}/rustc" --crate-name sase_core --emit=link src/b.rs
  end_b=$(date +%s%N)
  wait "${pid_a}" || true
  assert_same "0" "${WRAPPER_RC}"
  assert_file_exists "${TEST_TMP}/a.start"
  elapsed_ms=$(((end_b - start_b) / 1000000))
  if [[ "${elapsed_ms}" -lt 400 ]]; then
    printf 'expected serialization, second build finished in %sms\n' "${elapsed_ms}" >&2
    return 1
  fi
}

function test_unrelated_work_proceeds_during_hold() {
  APOLLO_TEST_SLEEP=2 \
    python3 -I "${WRAPPER}" "${FAKE_BIN}/rustc" --crate-name bob_cli --emit=link src/a.rs \
    >"${TEST_TMP}/hold.out" 2>"${TEST_TMP}/hold.err" &
  holder=$!
  track_pid "${holder}"
  sleep 0.3
  start=$(date +%s%N)
  run_gated "${FAKE_BIN}/rustc" --crate-name tiny_crate --emit=link src/tiny.rs
  rc=$?
  end=$(date +%s%N)
  assert_same "0" "${rc}"
  elapsed_ms=$(((end - start) / 1000000))
  if [[ "${elapsed_ms}" -gt 1500 ]]; then
    printf 'unrelated build blocked for %sms during hold\n' "${elapsed_ms}" >&2
    kill -TERM "${holder}" 2>/dev/null || true
    wait "${holder}" 2>/dev/null || true
    return 1
  fi
  wait "${holder}" || true
}

function test_low_memory_waiter_yields_to_eligible_work() {
  write_mem_kb $((8 * 1024 * 1024))
  APOLLO_RUSTC_DEADLINE_SECS=6 \
    python3 -I "${WRAPPER}" "${FAKE_BIN}/rustc" --crate-name bob_cli --emit=link src/slow.rs \
    >"${TEST_TMP}/slow.out" 2>"${TEST_TMP}/slow.err" &
  waiter=$!
  track_pid "${waiter}"
  sleep 0.3
  run_gated "${FAKE_BIN}/rustc" --crate-name bob_cli --emit=metadata src/fast.rs
  assert_same "0" "${WRAPPER_RC}"
  kill -TERM "${waiter}" 2>/dev/null || true
  wait "${waiter}" 2>/dev/null || true
}

function test_parent_loss_aborts_queued_build() {
  hold_compile_lock >/dev/null
  python3 -I -c "
import glob, os, subprocess, sys, time
wrapper = sys.argv[1]
rustc = sys.argv[2]
lock = sys.argv[3]
out_path = sys.argv[4]
err_path = sys.argv[5]
pid_path = sys.argv[6]
waiters = os.path.join(os.path.dirname(lock), 'waiters')
env = os.environ.copy()
with open(out_path, 'wb') as out, open(err_path, 'wb') as err:
    proc = subprocess.Popen(
        [sys.executable, '-I', wrapper, rustc,
         '--crate-name', 'bob_cli', '--emit=link', 'src/lib.rs'],
        stdout=out, stderr=err, env=env,
    )
with open(pid_path, 'w', encoding='utf-8') as handle:
    handle.write(str(proc.pid))
for _ in range(100):
    if glob.glob(os.path.join(waiters, '*.waiter')):
        sys.exit(0)
    if proc.poll() is not None:
        sys.exit(3)
    time.sleep(0.05)
proc.kill()
sys.exit(2)
" "${WRAPPER}" "${FAKE_BIN}/rustc" "${LOCK_PATH}" \
    "${TEST_TMP}/parent_out" "${TEST_TMP}/parent_err" "${TEST_TMP}/parent_pid"
  parent_rc=$?
  assert_same "0" "${parent_rc}"
  wrapper_pid="$(cat "${TEST_TMP}/parent_pid")"
  track_pid "${wrapper_pid}"
  wait_pid_exit "${wrapper_pid}"
  assert_file_not_exists "${TEST_TMP}/rustc_last.txt"
  assert_contains "parent" "$(cat "${TEST_TMP}/parent_err")"
}

function test_inherited_env_and_fd_survive_queue() {
  export APOLLO_TEST_FD_FILE="${TEST_TMP}/fdfile"
  rm -f "${APOLLO_TEST_FD_FILE}" "${TEST_TMP}/rustc_env.txt"
  FOO_BAR="baz-qux" run_gated "${FAKE_BIN}/rustc" --crate-name bob_cli --emit=link src/lib.rs
  assert_same "0" "${WRAPPER_RC}"
  assert_contains "FOO_BAR=baz-qux" "$(cat "${TEST_TMP}/rustc_env.txt")"
  python3 -I -c "import os; fd=os.open('${TEST_TMP}/fdfile', os.O_WRONLY|os.O_CREAT, 0o600); os.set_inheritable(fd, True); os.environ['APOLLO_TEST_FD']=str(fd); os.environ['APOLLO_RUSTC_LOCK_PATH']='${LOCK_PATH}'; os.environ['APOLLO_RUSTC_MEMINFO']='${MEMINFO}'; os.environ['APOLLO_RUSTC_POLL_SECS']='0.05'; os.execvpe('python3', ['python3','-I','${WRAPPER}','${FAKE_BIN}/rustc','--crate-name','bob_cli','--emit=link','src/lib.rs'], os.environ)"
  assert_file_exists "${TEST_TMP}/fdfile"
  assert_contains "fd-ok" "$(cat "${TEST_TMP}/fdfile")"
}

function test_cancel_waiter_releases_no_stale_launch() {
  APOLLO_TEST_SLEEP=2 APOLLO_TEST_BARRIER_START="${TEST_TMP}/holder.start" \
    python3 -I "${WRAPPER}" "${FAKE_BIN}/rustc" --crate-name bob_cli --emit=link src/h.rs \
    >"${TEST_TMP}/holder.out" 2>"${TEST_TMP}/holder.err" &
  holder=$!
  track_pid "${holder}"
  wait_file "${TEST_TMP}/holder.start"
  APOLLO_RUSTC_DEADLINE_SECS=30 \
    python3 -I "${WRAPPER}" "${FAKE_BIN}/rustc" --crate-name sase_core --emit=link src/w.rs \
    >"${TEST_TMP}/waiter.out" 2>"${TEST_TMP}/waiter.err" &
  waiter=$!
  track_pid "${waiter}"
  sleep 0.3
  kill -TERM "${waiter}" 2>/dev/null || true
  wait "${waiter}" 2>/dev/null || true
  wait "${holder}" || true
  rm -f "${TEST_TMP}/rustc_last.txt"
  run_gated "${FAKE_BIN}/rustc" --crate-name sase_gateway --emit=link src/next.rs
  assert_same "0" "${WRAPPER_RC}"
  assert_contains "sase_gateway" "$(cat "${TEST_TMP}/rustc_last.txt")"
}

function test_terminate_holder_releases_lock_for_waiter() {
  APOLLO_TEST_SLEEP=10 APOLLO_TEST_BARRIER_START="${TEST_TMP}/killholder.start" \
    python3 -I "${WRAPPER}" "${FAKE_BIN}/rustc" --crate-name bob_cli --emit=link src/h.rs \
    >"${TEST_TMP}/killholder.out" 2>"${TEST_TMP}/killholder.err" &
  holder=$!
  track_pid "${holder}"
  wait_file "${TEST_TMP}/killholder.start"
  APOLLO_RUSTC_DEADLINE_SECS=15 \
    python3 -I "${WRAPPER}" "${FAKE_BIN}/rustc" --crate-name sase_core --emit=link src/w.rs \
    >"${TEST_TMP}/killwaiter.out" 2>"${TEST_TMP}/killwaiter.err" &
  waiter=$!
  track_pid "${waiter}"
  sleep 0.5
  kill -TERM "${holder}" 2>/dev/null || true
  wait "${waiter}" || waiter_rc=$?
  assert_same "0" "${waiter_rc:-$?}"
  wait "${holder}" 2>/dev/null || true
}

function test_priority_order_high_before_normal_before_low() {
  write_mem_gib 16
  start_held_compiler hold sase_core_rs >/dev/null
  wait_file "${TEST_TMP}/hold.start"
  APOLLO_RUSTC_PRIORITY=low start_heavy low sase_gateway >/dev/null
  wait_n_tickets 1
  APOLLO_RUSTC_PRIORITY=normal start_heavy normal sase_core >/dev/null
  wait_n_tickets 2
  APOLLO_RUSTC_PRIORITY=high start_heavy high bob_cli >/dev/null
  wait_n_tickets 3
  assert_same "0 1 2" "$(ticket_prefixes)"
  touch "${TEST_TMP}/hold.release"
  wait_start_order "${TEST_TMP}/start_order.txt" "sase_core_rs,bob_cli,sase_core,sase_gateway"
  assert_same "0" "$?"
}

function test_fifo_among_equal_priority() {
  write_mem_gib 16
  start_held_compiler hold sase_core_rs >/dev/null
  wait_file "${TEST_TMP}/hold.start"
  APOLLO_RUSTC_PRIORITY=normal start_heavy first bob_cli >/dev/null
  wait_n_tickets 1
  APOLLO_RUSTC_PRIORITY=normal start_heavy second sase_core >/dev/null
  wait_n_tickets 2
  touch "${TEST_TMP}/hold.release"
  wait_start_order "${TEST_TMP}/start_order.txt" "sase_core_rs,bob_cli,sase_core"
  assert_same "0" "$?"
}

function test_pending_high_blocks_lower_priority_metadata() {
  write_mem_kb $((8 * 1024 * 1024))
  APOLLO_RUSTC_PRIORITY=high APOLLO_TEST_BARRIER_START="${TEST_TMP}/high.start" \
    APOLLO_TEST_BARRIER_WAIT="${TEST_TMP}/high.release" \
    start_heavy high bob_cli >/dev/null
  wait_n_tickets 1
  APOLLO_RUSTC_PRIORITY=normal APOLLO_TEST_BARRIER_START="${TEST_TMP}/meta.start" \
    start_heavy meta sase_core metadata >/dev/null
  wait_n_tickets 2
  sleep 0.4
  assert_file_not_exists "${TEST_TMP}/high.start"
  assert_file_not_exists "${TEST_TMP}/meta.start"
  write_mem_gib 13
  wait_file "${TEST_TMP}/high.start"
  sleep 0.3
  assert_file_not_exists "${TEST_TMP}/meta.start"
  assert_contains "overlap=no" "$(cat "${TEST_TMP}/high.err")"
  touch "${TEST_TMP}/high.release"
  wait_file "${TEST_TMP}/meta.start"
}

function test_simultaneous_waiters_no_duplicate_starts() {
  write_mem_gib 16
  APOLLO_RUSTC_PRIORITY=normal start_heavy a bob_cli >/dev/null
  APOLLO_RUSTC_PRIORITY=normal start_heavy b sase_core >/dev/null
  APOLLO_RUSTC_PRIORITY=normal start_heavy c sase_gateway >/dev/null
  python3 -I -c "
import time, sys
path = sys.argv[1]
want = set(sys.argv[2].split(','))
for _ in range(120):
    try:
        lines = open(path).read().splitlines()
    except FileNotFoundError:
        lines = []
    if set(lines) == want and len(lines) == 3:
        sys.exit(0)
    time.sleep(0.05)
sys.stderr.write('starts %r\n' % (lines,))
sys.exit(1)
" "${TEST_TMP}/start_order.txt" "bob_cli,sase_core,sase_gateway"
  state="$(lock_state)"
  assert_contains "compile=free" "${state}"
  assert_contains "high=free" "${state}"
}

function test_sigkill_queued_high_is_reclaimed() {
  write_mem_gib 16
  hold_compile_lock >/dev/null
  APOLLO_RUSTC_PRIORITY=high start_heavy high bob_cli >/dev/null
  wait_n_tickets 1
  high_pid="$(python3 -I -c "
import json, os, sys
d = sys.argv[1]
for name in os.listdir(d):
    if name.endswith('.waiter'):
        raw = open(os.path.join(d, name), 'rb').read()
        print(json.loads(raw)['pid'])
        break
" "$(waiters_dir)")"
  kill -KILL "${high_pid}" 2>/dev/null || true
  APOLLO_RUSTC_PRIORITY=normal start_heavy live sase_core >/dev/null
  python3 -I -c "
import os, sys, time
d = sys.argv[1]
for _ in range(100):
    names = [n for n in os.listdir(d) if n.endswith('.waiter')] if os.path.isdir(d) else []
    if len(names) == 1 and names[0].startswith('1-'):
        sys.exit(0)
    time.sleep(0.05)
sys.stderr.write('tickets %r\n' % (names,))
sys.exit(1)
" "$(waiters_dir)"
  assert_same "0" "$?"
}

function test_abandoned_temp_is_reclaimed() {
  mkdir -p "$(waiters_dir)"
  printf 'stale\n' >"$(waiters_dir)/.tmp-abandoned"
  run_gated "${FAKE_BIN}/rustc" --crate-name bob_cli --emit=link src/lib.rs
  assert_same "0" "${WRAPPER_RC}"
  assert_file_not_exists "$(waiters_dir)/.tmp-abandoned"
}

function test_queue_dir_symlink_fails_closed() {
  mkdir -p "${TEST_TMP}/real-queue"
  ln -s "${TEST_TMP}/real-queue" "${TEST_TMP}/queue"
  run_gated "${FAKE_BIN}/rustc" --crate-name bob_cli --emit=link src/lib.rs
  assert_same "1" "${WRAPPER_RC}"
  assert_file_not_exists "${TEST_TMP}/rustc_last.txt"
}

function test_waiters_symlink_fails_closed() {
  mkdir -p "$(dirname "${LOCK_PATH}")" "${TEST_TMP}/other-waiters"
  ln -s "${TEST_TMP}/other-waiters" "$(waiters_dir)"
  run_gated "${FAKE_BIN}/rustc" --crate-name bob_cli --emit=link src/lib.rs
  assert_same "1" "${WRAPPER_RC}"
  assert_file_not_exists "${TEST_TMP}/rustc_last.txt"
}

function test_ticket_symlink_fails_closed() {
  mkdir -p "$(waiters_dir)"
  ln -s "${TEST_TMP}/missing-ticket" "$(waiters_dir)/0-000.waiter"
  run_gated "${FAKE_BIN}/rustc" --crate-name bob_cli --emit=link src/lib.rs
  assert_same "1" "${WRAPPER_RC}"
  assert_file_not_exists "${TEST_TMP}/rustc_last.txt"
  assert_contains "unsafe wait queue" "$(cat "${TEST_TMP}/wrapper_err.txt")"
}

function test_high_lock_symlink_fails_closed() {
  mkdir -p "$(dirname "${LOCK_PATH}")"
  ln -s "${TEST_TMP}/missing-high" "$(dirname "${LOCK_PATH}")/high.lock"
  run_gated "${FAKE_BIN}/rustc" --crate-name bob_cli --emit=link src/lib.rs
  assert_same "1" "${WRAPPER_RC}"
  assert_file_not_exists "${TEST_TMP}/rustc_last.txt"
}

function test_exec_failure_returns_127() {
  run_gated "${TEST_TMP}/no-such-compiler" --crate-name bob_cli --emit=link src/lib.rs
  assert_same "127" "${WRAPPER_RC}"
  assert_contains "compiler exec failed" "$(cat "${TEST_TMP}/wrapper_err.txt")"
}

function test_overlap_at_exactly_20gib() {
  write_mem_kb $((20 * 1024 * 1024))
  APOLLO_RUSTC_PRIORITY=normal \
    APOLLO_TEST_BARRIER_START="${TEST_TMP}/n.start" \
    APOLLO_TEST_BARRIER_WAIT="${TEST_TMP}/n.release" \
    start_heavy n bob_cli >/dev/null
  wait_file "${TEST_TMP}/n.start"
  APOLLO_RUSTC_PRIORITY=high \
    APOLLO_TEST_BARRIER_START="${TEST_TMP}/h.start" \
    APOLLO_TEST_BARRIER_WAIT="${TEST_TMP}/h.release" \
    start_heavy h sase_core >/dev/null
  wait_file "${TEST_TMP}/h.start"
  assert_contains "overlap=yes" "$(cat "${TEST_TMP}/h.err")"
  state="$(lock_state)"
  assert_contains "compile=busy" "${state}"
  assert_contains "high=busy" "${state}"
}

function test_no_overlap_just_below_20gib() {
  write_mem_kb $(((20 * 1024 * 1024) - 1))
  APOLLO_RUSTC_PRIORITY=normal \
    APOLLO_TEST_BARRIER_START="${TEST_TMP}/n.start" \
    APOLLO_TEST_BARRIER_WAIT="${TEST_TMP}/n.release" \
    start_heavy n bob_cli >/dev/null
  wait_file "${TEST_TMP}/n.start"
  APOLLO_RUSTC_PRIORITY=high \
    APOLLO_TEST_BARRIER_START="${TEST_TMP}/h.start" \
    start_heavy h sase_core >/dev/null
  sleep 0.4
  assert_file_not_exists "${TEST_TMP}/h.start"
  touch "${TEST_TMP}/n.release"
  wait_file "${TEST_TMP}/h.start"
  assert_contains "overlap=no" "$(cat "${TEST_TMP}/h.err")"
}

function test_high_free_slot_at_13gib() {
  write_mem_gib 13
  APOLLO_RUSTC_PRIORITY=high \
    APOLLO_TEST_BARRIER_START="${TEST_TMP}/h.start" \
    APOLLO_TEST_BARRIER_WAIT="${TEST_TMP}/h.release" \
    start_heavy h bob_cli >/dev/null
  wait_file "${TEST_TMP}/h.start"
  assert_contains "overlap=no" "$(cat "${TEST_TMP}/h.err")"
  state="$(lock_state)"
  assert_contains "compile=busy" "${state}"
  assert_contains "high=busy" "${state}"
  touch "${TEST_TMP}/h.release"
}

function test_two_high_callers_never_overlap() {
  write_mem_gib 24
  APOLLO_RUSTC_PRIORITY=high \
    APOLLO_TEST_BARRIER_START="${TEST_TMP}/h1.start" \
    APOLLO_TEST_BARRIER_WAIT="${TEST_TMP}/h1.release" \
    start_heavy h1 bob_cli >/dev/null
  wait_file "${TEST_TMP}/h1.start"
  APOLLO_RUSTC_PRIORITY=high \
    APOLLO_TEST_BARRIER_START="${TEST_TMP}/h2.start" \
    start_heavy h2 sase_core >/dev/null
  sleep 0.4
  assert_file_not_exists "${TEST_TMP}/h2.start"
  touch "${TEST_TMP}/h1.release"
  wait_file "${TEST_TMP}/h2.start"
}

function test_overlap_high_survives_normal_exit_third_waits() {
  write_mem_gib 20
  APOLLO_RUSTC_PRIORITY=normal \
    APOLLO_TEST_BARRIER_START="${TEST_TMP}/n.start" \
    APOLLO_TEST_BARRIER_WAIT="${TEST_TMP}/n.release" \
    start_heavy n bob_cli
  n_pid=$!
  wait_file "${TEST_TMP}/n.start"
  APOLLO_RUSTC_PRIORITY=high \
    APOLLO_TEST_BARRIER_START="${TEST_TMP}/h.start" \
    APOLLO_TEST_BARRIER_WAIT="${TEST_TMP}/h.release" \
    start_heavy h sase_core
  h_pid=$!
  wait_file "${TEST_TMP}/h.start"
  touch "${TEST_TMP}/n.release"
  wait_pid_exit "${n_pid}"
  APOLLO_RUSTC_PRIORITY=normal \
    APOLLO_TEST_BARRIER_START="${TEST_TMP}/t.start" \
    start_heavy t sase_gateway >/dev/null
  sleep 0.5
  assert_file_not_exists "${TEST_TMP}/t.start"
  state="$(lock_state)"
  assert_contains "high=busy" "${state}"
  touch "${TEST_TMP}/h.release"
  wait_file "${TEST_TMP}/t.start"
}

function test_overlap_high_exits_first_normal_keeps_compile_lock() {
  write_mem_gib 20
  APOLLO_RUSTC_PRIORITY=normal \
    APOLLO_TEST_BARRIER_START="${TEST_TMP}/n.start" \
    APOLLO_TEST_BARRIER_WAIT="${TEST_TMP}/n.release" \
    start_heavy n bob_cli
  n_pid=$!
  wait_file "${TEST_TMP}/n.start"
  APOLLO_RUSTC_PRIORITY=high \
    APOLLO_TEST_BARRIER_START="${TEST_TMP}/h.start" \
    APOLLO_TEST_BARRIER_WAIT="${TEST_TMP}/h.release" \
    start_heavy h sase_core
  h_pid=$!
  wait_file "${TEST_TMP}/h.start"
  touch "${TEST_TMP}/h.release"
  wait_pid_exit "${h_pid}"
  state="$(lock_state)"
  assert_contains "compile=busy" "${state}"
  assert_contains "high=free" "${state}"
  APOLLO_RUSTC_PRIORITY=normal \
    APOLLO_TEST_BARRIER_START="${TEST_TMP}/t.start" \
    start_heavy t sase_gateway >/dev/null
  sleep 0.4
  assert_file_not_exists "${TEST_TMP}/t.start"
  touch "${TEST_TMP}/n.release"
  wait_file "${TEST_TMP}/t.start"
}

function test_normal_inherits_only_compile_lock() {
  APOLLO_RUSTC_PRIORITY=normal \
    APOLLO_TEST_BARRIER_START="${TEST_TMP}/n.start" \
    APOLLO_TEST_BARRIER_WAIT="${TEST_TMP}/n.release" \
    start_heavy n bob_cli
  n_pid=$!
  wait_file "${TEST_TMP}/n.start"
  fds="$(fd_targets "${n_pid}")"
  assert_contains "compile.lock" "${fds}"
  if printf '%s\n' "${fds}" | grep -q 'high.lock'; then
    printf 'normal compiler inherited high.lock\n%s\n' "${fds}" >&2
    return 1
  fi
  if printf '%s\n' "${fds}" | grep -Eq 'waiters|\.waiter'; then
    printf 'ticket or waiters fd leaked into compiler\n%s\n' "${fds}" >&2
    return 1
  fi
  state="$(lock_state)"
  assert_contains "compile=busy" "${state}"
  assert_contains "high=free" "${state}"
  touch "${TEST_TMP}/n.release"
}

function test_high_overlap_inherits_only_high_lock() {
  write_mem_gib 20
  APOLLO_RUSTC_PRIORITY=normal \
    APOLLO_TEST_BARRIER_START="${TEST_TMP}/n.start" \
    APOLLO_TEST_BARRIER_WAIT="${TEST_TMP}/n.release" \
    start_heavy n bob_cli
  n_pid=$!
  wait_file "${TEST_TMP}/n.start"
  APOLLO_RUSTC_PRIORITY=high \
    APOLLO_TEST_BARRIER_START="${TEST_TMP}/h.start" \
    APOLLO_TEST_BARRIER_WAIT="${TEST_TMP}/h.release" \
    start_heavy h sase_core
  h_pid=$!
  wait_file "${TEST_TMP}/h.start"
  n_fds="$(fd_targets "${n_pid}")"
  h_fds="$(fd_targets "${h_pid}")"
  assert_contains "compile.lock" "${n_fds}"
  assert_contains "high.lock" "${h_fds}"
  if printf '%s\n' "${n_fds}" | grep -q 'high.lock'; then
    printf 'normal inherited high.lock\n' >&2
    return 1
  fi
  if printf '%s\n' "${h_fds}" | grep -q 'compile.lock'; then
    printf 'overlapping high inherited compile.lock\n' >&2
    return 1
  fi
  touch "${TEST_TMP}/n.release" "${TEST_TMP}/h.release"
}

function test_high_exclusive_inherits_both_locks() {
  write_mem_gib 13
  APOLLO_RUSTC_PRIORITY=high \
    APOLLO_TEST_BARRIER_START="${TEST_TMP}/h.start" \
    APOLLO_TEST_BARRIER_WAIT="${TEST_TMP}/h.release" \
    start_heavy h bob_cli
  h_pid=$!
  wait_file "${TEST_TMP}/h.start"
  fds="$(fd_targets "${h_pid}")"
  assert_contains "compile.lock" "${fds}"
  assert_contains "high.lock" "${fds}"
  touch "${TEST_TMP}/h.release"
}

function test_writer_drain_holds_normal_through_gap() {
  write_mem_gib 16
  start_live_writer
  APOLLO_RUSTC_PRIORITY=high \
    APOLLO_TEST_BARRIER_START="${TEST_TMP}/h1.start" \
    APOLLO_TEST_BARRIER_WAIT="${TEST_TMP}/h1.release" \
    start_heavy h1 bob_cli >/dev/null
  wait_file "${TEST_TMP}/h1.start"
  APOLLO_RUSTC_PRIORITY=normal \
    APOLLO_TEST_BARRIER_START="${TEST_TMP}/n.start" \
    start_heavy n sase_core >/dev/null
  APOLLO_RUSTC_PRIORITY=low \
    APOLLO_TEST_BARRIER_START="${TEST_TMP}/l.start" \
    start_heavy l sase_gateway >/dev/null
  wait_n_tickets 2
  touch "${TEST_TMP}/h1.release"
  sleep 0.4
  assert_file_not_exists "${TEST_TMP}/n.start"
  assert_file_not_exists "${TEST_TMP}/l.start"
  APOLLO_RUSTC_PRIORITY=high \
    APOLLO_TEST_BARRIER_START="${TEST_TMP}/h2.start" \
    APOLLO_TEST_BARRIER_WAIT="${TEST_TMP}/h2.release" \
    start_heavy h2 bob_cli >/dev/null
  wait_file "${TEST_TMP}/h2.start"
  assert_file_not_exists "${TEST_TMP}/n.start"
  touch "${TEST_TMP}/h2.release"
  touch "${WRITER_STOP}"
  wait_file "${TEST_TMP}/n.start"
}

function test_writer_drain_grace_expires() {
  write_mem_gib 16
  export APOLLO_RUSTC_DRAIN_GRACE_SECS="0.4"
  start_live_writer
  start=$(date +%s%N)
  APOLLO_RUSTC_PRIORITY=normal \
    APOLLO_TEST_BARRIER_START="${TEST_TMP}/n.start" \
    start_heavy n bob_cli >/dev/null
  wait_file "${TEST_TMP}/n.start"
  end=$(date +%s%N)
  elapsed_ms=$(((end - start) / 1000000))
  if [[ "${elapsed_ms}" -lt 300 ]]; then
    printf 'drain grace did not delay admission (%sms)\n' "${elapsed_ms}" >&2
    return 1
  fi
  assert_contains "grace expired" "$(cat "${TEST_TMP}/n.err")"
}

function test_writer_replacement_resets_grace() {
  write_mem_gib 16
  export APOLLO_RUSTC_DRAIN_GRACE_SECS="0.8"
  start_live_writer dev.update tA
  APOLLO_RUSTC_PRIORITY=normal \
    APOLLO_TEST_BARRIER_START="${TEST_TMP}/n.start" \
    start_heavy n bob_cli >/dev/null
  sleep 0.35
  start_live_writer install.dev tB
  sleep 0.6
  assert_file_not_exists "${TEST_TMP}/n.start"
  wait_file "${TEST_TMP}/n.start" 40
}

function test_writer_ops_all_recognized() {
  write_mem_gib 16
  export APOLLO_RUSTC_DRAIN_GRACE_SECS="0.4"
  local op tag
  for op in "dev.update" "install.dev" "install.pypi"; do
    tag="n_${op//./_}"
    rm -f "${TEST_TMP}/${tag}.start"
    start_live_writer "${op}"
    start=$(date +%s%N)
    APOLLO_RUSTC_PRIORITY=normal \
      APOLLO_TEST_BARRIER_START="${TEST_TMP}/${tag}.start" \
      start_heavy "${tag}" bob_cli >/dev/null
    wait_file "${TEST_TMP}/${tag}.start"
    end=$(date +%s%N)
    elapsed_ms=$(((end - start) / 1000000))
    if [[ "${elapsed_ms}" -lt 250 ]]; then
      printf 'op %s did not drain (%sms)\n' "${op}" "${elapsed_ms}" >&2
      return 1
    fi
    assert_same "delayed" "$([[ "${elapsed_ms}" -ge 250 ]] && echo delayed || echo "${elapsed_ms}")"
    touch "${WRITER_STOP}"
    wait_pid_exit "$(cat "${TEST_TMP}/writer.ready")" 40 || true
  done
}

function test_dead_writer_is_ignored() {
  write_mem_gib 16
  sleep 30 &
  dead=$!
  track_pid "${dead}"
  python3 -I -c "
import json, os, sys
open(sys.argv[1], 'w').write(json.dumps({
    'op': 'dev.update', 'pid': int(sys.argv[2]), 'started_at': 't0'
}))
" "${APOLLO_RUSTC_CODE_SWAP_LOCK_PATH}" "${dead}"
  kill -KILL "${dead}" 2>/dev/null || true
  wait_pid_exit "${dead}"
  start=$(date +%s%N)
  run_gated "${FAKE_BIN}/rustc" --crate-name bob_cli --emit=link src/lib.rs
  end=$(date +%s%N)
  assert_same "0" "${WRAPPER_RC}"
  elapsed_ms=$(((end - start) / 1000000))
  if [[ "${elapsed_ms}" -gt 1500 ]]; then
    printf 'dead writer delayed compile by %sms\n' "${elapsed_ms}" >&2
    return 1
  fi
}

function test_zombie_writer_is_ignored() {
  write_mem_gib 16
  python3 -I -c "
import json, os, sys, time
lock, ready, stop = sys.argv[1], sys.argv[2], sys.argv[3]
child = os.fork()
if child == 0:
    os._exit(0)
open(lock, 'w').write(json.dumps({'op': 'dev.update', 'pid': child, 'started_at': 't0'}))
open(ready, 'w').write(str(child))
while not os.path.exists(stop):
    time.sleep(0.05)
os.waitpid(child, 0)
" "${APOLLO_RUSTC_CODE_SWAP_LOCK_PATH}" "${TEST_TMP}/zombie.ready" \
    "${TEST_TMP}/zombie.stop" &
  track_pid $!
  WRITER_STOP="${TEST_TMP}/zombie.stop"
  wait_file "${TEST_TMP}/zombie.ready"
  start=$(date +%s%N)
  run_gated "${FAKE_BIN}/rustc" --crate-name bob_cli --emit=link src/lib.rs
  end=$(date +%s%N)
  assert_same "0" "${WRAPPER_RC}"
  elapsed_ms=$(((end - start) / 1000000))
  if [[ "${elapsed_ms}" -gt 1500 ]]; then
    printf 'zombie writer delayed compile by %sms\n' "${elapsed_ms}" >&2
    return 1
  fi
}

function test_malformed_writer_is_ignored() {
  write_mem_gib 16
  printf '{not json' >"${APOLLO_RUSTC_CODE_SWAP_LOCK_PATH}"
  run_gated "${FAKE_BIN}/rustc" --crate-name bob_cli --emit=link src/lib.rs
  assert_same "0" "${WRAPPER_RC}"
}

function test_disable_code_swap_probe() {
  write_mem_gib 16
  export APOLLO_RUSTC_DRAIN_GRACE_SECS="2"
  start_live_writer
  SASE_DISABLE_CODE_SWAP_LOCK=1 start=$(date +%s%N)
  SASE_DISABLE_CODE_SWAP_LOCK=1 run_gated "${FAKE_BIN}/rustc" --crate-name bob_cli --emit=link src/lib.rs
  end=$(date +%s%N)
  assert_same "0" "${WRAPPER_RC}"
  elapsed_ms=$(((end - start) / 1000000))
  if [[ "${elapsed_ms}" -gt 1500 ]]; then
    printf 'disabled probe still drained (%sms)\n' "${elapsed_ms}" >&2
    return 1
  fi
}

function test_empty_swap_path_disables_probe() {
  write_mem_gib 16
  start_live_writer
  APOLLO_RUSTC_CODE_SWAP_LOCK_PATH="" run_gated "${FAKE_BIN}/rustc" --crate-name bob_cli --emit=link src/lib.rs
  assert_same "0" "${WRAPPER_RC}"
}

function test_sase_home_swap_path() {
  write_mem_gib 16
  unset APOLLO_RUSTC_CODE_SWAP_LOCK_PATH
  export SASE_HOME="${TEST_TMP}/sase-home"
  mkdir -p "${SASE_HOME}/locks"
  export APOLLO_RUSTC_CODE_SWAP_LOCK_PATH="${SASE_HOME}/locks/code-swap-v2.lock"
  export APOLLO_RUSTC_DRAIN_GRACE_SECS="0.4"
  start_live_writer
  unset APOLLO_RUSTC_CODE_SWAP_LOCK_PATH
  start=$(date +%s%N)
  APOLLO_RUSTC_PRIORITY=normal \
    APOLLO_TEST_BARRIER_START="${TEST_TMP}/n.start" \
    start_heavy n bob_cli >/dev/null
  wait_file "${TEST_TMP}/n.start"
  end=$(date +%s%N)
  elapsed_ms=$(((end - start) / 1000000))
  if [[ "${elapsed_ms}" -lt 250 ]]; then
    printf 'SASE_HOME writer was not observed (%sms)\n' "${elapsed_ms}" >&2
    return 1
  fi
  assert_same "delayed" "$([[ "${elapsed_ms}" -ge 250 ]] && echo delayed || echo "${elapsed_ms}")"
}

function test_probe_while_writer_holds_exclusive_flock() {
  write_mem_gib 16
  export APOLLO_RUSTC_DRAIN_GRACE_SECS="0.4"
  start_live_writer dev.update t0 1
  start=$(date +%s%N)
  APOLLO_RUSTC_PRIORITY=normal \
    APOLLO_TEST_BARRIER_START="${TEST_TMP}/n.start" \
    start_heavy n bob_cli >/dev/null
  wait_file "${TEST_TMP}/n.start"
  end=$(date +%s%N)
  elapsed_ms=$(((end - start) / 1000000))
  if [[ "${elapsed_ms}" -lt 250 ]]; then
    printf 'exclusive flock hid the writer (%sms)\n' "${elapsed_ms}" >&2
    return 1
  fi
  assert_same "delayed" "$([[ "${elapsed_ms}" -ge 250 ]] && echo delayed || echo "${elapsed_ms}")"
}

function test_legacy_promotion_uv_tool_targets() {
  hold_compile_lock >/dev/null
  python3 -I -c "
import json, os, sys
lock, wrapper, rustc, target = sys.argv[1:5]
os.environ['SASE_RUST_DEV_PROFILE'] = 'dev-update'
os.environ['CARGO_TARGET_DIR'] = target
os.environ.pop('SASE_RUSTC_PRIORITY', None)
os.environ.pop('APOLLO_RUSTC_PRIORITY', None)
os.makedirs(os.path.dirname(lock), exist_ok=True)
open(lock, 'w').write(json.dumps({
    'op': 'dev.update', 'pid': os.getpid(), 'started_at': 't0'
}))
os.execvpe(sys.executable, [sys.executable, '-I', wrapper, rustc,
    '--crate-name', 'bob_cli', '--emit=link', 'src/lib.rs'], os.environ)
" "${APOLLO_RUSTC_CODE_SWAP_LOCK_PATH}" "${WRAPPER}" "${FAKE_BIN}/rustc" \
    "${TEST_TMP}/target/uv-tool-py" &
  track_pid $!
  wait_n_tickets 1
  assert_same "0" "$(ticket_prefixes)"
  kill_test_pids
  hold_compile_lock >/dev/null
  python3 -I -c "
import json, os, sys
lock, wrapper, rustc, target = sys.argv[1:5]
os.environ['SASE_RUST_DEV_PROFILE'] = 'dev-update'
os.environ['CARGO_TARGET_DIR'] = target
os.environ.pop('SASE_RUSTC_PRIORITY', None)
os.environ.pop('APOLLO_RUSTC_PRIORITY', None)
open(lock, 'w').write(json.dumps({
    'op': 'dev.update', 'pid': os.getpid(), 'started_at': 't0'
}))
os.execvpe(sys.executable, [sys.executable, '-I', wrapper, rustc,
    '--crate-name', 'sase_core', '--emit=link', 'src/lib.rs'], os.environ)
" "${APOLLO_RUSTC_CODE_SWAP_LOCK_PATH}" "${WRAPPER}" "${FAKE_BIN}/rustc" \
    "${TEST_TMP}/target/uv-tool-lsp" &
  track_pid $!
  wait_n_tickets 1
  assert_same "0" "$(ticket_prefixes)"
}

function test_legacy_skips_unrelated_and_prebuild_targets() {
  hold_compile_lock >/dev/null
  start_live_writer
  SASE_RUST_DEV_PROFILE=dev-update CARGO_TARGET_DIR="${TEST_TMP}/target/uv-tool-py" \
    start_heavy unrelated bob_cli >/dev/null
  wait_n_tickets 1
  assert_same "1" "$(ticket_prefixes)"
  kill_test_pids
  hold_compile_lock >/dev/null
  python3 -I -c "
import json, os, sys
lock, wrapper, rustc, target = sys.argv[1:5]
os.environ['SASE_RUST_DEV_PROFILE'] = 'dev-update'
os.environ['CARGO_TARGET_DIR'] = target
os.environ.pop('SASE_RUSTC_PRIORITY', None)
os.environ.pop('APOLLO_RUSTC_PRIORITY', None)
open(lock, 'w').write(json.dumps({
    'op': 'dev.update', 'pid': os.getpid(), 'started_at': 't0'
}))
os.execvpe(sys.executable, [sys.executable, '-I', wrapper, rustc,
    '--crate-name', 'bob_cli', '--emit=link', 'src/lib.rs'], os.environ)
" "${APOLLO_RUSTC_CODE_SWAP_LOCK_PATH}" "${WRAPPER}" "${FAKE_BIN}/rustc" \
    "${TEST_TMP}/target/py" &
  track_pid $!
  wait_n_tickets 1
  assert_same "1" "$(ticket_prefixes)"
}

function test_agent_markers_clamp_high() {
  for marker in SASE_AGENT SASE_AGENT_NAME SASE_MONITOR_ID; do
    unset SASE_AGENT SASE_AGENT_NAME SASE_MONITOR_ID
    hold_compile_lock >/dev/null
    export "${marker}=1"
    export SASE_RUSTC_PRIORITY=high
    start_heavy clamp bob_cli >/dev/null
    wait_n_tickets 1
    assert_same "1" "$(ticket_prefixes)"
    unset "${marker}" SASE_RUSTC_PRIORITY
    kill_test_pids
    FLOCK_PID=""
  done
}

function test_explicit_low_preserved_under_agent() {
  hold_compile_lock >/dev/null
  SASE_AGENT=1 SASE_RUSTC_PRIORITY=low start_heavy low bob_cli >/dev/null
  wait_n_tickets 1
  assert_same "2" "$(ticket_prefixes)"
}

function test_apollo_priority_overrides_sase() {
  hold_compile_lock >/dev/null
  SASE_AGENT=1 SASE_RUSTC_PRIORITY=high APOLLO_RUSTC_PRIORITY=high \
    start_heavy high bob_cli >/dev/null
  wait_n_tickets 1
  assert_same "0" "$(ticket_prefixes)"
  kill_test_pids
  hold_compile_lock >/dev/null
  SASE_RUSTC_PRIORITY=high APOLLO_RUSTC_PRIORITY=low \
    start_heavy low sase_core >/dev/null
  wait_n_tickets 1
  assert_same "2" "$(ticket_prefixes)"
}

function test_niceness_hints_low() {
  hold_compile_lock >/dev/null
  nice -n 10 python3 -I "${WRAPPER}" "${FAKE_BIN}/rustc" --crate-name bob_cli \
    --emit=link src/nice.rs >"${TEST_TMP}/nice.out" 2>"${TEST_TMP}/nice.err" &
  track_pid $!
  wait_n_tickets 1
  assert_same "2" "$(ticket_prefixes)"
}

function test_invalid_priority_ignored() {
  hold_compile_lock >/dev/null
  SASE_RUSTC_PRIORITY=nope start_heavy inv bob_cli >/dev/null
  wait_n_tickets 1
  assert_same "1" "$(ticket_prefixes)"
}

function test_writer_owned_low_suspends_drain() {
  write_mem_gib 16
  export APOLLO_RUSTC_DRAIN_GRACE_SECS="8"
  export APOLLO_RUSTC_DEADLINE_SECS="6"
  hold_compile_lock >/dev/null
  start_live_writer
  APOLLO_RUSTC_PRIORITY=normal \
    APOLLO_TEST_BARRIER_START="${TEST_TMP}/n.start" \
    start_heavy n sase_core >/dev/null
  wait_n_tickets 1
  spec="$(
    PY="$(command -v python3)" WRAPPER="${WRAPPER}" RUSTC="${FAKE_BIN}/rustc" \
      TARGET="${TEST_TMP}/target/uv-tool-py" START="${TEST_TMP}/w.start" \
      OUT="${TEST_TMP}/w.out" ERR="${TEST_TMP}/w.err" python3 -I -c "
import json, os
print(json.dumps({
    'argv': [os.environ['PY'], '-I', os.environ['WRAPPER'], os.environ['RUSTC'],
             '--crate-name', 'bob_cli', '--emit=link', 'src/w.rs'],
    'env': {
        'SASE_RUSTC_PRIORITY': 'low',
        'SASE_RUST_DEV_PROFILE': 'dev-update',
        'CARGO_TARGET_DIR': os.environ['TARGET'],
        'APOLLO_TEST_BARRIER_START': os.environ['START'],
    },
    'unset': ['APOLLO_RUSTC_PRIORITY'],
    'stdout': os.environ['OUT'],
    'stderr': os.environ['ERR'],
}))
"
  )"
  spawn_writer_child "${spec}"
  wait_file "${TEST_TMP}/writer.child"
  track_pid "$(cat "${TEST_TMP}/writer.child")"
  wait_n_tickets 2
  release_compile_lock
  wait_file "${TEST_TMP}/n.start"
  wait_file "${TEST_TMP}/w.start"
  python3 -I -c "
import sys
lines = open(sys.argv[1]).read().splitlines()
if not lines or lines[0] != 'sase_core' or 'bob_cli' not in lines:
    sys.stderr.write('start order %r\n' % (lines,))
    sys.exit(1)
" "${TEST_TMP}/start_order.txt"
  assert_file_exists "${APOLLO_RUSTC_CODE_SWAP_LOCK_PATH}"
}
