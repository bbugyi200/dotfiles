#!/bin/bash

#################################################################################
# Tests for private staging and fail-closed annotated screenshot publication.    #
#################################################################################

SCRIPT="${PWD}/home/bin/executable_macscrot"

function set_up() {
  TEST_TMP="$(mktemp -d)"
  FAKE_BIN="${TEST_TMP}/bin"
  TEST_HOME="${TEST_TMP}/home"
  REMOTE_ROOT="${TEST_TMP}/remote"
  EVENT_LOG="${TEST_TMP}/events.log"
  STDOUT_FILE="${TEST_TMP}/stdout.log"
  STDERR_FILE="${TEST_TMP}/stderr.log"
  FAIL_HOST=""
  CANCEL_CAPTURE="0"
  RENDER_FAIL="0"
  TEST_MARKS="2"
  TEST_REDACTIONS="1"
  RUN_RC=0

  mkdir -p "${FAKE_BIN}" "${TEST_HOME}" "${REMOTE_ROOT}"
  : >"${EVENT_LOG}"
  export TEST_TMP EVENT_LOG REMOTE_ROOT

  write_screencapture_stub
  write_ssh_stub
  write_scp_stub
  write_pbcopy_stub
  write_osascript_stub
  write_renderer_stub
  write_jq_stub
}

function tear_down() {
  rm -rf "${TEST_TMP}"
}

function write_screencapture_stub() {
  cat >"${FAKE_BIN}/screencapture" <<'EOF'
#!/bin/bash
printf 'screencapture|%s\n' "$*" >>"${EVENT_LOG}"
out="${!#}"
if [[ "${CANCEL_CAPTURE:-0}" == "1" ]]; then
  : >"${out}"
  exit 0
fi
printf 'captured-png\n' >"${out}"
exit 0
EOF
  chmod +x "${FAKE_BIN}/screencapture"
}

function write_ssh_stub() {
  cat >"${FAKE_BIN}/ssh" <<'EOF'
#!/bin/bash
host=""
while (($# > 0)); do
  case "$1" in
  -o)
    shift 2
    ;;
  -*)
    shift
    ;;
  *)
    host="$1"
    shift
    break
    ;;
  esac
done
command="$1"
printf 'ssh|%s|%s\n' "${host}" "${command}" >>"${EVENT_LOG}"
if [[ "${FAIL_HOST:-}" == "${host}" || "${FAIL_HOST:-}" == "both" ]]; then
  exit 1
fi
mkdir -p "${REMOTE_ROOT}/${host}/tmp/screenshots"
if [[ "${command}" == mv\ -f\ * ]]; then
  from="$(printf '%s\n' "${command}" | sed -E 's/^mv -f ~\/([^ ]+) ~\/([^ ]+)$/\1/')"
  to="$(printf '%s\n' "${command}" | sed -E 's/^mv -f ~\/([^ ]+) ~\/([^ ]+)$/\2/')"
  mv "${REMOTE_ROOT}/${host}/${from}" "${REMOTE_ROOT}/${host}/${to}"
fi
exit 0
EOF
  chmod +x "${FAKE_BIN}/ssh"
}

function write_scp_stub() {
  cat >"${FAKE_BIN}/scp" <<'EOF'
#!/bin/bash
source_path=""
destination=""
while (($# > 0)); do
  case "$1" in
  -o)
    shift 2
    ;;
  -*)
    shift
    ;;
  *)
    if [[ -z "${source_path}" ]]; then
      source_path="$1"
    else
      destination="$1"
    fi
    shift
    ;;
  esac
done
host="${destination%%:*}"
remote_path="${destination#*:}"
remote_path="${remote_path#\~/}"
printf 'scp|%s|%s\n' "${host}" "${destination}" >>"${EVENT_LOG}"
if [[ "${FAIL_HOST:-}" == "${host}" || "${FAIL_HOST:-}" == "both" ]]; then
  exit 1
fi
mkdir -p "${REMOTE_ROOT}/${host}/$(dirname "${remote_path}")"
cp "${source_path}" "${REMOTE_ROOT}/${host}/${remote_path}"
exit 0
EOF
  chmod +x "${FAKE_BIN}/scp"
}

function write_pbcopy_stub() {
  cat >"${FAKE_BIN}/pbcopy" <<'EOF'
#!/bin/bash
cat >"${TEST_TMP}/clipboard.txt"
EOF
  chmod +x "${FAKE_BIN}/pbcopy"
}

function write_osascript_stub() {
  cat >"${FAKE_BIN}/osascript" <<'EOF'
#!/bin/bash
printf '%s\n' "$@" >"${TEST_TMP}/osascript.args"
EOF
  chmod +x "${FAKE_BIN}/osascript"
}

function write_renderer_stub() {
  cat >"${FAKE_BIN}/renderer" <<'EOF'
#!/bin/bash
printf 'renderer|%s|%s|%s\n' "$1" "$2" "$3" >>"${EVENT_LOG}"
if [[ "${RENDER_FAIL:-0}" == "1" ]]; then
  echo 'stub renderer failed' >&2
  exit 7
fi
printf 'rendered-png\n' >"$3"
EOF
  chmod +x "${FAKE_BIN}/renderer"
}

function write_jq_stub() {
  cat >"${FAKE_BIN}/jq" <<'EOF'
#!/bin/bash
printf 'jq|%s|%s\n' "$2" "$3" >>"${EVENT_LOG}"
case "$2" in
  *.marks*)
    printf '%s\n' "${TEST_MARKS}"
    ;;
  *.redactions*)
    printf '%s\n' "${TEST_REDACTIONS}"
    ;;
  *)
    exit 1
    ;;
esac
EOF
  chmod +x "${FAKE_BIN}/jq"
}

function run_macscrot() {
  if PATH="${FAKE_BIN}:${PATH}" \
    HOME="${TEST_HOME}" \
    SCREENCAPTURE_BIN="${FAKE_BIN}/screencapture" \
    MACSCROT_RENDER_BIN="${FAKE_BIN}/renderer" \
    JQ_BIN="${FAKE_BIN}/jq" \
    TEST_TMP="${TEST_TMP}" \
    EVENT_LOG="${EVENT_LOG}" \
    REMOTE_ROOT="${REMOTE_ROOT}" \
    FAIL_HOST="${FAIL_HOST}" \
    CANCEL_CAPTURE="${CANCEL_CAPTURE}" \
    RENDER_FAIL="${RENDER_FAIL}" \
    TEST_MARKS="${TEST_MARKS}" \
    TEST_REDACTIONS="${TEST_REDACTIONS}" \
    bash "${SCRIPT}" "$@" >"${STDOUT_FILE}" 2>"${STDERR_FILE}"; then
    RUN_RC=0
  else
    RUN_RC=$?
  fi
}

function make_staged_capture() {
  mkdir -p "${TEST_HOME}/tmp/screenshots/.staging"
  printf 'captured-png\n' >"${TEST_HOME}/tmp/screenshots/.staging/captured.png"
  STAGED_PATH="${TEST_HOME}/tmp/screenshots/.staging/captured.png"
}

function test_stage_is_private_sweeps_old_files_and_makes_no_network_calls() {
  mkdir -p "${TEST_HOME}/tmp/screenshots/.staging"
  printf 'old\n' >"${TEST_HOME}/tmp/screenshots/.staging/old.png"
  touch -d '2 days ago' "${TEST_HOME}/tmp/screenshots/.staging/old.png"
  printf 'fresh\n' >"${TEST_HOME}/tmp/screenshots/.staging/fresh.png"

  run_macscrot --stage 10,20,30,40

  assert_equals "0" "${RUN_RC}"
  assert_contains "staged=${TEST_HOME}/tmp/screenshots/.staging/" "$(cat "${STDOUT_FILE}")"
  assert_contains "screencapture|-R 10,20,30,40 -t png" "$(cat "${EVENT_LOG}")"
  assert_file_not_exists "${TEST_HOME}/tmp/screenshots/.staging/old.png"
  assert_file_exists "${TEST_HOME}/tmp/screenshots/.staging/fresh.png"
  assert_equals "700" "$(stat -c '%a' "${TEST_HOME}/tmp/screenshots/.staging")"
  assert_not_contains "ssh|" "$(cat "${EVENT_LOG}")"
  assert_not_contains "scp|" "$(cat "${EVENT_LOG}")"
  assert_file_not_exists "${TEST_TMP}/clipboard.txt"
  assert_file_not_exists "${TEST_TMP}/osascript.args"
}

function test_stage_empty_capture_fails_and_removes_stub() {
  CANCEL_CAPTURE=1
  run_macscrot --stage 1,2,3,4

  assert_equals "1" "${RUN_RC}"
  assert_contains "capture cancelled or empty" "$(cat "${STDERR_FILE}")"
  assert_equals "0" "$(find "${TEST_HOME}/tmp/screenshots/.staging" -type f | wc -l | tr -d ' ')"
  assert_empty "$(cat "${STDOUT_FILE}")"
  assert_not_contains "ssh|" "$(cat "${EVENT_LOG}")"
}

function test_ship_without_marks_uses_ship_time_name_and_atomically_uploads_bytes() {
  make_staged_capture
  run_macscrot --ship "${STAGED_PATH}" --no-clipboard --no-notify

  assert_equals "0" "${RUN_RC}"
  assert_contains "local:  ${TEST_HOME}/tmp/screenshots/" "$(cat "${STDOUT_FILE}")"
  local published_path
  published_path="$(sed -n 's/^local:  //p' "${STDOUT_FILE}")"
  assert_matches '[/][0-9]{8}_[0-9]{6}[.]png$' "${published_path}"
  assert_file_exists "${published_path}"
  assert_equals "captured-png" "$(cat "${published_path}")"
  assert_file_exists "${REMOTE_ROOT}/apollo/tmp/screenshots/${published_path##*/}"
  assert_file_exists "${REMOTE_ROOT}/athena/tmp/screenshots/${published_path##*/}"
  assert_contains "scp|apollo|apollo:~/tmp/screenshots/.${published_path##*/}.part" "$(cat "${EVENT_LOG}")"
  assert_contains "mv -f ~/tmp/screenshots/.${published_path##*/}.part ~/tmp/screenshots/${published_path##*/}" "$(cat "${EVENT_LOG}")"
  assert_file_not_exists "${REMOTE_ROOT}/apollo/tmp/screenshots/.${published_path##*/}.part"
  assert_file_not_exists "${REMOTE_ROOT}/athena/tmp/screenshots/.${published_path##*/}.part"
  assert_file_not_exists "${STAGED_PATH}"
  assert_file_not_exists "${TEST_TMP}/clipboard.txt"
  assert_file_not_exists "${TEST_TMP}/osascript.args"
}

function test_preexisting_ship_name_uses_next_free_suffix() {
  make_staged_capture
  printf 'occupied\n' >"${TEST_HOME}/tmp/screenshots/20260102_030405_case.png"
  run_macscrot --ship "${STAGED_PATH}" --name 20260102_030405_case --no-clipboard --no-notify

  assert_equals "0" "${RUN_RC}"
  assert_file_exists "${TEST_HOME}/tmp/screenshots/20260102_030405_case_2.png"
  assert_equals "occupied" "$(cat "${TEST_HOME}/tmp/screenshots/20260102_030405_case.png")"
  assert_contains "local:  ${TEST_HOME}/tmp/screenshots/20260102_030405_case_2.png" "$(cat "${STDOUT_FILE}")"
}

function test_invalid_name_is_usage_error() {
  make_staged_capture
  run_macscrot --ship "${STAGED_PATH}" --name invalid

  assert_equals "2" "${RUN_RC}"
  assert_contains "usage: macscrot" "$(cat "${STDERR_FILE}")"
  assert_file_exists "${STAGED_PATH}"

  run_macscrot --ship "${STAGED_PATH}" --name ""
  assert_equals "2" "${RUN_RC}"
  assert_file_exists "${STAGED_PATH}"
  assert_not_contains "ssh|" "$(cat "${EVENT_LOG}")"
}

function test_marks_render_with_exact_argv_and_adds_counts_to_notification() {
  make_staged_capture
  SPEC_PATH="${TEST_HOME}/tmp/screenshots/.staging/captured.marks.json"
  printf '{"counts":{"marks":2,"redactions":1}}\n' >"${SPEC_PATH}"
  run_macscrot --ship "${STAGED_PATH}" --marks "${SPEC_PATH}" --name 20260102_030405_annotated

  assert_equals "0" "${RUN_RC}"
  assert_contains "renderer|${STAGED_PATH}|${SPEC_PATH}|${TEST_HOME}/tmp/screenshots/.staging/captured.render.png" "$(cat "${EVENT_LOG}")"
  assert_equals "rendered-png" "$(cat "${TEST_HOME}/tmp/screenshots/20260102_030405_annotated.png")"
  assert_contains "· 2 marks · 1 redaction" "$(cat "${TEST_TMP}/osascript.args")"
  assert_file_exists "${TEST_TMP}/clipboard.txt"
  assert_file_not_exists "${STAGED_PATH}"
  assert_file_not_exists "${SPEC_PATH}"
  assert_file_not_exists "${TEST_HOME}/tmp/screenshots/.staging/captured.render.png"
}

function test_zero_redactions_still_allows_marked_ship() {
  make_staged_capture
  SPEC_PATH="${TEST_HOME}/tmp/screenshots/.staging/captured.marks.json"
  printf '{"counts":{"marks":1,"redactions":0}}\n' >"${SPEC_PATH}"
  TEST_MARKS="1"
  TEST_REDACTIONS="0"
  run_macscrot --ship "${STAGED_PATH}" --marks "${SPEC_PATH}" --name 20260102_030405_marked --no-clipboard

  assert_equals "0" "${RUN_RC}"
  assert_contains "· 1 mark" "$(cat "${TEST_TMP}/osascript.args")"
  assert_not_contains "redaction" "$(cat "${TEST_TMP}/osascript.args")"
}

function test_render_failure_is_closed_and_keeps_inputs() {
  make_staged_capture
  SPEC_PATH="${TEST_HOME}/tmp/screenshots/.staging/captured.marks.json"
  printf '{"counts":{"marks":1,"redactions":0}}\n' >"${SPEC_PATH}"
  RENDER_FAIL=1
  run_macscrot --ship "${STAGED_PATH}" --marks "${SPEC_PATH}" --name 20260102_030405_failed

  assert_equals "3" "${RUN_RC}"
  assert_contains "annotation render failed; nothing uploaded; kept ${STAGED_PATH}" "$(cat "${STDERR_FILE}")"
  assert_file_exists "${STAGED_PATH}"
  assert_file_exists "${SPEC_PATH}"
  assert_not_contains "ssh|" "$(cat "${EVENT_LOG}")"
  assert_not_contains "scp|" "$(cat "${EVENT_LOG}")"
  assert_file_not_exists "${TEST_TMP}/clipboard.txt"
  assert_file_not_exists "${TEST_TMP}/osascript.args"
  assert_file_not_exists "${TEST_HOME}/tmp/screenshots/20260102_030405_failed.png"
}

function test_one_host_failure_keeps_local_publish_and_reports_warning() {
  make_staged_capture
  FAIL_HOST=apollo
  run_macscrot --ship "${STAGED_PATH}" --name 20260102_030405_partial --no-clipboard --no-notify

  assert_equals "0" "${RUN_RC}"
  assert_file_exists "${TEST_HOME}/tmp/screenshots/20260102_030405_partial.png"
  assert_file_exists "${REMOTE_ROOT}/athena/tmp/screenshots/20260102_030405_partial.png"
  assert_file_not_exists "${REMOTE_ROOT}/apollo/tmp/screenshots/20260102_030405_partial.png"
  assert_contains "upload to apollo failed" "$(cat "${STDERR_FILE}")"
}

function test_both_host_failures_keep_local_publish_and_return_one() {
  make_staged_capture
  FAIL_HOST=both
  run_macscrot --ship "${STAGED_PATH}" --name 20260102_030405_local --no-clipboard --no-notify

  assert_equals "1" "${RUN_RC}"
  assert_file_exists "${TEST_HOME}/tmp/screenshots/20260102_030405_local.png"
  assert_contains "upload failed on apollo and athena" "$(cat "${STDERR_FILE}")"
  assert_file_not_exists "${STAGED_PATH}"
}

function test_outside_and_missing_staged_paths_return_four() {
  make_staged_capture
  run_macscrot --ship "${TEST_HOME}/outside.png" --no-clipboard --no-notify
  assert_equals "4" "${RUN_RC}"

  run_macscrot --ship "${TEST_HOME}/tmp/screenshots/.staging/missing.png" --no-clipboard --no-notify
  assert_equals "4" "${RUN_RC}"
  assert_file_exists "${STAGED_PATH}"
  assert_not_contains "ssh|" "$(cat "${EVENT_LOG}")"
}

