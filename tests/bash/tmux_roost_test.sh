#!/bin/bash

#################################################################################
# Regression tests for the `tmux_roost` tmux status-line helper.                #
#                                                                               #
# tmux's status-right runs this every `status-interval` (10s on macOS, 2s on    #
# Linux), so it must never error or hang: a missing, unreadable, or malformed   #
# status file must print nothing and exit 0 rather than breaking the status     #
# line.                                                                         #
#                                                                               #
# The status file is a temp file passed through ROOST_STATUS_FILE, and `date`  #
# is stubbed on a hermetic PATH to return TEST_NOW, so the suite never depends #
# on a live roost session or the wall clock. The pure formatter is also tested #
# directly.                                                                     #
#################################################################################

SCRIPT="${PWD}/home/bin/executable_tmux_roost"

BIRD=$'\xf3\xb1\x97\x86'

function set_up() {
  TEST_TMP="$(mktemp -d)"
  FAKE_BIN="${TEST_TMP}/bin"
  BASH_BIN="$(command -v bash)"
  CALL_LOG="${TEST_TMP}/calls.log"
  STATUS_FILE="${TEST_TMP}/status"

  export CALL_LOG
  export TEST_NOW=1795990000
  export DATE_FAIL=0

  mkdir -p "${FAKE_BIN}"

  cat > "${FAKE_BIN}/date" <<'EOF'
#!/bin/bash
printf 'date %s\n' "$*" >> "${CALL_LOG}"
if [[ "${DATE_FAIL:-0}" == 1 ]]; then
  exit 1
fi
printf '%s\n' "${TEST_NOW}"
EOF
  chmod +x "${FAKE_BIN}/date"
}

function tear_down() {
  rm -rf "${TEST_TMP}"
}

function calls() {
  if [[ -f "${CALL_LOG}" ]]; then
    cat "${CALL_LOG}"
  fi
}

function call_count() {
  local name="$1"

  if [[ -f "${CALL_LOG}" ]]; then
    grep -F -x -c "${name}" "${CALL_LOG}" || true
  else
    printf '0'
  fi
}

# Write one status line (LF-terminated, like roostd) to the temp status file.
function write_status() {
  printf '%s\n' "$1" > "${STATUS_FILE}"
}

# Write an `on` line whose end time is `seconds_left` after TEST_NOW. The
# `remaining_s` field is the optional third argument and defaults to the
# same value, so tests can make it disagree with the end time on purpose.
function write_session() {
  local seconds_left="$1" kind="$2" remaining_s="${3:-$1}"

  write_status "on ${remaining_s} $((TEST_NOW + seconds_left)) ${kind}"
}

# Run the real script end to end. Only the `date` stub is on PATH, so any
# other external command the script tried to fork would fail loudly.
function run_tmux_roost() {
  ROOST_STATUS_FILE="${STATUS_FILE}" PATH="${FAKE_BIN}" "${BASH_BIN}" "${SCRIPT}" "$@"
}

# Same, with the system PATH after the stub, for `--help` and argument
# errors, which print the legend through `cat` and `basename`.
function run_tmux_roost_system_path() {
  ROOST_STATUS_FILE="${STATUS_FILE}" PATH="${FAKE_BIN}:${PATH}" "${BASH_BIN}" "${SCRIPT}" "$@"
}

function render_segment_of() {
  "${BASH_BIN}" -c 'source "$1"; render_segment "$2" "$3"' bash "${SCRIPT}" "$1" "$2"
}

function dim_segment() {
  printf ' #[fg=#828bb8]%s #[default]%s#[default]' "${BIRD}" "$1"
}

function amber_segment() {
  printf ' #[fg=#ffc777]%s %s#[default]' "${BIRD}" "$1"
}

function pill_segment() {
  printf ' #[fg=white,bg=red,bold] %s %s #[default]' "${BIRD}" "$1"
}

# Assert that a run printed nothing, exited 0, wrote nothing to stderr, and
# forked nothing (no `date`).
function assert_quiet_empty_run() {
  local stderr_file="${TEST_TMP}/stderr" output exit_code
  output="$(run_tmux_roost 2> "${stderr_file}")"
  exit_code=$?

  assert_empty "${output}"
  assert_equals "0" "${exit_code}"
  assert_empty "$(cat "${stderr_file}")"
  assert_empty "$(calls)"
}

################################################################################
# Nothing to show: missing, unreadable, off, malformed
################################################################################

function test_missing_status_file_prints_nothing_and_forks_nothing() {
  assert_quiet_empty_run
}

function test_unreadable_status_file_prints_nothing_quietly() {
  mkdir -p "${STATUS_FILE}"

  assert_quiet_empty_run
}

function test_off_prints_nothing_and_forks_nothing() {
  write_status 'off'

  assert_quiet_empty_run
}

function test_malformed_lines_print_nothing_and_fork_nothing() {
  local line
  local malformed=(
    ''
    'on'
    'on 6120'
    "on 6120 $((TEST_NOW + 6120))"
    "on 6120 $((TEST_NOW + 6120)) weird"
    "on 6120 $((TEST_NOW + 6120)) normal extra"
    "on -5 $((TEST_NOW + 6120)) normal"
    "on 6120 nope normal"
    "on 1234567890123 $((TEST_NOW + 6120)) normal"
    "ON 6120 $((TEST_NOW + 6120)) normal"
    " on 6120 $((TEST_NOW + 6120)) normal"
    'off now'
    'garbage'
  )

  for line in "${malformed[@]}"; do
    write_status "${line}"
    assert_quiet_empty_run
  done
}

################################################################################
# Sessions: dim, amber, pill
################################################################################

function test_normal_session_renders_dim_bird_and_hours_minutes() {
  write_session 6120 normal

  assert_equals "$(dim_segment 1:42)" "$(run_tmux_roost)"
}

function test_under_an_hour_renders_zero_hours() {
  write_session 2520 normal

  assert_equals "$(dim_segment 0:42)" "$(run_tmux_roost)"
}

function test_minutes_round_down_like_roost_countdown() {
  write_session 6179 normal

  assert_equals "$(dim_segment 1:42)" "$(run_tmux_roost)"
}

function test_ten_minutes_or_less_left_renders_amber() {
  write_session 600 normal
  assert_equals "$(amber_segment 0:10)" "$(run_tmux_roost)"

  write_session 601 normal
  assert_equals "$(dim_segment 0:10)" "$(run_tmux_roost)"

  write_session 59 normal
  assert_equals "$(amber_segment 0:00)" "$(run_tmux_roost)"
}

function test_ending_field_renders_amber_even_with_time_left() {
  write_session 6120 ending

  assert_equals "$(amber_segment 1:42)" "$(run_tmux_roost)"
}

function test_problem_field_renders_red_pill() {
  write_session 6120 problem
  assert_equals "$(pill_segment 1:42)" "$(run_tmux_roost)"

  write_session 300 problem
  assert_equals "$(pill_segment 0:05)" "$(run_tmux_roost)"
}

function test_past_end_time_clamps_at_zero() {
  write_session -90 normal 30

  assert_equals "$(amber_segment 0:00)" "$(run_tmux_roost)"
}

function test_time_left_comes_from_end_time_not_stale_remaining() {
  write_session 6120 normal 9999

  assert_equals "$(dim_segment 1:42)" "$(run_tmux_roost)"
}

function test_failing_clock_falls_back_to_remaining_seconds() {
  DATE_FAIL=1
  write_session 9999 normal 2520

  local stderr_file="${TEST_TMP}/stderr"
  assert_equals "$(dim_segment 0:42)" "$(run_tmux_roost 2> "${stderr_file}")"
  assert_empty "$(cat "${stderr_file}")"
}

function test_missing_clock_falls_back_to_remaining_seconds_quietly() {
  rm -f "${FAKE_BIN}/date"
  write_session 9999 normal 2520

  local stderr_file="${TEST_TMP}/stderr" output exit_code
  output="$(run_tmux_roost 2> "${stderr_file}")"
  exit_code=$?

  assert_equals "$(dim_segment 0:42)" "${output}"
  assert_equals "0" "${exit_code}"
  assert_empty "$(cat "${stderr_file}")"
}

function test_leading_zeros_parse_as_decimal() {
  DATE_FAIL=1
  write_status "on 0599 $((TEST_NOW + 599)) normal"

  assert_equals "$(amber_segment 0:09)" "$(run_tmux_roost 2>&1)"
}

function test_status_without_trailing_newline_still_parses() {
  printf 'on 6120 %s normal' "$((TEST_NOW + 6120))" > "${STATUS_FILE}"

  assert_equals "$(dim_segment 1:42)" "$(run_tmux_roost)"
}

function test_session_forks_date_exactly_once() {
  write_session 6120 normal

  run_tmux_roost > /dev/null
  assert_equals "1" "$(call_count 'date +%s')"
  assert_equals "date +%s" "$(calls)"
}

function test_output_never_ends_with_a_newline() {
  write_session 6120 normal

  local expected_bytes
  expected_bytes="$(dim_segment 1:42 | wc -c | tr -d ' ')"
  assert_equals "${expected_bytes}" "$(run_tmux_roost | wc -c | tr -d ' ')"

  write_status 'off'
  assert_equals "0" "$(run_tmux_roost | wc -c | tr -d ' ')"
}

################################################################################
# Pure formatter and glyph bytes
################################################################################

function test_render_segment_bad_inputs_print_nothing() {
  assert_empty "$(render_segment_of '' '')"
  assert_empty "$(render_segment_of normal '')"
  assert_empty "$(render_segment_of '' 6120)"
  assert_empty "$(render_segment_of bogus 6120)"
  assert_empty "$(render_segment_of normal -5)"
  assert_empty "$(render_segment_of normal 1.5)"
}

function test_render_segment_formats_long_sessions() {
  assert_equals "$(dim_segment 8:00)" "$(render_segment_of normal 28800)"
  assert_equals "$(dim_segment 12:05)" "$(render_segment_of normal 43500)"
}

function test_bird_bytes_match_nf_md_bird_code_point() {
  local bird
  bird="$("${BASH_BIN}" -c 'source "$1"; printf "%s" "${BIRD}"' bash "${SCRIPT}")"

  assert_equals "f3 b1 97 86" "$(printf '%s' "${bird}" | od -An -tx1 | tr -s ' ' | sed -e 's/^ //')"
}

################################################################################
# Arguments
################################################################################

function test_help_flag_prints_legend_exits_zero_and_forks_nothing() {
  write_session 6120 normal

  local output
  output="$(run_tmux_roost_system_path --help)"
  local exit_code=$?

  assert_contains "usage:" "${output}"
  assert_contains "normal" "${output}"
  assert_contains "ending soon" "${output}"
  assert_contains "problem" "${output}"
  assert_contains "ROOST_STATUS_FILE" "${output}"
  assert_equals "0" "${exit_code}"
  assert_empty "$(calls)"
}

function test_unrecognized_argument_is_rejected_before_reading() {
  write_session 6120 normal

  local output
  output="$(run_tmux_roost_system_path --bogus 2>&1)"
  local exit_code=$?

  assert_equals "2" "${exit_code}"
  assert_contains "unrecognized argument" "${output}"
  assert_empty "$(calls)"
}

################################################################################
# Static Bash 3.2 guard
################################################################################

function test_source_avoids_bash32_forbidden_constructs() {
  local filtered="${TEST_TMP}/roost_code_only.sh"
  grep -v '^[[:space:]]*#' "${SCRIPT}" > "${filtered}"

  local code
  code="$(cat "${filtered}")"

  assert_not_contains "\$'\\u" "${code}"
  assert_not_contains "\$'\\U" "${code}"
  assert_not_contains "declare -A" "${code}"
  assert_not_contains "typeset -A" "${code}"
  assert_not_contains "mapfile" "${code}"
  assert_not_contains "readarray" "${code}"
  assert_not_contains ",,}" "${code}"
  assert_not_contains "^^}" "${code}"
  assert_not_contains "local -n" "${code}"
  assert_not_contains "EPOCHSECONDS" "${code}"
  assert_not_contains "%(" "${code}"
  assert_not_contains ";&" "${code}"

  assert_equals "0" "$(grep -c -E '\[-[$0-9]' "${filtered}" || true)"
}
