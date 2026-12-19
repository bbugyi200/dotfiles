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
  mkdir -p "${FAKE_BIN}"
  LOCK_PATH="${TEST_TMP}/queue/compile.lock"
  MEMINFO="${TEST_TMP}/meminfo"
  export APOLLO_RUSTC_LOCK_PATH="${LOCK_PATH}"
  export APOLLO_RUSTC_MEMINFO="${MEMINFO}"
  export APOLLO_RUSTC_POLL_SECS="0.05"
  export APOLLO_RUSTC_DIAG_SECS="3600"
  export APOLLO_RUSTC_DEADLINE_SECS="10"
  unset APOLLO_RUSTC_QUEUE APOLLO_RUSTC_WRAPPER_BYPASS
  write_mem_gib 20
  write_fake_rustc
  write_fake_clippy
}

function tear_down() {
  kill_test_pids
  rm -rf "${TEST_TMP}"
  unset APOLLO_RUSTC_LOCK_PATH APOLLO_RUSTC_MEMINFO
  unset APOLLO_RUSTC_POLL_SECS APOLLO_RUSTC_DIAG_SECS APOLLO_RUSTC_DEADLINE_SECS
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
  printf 'MemTotal:       32768 kB\nMemAvailable:   %s kB\n' "${kb}" >"${MEMINFO}"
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
if [[ -n "\${APOLLO_TEST_BARRIER_START:-}" ]]; then
  touch "\${APOLLO_TEST_BARRIER_START}"
fi
if [[ -n "\${APOLLO_TEST_BARRIER_WAIT:-}" ]]; then
  for _i in \$(seq 1 200); do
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
  rm -f "${TEST_TMP}/rustc_args.txt" "${TEST_TMP}/rustc_last.txt"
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
  # 7 GiB exactly passes, 1 MiB below waits then fails with short deadline.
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
  sleep 0.3
  start_b=$(date +%s%N)
  run_gated "${FAKE_BIN}/rustc" --crate-name sase_core --emit=link src/b.rs
  end_b=$(date +%s%N)
  wait "${pid_a}" || true
  assert_same "0" "${WRAPPER_RC}"
  assert_file_exists "${TEST_TMP}/a.start"
  elapsed_ms=$(((end_b - start_b) / 1000000))
  if [[ "${elapsed_ms}" -lt 500 ]]; then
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
  mkdir -p "$(dirname "${LOCK_PATH}")"
  flock -x "${LOCK_PATH}" sleep 10 &
  holder=$!
  track_pid "${holder}"
  sleep 0.2
  rm -f "${TEST_TMP}/parent_pid"
  rm -f "${TEST_TMP}/rustc_last.txt"
  bash -c "python3 -I \"${WRAPPER}\" \"${FAKE_BIN}/rustc\" --crate-name bob_cli --emit=link src/lib.rs >\"${TEST_TMP}/parent_out\" 2>\"${TEST_TMP}/parent_err\" & echo \$! >\"${TEST_TMP}/parent_pid\"; sleep 0.3; exit 0"
  sleep 1.0
  if [[ -f "${TEST_TMP}/parent_pid" ]]; then
    wrapper_pid=$(cat "${TEST_TMP}/parent_pid")
    track_pid "${wrapper_pid}"
    if kill -0 "${wrapper_pid}" 2>/dev/null; then
      kill -TERM "${wrapper_pid}" 2>/dev/null || true
    fi
  fi
  kill -TERM "${holder}" 2>/dev/null || true
  wait "${holder}" 2>/dev/null || true
  sleep 0.5
  assert_file_not_exists "${TEST_TMP}/rustc_last.txt"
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
  sleep 0.3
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
  for _i in $(seq 1 40); do
    [[ -e "${TEST_TMP}/killholder.start" ]] && break
    sleep 0.05
  done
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
