#!/bin/bash

#################################################################################
# Regression tests for portable shared tmux configuration.                      #
#################################################################################

TMUX_CONF="${PWD}/home/dot_config/tmux/tmux.conf"
THEME_CONF="${PWD}/home/dot_config/tmux/theme.conf"

function tmux_conf_contents() {
  cat "${TMUX_CONF}"
}

function require_tmux() {
  command -v tmux >/dev/null || {
    bashunit::skip "tmux is required to evaluate tmux.conf"
    return 1
  }
}

function eval_status_interval_for_os() {
  local os_name="$1"
  local tmp sock fake_home fake_bin interval

  tmp="$(mktemp -d)"
  sock="tmux_conf_portability_test_$$_${os_name}"
  # shellcheck disable=SC2064
  trap "tmux -L '${sock}' kill-server 2>/dev/null || true; rm -rf '${tmp}'" EXIT

  fake_home="${tmp}/home"
  fake_bin="${tmp}/bin"
  mkdir -p "${fake_bin}" "${fake_home}/.config/tmux" "${fake_home}/.tmux/plugins/tpm"
  cp "${THEME_CONF}" "${fake_home}/.config/tmux/theme.conf"

  cat >"${fake_home}/.tmux/plugins/tpm/tpm" <<'EOF'
#!/bin/bash
exit 0
EOF
  chmod +x "${fake_home}/.tmux/plugins/tpm/tpm"

  cat >"${fake_bin}/uname" <<EOF
#!/bin/bash
printf '%s\n' '${os_name}'
EOF
  chmod +x "${fake_bin}/uname"

  env -u TMUX HOME="${fake_home}" PATH="${fake_bin}:${PATH}" \
    tmux -L "${sock}" -f "${TMUX_CONF}" new-session -d 'sleep 60' 2>/dev/null

  interval="$(tmux -L "${sock}" show-option -gv status-interval)"
  printf '%s' "${interval}"
}

function test_extended_keys_format_is_quiet_on_older_tmux() {
  local contents
  contents="$(tmux_conf_contents)"

  assert_contains 'set -sq extended-keys-format csi-u' "${contents}"
  assert_not_contains 'set -s extended-keys-format' "${contents}"
}

function test_status_interval_uses_portable_os_conditional() {
  local contents line
  contents="$(tmux_conf_contents)"

  assert_contains "if-shell '[ \"\$(uname -s)\" = \"Darwin\" ]' 'set -g status-interval 10' 'set -g status-interval 2'" "${contents}"

  while IFS= read -r line; do
    case "${line}" in
    'set -g status-interval '*)
      assert_equals "" "${line}"
      ;;
    esac
  done <<<"${contents}"
}

function test_status_interval_is_10_on_macos() {
  require_tmux || return 0

  assert_equals "10" "$(eval_status_interval_for_os Darwin)"
}

function test_status_interval_is_2_on_linux() {
  require_tmux || return 0

  assert_equals "2" "$(eval_status_interval_for_os Linux)"
}

function test_clipboard_uses_native_tmux_osc52_bindings() {
  local contents
  contents="$(tmux_conf_contents)"

  assert_contains 'set -s set-clipboard on' "${contents}"
  assert_contains "set -as terminal-features ',tmux-256color:clipboard'" "${contents}"
  assert_contains "set -as terminal-features ',screen*:clipboard'" "${contents}"
  assert_contains 'bind -T copy-mode-vi '"'"'y'"'"' send-keys -X copy-selection' "${contents}"
  assert_contains 'bind -T copy-mode-vi '"'"'Y'"'"' send-keys -X copy-selection' "${contents}"
  assert_contains 'bind y run "tmux capture-pane -p | tmux load-buffer -w -"' "${contents}"
}

function test_clipboard_bindings_do_not_use_x11_or_legacy_helpers() {
  local contents line
  contents="$(tmux_conf_contents)"

  assert_not_contains 'tm-copy' "${contents}"
  assert_not_contains 'xclip' "${contents}"
  assert_not_contains 'xsel' "${contents}"
  assert_not_contains 'yank >' "${contents}"

  while IFS= read -r line; do
    case "${line}" in
    bind\ * | bind-key\ *)
      assert_not_contains '| xc' "${line}"
      assert_not_contains ' xc' "${line}"
      ;;
    esac
  done <<<"${contents}"
}
