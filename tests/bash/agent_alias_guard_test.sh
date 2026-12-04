#!/bin/bash

#################################################################################
# Behavioral tests for removing privileged aliases from agent zsh shells.        #
#################################################################################

REPO_ROOT="${PWD}"
GUARD="${REPO_ROOT}/home/dot_config/zsh/agent_alias_guard.zsh"

function set_up() {
  TEST_TMP="$(mktemp -d)"
  TEST_HOME="${TEST_TMP}/home"
  mkdir -p "${TEST_HOME}"
}

function tear_down() {
  rm -rf "${TEST_TMP}"
}

function require_zsh() {
  if ! command -v zsh >/dev/null 2>&1; then
    bashunit::skip "zsh is required for agent alias guard verification"
    return 1
  fi
}

function run_guard_probe() {
  local mode="${1}"
  local -a env_args=(env -u SASE_AGENT -u CLAUDECODE)

  case "${mode}" in
    sase) env_args+=(SASE_AGENT=1) ;;
    claude) env_args+=(CLAUDECODE=1) ;;
    none) ;;
    *) return 2 ;;
  esac

  "${env_args[@]}" HOME="${TEST_HOME}" zsh -f -c '
    zmodload zsh/parameter
    alias du="sudo ncdu --color dark"
    alias sudo="sudo -E "
    alias rrg="cat f | sudo xargs rg"
    alias dosomething="doas apt install pkg"
    alias pk="pkexec apt install pkg"
    alias ls="ls --color"
    alias sv="vim ~/sudoers-notes"
    alias ps2="pseudo-thing"
    alias -g Gsudo="sudo xargs"

    source "$1"
    zmodload zsh/parameter
    for alias_name in du sudo rrg dosomething pk ls sv ps2; do
      (( $+aliases[$alias_name] )) && print -r -- "regular:$alias_name"
    done
    for alias_name in Gsudo; do
      (( $+galiases[$alias_name] )) && print -r -- "global:$alias_name"
    done
  ' alias-guard-probe "${GUARD}"
}

function assert_privileged_aliases_removed() {
  local output="${1}"
  assert_not_contains "regular:du" "${output}"
  assert_not_contains "regular:sudo" "${output}"
  assert_not_contains "regular:rrg" "${output}"
  assert_not_contains "regular:dosomething" "${output}"
  assert_not_contains "regular:pk" "${output}"
  assert_not_contains "global:Gsudo" "${output}"
  assert_contains "regular:ls" "${output}"
  assert_contains "regular:sv" "${output}"
  assert_contains "regular:ps2" "${output}"
}

function test_sase_agent_removes_privileged_regular_and_global_aliases() {
  require_zsh || return 0
  assert_privileged_aliases_removed "$(run_guard_probe sase)"
}

function test_claudecode_removes_privileged_aliases() {
  require_zsh || return 0
  assert_privileged_aliases_removed "$(run_guard_probe claude)"
}

function test_non_agent_shell_keeps_all_aliases() {
  require_zsh || return 0
  local output
  output="$(run_guard_probe none)"

  assert_contains "regular:du" "${output}"
  assert_contains "regular:sudo" "${output}"
  assert_contains "regular:rrg" "${output}"
  assert_contains "regular:dosomething" "${output}"
  assert_contains "regular:pk" "${output}"
  assert_contains "regular:ls" "${output}"
  assert_contains "regular:sv" "${output}"
  assert_contains "regular:ps2" "${output}"
  assert_contains "global:Gsudo" "${output}"
}

function test_guard_is_sourced_after_machine_local_zshrc_files() {
  local zshrc_contents guard_line post_line
  zshrc_contents="$(cat "${REPO_ROOT}/home/dot_zshrc")"
  guard_line="$(grep -nF 'source_if_exists "${HOME}/.config/zsh/agent_alias_guard.zsh"' "${REPO_ROOT}/home/dot_zshrc" | cut -d: -f1)"
  post_line="$(grep -nF 'source_if_exists "${HOME}/.zshrc.post.local"' "${REPO_ROOT}/home/dot_zshrc" | cut -d: -f1)"

  assert_contains 'source_if_exists "${HOME}/.config/zsh/agent_alias_guard.zsh"' "${zshrc_contents}"
  assert_true test "${guard_line}" -gt "${post_line}"
}
