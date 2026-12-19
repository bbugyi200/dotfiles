#!/bin/bash

#################################################################################
# Isolated startup tests for the chezmoi-managed Snipstop Zsh completion block. #
#################################################################################

REPO_ROOT="${PWD}"
ZSHRC="${REPO_ROOT}/home/dot_zshrc"

function set_up() {
  TEST_TMP="$(mktemp -d)"
  TEST_HOME="${TEST_TMP}/home"
  FAKE_BIN="${TEST_TMP}/bin"
  BLOCK_FILE="${TEST_TMP}/snipstop-completion-block.zsh"
  SNIPSTOP_CALL_LOG="${TEST_TMP}/snipstop-calls.log"
  ERR_FILE="${TEST_TMP}/stderr.log"
  mkdir -p "${TEST_HOME}" "${FAKE_BIN}"
  : >"${SNIPSTOP_CALL_LOG}"
  extract_snipstop_completion_block >"${BLOCK_FILE}"
}

function tear_down() {
  rm -rf "${TEST_TMP}"
}

function require_zsh() {
  if ! command -v zsh >/dev/null 2>&1; then
    bashunit::skip "zsh is required for snipstop completion verification"
    return 1
  fi
}

function extract_snipstop_completion_block() {
  awk '
    /^# setup snipstop$/ { capture = 1 }
    capture { print }
    capture && /^fi$/ { exit }
  ' "${ZSHRC}"
}

function write_fake_snipstop() {
  cat >"${FAKE_BIN}/snipstop" <<'EOF'
#!/bin/sh
printf '%s\n' "$*" >>"${SNIPSTOP_CALL_LOG:?}"
if [ "${SNIPSTOP_FAIL:-0}" = 1 ]; then
  echo "snipstop completions failed" >&2
  exit 1
fi
if [ "$1" = "completions" ] && [ "$2" = "zsh" ]; then
  cat <<'ZSH'
_snipstop() {
  :
}
compdef _snipstop snipstop
ZSH
  exit 0
fi
exit 64
EOF
  chmod +x "${FAKE_BIN}/snipstop"
}

function isolated_path() {
  if [[ "${1}" == "with-snipstop" ]]; then
    printf '%s\n' "${FAKE_BIN}:/usr/bin:/bin"
  else
    printf '%s\n' "/usr/bin:/bin"
  fi
}

function run_snipstop_completion_probe() {
  local path
  path="$(isolated_path "${1}")"
  local setup="${2}"
  local after="${3}"

  PATH="${path}" HOME="${TEST_HOME}" ZDOTDIR="${TEST_HOME}" \
    SNIPSTOP_CALL_LOG="${SNIPSTOP_CALL_LOG}" \
    SNIPSTOP_FAIL="${SNIPSTOP_FAIL:-0}" \
    zsh -f -c '
      autoload -Uz compinit
      compinit -u -D >/dev/null 2>&1
      unfunction _snipstop 2>/dev/null || true
      unset "_comps[snipstop]"
      eval "$1"
      source "$2"
      eval "$3"
      print -r -- "comps=${_comps[snipstop]:-UNSET}"
      if (( $+functions[_snipstop] )); then
        print -r -- "fn=yes"
      else
        print -r -- "fn=UNSET"
      fi
    ' snipstop-completion-probe "${setup}" "${BLOCK_FILE}" "${after}" \
    2>"${ERR_FILE}"
}

function test_extracted_block_is_the_zshrc_guard() {
  local block
  block="$(cat "${BLOCK_FILE}")"

  assert_contains '(( $+commands[snipstop] && ! $+_comps[snipstop] ))' "${block}"
  assert_contains 'source <(command snipstop completions zsh 2>/dev/null)' "${block}"
}

function test_first_load_registers_callable_snipstop_and_second_load_is_a_noop() {
  require_zsh || return 0
  write_fake_snipstop

  output="$(run_snipstop_completion_probe with-snipstop "" "source \"\$2\"")"

  assert_empty "$(cat "${ERR_FILE}")"
  assert_contains "comps=_snipstop" "${output}"
  assert_contains "fn=yes" "${output}"
  assert_same "completions zsh" "$(cat "${SNIPSTOP_CALL_LOG}")"
}

function test_preregistered_handler_wins_without_invoking_binary() {
  require_zsh || return 0
  write_fake_snipstop

  output="$(run_snipstop_completion_probe with-snipstop '
    _snipstop_packaged() { : }
    compdef _snipstop_packaged snipstop
  ' "")"

  assert_empty "$(cat "${ERR_FILE}")"
  assert_contains "comps=_snipstop_packaged" "${output}"
  assert_empty "$(cat "${SNIPSTOP_CALL_LOG}")"
}

function test_missing_binary_starts_clean_without_binding() {
  require_zsh || return 0

  output="$(run_snipstop_completion_probe missing "" "")"

  assert_empty "$(cat "${ERR_FILE}")"
  assert_contains "comps=UNSET" "${output}"
  assert_contains "fn=UNSET" "${output}"
  assert_empty "$(cat "${SNIPSTOP_CALL_LOG}")"
}

function test_failing_binary_starts_clean_without_binding() {
  require_zsh || return 0
  write_fake_snipstop
  SNIPSTOP_FAIL=1

  output="$(run_snipstop_completion_probe with-snipstop "" "")"

  assert_empty "$(cat "${ERR_FILE}")"
  assert_contains "comps=UNSET" "${output}"
  assert_contains "fn=UNSET" "${output}"
  assert_same "completions zsh" "$(cat "${SNIPSTOP_CALL_LOG}")"
}
