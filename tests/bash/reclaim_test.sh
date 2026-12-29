#!/bin/bash

#################################################################################
# Tests that the reclaim launcher finds its package and never writes on its own. #
#################################################################################

REPO_ROOT="${PWD}"

function set_up() {
  TEST_TMP="$(mktemp -d)"
  TEST_HOME="${TEST_TMP}/home"
  mkdir -p "${TEST_HOME}/bin" "${TEST_HOME}/lib"
  # Laid out the way chezmoi installs it.
  cp "${REPO_ROOT}/home/bin/executable_reclaim" "${TEST_HOME}/bin/reclaim"
  cp -R "${REPO_ROOT}/home/lib/reclaim" "${TEST_HOME}/lib/reclaim"
  find "${TEST_HOME}/lib" -name __pycache__ -type d -prune -exec rm -rf {} +
  chmod +x "${TEST_HOME}/bin/reclaim"
}

function tear_down() {
  rm -rf "${TEST_TMP}"
}

function run_reclaim() {
  HOME="${TEST_HOME}" "${TEST_HOME}/bin/reclaim" "$@" </dev/null 2>&1
}

function test_reclaim_help_works_from_any_directory() {
  local output
  output="$(cd / && run_reclaim --help)"

  assert_successful_code
  assert_contains "Free disk space safely" "${output}"
  assert_contains "bob-test-vaults" "${output}"
}

function test_reclaim_works_through_a_symlink() {
  ln -s "${TEST_HOME}/bin/reclaim" "${TEST_TMP}/link"
  local output
  output="$(HOME="${TEST_HOME}" "${TEST_TMP}/link" --version)"

  assert_successful_code
  assert_matches "^reclaim [0-9]" "${output}"
}

function test_reclaim_ignores_modules_planted_beside_it() {
  echo 'raise SystemExit("planted")' >"${TEST_HOME}/bin/json.py"
  echo 'raise SystemExit("planted")' >"${TEST_TMP}/json.py"
  local output
  output="$(cd "${TEST_TMP}" && PYTHONPATH="${TEST_TMP}" run_reclaim --version)"

  assert_not_contains "planted" "${output}"
}

function test_reclaim_leaves_no_bytecode_behind() {
  run_reclaim --version >/dev/null

  assert_empty "$(find "${TEST_HOME}" -name __pycache__)"
}

function test_reclaim_rejects_bad_arguments() {
  local code=0
  run_reclaim -n --yes >/dev/null || code=$?
  assert_same 2 "${code}"

  code=0
  run_reclaim --only no-such-rule >/dev/null || code=$?
  assert_same 2 "${code}"
}

function test_reclaim_previews_and_deletes_only_the_old_version() {
  local versions="${TEST_HOME}/.local/share/claude/versions"
  mkdir -p "${versions}" "${TEST_HOME}/.local/bin"
  echo old >"${versions}/1.0.0"
  echo new >"${versions}/1.0.1"
  ln -s "${versions}/1.0.1" "${TEST_HOME}/.local/bin/claude"

  run_reclaim -n --only old-versions >/dev/null
  assert_file_exists "${versions}/1.0.0"

  run_reclaim --yes --only old-versions >/dev/null
  assert_file_not_exists "${versions}/1.0.0"
  assert_file_exists "${versions}/1.0.1"
}
