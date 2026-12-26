#!/bin/bash

#################################################################################
# Tests for sase_update_when_idle, the guarded SASE updater behind the Mac's    #
# hourly `sase-update` cron job.                                                #
#                                                                               #
# pmset, ioreg, sase, caffeinate, and date are fakes, and every run gets a fake #
# HOME under `env -i`. Unless a test says otherwise, every condition holds:     #
# it is 03:17, the Mac is on AC power and idle, no agent runs, and the last     #
# attempt succeeded 24 hours ago.                                               #
#################################################################################

SCRIPT="${PWD}/home/bin/executable_sase_update_when_idle"
NOW=1800000000
HOUR=3600

function set_up() {
  TEST_TMP="$(mktemp -d)"
  TEST_HOME="${TEST_TMP}/home"
  FAKE_BIN="${TEST_TMP}/bin"
  FAKE="${TEST_TMP}/fake"
  CALLS="${TEST_TMP}/calls"
  STATE_DIR="${TEST_HOME}/.local/state/sase_update_when_idle"
  STATE="${STATE_DIR}/state"
  mkdir -p "${TEST_HOME}" "${FAKE_BIN}" "${FAKE}"
  : >"${CALLS}"

  write_fake date '[ "$*" = "+%s %H:%M" ] || exit 9; cat "$FAKE/clock"'
  write_fake pmset 'cat "$FAKE/pmset"'
  write_fake ioreg 'cat "$FAKE/ioreg"'
  write_fake caffeinate 'echo "caffeinate $*" >>"$CALLS"; shift; exec "$@"'
  write_fake sase '
    echo "sase $*" >>"$CALLS"
    case "$1 $2" in
    "agent list") name=agents ;;
    "update -j") name=update; cp "$HOME/.local/state/sase_update_when_idle/state" "$FAKE/state_during_update" ;;
    "bob doctor") name=doctor ;;
    *) exit 9 ;;
    esac
    cat "$FAKE/$name"
    exit "$(cat "$FAKE/$name.rc")"'

  set_clock 03:17
  printf "Now drawing from 'AC Power'\n" >"${FAKE}/pmset"
  set_idle $((2 * HOUR))
  set_result agents 0 '[]'
  set_result update 0 "$(update_json)"
  set_result doctor 0 '0 errors, 0 warnings'
  succeeded_ago $((24 * HOUR))
}

function tear_down() {
  rm -rf "${TEST_TMP}"
}

function write_fake() {
  printf '#!/bin/sh\n%s\n' "$2" >"${FAKE_BIN}/$1"
  chmod +x "${FAKE_BIN}/$1"
}

function set_clock() {
  printf '%s %s\n' "${NOW}" "$1" >"${FAKE}/clock"
}

function set_idle() {
  printf '    "HIDIdleTime" = %s\n' "${1}000000000" >"${FAKE}/ioreg"
}

# set_result <agents|update|doctor> <exit code> <stdout>
function set_result() {
  printf '%s\n' "$2" >"${FAKE}/$1.rc"
  printf '%s\n' "$3" >"${FAKE}/$1"
}

# Print the JSON of an update that changed code and restarted everything, after
# applying a jq filter to it.
function update_json() {
  jq -n '{
    schema_version: 4,
    changed: true,
    restart: {status: "restarted", message: "scheduler restarted", reason: null},
    gateway_restart: {status: "restarted", message: "gateway restarted", reason: null},
    log_path: "/logs/update.log",
    dev: {
      deferred: false,
      packages: [{name: "sase", status: "updated", reason: "behind upstream by 2 commit(s)"}],
      plan: {packages: [
        {name: "sase", status: "actionable", behind: 2, fetch_error: null, reason: "behind upstream by 2 commit(s)"},
        {name: "sase-github", status: "skipped", behind: 0, fetch_error: null, reason: "already current"}
      ]}
    }
  }' | jq "${1:-.}"
}

function write_state() {
  mkdir -p "${STATE_DIR}"
  printf 'last_attempt=%s\nlast_success=%s\nfailure=%s\n' "$1" "$2" "$3" >"${STATE}"
}

function succeeded_ago() {
  write_state $((NOW - $1)) $((NOW - $1)) ""
}

# failed_ago <seconds since the failure> <seconds since the last success>
function failed_ago() {
  write_state $((NOW - $1)) $((NOW - $2)) "the build broke"
}

# Sets RC and OUT, and leaves only this run's calls in CALLS.
function run_script() {
  : >"${CALLS}"
  OUT="$(env -i HOME="${TEST_HOME}" PATH="${FAKE_BIN}:/usr/bin:/bin" \
    FAKE="${FAKE}" CALLS="${CALLS}" "${BASH}" "${SCRIPT}" "$@" 2>&1)"
  RC=$?
}

function state_value() {
  sed -n "s/^$1=//p" "${STATE}"
}

function assert_updated() {
  assert_same "0" "${RC}"
  assert_contains "caffeinate -i sase update -j" "$(cat "${CALLS}")"
  assert_same "${NOW}" "$(state_value last_attempt)"
  assert_same "${NOW}" "$(state_value last_success)"
  assert_empty "$(state_value failure)"
}

# assert_skipped <exit code> <reason>: nothing ran, and the state is untouched.
function assert_skipped() {
  assert_same "$1" "${RC}"
  assert_contains "skipped: " "${OUT}"
  assert_contains "$2" "${OUT}"
  assert_not_contains "sase update" "$(cat "${CALLS}")"
}

function assert_failed_attempt() {
  assert_same "1" "${RC}"
  assert_contains "failed: " "${OUT}"
  assert_contains "$1" "${OUT}"
  assert_same "${NOW}" "$(state_value last_attempt)"
  assert_same "$((NOW - 24 * HOUR))" "$(state_value last_success)"
  assert_contains "$1" "$(state_value failure)"
}

#############################
#  Conditions               #
#############################
function test_updates_and_runs_the_doctor_when_every_condition_holds() {
  run_script

  assert_updated
  assert_contains "updated SASE" "${OUT}"
  assert_same "sase agent list -j
caffeinate -i sase update -j
sase update -j
sase bob doctor" "$(cat "${CALLS}")"
}

function test_skips_when_the_last_attempt_is_under_20_hours_old() {
  succeeded_ago $((20 * HOUR - 1))
  run_script
  assert_skipped 0 "the last attempt was 19h 59m ago"
  assert_same "1" "$(printf '%s\n' "${OUT}" | wc -l | tr -d ' ')"
  assert_same "$((NOW - 20 * HOUR + 1))" "$(state_value last_attempt)"

  succeeded_ago $((20 * HOUR))
  run_script
  assert_updated
}

function test_skips_on_battery_and_when_the_power_source_is_unknown() {
  printf "Now drawing from 'Battery Power'\n" >"${FAKE}/pmset"
  run_script
  assert_skipped 0 "not on AC power"

  write_fake pmset 'exit 1'
  run_script
  assert_skipped 0 "not on AC power"
}

function test_skips_while_an_agent_is_in_the_list() {
  set_result agents 0 '[{"name": "a1"}, {"name": "a2"}]'
  run_script
  assert_skipped 0 "2 agent(s) in the agent list"
}

function test_night_window_edges() {
  local clock
  set_idle 0
  for clock in 00:59 06:00 08:30 23:59; do
    set_clock "${clock}"
    run_script
    assert_skipped 0 "${clock} is not between 01:00 and 06:00"
  done
  for clock in 01:00 05:59; do
    succeeded_ago $((24 * HOUR))
    set_clock "${clock}"
    run_script
    assert_updated
  done
}

function test_overdue_window_needs_a_success_over_36_hours_old() {
  set_clock 14:17
  succeeded_ago $((36 * HOUR))
  run_script
  assert_skipped 0 "the last success was 36h 0m ago"

  succeeded_ago $((36 * HOUR + 1))
  run_script
  assert_updated
}

function test_overdue_window_needs_30_idle_minutes() {
  set_clock 14:17
  succeeded_ago $((40 * HOUR))
  set_idle 1799
  run_script
  assert_skipped 0 "idle for 0h 29m (30m needed)"

  : >"${FAKE}/ioreg"
  run_script
  assert_skipped 0 "the idle time is unknown"

  set_idle 1800
  run_script
  assert_updated
}

#############################
#  Results                  #
#############################
function test_already_current_is_a_success() {
  set_result update 0 "$(update_json '
    .changed = false
    | .restart = {status: "skipped_no_change", message: "", reason: "no code changed"}
    | .gateway_restart = .restart
    | .dev.plan.packages |= map(.status = "skipped" | .behind = 0)')"
  run_script
  assert_updated
  assert_contains "SASE is already current" "${OUT}"
}

function test_an_update_without_a_dev_plan_or_gateway_restart_is_a_success() {
  set_result update 0 "$(update_json '.dev = null | del(.gateway_restart)')"
  run_script
  assert_updated
}

function test_restarts_that_were_not_needed_are_a_success() {
  set_result update 0 "$(update_json '
    .restart.status = "skipped_not_running" | .gateway_restart.status = "skipped_not_running"')"
  run_script
  assert_updated
}

function test_a_deferred_update_is_not_an_attempt() {
  set_result update 1 "$(update_json '.dev.deferred = true')"
  run_script

  assert_same "0" "${RC}"
  assert_contains "skipped: the update gave way to a running launch" "${OUT}"
  assert_same "$((NOW - 24 * HOUR))" "$(state_value last_attempt)"
  assert_same "$((NOW - 24 * HOUR))" "$(state_value last_success)"
  assert_not_contains "bob doctor" "$(cat "${CALLS}")"
}

function test_a_deferred_update_after_a_failed_attempt_still_fails() {
  failed_ago $((21 * HOUR)) $((50 * HOUR))
  set_result update 1 "$(update_json '.dev.deferred = true')"
  run_script

  assert_same "1" "${RC}"
  assert_contains "skipped: the update gave way" "${OUT}"
  assert_same "$((NOW - 21 * HOUR))" "$(state_value last_attempt)"
  assert_same "the build broke" "$(state_value failure)"
}

function test_a_deferred_first_update_leaves_a_valid_state() {
  rm -rf "${STATE_DIR}"
  set_result update 1 "$(update_json '.dev.deferred = true')"
  run_script
  assert_same "0" "${RC}"

  set_result update 0 "$(update_json)"
  run_script
  assert_updated
  assert_not_contains "damaged" "${OUT}"
}

function test_a_failed_update_is_a_failed_attempt() {
  set_result update 1 "$(update_json '
    .dev.packages = [{name: "sase", status: "failed", reason: "uv exited 2"}]')"
  run_script
  assert_failed_attempt "sase update exited 1: uv exited 2; full log: /logs/update.log"
  assert_not_contains "bob doctor" "$(cat "${CALLS}")"
}

function test_a_failure_before_the_plan_reports_its_error() {
  set_result update 1 '{"schema_version": 4, "error": "not a uv tool install", "log_path": null}'
  run_script
  assert_failed_attempt "not a uv tool install"
}

function test_unreadable_update_output_is_a_failed_attempt() {
  set_result update 0 'Traceback'
  run_script
  assert_failed_attempt "could not read the result of sase update"

  succeeded_ago $((24 * HOUR))
  set_result update 0 ''
  run_script
  assert_failed_attempt "could not read the result of sase update"
}

function test_a_restart_that_is_not_confirmed_is_a_failed_attempt() {
  local key status filter
  for key in restart gateway_restart; do
    for status in unconfirmed failed skipped_core_bindings; do
      succeeded_ago $((24 * HOUR))
      # In a variable: bash 3.2 brace-expands it inside the nested quotes.
      filter=".${key} = {status: \"${status}\", message: \"no answer\"}"
      set_result update 0 "$(update_json "${filter}")"
      run_script
      assert_failed_attempt "restart is ${status}: no answer"
    done
  done
  assert_contains "the gateway restart" "${OUT}"
}

function test_a_checkout_that_was_held_back_is_a_failed_attempt() {
  set_result update 0 "$(update_json '
    .dev.plan.packages[1] += {behind: 3, reason: "checkout has local changes"}')"
  run_script
  assert_failed_attempt "sase-github is not up to date: checkout has local changes"

  succeeded_ago $((24 * HOUR))
  set_result update 0 "$(update_json '
    .dev.plan.packages[1] += {fetch_error: "offline", reason: "fetch failed"}')"
  run_script
  assert_failed_attempt "sase-github is not up to date: fetch failed"
}

function test_local_changes_in_a_current_checkout_are_fine() {
  set_result update 0 "$(update_json '
    .dev.plan.packages[1].reason = "checkout has local changes"')"
  run_script
  assert_updated
}

function test_a_doctor_error_is_a_failed_attempt() {
  set_result doctor 1 'vault is missing'
  run_script
  assert_failed_attempt "sase bob doctor reports an error"
  assert_contains "vault is missing" "${OUT}"
}

function test_an_unreadable_agent_list_is_a_failed_attempt() {
  local output
  for output in '' 'Traceback' '{"agents": []}'; do
    succeeded_ago $((24 * HOUR))
    set_result agents 0 "${output}"
    run_script
    assert_failed_attempt "could not read the agent list"
  done

  succeeded_ago $((24 * HOUR))
  set_result agents 1 '[]'
  run_script
  assert_failed_attempt "could not read the agent list"
  assert_not_contains "sase update" "$(cat "${CALLS}")"
}

function test_a_skip_after_a_failed_attempt_exits_1_again() {
  failed_ago $((2 * HOUR)) $((30 * HOUR))
  run_script
  assert_skipped 1 "the last attempt was 2h 0m ago"
  assert_contains "the last attempt, 2h 0m ago, failed: the build broke" "${OUT}"
}

function test_a_success_after_a_failed_attempt_clears_the_failure() {
  failed_ago $((21 * HOUR)) $((50 * HOUR))
  run_script
  assert_updated

  run_script
  assert_skipped 0 "the last attempt was 0h 0m ago"
}

function test_an_update_that_is_killed_counts_as_a_failed_attempt() {
  run_script

  assert_same "last_attempt=${NOW}
last_success=$((NOW - 24 * HOUR))
failure=the update did not finish" "$(cat "${FAKE}/state_during_update")"
}

#############################
#  State file               #
#############################
function test_a_missing_state_file_counts_as_never_updated() {
  rm -rf "${STATE_DIR}"
  set_clock 14:17
  set_idle 0
  run_script
  assert_skipped 0 "no success on record"
  assert_directory_not_exists "${STATE_DIR}"

  set_idle 1800
  run_script
  assert_updated
}

function test_a_damaged_state_file_is_replaced() {
  local content
  for content in '' 'garbage' $'last_attempt=soon\nlast_success=08x' \
    "last_attempt=$((NOW + HOUR))" 'last_attempt=99999999999999999999' 'last_attempt=0123'; do
    printf '%s' "${content}" >"${STATE}"
    run_script
    assert_contains "damaged state file" "${OUT}"
    assert_updated
  done
}

function test_does_not_update_when_the_state_cannot_be_written() {
  rm -rf "${STATE_DIR}"
  : >"${STATE_DIR}"
  run_script
  assert_same "1" "${RC}"
  assert_contains "so SASE was not updated" "${OUT}"
  assert_not_contains "sase update" "$(cat "${CALLS}")"
}

#############################
#  Command line             #
#############################
function test_dry_run_prints_each_condition_and_changes_nothing() {
  local before
  before="$(cat "${STATE}")"
  run_script --dry-run

  assert_same "0" "${RC}"
  assert_contains "yes  last_attempt" "${OUT}"
  assert_contains "yes  power" "${OUT}"
  assert_contains "yes  time" "${OUT}"
  assert_contains "yes  agents" "${OUT}"
  assert_contains "decision: update now" "${OUT}"
  assert_same "sase agent list -j" "$(cat "${CALLS}")"
  assert_same "${before}" "$(cat "${STATE}")"

  rm -rf "${STATE_DIR}"
  run_script -n
  assert_same "0" "${RC}"
  assert_directory_not_exists "${STATE_DIR}"
}

function test_dry_run_reports_every_blocker_and_exits_0() {
  failed_ago $((2 * HOUR)) $((30 * HOUR))
  printf "Now drawing from 'Battery Power'\n" >"${FAKE}/pmset"
  set_result agents 1 ''
  run_script --dry-run

  assert_same "0" "${RC}"
  assert_contains "no   last_attempt" "${OUT}"
  assert_contains "no   power" "${OUT}"
  assert_contains "no   agents" "${OUT}"
  assert_contains "decision: skip, because the last attempt was 2h 0m ago" "${OUT}"
  assert_contains "this skip would exit 1: the build broke" "${OUT}"
}

function test_dry_run_reports_an_unreadable_agent_list() {
  set_result agents 1 ''
  run_script --dry-run
  assert_same "0" "${RC}"
  assert_contains "decision: record a failed attempt, because it could not read the agent list" "${OUT}"
  assert_same "$((NOW - 24 * HOUR))" "$(state_value last_attempt)"
}

function test_help_and_unknown_arguments() {
  run_script --help
  assert_same "0" "${RC}"
  assert_contains "usage: sase_update_when_idle" "${OUT}"

  run_script --bogus
  assert_same "2" "${RC}"
  assert_contains "unrecognized argument: --bogus" "${OUT}"
  assert_empty "$(cat "${CALLS}")"
}
