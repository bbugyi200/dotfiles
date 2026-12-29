#!/bin/bash

# Render each host's managed Include and ask OpenSSH for the effective config.
# No connections or changes to the user's SSH configuration are made.

function set_up() {
  SSH_TEST_DIR="$(mktemp -d)"
}

function tear_down() {
  rm -rf "${SSH_TEST_DIR}"
}

function render_tailnet() {
  local host="$1"
  sed "s/\\.chezmoi\\.hostname/\"${host}\"/g" home/private_dot_ssh/private_tailnet.conf* |
    chezmoi execute-template >"${SSH_TEST_DIR}/tailnet.conf"
}

function render_github() {
  local os="$1"
  sed "s/\\.chezmoi\\.os/\"${os}\"/g" home/private_dot_ssh/private_github.conf.tmpl |
    chezmoi execute-template >"${SSH_TEST_DIR}/github.conf"
}

function write_github_test_config() {
  {
    printf 'Include %s/github.conf\n' "${SSH_TEST_DIR}"
    printf 'Include %s/tailnet.conf\n' "${SSH_TEST_DIR}"
    printf 'Host github-bob\n  HostName github.com\n  User git\n'
    printf '  IdentityFile ~/.ssh/id_bob\n  ControlMaster no\n'
  } >"${SSH_TEST_DIR}/config"
}

function write_existing_config() {
  local host="$1"
  printf 'Include %s/tailnet.conf\n' "${SSH_TEST_DIR}" >"${SSH_TEST_DIR}/config"
  if [[ "${host}" == "athena" ]]; then
    cat >>"${SSH_TEST_DIR}/config" <<'EOF'
Host github.com
  HostName ssh.github.com
  Port 443
  User git
  IdentityFile ~/.ssh/id_sase_service
  IdentitiesOnly yes
  ForwardAgent no
EOF
  fi
  cat >>"${SSH_TEST_DIR}/config" <<'EOF'
Host *
  ForwardAgent yes
EOF
}

function effective_config() {
  ssh -G -F "${SSH_TEST_DIR}/config" "$1" 2>/dev/null
}

function test_apollo_selects_its_own_github_identity() {
  render_tailnet apollo
  write_existing_config apollo
  local config
  config="$(effective_config github.com)"
  assert_contains "user git" "${config}"
  assert_contains "identitiesonly yes" "${config}"
  assert_contains "identityfile ~/.ssh/id_rsa" "${config}"
  assert_same "1" "$(printf '%s\n' "${config}" | grep -c '^identityfile ')"
}

function test_other_hosts_keep_their_github_settings() {
  local host before after
  for host in athena Kellys-MacBook-Pro hypnos apollo-other; do
    : >"${SSH_TEST_DIR}/tailnet.conf"
    write_existing_config "${host}"
    before="$(effective_config github.com)"
    render_tailnet "${host}"
    after="$(effective_config github.com)"
    assert_same "${before}" "${after}"
  done
}

function test_tailnet_forwarding_is_preserved() {
  local host target config
  for host in athena apollo Kellys-MacBook-Pro hypnos; do
    render_tailnet "${host}"
    write_existing_config "${host}"
    for target in athena apollo apollo-do hypnos mac; do
      config="$(effective_config "${target}")"
      assert_contains "forwardagent yes" "${config}"
    done
  done
}

function test_macbook_answers_to_both_aliases() {
  local host target config
  for host in athena apollo Kellys-MacBook-Pro hypnos; do
    render_tailnet "${host}"
    write_existing_config "${host}"
    for target in hypnos mac; do
      config="$(effective_config "${target}")"
      assert_contains "user bbugyi" "${config}"
      assert_contains "hostname 100.108.201.99" "${config}"
      assert_contains "hostkeyalias hypnos.tail297af1.ts.net" "${config}"
      assert_contains "identityfile ~/.ssh/id_rsa" "${config}"
      assert_contains "identitiesonly yes" "${config}"
      assert_contains "sendenv LC_SASE_AGENT" "${config}"
    done
  done
}

function test_include_hook_runs_under_either_macbook_hostname() {
  local host template="home/.chezmoiscripts/run_onchange_after_ensure_ssh_tailnet_include.tmpl"
  for host in Kellys-MacBook-Pro hypnos; do
    assert_contains "Include tailnet.conf" \
      "$(sed "s/\\.chezmoi\\.hostname/\"${host}\"/g" "${template}" |
        chezmoi --source "${PWD}" execute-template)"
  done
}

function test_include_hook_hashes_the_template() {
  local rendered digest
  rendered="$(sed 's/\.chezmoi\.hostname/"athena"/g' home/.chezmoiscripts/run_onchange_after_ensure_ssh_tailnet_include.tmpl |
    chezmoi --source "${PWD}" execute-template)"
  digest="$(sha256sum home/private_dot_ssh/private_tailnet.conf* | cut -d ' ' -f 1)"
  assert_contains "# tailnet.conf: ${digest}" "${rendered}"
}

function render_include_hook() {
  sed 's/\.chezmoi\.hostname/"athena"/g' home/.chezmoiscripts/run_onchange_after_ensure_ssh_tailnet_include.tmpl |
    chezmoi --source "${PWD}" execute-template >"${SSH_TEST_DIR}/hook.sh"
}

function run_include_hook() {
  HOME="${SSH_TEST_DIR}/home" bash "${SSH_TEST_DIR}/hook.sh" >/dev/null
}

function test_include_hook_hashes_the_github_options() {
  local digest
  render_include_hook
  digest="$(sha256sum home/private_dot_ssh/private_github.conf.tmpl | cut -d ' ' -f 1)"
  assert_contains "# github.conf: ${digest}" "$(cat "${SSH_TEST_DIR}/hook.sh")"
}

function test_include_hook_creates_config_with_github_first() {
  render_include_hook
  run_include_hook
  assert_same $'Include github.conf\nInclude tailnet.conf' "$(cat "${SSH_TEST_DIR}/home/.ssh/config")"
}

function test_include_hook_prepends_github_once() {
  local config="${SSH_TEST_DIR}/home/.ssh/config"
  mkdir -p "${SSH_TEST_DIR}/home/.ssh"
  printf 'Include tailnet.conf\n\nHost github-bob\n  HostName github.com\n' >"${config}"
  render_include_hook
  run_include_hook
  run_include_hook
  assert_same "Include github.conf" "$(head -n 1 "${config}")"
  assert_same "1" "$(grep -c 'Include github.conf' "${config}")"
  assert_contains "Host github-bob" "$(cat "${config}")"
}

function test_include_hook_moves_a_buried_github_include_to_the_top() {
  local config="${SSH_TEST_DIR}/home/.ssh/config"
  mkdir -p "${SSH_TEST_DIR}/home/.ssh"
  printf 'Host *\n  ForwardAgent yes\nInclude github.conf\n' >"${config}"
  render_include_hook
  run_include_hook
  assert_same "Include github.conf" "$(head -n 1 "${config}")"
  assert_same "1" "$(grep -c 'Include github.conf' "${config}")"
  assert_same "1" "$(grep -c 'Include tailnet.conf' "${config}")"
}

function test_github_bob_multiplexes_on_linux_without_replacing_unmanaged_hosts() {
  local config
  render_github linux
  render_tailnet apollo
  write_github_test_config
  config="$(effective_config github-bob)"
  assert_contains "controlmaster auto" "${config}"
  assert_contains "controlpath ${HOME}/.ssh/cm-github-bob-" "${config}"
  assert_contains "controlpersist 600" "${config}"
  assert_contains "serveraliveinterval 15" "${config}"
  assert_contains "serveralivecountmax 2" "${config}"
  assert_contains "connecttimeout 10" "${config}"
  assert_contains "hostname github.com" "${config}"
  assert_contains "identityfile ~/.ssh/id_bob" "${config}"
}

function test_github_com_does_not_multiplex_on_linux() {
  local config
  render_github linux
  render_tailnet apollo
  write_github_test_config
  config="$(effective_config github.com)"
  assert_contains "controlmaster false" "${config}"
  assert_contains "controlpersist no" "${config}"
  assert_same "" "$(printf '%s\n' "${config}" | grep '^controlpath ' || true)"
  assert_contains "serveraliveinterval 15" "${config}"
  assert_contains "serveralivecountmax 2" "${config}"
  assert_contains "connecttimeout 10" "${config}"
  assert_contains "identityfile ~/.ssh/id_rsa" "${config}"
}

function test_github_com_multiplexes_on_darwin_without_replacing_unmanaged_hosts() {
  local target config
  render_github darwin
  render_tailnet apollo
  write_github_test_config
  for target in github-bob github.com; do
    config="$(effective_config "${target}")"
    assert_contains "controlmaster auto" "${config}"
    assert_contains "controlpath ${HOME}/.ssh/cm-${target}-" "${config}"
    assert_contains "controlpersist 600" "${config}"
    assert_contains "serveraliveinterval 15" "${config}"
    assert_contains "serveralivecountmax 2" "${config}"
    assert_contains "connecttimeout 10" "${config}"
  done
  config="$(effective_config github-bob)"
  assert_contains "hostname github.com" "${config}"
  assert_contains "identityfile ~/.ssh/id_bob" "${config}"
  config="$(effective_config github.com)"
  assert_contains "identityfile ~/.ssh/id_rsa" "${config}"
}

function test_github_aliases_with_different_keys_never_share_a_master() {
  # Both aliases resolve to git@github.com:22, so %C alone would hash them to
  # one socket and the second alias would ride the first alias's key.
  render_github darwin
  {
    printf 'Include %s/github.conf\n' "${SSH_TEST_DIR}"
    printf 'Host github-bob\n  HostName github.com\n  User git\n  IdentityFile ~/.ssh/id_bob\n'
    printf 'Host github.com\n  User git\n  IdentityFile ~/.ssh/id_service\n'
  } >"${SSH_TEST_DIR}/config"
  local bob_path service_path
  bob_path="$(effective_config github-bob | grep '^controlpath ')"
  service_path="$(effective_config github.com | grep '^controlpath ')"
  assert_not_empty "${bob_path}"
  assert_not_same "${bob_path}" "${service_path}"
}
