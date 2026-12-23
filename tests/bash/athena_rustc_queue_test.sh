#!/bin/bash

#################################################################################
# Offline tests for Athena's two-slot rustc queue, run through the real Bash    #
# wrapper. Compilers, sccache, meminfo, queue state and timing are all private  #
# fixtures. A healthy fake Poseidon proves queued crates never reach sccache.   #
#################################################################################

WRAPPER="${PWD}/home/bin/executable_sase-rustc-wrapper"
APOLLO_WRAPPER="${PWD}/home/bin/executable_apollo-rustc-wrapper"
QUEUE_MODULE="${PWD}/home/lib/rustc_queue.py"
GIB_KB=$((1024 * 1024))

function set_up() {
  local name
  for name in $(compgen -e | grep -E '^(APOLLO_RUSTC_|ATHENA_RUSTC_|SASE_RUST|SCCACHE_)' || true); do
    unset "${name}"
  done
  unset SASE_AGENT SASE_AGENT_NAME SASE_MONITOR_ID SASE_DISABLE_CODE_SWAP_LOCK
  unset CARGO_TARGET_DIR HOLD_START HOLD_RELEASE PASS_FD FAKE_EXIT FAKE_STDOUT
  TEST_TMP="$(mktemp -d)"
  FAKE_BIN="${TEST_TMP}/fake bin"
  QUEUE_DIR="${TEST_TMP}/queue"
  CALLS="${TEST_TMP}/calls"
  mkdir -p "${FAKE_BIN}" "${CALLS}" "${TEST_TMP}/poseidon/sccache"
  export ATHENA_RUSTC_QUEUE_DIR="${QUEUE_DIR}"
  export ATHENA_RUSTC_MEMINFO="${TEST_TMP}/meminfo"
  export ATHENA_RUSTC_POLL_SECS="0.05"
  export ATHENA_RUSTC_DIAG_SECS="1"
  export ATHENA_RUSTC_DEADLINE_SECS="20"
  export ATHENA_RUSTC_CODE_SWAP_LOCK_PATH="${TEST_TMP}/code-swap.lock"
  export POSEIDON_MOUNT="${TEST_TMP}/poseidon"
  export POSEIDON_SCCACHE_DIR="${TEST_TMP}/poseidon/sccache"
  export POSEIDON_SCCACHE_CONF="${TEST_TMP}/sccache.conf"
  export POSEIDON_SCCACHE_SOCK="${TEST_TMP}/poseidon/sccache/sccache.sock"
  export POSEIDON_FAKE_MOUNTED=1 POSEIDON_FAKE_UUID=e0d96fde-be60-4f3b-bed7-3e9700060fdb
  export POSEIDON_FAKE_AVAIL=200000000000 POSEIDON_FAKE_USED_PCT=1
  export POSEIDON_FAKE_LISTENING=1
  TEST_PIDS=""
  LAST_PID=""
  write_mem_gib 64
  write_fakes
}

function tear_down() {
  local pid
  touch "${TEST_TMP}/release_all"
  for pid in ${TEST_PIDS}; do
    kill -TERM "${pid}" 2>/dev/null || true
  done
  sleep 0.05
  for pid in ${TEST_PIDS}; do
    kill -KILL "${pid}" 2>/dev/null || true
  done
  wait 2>/dev/null || true
  rm -rf "${TEST_TMP:?}"
}

function write_mem_kb() {
  printf 'MemTotal: 65536000 kB\nMemAvailable: %s kB\n' "$1" >"${TEST_TMP}/meminfo.tmp"
  mv -f "${TEST_TMP}/meminfo.tmp" "${TEST_TMP}/meminfo"
}

function write_mem_gib() {
  write_mem_kb $(($1 * GIB_KB))
}

function write_fakes() {
  cat >"${FAKE_BIN}/rustc" <<EOF
#!/bin/bash
echo x >>"${CALLS}/rustc.n"
printf '%s\n' "\$@" >"${CALLS}/rustc.args"
env >"${CALLS}/rustc.env"
prev=""
for arg in "\$@"; do
  [[ "\$prev" == "--crate-name" ]] && echo "\$arg" >>"${CALLS}/order"
  [[ "\$arg" == --crate-name=* ]] && echo "\${arg#--crate-name=}" >>"${CALLS}/order"
  prev="\$arg"
done
[[ -n "\${PASS_FD:-}" ]] && echo fd-ok >"/proc/self/fd/\${PASS_FD}"
[[ -n "\${HOLD_START:-}" ]] && touch "\${HOLD_START}"
if [[ -n "\${HOLD_RELEASE:-}" ]]; then
  for _ in \$(seq 400); do
    [[ -e "\${HOLD_RELEASE}" || -e "${TEST_TMP}/release_all" ]] && break
    sleep 0.05
  done
fi
printf '%s' "\${FAKE_STDOUT:-}"
exit "\${FAKE_EXIT:-0}"
EOF
  cat >"${FAKE_BIN}/clippy-driver" <<EOF
#!/bin/bash
echo x >>"${CALLS}/clippy.n"
printf '%s\n' "\$@" >"${CALLS}/clippy.args"
compiler="\$1"
shift
exec "\$compiler" "\$@"
EOF
  cat >"${FAKE_BIN}/sccache" <<EOF
#!/bin/bash
echo x >>"${CALLS}/sccache.n"
compiler="\$1"
shift
exec "\$compiler" "\$@"
EOF
  chmod +x "${FAKE_BIN}"/*
}

function calls() {
  if [[ -f "${CALLS}/$1.n" ]]; then
    wc -l <"${CALLS}/$1.n" | tr -d '[:space:]'
  else
    printf '0'
  fi
}

function reset_calls() {
  rm -f "${CALLS:?}"/*
}

# Run the wrapper in the foreground: run_wrapper COMPILER [args...]
function run_wrapper() {
  RC=0
  PATH="${FAKE_BIN}:${PATH}" /bin/bash "${WRAPPER}" "$@" \
    >"${TEST_TMP}/out" 2>"${TEST_TMP}/err" || RC=$?
}

function run_rustc() {
  run_wrapper "${FAKE_BIN}/rustc" "$@"
}

# Start a barrier-held compile from its own checkout: start_held TAG CRATE [PRIORITY]
function start_held() {
  local tag="$1" crate="$2" priority="${3-normal}"
  mkdir -p "${TEST_TMP}/checkout-${tag}"
  (
    cd "${TEST_TMP}/checkout-${tag}" || exit 1
    export HOLD_START="${TEST_TMP}/${tag}.start" HOLD_RELEASE="${TEST_TMP}/${tag}.release"
    export ATHENA_RUSTC_PRIORITY="${priority}" CARGO_TARGET_DIR="${PWD}/target"
    export PATH="${FAKE_BIN}:${PATH}"
    exec /bin/bash "${WRAPPER}" "${FAKE_BIN}/rustc" --crate-name "${crate}" --emit=link src/lib.rs \
      >"${TEST_TMP}/${tag}.out" 2>"${TEST_TMP}/${tag}.err"
  ) &
  LAST_PID=$!
  TEST_PIDS="${TEST_PIDS} ${LAST_PID}"
}

function release() {
  touch "${TEST_TMP}/$1.release"
}

# Poll a command for up to 10 seconds.
function eventually() {
  local _
  for _ in $(seq 200); do
    "$@" && return 0
    sleep 0.05
  done
  return 1
}

function err_has() {
  grep -q -- "$2" "${TEST_TMP}/$1.err" 2>/dev/null
}

function is_gone() {
  ! kill -0 "$1" 2>/dev/null
}

function ticket_count() {
  local -a names=("${QUEUE_DIR}/waiters/"*.waiter)
  [[ -e "${names[0]}" || -L "${names[0]}" ]] || names=()
  printf '%s' "${#names[@]}"
}

function ticket_count_is() {
  [[ "$(ticket_count)" == "$1" ]]
}

function order() {
  paste -sd, "${CALLS}/order" 2>/dev/null
}

function order_is() {
  [[ "$(order)" == "$1" ]]
}

function assert_order() {
  eventually order_is "$1"
  assert_same "$1" "$(order)"
}

function assert_tickets() {
  eventually ticket_count_is "$1"
  assert_same "$1" "$(ticket_count)"
}

function assert_starts() {
  eventually test -e "${TEST_TMP}/$1.start"
  assert_file_exists "${TEST_TMP}/$1.start"
}

# The wrapper has reported REASON and several polls later still has not started.
function assert_waits() {
  eventually err_has "$1" "waiting for compile slot .*reason=$2"
  assert_contains "reason=$2" "$(cat "${TEST_TMP}/$1.err")"
  sleep 0.3
  assert_file_not_exists "${TEST_TMP}/$1.start"
}

function slot_states() {
  python3 -I -c "
import fcntl, os, sys
states = []
for name in ('slot-1.lock', 'slot-2.lock'):
    fd = os.open(os.path.join(sys.argv[1], name), os.O_RDWR)
    try:
        fcntl.flock(fd, fcntl.LOCK_EX | fcntl.LOCK_NB)
        states.append('free')
    except BlockingIOError:
        states.append('busy')
    os.close(fd)
print(*states)
" "${QUEUE_DIR}"
}

# RC matches, nothing compiled and no ticket was left behind.
function assert_clean_failure() {
  assert_same "$1" "${RC}"
  assert_same "0" "$(calls rustc)"
  assert_same "0" "$(ticket_count)"
}

function test_first_compile_needs_exactly_14_gib() {
  write_mem_kb $((14 * GIB_KB))
  run_rustc --crate-name bob_cli --emit=link src/lib.rs
  assert_same "0" "${RC}"
  assert_same "1" "$(calls rustc)"
  assert_contains "admitted crate=bob_cli prio=normal waited=" "$(cat "${TEST_TMP}/err")"
  assert_contains "mem=14GiB overlap=no" "$(cat "${TEST_TMP}/err")"
  reset_calls
  write_mem_kb $((14 * GIB_KB - 1))
  ATHENA_RUSTC_DEADLINE_SECS=0.5 run_rustc --crate-name bob_cli --emit=metadata src/lib.rs
  assert_clean_failure 75
  assert_contains "reason=memory (13GiB available)" "$(cat "${TEST_TMP}/err")"
  assert_contains "deadline" "$(cat "${TEST_TMP}/err")"
  assert_same "free free" "$(slot_states)"
}

function test_second_compile_needs_exactly_24_gib() {
  write_mem_kb $((24 * GIB_KB - 1))
  start_held a bob_cli
  assert_starts a
  start_held b sase_core
  assert_waits b overlap-memory
  assert_contains "crate=sase_core elapsed=" "$(cat "${TEST_TMP}/b.err")"
  assert_contains "(23GiB available)" "$(cat "${TEST_TMP}/b.err")"
  write_mem_kb $((24 * GIB_KB))
  assert_starts b
  assert_contains "overlap=yes" "$(cat "${TEST_TMP}/b.err")"
  assert_same "busy busy" "$(slot_states)"
}

function test_waiter_starts_alone_once_the_first_ends() {
  write_mem_gib 14
  start_held a bob_cli
  assert_starts a
  start_held b sase_core
  assert_waits b overlap-memory
  release a
  assert_starts b
  assert_contains "overlap=no" "$(cat "${TEST_TMP}/b.err")"
}

function test_priority_grants_no_extra_capacity() {
  write_mem_kb $((24 * GIB_KB - 1))
  start_held a bob_cli low
  assert_starts a
  start_held b sase_core high
  assert_waits b overlap-memory
  assert_contains "prio=high" "$(cat "${TEST_TMP}/b.err")"
}

function test_low_priority_may_take_the_second_slot() {
  write_mem_gib 24
  start_held a bob_cli high
  assert_starts a
  start_held b sase_core low
  assert_starts b
  assert_contains "prio=low" "$(cat "${TEST_TMP}/b.err")"
  assert_contains "overlap=yes" "$(cat "${TEST_TMP}/b.err")"
}

function check_third_waits_until_release() {
  write_mem_gib 1024
  start_held a bob_cli
  assert_starts a
  start_held b sase_core
  assert_starts b
  start_held c sase_gateway high
  assert_waits c slot
  release "$1"
  assert_starts c
  assert_contains "overlap=yes" "$(cat "${TEST_TMP}/c.err")"
  assert_same "3" "$(calls rustc)"
}

function test_third_waits_until_the_first_ends() {
  check_third_waits_until_release a
}

function test_third_waits_until_the_second_ends() {
  check_third_waits_until_release b
}

function test_refill_beside_a_running_compile_needs_24_gib() {
  write_mem_gib 24
  start_held a bob_cli
  assert_starts a
  start_held b sase_core
  assert_starts b
  start_held c sase_gateway
  assert_waits c slot
  write_mem_kb $((24 * GIB_KB - 1))
  release a
  assert_waits c overlap-memory
  write_mem_kb $((24 * GIB_KB))
  assert_starts c
}

function test_priority_orders_waiters() {
  start_held a bob_cli
  assert_starts a
  start_held b sase_core
  assert_starts b
  release low
  release normal
  release high
  start_held low bob_cli low
  assert_tickets 1
  start_held normal sase_core_rs normal
  assert_tickets 2
  start_held high sase_gateway high
  assert_tickets 3
  release a
  assert_order bob_cli,sase_core,sase_gateway,sase_core_rs,bob_cli
}

function test_equal_priority_is_first_come_first_served() {
  start_held a bob_cli
  assert_starts a
  start_held b sase_core
  assert_starts b
  release first
  release second
  start_held first sase_gateway
  assert_tickets 1
  start_held second sase_core_rs
  assert_tickets 2
  release b
  assert_order bob_cli,sase_core,sase_gateway,sase_core_rs
}

function test_agent_cannot_request_high() {
  write_mem_gib 1
  export SASE_AGENT=1 SASE_RUSTC_PRIORITY=high
  start_held a bob_cli ""
  unset SASE_AGENT SASE_RUSTC_PRIORITY
  assert_waits a memory
  assert_contains "prio=normal" "$(cat "${TEST_TMP}/a.err")"
}

function test_running_update_pauses_ordinary_work() {
  printf '{"op": "dev.update", "pid": %s, "started_at": "t0"}' "$$" \
    >"${ATHENA_RUSTC_CODE_SWAP_LOCK_PATH}"
  export ATHENA_RUSTC_DRAIN_GRACE_SECS=1.5
  start_held a bob_cli
  assert_waits a update
  assert_starts a
  assert_contains "update drain grace expired" "$(cat "${TEST_TMP}/a.err")"
  assert_contains "admitted crate=bob_cli" "$(cat "${TEST_TMP}/a.err")"
}

function test_killed_compiler_frees_its_slot() {
  write_mem_gib 1024
  start_held a bob_cli
  local holder="${LAST_PID}"
  assert_starts a
  start_held b sase_core
  assert_starts b
  start_held c sase_gateway
  assert_waits c slot
  # The compiler replaced the wrapper, so this PID is the compiler itself.
  kill -KILL "${holder}"
  assert_starts c
}

function test_compiler_inherits_one_slot_and_no_queue_files() {
  local links
  start_held a bob_cli
  assert_starts a
  links="$(readlink "/proc/${LAST_PID}/fd/"* | grep -F "${QUEUE_DIR}")"
  assert_same "${QUEUE_DIR}/slot-1.lock" "${links}"
  assert_same "busy free" "$(slot_states)"
  start_held b sase_core
  assert_starts b
  links="$(readlink "/proc/${LAST_PID}/fd/"* | grep -F "${QUEUE_DIR}")"
  assert_same "${QUEUE_DIR}/slot-2.lock" "${links}"
}

function check_crate_is_queued_and_never_cached() {
  local crate="$1" emit name
  local -a args
  for emit in --emit=dep-info,metadata --emit=dep-info,metadata,link ""; do
    for name in "--crate-name ${crate}" "--crate-name=${crate}"; do
      reset_calls
      read -r -a args <<<"${name} ${emit}"
      run_rustc "${args[@]}" src/lib.rs
      assert_same "0" "${RC}"
      assert_same "1 0" "$(calls rustc) $(calls sccache)"
      assert_contains "admitted crate=${crate} " "$(cat "${TEST_TMP}/err")"
    done
  done
}

function test_bob_cli_is_queued_and_never_cached() {
  check_crate_is_queued_and_never_cached bob_cli
}

function test_sase_core_is_queued_and_never_cached() {
  check_crate_is_queued_and_never_cached sase_core
}

function test_sase_core_rs_is_queued_and_never_cached() {
  check_crate_is_queued_and_never_cached sase_core_rs
}

function test_sase_gateway_is_queued_and_never_cached() {
  check_crate_is_queued_and_never_cached sase_gateway
}

function test_metadata_units_keep_incremental_exactly() {
  local emit
  local -a emits args
  for emit in "--emit=dep-info,metadata" "--emit dep-info,metadata" \
    "--emit=dep-info --emit=metadata" "--emit dep-info --emit=metadata=/x/y"; do
    read -r -a emits <<<"${emit}"
    args=(--crate-name bob_cli "${emits[@]}" "-Cincremental=/a b/inc"
      -C "incremental=/c d/inc" "src/my lib.rs")
    run_rustc "${args[@]}"
    assert_same "0" "${RC}"
    assert_same "$(printf '%s\n' "${args[@]}")" "$(cat "${CALLS}/rustc.args")"
  done
  assert_same "0" "$(calls sccache)"
}

function test_codegen_units_lose_only_incremental() {
  local emit expected
  local -a emits
  for emit in "--emit=dep-info,metadata,link" "--emit dep-info,link" \
    "--emit=metadata --emit=link" "--emit metadata --emit link=/x/y" "--emit=obj" ""; do
    read -r -a emits <<<"${emit}"
    run_rustc --crate-name bob_cli "${emits[@]}" "-Cincremental=/a b/inc" -C opt-level=0 \
      -C "incremental=/c d/inc" --cfg 'feature="x y"' "src/my lib.rs"
    assert_same "0" "${RC}"
    expected="$(printf '%s\n' --crate-name bob_cli "${emits[@]}" -C opt-level=0 \
      --cfg 'feature="x y"' "src/my lib.rs")"
    assert_same "${expected}" "$(cat "${CALLS}/rustc.args")"
  done
  assert_same "0" "$(calls sccache)"
}

function test_nested_clippy_is_queued_with_its_rustc_argument() {
  run_wrapper "${FAKE_BIN}/clippy-driver" "${FAKE_BIN}/rustc" --crate-name bob_cli \
    --emit=dep-info,metadata -C incremental=/inc src/lib.rs
  assert_same "0" "${RC}"
  assert_same "1 1 0" "$(calls clippy) $(calls rustc) $(calls sccache)"
  assert_same "${FAKE_BIN}/rustc" "$(head -1 "${CALLS}/clippy.args")"
  assert_contains "incremental=/inc" "$(cat "${CALLS}/clippy.args")"
  assert_contains "admitted crate=bob_cli" "$(cat "${TEST_TMP}/err")"
}

function test_status_output_env_and_descriptors_survive() {
  local keep
  exec {keep}>"${TEST_TMP}/inherited"
  FAKE_EXIT=3 FAKE_STDOUT='{"ok":true}' PASS_FD="${keep}" CARGO_INCREMENTAL=1 \
    run_rustc --crate-name bob_cli --emit=link src/lib.rs
  exec {keep}>&-
  assert_same "3" "${RC}"
  assert_same '{"ok":true}' "$(cat "${TEST_TMP}/out")"
  assert_same "fd-ok" "$(cat "${TEST_TMP}/inherited")"
  assert_contains "CARGO_INCREMENTAL=1" "$(cat "${CALLS}/rustc.env")"
  assert_same "free free" "$(slot_states)"
}

function test_small_work_keeps_its_route_while_the_queue_is_full() {
  local crate
  start_held a bob_cli
  assert_starts a
  start_held b sase_core
  assert_starts b
  # Any Python started from here on is recorded and refused.
  printf '#!/bin/bash\necho x >>"%s/python.n"\nexit 99\n' "${CALLS}" >"${FAKE_BIN}/python3"
  chmod +x "${FAKE_BIN}/python3"
  for crate in serde build_script_build my_bob_cli bob_cli_extra sase_core_rs2; do
    reset_calls
    run_rustc --crate-name "${crate}" --emit=link src/lib.rs
    assert_same "0 1 0" "${RC} $(calls sccache) $(calls python)"
  done
  reset_calls
  run_rustc --crate-name serde --emit=metadata -Cincremental=/inc src/lib.rs
  assert_same "0 0" "${RC} $(calls sccache)"
  run_rustc -vV
  assert_same "0 1" "${RC} $(calls sccache)"
  run_rustc --crate-name bob_cli --print=file-names
  assert_same "0 2 0" "${RC} $(calls sccache) $(calls python)"
}

function test_verbose_compile_is_not_a_probe() {
  run_rustc --crate-name bob_cli -v --emit=link src/lib.rs
  assert_same "0" "${RC}"
  assert_contains "admitted crate=bob_cli" "$(cat "${TEST_TMP}/err")"
}

function test_bypass_compiles_directly_without_the_queue() {
  write_mem_gib 1
  ATHENA_RUSTC_QUEUE=0 run_rustc --crate-name bob_cli --emit=link -Cincremental=/inc src/lib.rs
  assert_same "0" "${RC}"
  assert_same "1 0" "$(calls rustc) $(calls sccache)"
  assert_not_contains "incremental" "$(cat "${CALLS}/rustc.args")"
  assert_same "" "$(cat "${TEST_TMP}/err")"
  assert_directory_not_exists "${QUEUE_DIR}"
}

function test_lost_parent_aborts_the_wait() {
  local pid
  write_mem_gib 1
  # The subshell stands in for Cargo: it exits once the wrapper has a ticket.
  (
    PATH="${FAKE_BIN}:${PATH}" /bin/bash "${WRAPPER}" "${FAKE_BIN}/rustc" \
      --crate-name bob_cli --emit=link src/lib.rs >/dev/null 2>"${TEST_TMP}/a.err" &
    echo $! >"${TEST_TMP}/a.pid"
    eventually ticket_count_is 1
  )
  pid="$(cat "${TEST_TMP}/a.pid")"
  TEST_PIDS="${TEST_PIDS} ${pid}"
  eventually is_gone "${pid}"
  assert_contains "cargo parent exited" "$(cat "${TEST_TMP}/a.err")"
  assert_same "0 0" "$(calls rustc) $(ticket_count)"
  assert_same "free free" "$(touch "${QUEUE_DIR}/slot-1.lock" "${QUEUE_DIR}/slot-2.lock" && slot_states)"
}

function test_cancelled_wait_leaves_nothing_behind() {
  write_mem_gib 1
  start_held a bob_cli
  assert_tickets 1
  kill -TERM "${LAST_PID}"
  assert_tickets 0
  write_mem_gib 64
  run_rustc --crate-name sase_core --emit=link src/lib.rs
  assert_same "0" "${RC}"
  assert_same "sase_core" "$(order)"
}

function test_killed_waiter_does_not_block_the_queue() {
  local pid
  write_mem_gib 1
  start_held a bob_cli high
  pid="${LAST_PID}"
  assert_tickets 1
  kill -KILL "${pid}"
  wait "${pid}" 2>/dev/null
  assert_same "1" "$(ticket_count)"
  write_mem_gib 64
  run_rustc --crate-name sase_core --emit=link src/lib.rs
  assert_same "0" "${RC}"
  assert_same "0" "$(ticket_count)"
}

function test_unreadable_memory_fails_closed() {
  rm -f "${TEST_TMP}/meminfo"
  run_rustc --crate-name bob_cli --emit=link src/lib.rs
  assert_clean_failure 1
  printf 'MemAvailable: lots kB\n' >"${TEST_TMP}/meminfo"
  run_rustc --crate-name bob_cli --emit=link src/lib.rs
  assert_clean_failure 1
  assert_contains "unreadable memory" "$(cat "${TEST_TMP}/err")"
}

function check_symlinked_slot_fails_closed() {
  mkdir -p "${QUEUE_DIR}"
  ln -s "${TEST_TMP}/elsewhere" "${QUEUE_DIR}/$1"
  run_rustc --crate-name bob_cli --emit=link src/lib.rs
  assert_clean_failure 1
  assert_contains "unsafe queue lock" "$(cat "${TEST_TMP}/err")"
  assert_file_not_exists "${TEST_TMP}/elsewhere"
}

function test_symlinked_first_slot_fails_closed() {
  check_symlinked_slot_fails_closed slot-1.lock
}

function test_symlinked_second_slot_fails_closed() {
  check_symlinked_slot_fails_closed slot-2.lock
}

function test_failed_exec_returns_127_and_frees_the_slot() {
  run_wrapper "${TEST_TMP}/no-such-compiler" --crate-name bob_cli --emit=link src/lib.rs
  assert_clean_failure 127
  assert_contains "compiler exec failed" "$(cat "${TEST_TMP}/err")"
  assert_same "free free" "$(slot_states)"
}

function test_missing_module_never_compiles_unqueued() {
  mkdir -p "${TEST_TMP}/home/bin" "${TEST_TMP}/home/lib"
  cp "${WRAPPER}" "${TEST_TMP}/home/bin/sase-rustc-wrapper"
  cp "${APOLLO_WRAPPER}" "${TEST_TMP}/home/bin/apollo-rustc-wrapper"
  cp "${PWD}/home/lib/poseidon_cache.sh" "${TEST_TMP}/home/lib/"
  WRAPPER="${TEST_TMP}/home/bin/sase-rustc-wrapper" \
    run_rustc --crate-name bob_cli --emit=link src/lib.rs
  assert_clean_failure 2
  RC=0
  python3 -I "${TEST_TMP}/home/bin/apollo-rustc-wrapper" "${FAKE_BIN}/rustc" \
    --crate-name bob_cli --emit=link src/lib.rs 2>"${TEST_TMP}/err" || RC=$?
  assert_clean_failure 1
  assert_contains "cannot load" "$(cat "${TEST_TMP}/err")"
}

function test_default_queue_is_private_and_shared_per_user() {
  unset ATHENA_RUSTC_QUEUE_DIR
  XDG_STATE_HOME="${TEST_TMP}/state" run_rustc --crate-name bob_cli --emit=link src/lib.rs
  assert_same "0" "${RC}"
  assert_file_exists "${TEST_TMP}/state/athena-rustc-queue/slot-1.lock"
  assert_same "700" "$(stat -c %a "${TEST_TMP}/state/athena-rustc-queue")"
  assert_same "600" "$(stat -c %a "${TEST_TMP}/state/athena-rustc-queue/slot-1.lock")"
}

function test_athena_ignores_apollo_overrides() {
  APOLLO_RUSTC_QUEUE=0 APOLLO_RUSTC_MEMINFO=/nonexistent \
    APOLLO_RUSTC_LOCK_PATH="${TEST_TMP}/apollo/compile.lock" \
    run_rustc --crate-name bob_cli --emit=link src/lib.rs
  assert_same "0" "${RC}"
  assert_contains "admitted crate=bob_cli" "$(cat "${TEST_TMP}/err")"
  assert_directory_not_exists "${TEST_TMP}/apollo"
}

function test_apollo_ignores_athena_overrides() {
  RC=0
  ATHENA_RUSTC_QUEUE=0 ATHENA_RUSTC_MEMINFO=/nonexistent \
    APOLLO_RUSTC_MEMINFO="${TEST_TMP}/meminfo" \
    APOLLO_RUSTC_CODE_SWAP_LOCK_PATH="" \
    APOLLO_RUSTC_LOCK_PATH="${TEST_TMP}/apollo/compile.lock" \
    python3 -I "${APOLLO_WRAPPER}" "${FAKE_BIN}/rustc" --crate-name bob_cli --emit=link \
    src/lib.rs 2>"${TEST_TMP}/err" || RC=$?
  assert_same "0" "${RC}"
  assert_file_exists "${TEST_TMP}/apollo/compile.lock"
  assert_directory_not_exists "${QUEUE_DIR}"
}

function test_module_requires_a_known_policy() {
  RC=0
  python3 -I "${QUEUE_MODULE}" mars bob_cli "${FAKE_BIN}/rustc" 2>/dev/null || RC=$?
  assert_clean_failure 2
}
