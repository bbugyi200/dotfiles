#!/bin/bash

#################################################################################
# Regression tests for the vault-sync LaunchAgent reload chezmoi hook.          #
#################################################################################

REPO_ROOT="${PWD}"
HOOK_TEMPLATE="${REPO_ROOT}/home/.chezmoiscripts/run_onchange_after_reload_bob_vault_sync.tmpl"
PLIST="${REPO_ROOT}/home/Library/LaunchAgents/com.bbugyi.bob-vault-sync.plist"

function set_up() {
  TEST_TMP="$(mktemp -d)"
  EMPTY_CONFIG="${TEST_TMP}/empty.yaml"
  HOOK_SCRIPT="${TEST_TMP}/reload-hook.sh"
  FAKE_BIN="${TEST_TMP}/bin"
  CALLS_FILE="${TEST_TMP}/calls.txt"
  STDERR_FILE="${TEST_TMP}/stderr.txt"

  mkdir -p "${FAKE_BIN}"
  : >"${EMPTY_CONFIG}"
  : >"${CALLS_FILE}"
  FAKE_LINGER_PRINTS=0
  FAKE_BOOTSTRAP_FAILS=0
  write_stubs
}

function tear_down() {
  rm -rf "${TEST_TMP}"
}

function require_chezmoi() {
  if ! command -v chezmoi >/dev/null 2>&1; then
    bashunit::skip "chezmoi is required to render the hook template"
    return 1
  fi
}

function write_stubs() {
  # `print` succeeds while the old instance lingers; `bootstrap` fails the
  # first FAKE_BOOTSTRAP_FAILS times, like launchd's I/O error race.
  cat >"${FAKE_BIN}/launchctl" <<'EOF'
#!/bin/bash
printf 'launchctl %s\n' "$*" >>"${CALLS_FILE}"
bump() {
  local file="${TEST_TMP}/$1.count" count=0
  [[ -f "${file}" ]] && count="$(cat "${file}")"
  count=$((count + 1))
  printf '%s\n' "${count}" >"${file}"
  printf '%s' "${count}"
}
case "$1" in
  bootout) exit 0 ;;
  print) (($(bump print) <= FAKE_LINGER_PRINTS)) && exit 0 || exit 113 ;;
  bootstrap)
    if (($(bump bootstrap) <= FAKE_BOOTSTRAP_FAILS)); then
      echo "Bootstrap failed: 5: Input/output error" >&2
      exit 5
    fi
    exit 0
    ;;
esac
exit 64
EOF
  chmod +x "${FAKE_BIN}/launchctl"

  cat >"${FAKE_BIN}/id" <<'EOF'
#!/bin/bash
echo 501
EOF
  chmod +x "${FAKE_BIN}/id"

  # No-op so the wait and retry loops stay fast.
  cat >"${FAKE_BIN}/sleep" <<'EOF'
#!/bin/bash
exit 0
EOF
  chmod +x "${FAKE_BIN}/sleep"
}

function render_darwin_hook() {
  sed 's/eq \.chezmoi\.os "darwin"/true/' "${HOOK_TEMPLATE}" |
    chezmoi --config "${EMPTY_CONFIG}" --source "${REPO_ROOT}" \
      execute-template >"${HOOK_SCRIPT}"
}

function run_hook() {
  PATH="${FAKE_BIN}:/usr/bin:/bin" \
    HOME="/Users/tester" \
    CALLS_FILE="${CALLS_FILE}" \
    TEST_TMP="${TEST_TMP}" \
    FAKE_LINGER_PRINTS="${FAKE_LINGER_PRINTS}" \
    FAKE_BOOTSTRAP_FAILS="${FAKE_BOOTSTRAP_FAILS}" \
    sh "${HOOK_SCRIPT}" >/dev/null 2>"${STDERR_FILE}"
}

function call_count() {
  grep -c "^launchctl $1" "${CALLS_FILE}" || true
}

function test_plist_runs_every_60_seconds() {
  local interval
  interval="$(grep -A1 '<key>StartInterval</key>' "${PLIST}" | grep -o '[0-9][0-9]*')"
  assert_same "60" "${interval}"
}

function test_hook_hashes_the_plist() {
  require_chezmoi || return 0
  local digest
  render_darwin_hook
  digest="$(sha256sum "${PLIST}" | cut -d ' ' -f 1)"
  assert_contains "# com.bbugyi.bob-vault-sync: ${digest}" "$(cat "${HOOK_SCRIPT}")"
}

function test_hook_renders_empty_off_darwin() {
  require_chezmoi || return 0
  if [[ "$(uname -s)" == "Darwin" ]]; then
    bashunit::skip "hook renders a reload body on Darwin"
    return 0
  fi
  local output
  output="$(chezmoi --config "${EMPTY_CONFIG}" --source "${REPO_ROOT}" \
    execute-template <"${HOOK_TEMPLATE}")"
  assert_same "" "$(printf '%s' "${output}" | tr -d '[:space:]')"
}

function test_reload_boots_out_then_bootstraps_the_gui_domain() {
  require_chezmoi || return 0
  render_darwin_hook
  run_hook
  assert_same "0" "$?"
  assert_same "launchctl bootout gui/501/com.bbugyi.bob-vault-sync" "$(head -n 1 "${CALLS_FILE}")"
  assert_same \
    "launchctl bootstrap gui/501 /Users/tester/Library/LaunchAgents/com.bbugyi.bob-vault-sync.plist" \
    "$(tail -n 1 "${CALLS_FILE}")"
}

function test_reload_waits_for_a_lingering_instance_before_bootstrap() {
  require_chezmoi || return 0
  FAKE_LINGER_PRINTS=3
  render_darwin_hook
  run_hook
  assert_same "0" "$?"
  assert_same "4" "$(call_count print)"
  assert_same "1" "$(call_count bootstrap)"
}

function test_reload_retries_a_transient_bootstrap_failure() {
  require_chezmoi || return 0
  FAKE_BOOTSTRAP_FAILS=2
  render_darwin_hook
  run_hook
  assert_same "0" "$?"
  assert_same "3" "$(call_count bootstrap)"
}

function test_reload_fails_loudly_when_bootstrap_never_succeeds() {
  require_chezmoi || return 0
  FAKE_BOOTSTRAP_FAILS=99
  render_darwin_hook
  run_hook
  assert_same "1" "$?"
  assert_same "5" "$(call_count bootstrap)"
  assert_contains "Could not load com.bbugyi.bob-vault-sync" "$(cat "${STDERR_FILE}")"
}
