#!/bin/bash

#################################################################################
# Behavioral tests for the host-scoped reboot command in aliases.sh.            #
#################################################################################

REPO_ROOT="${PWD}"
ALIASES="${REPO_ROOT}/home/dot_config/aliases.sh"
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
    bashunit::skip "zsh is required for reboot alias verification"
    return 1
  fi
}

function run_zsh_probe() {
  local host_value="${1}"
  local script="${2}"

  env -u SASE_AGENT -u CLAUDECODE HOME="${TEST_HOME}" TEST_HOST="${host_value}" zsh -f -c '
    setopt aliases
    HOST="${TEST_HOST}"
    eval "${1}"
  ' reboot-alias-probe "${script}" "${ALIASES}" "${GUARD}"
}

function test_athena_reboot_runs_sase_reboot_and_keeps_sudo_reboot_direct() {
  require_zsh || return 0
  local output
  output="$(run_zsh_probe "athena" '
    source "$2"
    zmodload zsh/parameter
    (( $+aliases[reboot] )) && print -r -- "is_alias:yes" || print -r -- "is_alias:no"
    (( $+functions[reboot] )) && print -r -- "is_func:yes" || print -r -- "is_func:no"
    sase() { print -r -- "sase:$*"; }
    _fake_sudo() { print -r -- "sudo:$*"; }
    unalias sudo
    alias sudo="_fake_sudo -E "
    eval "reboot -n --wait 30m"
    eval "sudo reboot"
  ')"

  assert_contains "is_alias:no" "${output}"
  assert_contains "is_func:yes" "${output}"
  assert_contains "sase:reboot -n --wait 30m" "${output}"
  assert_contains "sudo:-E reboot" "${output}"
  assert_not_contains "sudo:-E sase" "${output}"
}

function test_athena_fqdn_matches_short_hostname() {
  require_zsh || return 0
  local output
  output="$(run_zsh_probe "athena.tail297af1.ts.net" '
    source "$2"
    sase() { print -r -- "sase:$*"; }
    reboot status
  ')"

  assert_contains "sase:reboot status" "${output}"
}

function test_athena_reload_replaces_existing_reboot_alias_cleanly() {
  require_zsh || return 0
  local output
  output="$(run_zsh_probe "athena" '
    alias reboot="sudo reboot"
    source "$2"
    sase() { print -r -- "sase:$*"; }
    reboot -n
  ')"

  assert_contains "sase:reboot -n" "${output}"
}

function test_other_machines_keep_sudo_reboot_alias() {
  require_zsh || return 0
  local host output
  for host in apollo hypnos athena2; do
    output="$(run_zsh_probe "${host}" '
      source "$2"
      zmodload zsh/parameter
      (( $+functions[reboot] )) && print -r -- "is_func:yes" || print -r -- "is_func:no"
      print -r -- "alias:${aliases[reboot]:-}"
    ')"
    assert_contains "is_func:no" "${output}"
    assert_contains "alias:sudo reboot" "${output}"
  done
}

function test_other_machines_agent_alias_guard_still_strips_reboot_alias() {
  require_zsh || return 0
  local output
  output="$(env HOME="${TEST_HOME}" SASE_AGENT=1 TEST_HOST="apollo" zsh -f -c '
    setopt aliases
    HOST="${TEST_HOST}"
    source "$1"
    source "$2"
    zmodload zsh/parameter
    (( $+aliases[reboot] )) && print -r -- "has_alias:yes" || print -r -- "has_alias:no"
  ' reboot-guard-probe "${ALIASES}" "${GUARD}")"

  assert_contains "has_alias:no" "${output}"
}
