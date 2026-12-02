#!/bin/bash

#################################################################################
# Tests for cronrun, the runner behind every chezmoi-managed cron job. Each     #
# run uses a fake HOME under `env -i`, which is close to what cron provides.    #
#################################################################################

# Job commands are single-quoted on purpose: the job, not this file, expands them.
# shellcheck disable=SC2016

SCRIPT="${PWD}/home/bin/executable_cronrun"

function set_up() {
  TEST_TMP="$(mktemp -d)"
  TEST_HOME="${TEST_TMP}/home"
  STATE_DIR="${TEST_HOME}/.local/state/cron"
  OUT_FILE="${TEST_TMP}/stdout"
  ERR_FILE="${TEST_TMP}/stderr"
  # AF_UNIX socket paths are capped near 104 bytes, so sockets live in a
  # short directory instead of the (possibly long) TMPDIR.
  SOCK_DIR="$(mktemp -d /tmp/cronrun.XXXXXX)"
  mkdir -p "${TEST_HOME}/bin"
  RUN_OS="Darwin"
  RUN_LOCK_IMPL=""
  RUN_LOG_MAX="1048576"
  RUN_ENV=()
  RUN_STDIN="/dev/null"
  RUN_MAILTO=""
  RUN_SENDMAIL=""
  RUN_MAIL=""
  RUN_REMIND=""
  MAIL_FILE="${TEST_TMP}/mail.out"
  MAIL_ARGS_FILE="${TEST_TMP}/mail.args"
  : >"${MAIL_FILE}"
  : >"${MAIL_ARGS_FILE}"
  write_pmset 'printf "%s\n" "Current System Capabilities are: CPU Graphics Audio Network"'
}

function write_pmset() {
  RUN_PMSET="${TEST_TMP}/pmset"
  printf '%s\n' '#!/bin/sh' "$1" >"${RUN_PMSET}"
  chmod +x "${RUN_PMSET}"
}

function tear_down() {
  rm -rf "${TEST_TMP}" "${SOCK_DIR}"
}

# Sets CRONRUN_CMD to a cron-like `env -i` invocation of cronrun. env execs
# bash, so a backgrounded "${CRONRUN_CMD[@]}" has cronrun's own pid in $!.
function build_cronrun_cmd() {
  CRONRUN_CMD=(
    env -i
    HOME="${TEST_HOME}"
    PATH="/usr/bin:/bin"
    CRONRUN_OS="${RUN_OS}"
    CRONRUN_RUN_USER_DIR="${SOCK_DIR}/run/user"
    CRONRUN_X11_DIR="${SOCK_DIR}/x11"
    CRONRUN_LOCK_IMPL="${RUN_LOCK_IMPL}"
    CRONRUN_LOG_MAX_BYTES="${RUN_LOG_MAX}"
    CRONRUN_PMSET="${RUN_PMSET}"
    MAILTO="${RUN_MAILTO}"
    CRONRUN_SENDMAIL="${RUN_SENDMAIL}"
    CRONRUN_MAIL="${RUN_MAIL}"
    CRONRUN_REMIND_SECONDS="${RUN_REMIND}"
    ${RUN_ENV[@]+"${RUN_ENV[@]}"}
    "${BASH}" "${SCRIPT}"
  )
}

# Runs cronrun in the foreground; sets RC and fills OUT_FILE and ERR_FILE.
function run_cronrun() {
  build_cronrun_cmd
  "${CRONRUN_CMD[@]}" "$@" <"${RUN_STDIN}" >"${OUT_FILE}" 2>"${ERR_FILE}"
  RC=$?
}

function wait_for_file() {
  local i
  for ((i = 0; i < 100; i++)); do
    [[ -e "$1" ]] && return 0
    sleep 0.1
  done
  return 1
}

# Starts a run of demo-job that blocks until $HOME/release exists; sets BG_PID.
function start_blocking_run() {
  build_cronrun_cmd
  "${CRONRUN_CMD[@]}" demo-job \
    'touch "$HOME/started"; while [ ! -f "$HOME/release" ]; do sleep 0.1; done' \
    </dev/null >"${TEST_TMP}/bg.out" 2>"${TEST_TMP}/bg.err" &
  BG_PID=$!
  wait_for_file "${TEST_HOME}/started"
}

function finish_blocking_run() {
  touch "${TEST_HOME}/release"
  wait "${BG_PID}"
  BG_RC=$?
}

function status_value() {
  sed -n "s/^$1=//p" "${STATE_DIR}/demo-job.status"
}


function write_sendmail() {
  RUN_MAILTO="bryan@example.com"
  RUN_SENDMAIL="${TEST_TMP}/sendmail"
  {
    printf '%s\n' '#!/bin/sh'
    printf 'echo "$@" >>"%s"\n' "${MAIL_ARGS_FILE}"
    printf 'cat >>"%s"\n' "${MAIL_FILE}"
    printf "printf '\\n---MAIL-BOUNDARY---\\n' >>\"%s\"\n" "${MAIL_FILE}"
    printf 'exit %s\n' "$1"
  } >"${RUN_SENDMAIL}"
  chmod +x "${RUN_SENDMAIL}"
}

function mail_count() {
  grep -c -- "---MAIL-BOUNDARY---" "${MAIL_FILE}" 2>/dev/null || true
}

function mail_subjects() {
  grep -- "^Subject: " "${MAIL_FILE}" 2>/dev/null || true
}

function make_socket() {
  mkdir -p "$(dirname "$1")"
  python3 -c 'import socket, sys; socket.socket(socket.AF_UNIX).bind(sys.argv[1])' "$1"
}

function test_success_is_silent_and_writes_the_log_and_status() {
  run_cronrun demo-job 'echo "hello from $0"'

  assert_same "0" "${RC}"
  assert_empty "$(cat "${OUT_FILE}")"
  assert_empty "$(cat "${ERR_FILE}")"

  local log
  log="$(cat "${STATE_DIR}/demo-job.log")"
  assert_contains "start demo-job pid=" "${log}"
  assert_contains "hello from demo-job" "${log}"
  assert_contains "end demo-job exit=0 duration=" "${log}"

  assert_same "job host pid start end exit fail_streak fail_since notified_at last_ok" \
    "$(cut -d= -f1 "${STATE_DIR}/demo-job.status" | tr '\n' ' ' | sed 's/ $//')"
  assert_same "demo-job" "$(status_value job)"
  assert_same "0" "$(status_value exit)"
  assert_not_empty "$(status_value host)"
  assert_same "true" \
    "$([[ "$(status_value start)" =~ ^[0-9]{4}-[0-9]{2}-[0-9]{2}T[0-9:]{8}Z$ ]] && echo true)"
  assert_same "true" \
    "$([[ "$(status_value end)" =~ ^[0-9]{4}-[0-9]{2}-[0-9]{2}T[0-9:]{8}Z$ ]] && echo true)"
}

function test_failure_prints_the_summary_and_tail_and_propagates_the_exit_code() {
  run_cronrun demo-job 'echo previous-run-marker'
  run_cronrun demo-job 'for i in $(seq 1 60); do echo "line-$i"; done; echo boom >&2; exit 7'

  assert_same "7" "${RC}"
  assert_empty "$(cat "${OUT_FILE}")"
  local err
  err="$(cat "${ERR_FILE}")"
  assert_contains "cronrun: demo-job failed (exit 7) on " "${err}"
  assert_contains "boom" "${err}"
  assert_contains "line-60" "${err}"
  assert_contains "line-23" "${err}"
  assert_not_contains "line-22" "${err}"
  assert_not_contains "previous-run-marker" "${err}"
  assert_same "7" "$(status_value exit)"
  assert_contains "end demo-job exit=7" "$(cat "${STATE_DIR}/demo-job.log")"
}

function test_the_end_marker_starts_its_own_line() {
  run_cronrun demo-job 'printf no-trailing-newline'

  assert_same "0" "${RC}"
  assert_same "no-trailing-newline" "$(sed -n 2p "${STATE_DIR}/demo-job.log")"
  assert_contains "==> " "$(sed -n 3p "${STATE_DIR}/demo-job.log")"
  assert_contains "end demo-job exit=0" "$(sed -n 3p "${STATE_DIR}/demo-job.log")"
}

function test_the_command_gets_no_stdin() {
  printf 'secret\n' >"${TEST_TMP}/stdin"
  RUN_STDIN="${TEST_TMP}/stdin"

  run_cronrun demo-job 'if read -r line; then echo "got:$line"; else echo no-input; fi'

  assert_same "0" "${RC}"
  assert_contains "no-input" "$(cat "${STATE_DIR}/demo-job.log")"
}

function test_an_overlapping_run_is_skipped() {
  start_blocking_run
  assert_empty "$(status_value end)"
  assert_empty "$(status_value exit)"

  run_cronrun demo-job 'touch "$HOME/second-ran"'
  finish_blocking_run

  assert_same "0" "${RC}"
  assert_empty "$(cat "${OUT_FILE}")"
  assert_empty "$(cat "${ERR_FILE}")"
  assert_file_not_exists "${TEST_HOME}/second-ran"
  assert_contains "skipped demo-job: an earlier run (pid ${BG_PID})" \
    "$(cat "${STATE_DIR}/demo-job.log")"
  assert_same "0" "${BG_RC}"
  assert_same "${BG_PID}" "$(status_value pid)"

  run_cronrun demo-job 'touch "$HOME/third-ran"'
  assert_same "0" "${RC}"
  assert_file_exists "${TEST_HOME}/third-ran"
}

function test_the_mkdir_lock_fallback_skips_an_overlap_and_releases() {
  RUN_LOCK_IMPL="mkdir"
  start_blocking_run
  assert_same "${BG_PID}" "$(cat "${STATE_DIR}/demo-job.lock.d/pid")"

  run_cronrun demo-job 'touch "$HOME/second-ran"'
  finish_blocking_run

  assert_same "0" "${RC}"
  assert_empty "$(cat "${ERR_FILE}")"
  assert_file_not_exists "${TEST_HOME}/second-ran"
  assert_contains "skipped demo-job: an earlier run (pid ${BG_PID})" \
    "$(cat "${STATE_DIR}/demo-job.log")"
  assert_file_not_exists "${STATE_DIR}/demo-job.lock.d"

  run_cronrun demo-job 'touch "$HOME/third-ran"'
  assert_same "0" "${RC}"
  assert_file_exists "${TEST_HOME}/third-ran"
}

function test_the_mkdir_lock_fallback_breaks_stale_locks() {
  RUN_LOCK_IMPL="mkdir"
  local dead_pid live_pid
  sleep 0 &
  dead_pid=$!
  wait "${dead_pid}"
  mkdir -p "${STATE_DIR}/demo-job.lock.d"
  echo "${dead_pid}" >"${STATE_DIR}/demo-job.lock.d/pid"

  run_cronrun demo-job 'touch "$HOME/after-dead-pid"'

  assert_same "0" "${RC}"
  assert_file_exists "${TEST_HOME}/after-dead-pid"
  assert_file_not_exists "${STATE_DIR}/demo-job.lock.d"

  # A live pid that is not cronrun is a recycled pid, so the lock is stale too.
  sleep 30 &
  live_pid=$!
  mkdir -p "${STATE_DIR}/demo-job.lock.d"
  echo "${live_pid}" >"${STATE_DIR}/demo-job.lock.d/pid"

  run_cronrun demo-job 'touch "$HOME/after-recycled-pid"'
  kill "${live_pid}" 2>/dev/null
  wait "${live_pid}" 2>/dev/null

  assert_same "0" "${RC}"
  assert_file_exists "${TEST_HOME}/after-recycled-pid"
}

function test_a_background_child_does_not_keep_the_flock_lock() {
  if ! command -v flock >/dev/null 2>&1; then
    bashunit::skip "flock is not installed (macOS uses the mkdir lock)"
    return
  fi
  RUN_LOCK_IMPL="flock"
  run_cronrun demo-job 'sleep 30 >/dev/null 2>&1 & echo $! >"$HOME/bg.pid"'
  assert_same "0" "${RC}"

  run_cronrun demo-job 'touch "$HOME/second-ran"'
  kill "$(cat "${TEST_HOME}/bg.pid")" 2>/dev/null

  assert_same "0" "${RC}"
  assert_file_exists "${TEST_HOME}/second-ran"
  assert_not_contains "skipped" "$(cat "${STATE_DIR}/demo-job.log")"
}

function test_an_interrupted_run_still_records_its_end_and_releases_the_lock() {
  RUN_LOCK_IMPL="mkdir"
  start_blocking_run
  kill -TERM "${BG_PID}"
  finish_blocking_run

  assert_same "143" "${BG_RC}"
  assert_same "143" "$(status_value exit)"
  assert_not_empty "$(status_value end)"
  assert_contains "exit=143 (cronrun was interrupted)" "$(cat "${STATE_DIR}/demo-job.log")"
  assert_file_not_exists "${STATE_DIR}/demo-job.lock.d"
}

function test_the_log_rotates_past_its_size_limit() {
  RUN_LOG_MAX="100"
  mkdir -p "${STATE_DIR}"
  printf 'old-content %0200d\n' 0 >"${STATE_DIR}/demo-job.log"

  run_cronrun demo-job 'echo new-run'

  assert_same "0" "${RC}"
  assert_contains "old-content" "$(cat "${STATE_DIR}/demo-job.log.1")"
  assert_not_contains "old-content" "$(cat "${STATE_DIR}/demo-job.log")"
  assert_contains "new-run" "$(cat "${STATE_DIR}/demo-job.log")"

  RUN_LOG_MAX="1048576"
  run_cronrun demo-job 'echo another-run'
  assert_contains "new-run" "$(cat "${STATE_DIR}/demo-job.log")"
  assert_contains "another-run" "$(cat "${STATE_DIR}/demo-job.log")"
  assert_contains "old-content" "$(cat "${STATE_DIR}/demo-job.log.1")"
}

function test_dry_run_never_executes_or_writes_state() {
  run_cronrun --dry-run demo-job 'touch "$HOME/ran"'

  assert_same "0" "${RC}"
  assert_file_not_exists "${TEST_HOME}/ran"
  assert_same "absent" "$([[ -e "${STATE_DIR}" ]] && echo present || echo absent)"
  local out
  out="$(cat "${OUT_FILE}")"
  assert_contains "dry run of job demo-job" "${out}"
  assert_contains "PATH=${TEST_HOME}/bin:${TEST_HOME}/.local/bin:" "${out}"
  assert_contains "XDG_RUNTIME_DIR=<unset>" "${out}"
  assert_contains "first word: touch -> " "${out}"
}

function test_dry_run_fails_when_the_first_word_does_not_resolve() {
  run_cronrun --dry-run demo-job 'FOO=1 no-such-cronrun-tool --flag'

  assert_same "1" "${RC}"
  assert_contains "first word: no-such-cronrun-tool -> NOT FOUND" "$(cat "${OUT_FILE}")"
  assert_same "absent" "$([[ -e "${STATE_DIR}" ]] && echo present || echo absent)"
}

function test_dry_run_resolves_tools_from_the_baseline_path_and_profile() {
  mkdir -p "${TEST_HOME}/opt/bin"
  printf '#!/bin/sh\n' >"${TEST_HOME}/bin/home-tool"
  printf '#!/bin/sh\n' >"${TEST_HOME}/opt/bin/profile-tool"
  chmod +x "${TEST_HOME}/bin/home-tool" "${TEST_HOME}/opt/bin/profile-tool"
  printf 'export PATH="$HOME/opt/bin:$PATH"\n' >"${TEST_HOME}/.profile"

  run_cronrun --dry-run demo-job 'home-tool --flag'
  assert_same "0" "${RC}"
  assert_contains "first word: home-tool -> ${TEST_HOME}/bin/home-tool" "$(cat "${OUT_FILE}")"

  run_cronrun --dry-run demo-job '"$HOME/opt/bin/profile-tool"'
  assert_same "0" "${RC}"
  assert_contains "profile: sourced ${TEST_HOME}/.profile" "$(cat "${OUT_FILE}")"

  run_cronrun --dry-run demo-job 'profile-tool | cat'
  assert_same "0" "${RC}"
  assert_contains "first word: profile-tool -> ${TEST_HOME}/opt/bin/profile-tool" \
    "$(cat "${OUT_FILE}")"
}

function test_the_profile_is_sourced_and_its_failure_is_logged() {
  cat >"${TEST_HOME}/.profile" <<'EOF'
echo "profile noise"
export CRONRUN_TEST_VALUE=from-profile
declare -x CRONRUN_TEST_DECLARED=declared
return 3
EOF

  run_cronrun demo-job \
    'printf "%s %s\n" "$CRONRUN_TEST_VALUE" "$CRONRUN_TEST_DECLARED" >"$HOME/value"'

  assert_same "0" "${RC}"
  assert_empty "$(cat "${OUT_FILE}")"
  assert_empty "$(cat "${ERR_FILE}")"
  assert_same "from-profile declared" "$(cat "${TEST_HOME}/value")"
  local log
  log="$(cat "${STATE_DIR}/demo-job.log")"
  assert_contains "profile noise" "${log}"
  assert_contains "warning: sourcing ${TEST_HOME}/.profile failed (exit 3); continued" "${log}"
}

function test_the_runtime_env_is_derived_on_linux() {
  RUN_OS="Linux"
  make_socket "${SOCK_DIR}/run/user/$(id -u)/bus"
  make_socket "${SOCK_DIR}/x11/X0"

  run_cronrun demo-job 'env >"$HOME/env.out"'

  assert_same "0" "${RC}"
  local env_out
  env_out="$(cat "${TEST_HOME}/env.out")"
  assert_contains "XDG_RUNTIME_DIR=${SOCK_DIR}/run/user/$(id -u)" "${env_out}"
  assert_contains \
    "DBUS_SESSION_BUS_ADDRESS=unix:path=${SOCK_DIR}/run/user/$(id -u)/bus" "${env_out}"
  assert_contains "DISPLAY=:0" "${env_out}"

  run_cronrun --dry-run demo-job 'env'
  assert_contains "DISPLAY=:0 (derived by cronrun)" "$(cat "${OUT_FILE}")"
}

function test_the_runtime_env_is_only_set_when_unset() {
  RUN_OS="Linux"
  make_socket "${SOCK_DIR}/run/user/$(id -u)/bus"
  make_socket "${SOCK_DIR}/x11/X0"
  RUN_ENV=(DISPLAY=:7 XDG_RUNTIME_DIR="${TEST_TMP}/custom-runtime")

  run_cronrun demo-job 'env >"$HOME/env.out"'

  assert_same "0" "${RC}"
  local env_out
  env_out="$(cat "${TEST_HOME}/env.out")"
  assert_contains "DISPLAY=:7" "${env_out}"
  assert_not_contains "DISPLAY=:0" "${env_out}"
  assert_contains "XDG_RUNTIME_DIR=${TEST_TMP}/custom-runtime" "${env_out}"
  # The preset runtime dir has no bus socket, so no bus address is derived.
  assert_not_contains "DBUS_SESSION_BUS_ADDRESS=" "${env_out}"
}

function test_the_runtime_env_needs_linux_and_existing_targets() {
  RUN_OS="Linux"
  run_cronrun demo-job 'env >"$HOME/env.out"'
  assert_not_contains "XDG_RUNTIME_DIR=" "$(cat "${TEST_HOME}/env.out")"
  assert_not_contains "DISPLAY=" "$(cat "${TEST_HOME}/env.out")"

  RUN_OS="Darwin"
  make_socket "${SOCK_DIR}/run/user/$(id -u)/bus"
  make_socket "${SOCK_DIR}/x11/X0"
  run_cronrun demo-job 'env >"$HOME/env.out"'
  assert_not_contains "XDG_RUNTIME_DIR=" "$(cat "${TEST_HOME}/env.out")"
  assert_not_contains "DBUS_SESSION_BUS_ADDRESS=" "$(cat "${TEST_HOME}/env.out")"
  assert_not_contains "DISPLAY=" "$(cat "${TEST_HOME}/env.out")"
}

function test_usage_errors_exit_2_without_running() {
  run_cronrun
  assert_same "2" "${RC}"
  assert_contains "expected <job> <command>" "$(cat "${ERR_FILE}")"

  run_cronrun Bad_Name 'touch "$HOME/ran"'
  assert_same "2" "${RC}"
  assert_contains "invalid job name" "$(cat "${ERR_FILE}")"

  run_cronrun ../escape 'touch "$HOME/ran"'
  assert_same "2" "${RC}"

  run_cronrun demo-job '   '
  assert_same "2" "${RC}"
  assert_contains "empty command" "$(cat "${ERR_FILE}")"

  run_cronrun --bogus demo-job 'touch "$HOME/ran"'
  assert_same "2" "${RC}"

  assert_file_not_exists "${TEST_HOME}/ran"
  assert_same "absent" "$([[ -e "${STATE_DIR}" ]] && echo present || echo absent)"

  run_cronrun --help
  assert_same "0" "${RC}"
  assert_contains "usage: cronrun [-h] [--dry-run] <job> <command>" "$(cat "${OUT_FILE}")"
}

function test_a_dark_wake_skips_without_running_or_locking() {
  write_pmset 'printf "%s\n" "Current System Capabilities are: CPU Network"'

  run_cronrun demo-job 'touch "$HOME/ran"'

  assert_same "0" "${RC}"
  assert_empty "$(cat "${OUT_FILE}")"
  assert_empty "$(cat "${ERR_FILE}")"
  assert_file_not_exists "${TEST_HOME}/ran"
  assert_file_not_exists "${STATE_DIR}/demo-job.status"
  assert_contains "skipped demo-job: macOS dark wake (capabilities: CPU Network)" \
    "$(cat "${STATE_DIR}/demo-job.log")"
}

function test_a_full_wake_runs_normally() {
  run_cronrun demo-job 'touch "$HOME/ran"'

  assert_same "0" "${RC}"
  assert_file_exists "${TEST_HOME}/ran"
  assert_same "0" "$(status_value exit)"
  assert_not_contains "dark wake" "$(cat "${STATE_DIR}/demo-job.log")"
}

function test_a_missing_pmset_fails_open_and_runs() {
  RUN_PMSET="${TEST_TMP}/missing-pmset"

  run_cronrun demo-job 'touch "$HOME/ran"'

  assert_same "0" "${RC}"
  assert_file_exists "${TEST_HOME}/ran"
}

function test_a_failing_pmset_fails_open_and_runs() {
  write_pmset 'exit 1'

  run_cronrun demo-job 'touch "$HOME/ran"'

  assert_same "0" "${RC}"
  assert_file_exists "${TEST_HOME}/ran"
}

function test_garbage_pmset_output_fails_open_and_runs() {
  write_pmset 'printf "%s\n" "not a capabilities line"'

  run_cronrun demo-job 'touch "$HOME/ran"'

  assert_same "0" "${RC}"
  assert_file_exists "${TEST_HOME}/ran"
}

function test_linux_never_invokes_pmset() {
  RUN_OS="Linux"
  write_pmset 'touch "$CRONRUN_PMSET.called"; printf "%s\n" "Current System Capabilities are: CPU Network"'

  run_cronrun demo-job 'touch "$HOME/ran"'

  assert_same "0" "${RC}"
  assert_file_exists "${TEST_HOME}/ran"
  assert_file_not_exists "${RUN_PMSET}.called"
}

function test_a_dark_wake_skips_before_the_overlap_guard() {
  start_blocking_run
  write_pmset 'printf "%s\n" "Current System Capabilities are: CPU Network"'

  run_cronrun demo-job 'touch "$HOME/second-ran"'
  finish_blocking_run

  assert_same "0" "${RC}"
  assert_empty "$(cat "${ERR_FILE}")"
  assert_file_not_exists "${TEST_HOME}/second-ran"
  assert_contains "skipped demo-job: macOS dark wake (capabilities: CPU Network)" \
    "$(cat "${STATE_DIR}/demo-job.log")"
  assert_not_contains "still holds the lock" "$(cat "${STATE_DIR}/demo-job.log")"
  assert_same "0" "${BG_RC}"
}

function test_dry_run_prints_the_wake_line() {
  run_cronrun --dry-run demo-job 'true'
  assert_same "0" "${RC}"
  assert_contains "wake: full (CPU Graphics Audio Network)" "$(cat "${OUT_FILE}")"

  write_pmset 'printf "%s\n" "Current System Capabilities are: CPU Network"'
  run_cronrun --dry-run demo-job 'true'
  assert_same "0" "${RC}"
  assert_contains "wake: dark (CPU Network)" "$(cat "${OUT_FILE}")"

  write_pmset 'exit 1'
  run_cronrun --dry-run demo-job 'true'
  assert_same "0" "${RC}"
  assert_contains "wake: unknown" "$(cat "${OUT_FILE}")"
}

function test_first_failure_mails_in_fleet_grammar_and_sets_state() {
  write_sendmail 0

  run_cronrun demo-job 'echo boom >&2; exit 7'

  assert_same "7" "${RC}"
  assert_empty "$(cat "${OUT_FILE}")"
  assert_empty "$(cat "${ERR_FILE}")"
  assert_same "1" "$(mail_count)"

  local mail
  mail="$(cat "${MAIL_FILE}")"
  assert_contains "To: bryan@example.com" "${mail}"
  assert_contains "CronJobFailed" "${mail}"
  assert_contains "WARNING" "${mail}"
  assert_contains "References: <fleet." "${mail}"
  assert_contains "In-Reply-To: <fleet." "${mail}"
  assert_contains "failed" "${mail}"
  assert_contains "exit 7" "${mail}"
  assert_contains "since " "${mail}"
  assert_contains "Host: " "${mail}"
  assert_contains "Log: " "${mail}"
  assert_contains "cronctl run demo-job --machine " "${mail}"
  assert_contains "boom" "${mail}"
  assert_contains "Content-Type: text/plain; charset=UTF-8" "${mail}"

  assert_same "1" "$(status_value fail_streak)"
  assert_not_empty "$(status_value fail_since)"
  assert_not_empty "$(status_value notified_at)"
}

function test_second_failure_stays_silent_until_the_reminder_window() {
  write_sendmail 0

  run_cronrun demo-job 'exit 3'
  assert_same "1" "$(mail_count)"
  local first_notified
  first_notified="$(status_value notified_at)"

  run_cronrun demo-job 'exit 5'
  assert_same "5" "${RC}"
  assert_empty "$(cat "${ERR_FILE}")"
  assert_same "1" "$(mail_count)"
  assert_same "2" "$(status_value fail_streak)"
  assert_same "${first_notified}" "$(status_value notified_at)"
}

function test_reminder_mails_again_after_the_window() {
  write_sendmail 0
  RUN_REMIND="3600"

  run_cronrun demo-job 'exit 3'
  assert_same "1" "$(mail_count)"

  run_cronrun demo-job 'exit 4'
  assert_same "1" "$(mail_count)"

  RUN_REMIND="0"
  run_cronrun demo-job 'exit 6'
  assert_same "6" "${RC}"
  assert_empty "$(cat "${ERR_FILE}")"
  assert_same "2" "$(mail_count)"
  assert_same "3" "$(status_value fail_streak)"
  assert_contains "still failing" "$(cat "${MAIL_FILE}")"
  assert_contains "3 failed runs since " "$(cat "${MAIL_FILE}")"
}

function test_recovery_mails_and_resets_the_state() {
  write_sendmail 0

  run_cronrun demo-job 'exit 9'
  assert_same "1" "$(mail_count)"
  local first_subject
  first_subject="$(mail_subjects | head -n 1)"

  run_cronrun demo-job 'echo back; exit 0'
  assert_same "0" "${RC}"
  assert_empty "$(cat "${ERR_FILE}")"
  assert_same "2" "$(mail_count)"
  assert_contains "Recovered" "$(cat "${MAIL_FILE}")"
  assert_contains "1 failed runs" "$(cat "${MAIL_FILE}")"
  assert_contains "succeeded after " "$(cat "${MAIL_FILE}")"

  local second_subject
  second_subject="$(mail_subjects | tail -n 1)"
  assert_same "${first_subject}" "${second_subject}"

  assert_same "0" "$(status_value fail_streak)"
  assert_empty "$(status_value fail_since)"
  assert_not_empty "$(status_value last_ok)"
}

# Prints the UTC ISO timestamp <seconds> ago (GNU date, else BSD date).
function iso_ago() {
  local epoch=$(($(date +%s) - $1))
  date -u -d "@${epoch}" +%Y-%m-%dT%H:%M:%SZ 2>/dev/null ||
    date -u -r "${epoch}" +%Y-%m-%dT%H:%M:%SZ
}

# Seeds demo-job.status as a job that has failed <streak> times since <iso>.
function seed_failing_status() {
  mkdir -p "${STATE_DIR}"
  printf '%s\n' "job=demo-job" "host=old" "pid=1" "start=$2" "end=$2" "exit=1" \
    "fail_streak=$1" "fail_since=$2" "notified_at=$(date +%s)" "last_ok=" \
    >"${STATE_DIR}/demo-job.status"
}

function test_mail_names_the_fleet_host_from_the_managed_crontab() {
  write_sendmail 0
  mkdir -p "${TEST_HOME}/.config/cron"
  printf '%s\n' '# BEGIN chezmoi-cron (machine: testbox; source: cron: in home/.chezmoidata.yaml; manage with cronctl)' \
    >"${TEST_HOME}/.config/cron/managed.crontab"

  run_cronrun demo-job 'exit 2'

  assert_same "2" "${RC}"
  assert_same "Subject: [testbox =?UTF-8?Q?=C2=B7?= WARNING] CronJobFailed =?UTF-8?Q?=E2=80=94?= demo-job" \
    "$(mail_subjects)"
  assert_contains "References: <fleet.testbox.demo-job@bbugyi.ddns.net>" "$(cat "${MAIL_FILE}")"
  assert_contains "cronctl run demo-job --machine testbox" "$(cat "${MAIL_FILE}")"
  assert_contains "Host: testbox (" "$(cat "${MAIL_FILE}")"
  assert_same "-t -oi -F testbox" "$(cat "${MAIL_ARGS_FILE}")"
}

function test_subject_is_seven_bit_and_since_is_local_hh_mm() {
  write_sendmail 0

  run_cronrun demo-job 'exit 2'

  assert_empty "$(mail_subjects | LC_ALL=C grep '[^ -~]' || true)"
  assert_matches "· since [0-9][0-9]:[0-9][0-9]$" "$(grep -- 'Warning' "${MAIL_FILE}")"
}

function test_recovery_reports_the_streak_duration_and_count() {
  write_sendmail 0
  seed_failing_status 26 "$(iso_ago 7830)"

  run_cronrun demo-job 'exit 0'

  assert_same "0" "${RC}"
  assert_empty "$(cat "${ERR_FILE}")"
  assert_contains "✅ Recovered · demo-job succeeded after 2 h 10 min (26 failed runs)" \
    "$(cat "${MAIL_FILE}")"
  assert_same "0" "$(status_value fail_streak)"
}

function test_reminder_counts_the_seeded_streak() {
  write_sendmail 0
  RUN_REMIND="0"
  seed_failing_status 4 "$(iso_ago 600)"

  run_cronrun demo-job 'exit 1'

  assert_same "1" "$(mail_count)"
  assert_contains "🟠 Warning · still failing · 5 failed runs since " "$(cat "${MAIL_FILE}")"
}

function test_recovery_without_mail_stays_quiet() {
  RUN_MAIL="0"

  run_cronrun demo-job 'exit 3'
  assert_contains "cronrun: demo-job failed (exit 3) on " "$(cat "${ERR_FILE}")"

  run_cronrun demo-job 'exit 0'
  assert_same "0" "${RC}"
  assert_empty "$(cat "${OUT_FILE}")"
  assert_empty "$(cat "${ERR_FILE}")"
  assert_same "0" "$(status_value fail_streak)"
}

function test_clean_success_stays_quiet_and_records_last_ok() {
  write_sendmail 0

  run_cronrun demo-job 'exit 0'
  assert_same "0" "${RC}"
  assert_empty "$(cat "${ERR_FILE}")"
  assert_same "0" "$(mail_count)"
  assert_same "0" "$(status_value fail_streak)"
  assert_not_empty "$(status_value last_ok)"
}

function test_mail_opt_out_falls_back_to_stderr() {
  write_sendmail 0
  RUN_MAIL="0"

  run_cronrun demo-job 'echo boom >&2; exit 7'

  assert_same "7" "${RC}"
  assert_same "0" "$(mail_count)"
  assert_contains "cronrun: demo-job failed (exit 7) on " "$(cat "${ERR_FILE}")"
  assert_contains "boom" "$(cat "${ERR_FILE}")"
  assert_same "1" "$(status_value fail_streak)"
}

function test_missing_sendmail_falls_back_to_stderr() {
  RUN_MAILTO="bryan@example.com"
  RUN_SENDMAIL="${TEST_TMP}/missing-sendmail"

  run_cronrun demo-job 'echo boom >&2; exit 7'

  assert_same "7" "${RC}"
  assert_contains "cronrun: demo-job failed (exit 7) on " "$(cat "${ERR_FILE}")"
  assert_contains "boom" "$(cat "${ERR_FILE}")"
}

function test_failing_sendmail_falls_back_to_stderr() {
  write_sendmail 1

  run_cronrun demo-job 'echo boom >&2; exit 7'

  assert_same "7" "${RC}"
  assert_contains "cronrun: demo-job failed (exit 7) on " "$(cat "${ERR_FILE}")"
  assert_contains "boom" "$(cat "${ERR_FILE}")"
}

function test_overlap_skip_preserves_the_mail_state() {
  write_sendmail 0
  RUN_LOCK_IMPL="mkdir"

  run_cronrun demo-job 'exit 4'
  assert_same "1" "$(mail_count)"
  assert_same "1" "$(status_value fail_streak)"

  start_blocking_run
  run_cronrun demo-job 'exit 9'
  assert_same "0" "${RC}"
  assert_empty "$(cat "${ERR_FILE}")"
  assert_same "1" "$(mail_count)"
  assert_same "1" "$(status_value fail_streak)"
  finish_blocking_run

  assert_same "0" "${BG_RC}"
  assert_same "2" "$(mail_count)"
  assert_contains "Recovered" "$(cat "${MAIL_FILE}")"
  assert_same "0" "$(status_value fail_streak)"
}

function test_dark_wake_skip_preserves_the_mail_state() {
  write_sendmail 0

  run_cronrun demo-job 'exit 4'
  assert_same "1" "$(mail_count)"
  assert_same "1" "$(status_value fail_streak)"

  write_pmset 'printf "%s\n" "Current System Capabilities are: CPU Network"'
  run_cronrun demo-job 'exit 9'

  assert_same "0" "${RC}"
  assert_empty "$(cat "${ERR_FILE}")"
  assert_same "1" "$(mail_count)"
  assert_same "1" "$(status_value fail_streak)"
  assert_contains "dark wake" "$(cat "${STATE_DIR}/demo-job.log")"
}
