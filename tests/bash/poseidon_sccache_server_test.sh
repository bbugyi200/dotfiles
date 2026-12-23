#!/bin/bash

#################################################################################
# Tests for Athena's shared sccache server script and the listening check its   #
# clients use. A fake sccache records its environment; no real server runs.     #
#################################################################################

SERVER="${PWD}/home/bin/executable_poseidon-sccache-server"
LIB="${PWD}/home/lib/poseidon_cache.sh"
UNIT="${PWD}/home/dot_config/systemd/user/poseidon-sccache.service"

function set_up() {
  TEST_TMP="$(mktemp -d)"
  FAKE_BIN="${TEST_TMP}/bin"
  CALLS="${TEST_TMP}/calls.txt"
  LISTENER_PID=""
  unset POSEIDON_FAKE_LISTENING POSEIDON_SCCACHE_ENABLED
  mkdir -p "${FAKE_BIN}" "${TEST_TMP}/poseidon/sccache"
  cat >"${FAKE_BIN}/sccache" <<EOF
#!/bin/bash
echo "call: \$*" >>"${CALLS}"
[[ \$# -gt 0 ]] && exit "\${FAKE_STOP_EXIT:-0}"
env | grep -E '^(SCCACHE_|CARGO_|TMPDIR=|AWS_)' >"${TEST_TMP}/server.env"
exit 0
EOF
  chmod +x "${FAKE_BIN}/sccache" "${SERVER}"
}

function tear_down() {
  if [[ -n "${LISTENER_PID}" ]]; then
    kill -KILL "${LISTENER_PID}" 2>/dev/null || true
    wait "${LISTENER_PID}" 2>/dev/null || true
  fi
  rm -rf "${TEST_TMP}"
}

# run_server MODE: healthy unless the caller overrides a POSEIDON_FAKE_* value.
function run_server() {
  RC=0
  PATH="${SERVER_PATH:-${FAKE_BIN}:${PATH}}" \
    POSEIDON_MOUNT="${TEST_TMP}/poseidon" \
    POSEIDON_SCCACHE_CONF="${TEST_TMP}/sccache.conf" \
    POSEIDON_FAKE_MOUNTED="${POSEIDON_FAKE_MOUNTED:-1}" \
    POSEIDON_FAKE_UUID="${POSEIDON_FAKE_UUID-e0d96fde-be60-4f3b-bed7-3e9700060fdb}" \
    POSEIDON_FAKE_AVAIL="${POSEIDON_FAKE_AVAIL:-200000000000}" \
    POSEIDON_FAKE_USED_PCT="${POSEIDON_FAKE_USED_PCT:-1}" \
    /bin/bash "${SERVER}" "$@" >"${TEST_TMP}/out" 2>"${TEST_TMP}/err" || RC=$?
}

function listening() {
  if POSEIDON_SCCACHE_SOCK="$1" /bin/bash -c \
    'source "$1"; poseidon_sccache_listening' _ "${LIB}"; then
    echo yes
  else
    echo no
  fi
}

function test_check_passes_when_the_cache_is_usable() {
  run_server check
  assert_same "0" "${RC}"
}

function test_check_fails_when_the_drive_is_missing_or_wrong() {
  POSEIDON_FAKE_MOUNTED=0 POSEIDON_FAKE_UUID="" run_server check
  assert_same "1" "${RC}"
  POSEIDON_FAKE_UUID=deadbeef run_server check
  assert_same "1" "${RC}"
}

function test_check_fails_when_the_drive_is_too_full() {
  POSEIDON_FAKE_USED_PCT=80 run_server check
  assert_same "1" "${RC}"
  POSEIDON_FAKE_AVAIL=30000000000 run_server check
  assert_same "1" "${RC}"
}

function test_check_fails_when_the_cache_is_switched_off() {
  POSEIDON_SCCACHE_ENABLED=0 run_server check
  assert_same "1" "${RC}"
  assert_contains "switched off" "$(cat "${TEST_TMP}/err")"
}

function test_check_fails_when_sccache_is_missing() {
  mkdir "${TEST_TMP}/no-sccache"
  ln -s /usr/bin/dirname "${TEST_TMP}/no-sccache/dirname"
  SERVER_PATH="${TEST_TMP}/no-sccache" run_server check
  assert_same "1" "${RC}"
  assert_contains "not installed" "$(cat "${TEST_TMP}/err")"
}

function test_run_replaces_an_old_server_then_stays_in_the_foreground() {
  local env sccache_dir="${TEST_TMP}/poseidon/sccache"
  CARGO_INCREMENTAL=1 SCCACHE_BUCKET=other SCCACHE_ERROR_LOG=/dev/null/x \
    AWS_SECRET_ACCESS_KEY=secret run_server run
  assert_same "0" "${RC}"
  assert_same "call: --stop-server"$'\n'"call: " "$(cat "${CALLS}")"
  env="$(cat "${TEST_TMP}/server.env")"
  assert_contains "SCCACHE_NO_DAEMON=1" "${env}"
  assert_contains "SCCACHE_START_SERVER=1" "${env}"
  assert_contains "SCCACHE_IDLE_TIMEOUT=0" "${env}"
  assert_contains "SCCACHE_DIR=${sccache_dir}" "${env}"
  assert_contains "SCCACHE_SERVER_UDS=${sccache_dir}/sccache.sock" "${env}"
  assert_contains "SCCACHE_CACHE_SIZE=42949672960" "${env}"
  assert_contains "TMPDIR=${sccache_dir}/tmp" "${env}"
  assert_directory_exists "${sccache_dir}/tmp"
  assert_not_contains "CARGO_INCREMENTAL" "${env}"
  assert_not_contains "SCCACHE_ERROR_LOG" "${env}"
  assert_not_contains "SCCACHE_BUCKET" "${env}"
  assert_not_contains "AWS_SECRET_ACCESS_KEY" "${env}"
}

function test_run_starts_when_there_is_no_old_server() {
  FAKE_STOP_EXIT=2 run_server run
  assert_same "0" "${RC}"
  assert_file_exists "${TEST_TMP}/server.env"
}

function test_unknown_mode_is_refused() {
  run_server
  assert_same "2" "${RC}"
  assert_file_not_exists "${CALLS}"
}

function test_unit_runs_the_script_in_the_sase_slice() {
  local unit
  unit="$(cat "${UNIT}")"
  assert_contains "Slice=sase.slice" "${unit}"
  assert_contains "Restart=on-failure" "${unit}"
  assert_contains "ExecCondition=%h/bin/poseidon-sccache-server check" "${unit}"
  assert_contains "ExecStart=%h/bin/poseidon-sccache-server run" "${unit}"
}

function test_listening_needs_a_live_server_not_just_a_socket_file() {
  if [[ ! -r /proc/net/unix ]]; then
    bashunit::skip "needs /proc/net/unix"
    return
  fi
  local sock="${TEST_TMP}/s.sock"
  assert_same "no" "$(listening "${sock}")"
  python3 -I -c '
import socket, sys, time
s = socket.socket(socket.AF_UNIX)
s.bind(sys.argv[1])
s.listen()
open(sys.argv[1] + ".ready", "w").close()
time.sleep(60)
' "${sock}" >/dev/null 2>&1 &
  LISTENER_PID=$!
  for _ in $(seq 100); do
    [[ -e "${sock}.ready" ]] && break
    sleep 0.05
  done
  assert_same "yes" "$(listening "${sock}")"
  assert_same "no" "$(listening "${TEST_TMP}/other.sock")"
  kill -KILL "${LISTENER_PID}"
  wait "${LISTENER_PID}" 2>/dev/null || true
  LISTENER_PID=""
  # The dead server leaves its socket file behind.
  assert_same "socket" "$([[ -S "${sock}" ]] && echo socket)"
  assert_same "no" "$(listening "${sock}")"
}
