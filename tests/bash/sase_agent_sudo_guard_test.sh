#!/bin/bash

#################################################################################
# Behavioral tests for the cross-runtime SASE agent sudo guard.                 #
#################################################################################

REPO_ROOT="${PWD}"
SHIM_SOURCE="${REPO_ROOT}/home/dot_local/libexec/sase-agent-guard/executable_sudo"
GUARD="${REPO_ROOT}/home/dot_config/sh/sase_agent_sudo_guard.sh"
SSH_TEMPLATE="${REPO_ROOT}/home/private_dot_ssh/private_tailnet.conf.tmpl"

function set_up() {
  TEST_TMP="$(mktemp -d)"
  TEST_HOME="${TEST_TMP}/home"
  GUARD_DIR="${TEST_HOME}/.local/libexec/sase-agent-guard"
  mkdir -p "${GUARD_DIR}" "${TEST_HOME}"
}

function tear_down() {
  rm -rf "${TEST_TMP}"
}

function require_zsh() {
  if ! command -v zsh >/dev/null 2>&1; then
    bashunit::skip "zsh is required for agent sudo guard verification"
    return 1
  fi
}

function install_test_shims() {
  cp "${SHIM_SOURCE}" "${GUARD_DIR}/sudo"
  chmod +x "${GUARD_DIR}/sudo"
  ln -s sudo "${GUARD_DIR}/doas"
  ln -s sudo "${GUARD_DIR}/pkexec"
}

function test_sudo_doas_and_pkexec_shims_refuse_and_log_without_running_later_sudo() {
  install_test_shims
  local fake_bin="${TEST_TMP}/later-bin"
  local marker="${TEST_TMP}/real-sudo-ran"
  mkdir -p "${fake_bin}"
  cat >"${fake_bin}/sudo" <<'EOF'
#!/bin/sh
: >"${FAKE_SUDO_MARKER}"
EOF
  chmod +x "${fake_bin}/sudo"

  local command rc stderr_file
  for command in sudo doas pkexec; do
    rc=0
    HOME="${TEST_HOME}" \
      XDG_STATE_HOME="${TEST_TMP}/state" \
      SASE_AGENT_NAME=guard-test \
      FAKE_SUDO_MARKER="${marker}" \
      PATH="${GUARD_DIR}:${fake_bin}:/usr/bin:/bin" \
      "${GUARD_DIR}/${command}" -n "$(printf 'x%.0s' {1..400})" \
      2>"${TEST_TMP}/${command}.stderr" || rc=$?
    stderr_file="${TEST_TMP}/${command}.stderr"

    assert_same "1" "${rc}"
    assert_contains "${command}" "$(cat "${stderr_file}")"
    assert_contains "/sase_sudo" "$(cat "${stderr_file}")"
    assert_contains "do not probe for passwordless sudo" "$(tr '[:upper:]' '[:lower:]' <"${stderr_file}")"
  done

  assert_false test -e "${marker}"
  local log_file="${TEST_TMP}/state/sase-agent-guard/blocked.log"
  assert_true test -f "${log_file}"
  assert_same "3" "$(awk 'END { print NR }' "${log_file}")"
  local log_line logged_args
  log_line="$(head -1 "${log_file}")"
  assert_contains "host=" "${log_line}"
  assert_contains "agent=guard-test" "${log_line}"
  assert_contains "pwd=${PWD}" "${log_line}"
  assert_contains "command=sudo" "${log_line}"
  [[ "${log_line}" =~ ^[0-9]{4}-[0-9]{2}-[0-9]{2}T[0-9]{2}:[0-9]{2}:[0-9]{2}Z\ host= ]] || return 1
  logged_args="${log_line##* argv=}"
  assert_same "300" "${#logged_args}"
}

function test_agent_marker_moves_guard_to_front_once_and_exports_remote_marker() {
  install_test_shims
  require_zsh || return 0
  local input_path="${TEST_TMP}/first:${GUARD_DIR}:${TEST_TMP}/second:${GUARD_DIR}:/bin"
  local output expected_path
  expected_path="${GUARD_DIR}:${TEST_TMP}/first:${TEST_TMP}/second:/bin"

  output="$(HOME="${TEST_HOME}" PATH="${input_path}" SASE_AGENT=1 zsh -f -c '
    . "$1"
    first=$PATH
    exported=$(/bin/sh -c "printf %s \"\$LC_SASE_AGENT\"")
    . "$1"
    printf "%s\n%s\n%s\n" "$first" "$exported" "$PATH"
  ' sudo-guard-test "${GUARD}")"

  assert_same "${expected_path}" "$(printf '%s\n' "${output}" | sed -n '1p')"
  assert_same "1" "$(printf '%s\n' "${output}" | sed -n '2p')"
  assert_same "${expected_path}" "$(printf '%s\n' "${output}" | sed -n '3p')"
  assert_same "1" "$(printf '%s\n' "${output}" | sed -n '1p' | tr ':' '\n' | grep -Fxc "${GUARD_DIR}")"
}

function test_remote_locale_and_claude_markers_activate_the_guard() {
  install_test_shims
  local marker output
  for marker in LC_SASE_AGENT CLAUDECODE; do
    output="$(env -u SASE_AGENT -u LC_SASE_AGENT -u CLAUDECODE \
      "${marker}=1" HOME="${TEST_HOME}" PATH="/usr/bin:/bin" \
      /bin/sh -c '. "$1"; command -v sudo; printf "%s" "$LC_SASE_AGENT"' \
      sh "${GUARD}")"
    assert_same "${GUARD_DIR}/sudo
1" "${output}"
  done
}

function test_no_marker_leaves_path_and_lc_sase_agent_unchanged() {
  install_test_shims
  local original_path="${TEST_TMP}/one::/bin:${TEST_TMP}/two:"
  local output
  output="$(env -u SASE_AGENT -u LC_SASE_AGENT -u CLAUDECODE \
    HOME="${TEST_HOME}" PATH="${original_path}" \
    /bin/sh -c '. "$1"; printf "%s\n%s" "$PATH" "${LC_SASE_AGENT-unset}"' \
    sh "${GUARD}")"

  assert_same "${original_path}
unset" "${output}"
}

function test_missing_shim_directory_is_a_noop_even_with_agent_marker() {
  local missing_home="${TEST_TMP}/missing-home"
  local original_path="${TEST_TMP}/one:/bin"
  mkdir -p "${missing_home}"
  local output
  output="$(env -u LC_SASE_AGENT -u CLAUDECODE \
    HOME="${missing_home}" PATH="${original_path}" SASE_AGENT=1 \
    /bin/sh -c '. "$1"; printf "%s\n%s" "$PATH" "${LC_SASE_AGENT-unset}"' \
    sh "${GUARD}")"

  assert_same "${original_path}
unset" "${output}"
}

function test_sh_and_zsh_resolve_sudo_to_the_shim_after_sourcing() {
  install_test_shims
  require_zsh || return 0
  local shell resolved
  for shell in /bin/sh zsh; do
    if [[ "${shell}" == "zsh" ]]; then
      resolved="$(HOME="${TEST_HOME}" PATH="/usr/bin:/bin" SASE_AGENT=1 \
        zsh -f -c '. "$1"; command -v sudo' sudo-guard-test "${GUARD}")"
    else
      resolved="$(HOME="${TEST_HOME}" PATH="/usr/bin:/bin" SASE_AGENT=1 \
        "${shell}" -c '. "$1"; command -v sudo' sudo-guard-test "${GUARD}")"
    fi
    assert_same "${GUARD_DIR}/sudo" "${resolved}"
  done
}

function test_tailnet_ssh_host_blocks_send_the_marker_except_github() {
  local rendered="${TEST_TMP}/tailnet.conf"
  sed 's/\.chezmoi\.hostname/"apollo"/g' "${SSH_TEMPLATE}" |
    chezmoi --source "${REPO_ROOT}" execute-template >"${rendered}"

  local host
  for host in athena apollo apollo-do mac; do
    assert_true awk -v host="${host}" '
      /^Host / { active = 0; for (i = 2; i <= NF; i++) if ($i == host) active = 1 }
      active && $1 == "SendEnv" && $2 == "LC_SASE_AGENT" { found = 1 }
      END { exit !found }
    ' "${rendered}"
  done
  assert_same "4" "$(grep -c '^  SendEnv LC_SASE_AGENT$' "${rendered}")"
  assert_false awk '
    /^Host github\.com$/ { active = 1; next }
    /^Host / { active = 0 }
    active && $1 == "SendEnv" && $2 == "LC_SASE_AGENT" { found = 1 }
    END { exit !found }
  ' "${rendered}"
}

function test_all_three_startup_files_source_the_guard_at_the_required_points() {
  local zshenv profile zshrc
  zshenv="$(cat "${REPO_ROOT}/home/dot_zshenv.tmpl")"
  profile="$(cat "${REPO_ROOT}/home/dot_profile")"
  zshrc="$(cat "${REPO_ROOT}/home/dot_zshrc")"

  assert_contains '. "${HOME}/.config/sh/sase_agent_sudo_guard.sh"' "${zshenv}"
  assert_true test "$(grep -nF '. "${HOME}/.config/sh/sase_agent_sudo_guard.sh"' "${REPO_ROOT}/home/dot_zshenv.tmpl" | cut -d: -f1)" -gt "$(grep -nF '{{ end }}' "${REPO_ROOT}/home/dot_zshenv.tmpl" | tail -1 | cut -d: -f1)"

  assert_contains 'source "${HOME}/.config/sh/sase_agent_sudo_guard.sh"' "${profile}"
  assert_true test "$(grep -nF 'source "${HOME}/.config/sh/sase_agent_sudo_guard.sh"' "${REPO_ROOT}/home/dot_profile" | cut -d: -f1)" -gt "$(grep -nF 'source_if_exists "$HOME/.profile.local"' "${REPO_ROOT}/home/dot_profile" | cut -d: -f1)"

  assert_contains 'source "${HOME}/.config/sh/sase_agent_sudo_guard.sh"' "${zshrc}"
  assert_true test "$(grep -nF 'source "${HOME}/.config/sh/sase_agent_sudo_guard.sh"' "${REPO_ROOT}/home/dot_zshrc" | cut -d: -f1)" -gt "$(grep -nF 'source "${HOME}/.config/zsh/agent_alias_guard.zsh"' "${REPO_ROOT}/home/dot_zshrc" | cut -d: -f1)"
}
