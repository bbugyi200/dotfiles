#!/bin/bash

#################################################################################
# Regression tests for the Snipstop Neovim VS Code export chezmoi hook.         #
#################################################################################

REPO_ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd)"
HOOK_TEMPLATE="${REPO_ROOT}/home/.chezmoiscripts/run_onchange_after_export_snipstop_nvim.sh.tmpl"
SNIPSTOP_LUA_CONFIG="${REPO_ROOT}/home/dot_config/nvim/lua/config/snipstop.lua"

function set_up() {
  TEST_TMP="$(mktemp -d)"
  EMPTY_CONFIG="${TEST_TMP}/empty.yaml"
  HOOK_SCRIPT="${TEST_TMP}/export-hook.sh"
  FAKE_BIN="${TEST_TMP}/bin"
  EMPTY_BIN="${TEST_TMP}/empty-bin"
  HOME_DIR="${TEST_TMP}/home"
  XDG_CONFIG_DIR="${HOME_DIR}/.config"
  XDG_CACHE_DIR="${HOME_DIR}/.cache"
  CALLS_FILE="${TEST_TMP}/calls.txt"
  STDOUT_FILE="${TEST_TMP}/stdout.txt"
  STDERR_FILE="${TEST_TMP}/stderr.txt"

  mkdir -p "${FAKE_BIN}" "${EMPTY_BIN}" "${XDG_CONFIG_DIR}/snipstop" "${XDG_CACHE_DIR}"
  : >"${EMPTY_CONFIG}"
  : >"${CALLS_FILE}"
  FAKE_CATALOG_EMPTY=0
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

function require_lua() {
  if command -v lua >/dev/null 2>&1; then
    LUA_BIN="lua"
  elif command -v luajit >/dev/null 2>&1; then
    LUA_BIN="luajit"
  else
    bashunit::skip "lua is required to read EXPORT_EXCLUDES from config/snipstop.lua"
    return 1
  fi
}

function read_export_excludes() {
  "${LUA_BIN}" - "${SNIPSTOP_LUA_CONFIG}" <<'EOF'
local mod = assert(dofile(arg[1]))
local excludes = mod.EXPORT_EXCLUDES
assert(type(excludes) == "table", "EXPORT_EXCLUDES must be a table")
local count = 0
for _ in pairs(excludes) do
  count = count + 1
end
assert(#excludes == 3 and count == 3, "expected 3-element EXPORT_EXCLUDES array")
assert(excludes[1] == "cb", "expected first exclude to be cb")
assert(excludes[2] == "cbb", "expected second exclude to be cbb")
assert(
  type(excludes[3]) == "string" and excludes[3]:match("^[A-Za-z]$") ~= nil,
  "expected third exclude to be a single-letter trigger"
)
io.write(table.concat(excludes, ","))
EOF
}

function assert_hook_export_args() {
  local expected_out="$1"
  local expected_excludes
  expected_excludes="$(read_export_excludes)"
  assert_same "0" "$?"
  assert_not_empty "${expected_excludes}"

  local expected_args="export --format vscode --vscode-scope markdown,codecompanion,bugged,yaml --exclude ${expected_excludes} --output ${expected_out}"
  assert_same "${expected_args}" "$(cat "${CALLS_FILE}")"
}

function write_stubs() {
  cat >"${FAKE_BIN}/snipstop" <<'EOF'
#!/bin/bash
set -eu
printf '%s\n' "$*" >>"${CALLS_FILE}"
out=""
while [ "$#" -gt 0 ]; do
  case "$1" in
    --output|-o)
      out="$2"
      shift 2
      ;;
    *)
      shift
      ;;
  esac
done
if [ -n "${out}" ]; then
  mkdir -p "$(dirname "${out}")"
  if [ "${FAKE_CATALOG_EMPTY:-0}" = "1" ]; then
    printf '{}\n' >"${out}"
  else
    printf '{"demo":{"prefix":["demo","Demo"],"body":["hello"],"scope":"markdown,codecompanion,bugged,yaml"}}\n' >"${out}"
  fi
fi
EOF
  chmod +x "${FAKE_BIN}/snipstop"
}

function render_hook() {
  local source_root="${1:-${REPO_ROOT}}"
  chezmoi --config "${EMPTY_CONFIG}" --source "${source_root}" \
    execute-template <"${HOOK_TEMPLATE}" >"${HOOK_SCRIPT}"
}

function run_hook() {
  local path_val="${1:-${FAKE_BIN}:/usr/bin:/bin}"
  PATH="${path_val}" \
    HOME="${HOME_DIR}" \
    XDG_CONFIG_HOME="${XDG_CONFIG_DIR}" \
    XDG_CACHE_HOME="${XDG_CACHE_DIR}" \
    SNIPSTOP_CONFIG="${TEST_SNIPSTOP_CONFIG:-}" \
    CALLS_FILE="${CALLS_FILE}" \
    FAKE_CATALOG_EMPTY="${FAKE_CATALOG_EMPTY}" \
    sh "${HOOK_SCRIPT}" >"${STDOUT_FILE}" 2>"${STDERR_FILE}"
}

function test_hook_renders_absent_digest_when_snippets_yml_missing() {
  require_chezmoi || return 0
  local source_copy="${TEST_TMP}/src-absent"
  mkdir -p "${source_copy}/home"
  printf 'home\n' >"${source_copy}/.chezmoiroot"
  render_hook "${source_copy}"
  assert_contains "# snippets.yml: absent" "$(cat "${HOOK_SCRIPT}")"
}

function test_hook_embeds_sha256_when_snippets_yml_present() {
  require_chezmoi || return 0
  local source_copy="${TEST_TMP}/src-present"
  local snippets_file="${source_copy}/home/dot_config/snipstop/snippets.yml"
  local digest
  mkdir -p "$(dirname "${snippets_file}")"
  printf 'home\n' >"${source_copy}/.chezmoiroot"
  printf 'snippets:\n  demo:\n    body: hello\n' >"${snippets_file}"
  digest="$(sha256sum "${snippets_file}" | cut -d ' ' -f 1)"

  render_hook "${source_copy}"
  assert_contains "# snippets.yml: ${digest}" "$(cat "${HOOK_SCRIPT}")"
}

function test_hook_exits_zero_silently_when_snipstop_binary_absent() {
  require_chezmoi || return 0
  printf 'snippets:\n  demo:\n    body: hello\n' >"${XDG_CONFIG_DIR}/snipstop/snippets.yml"
  render_hook
  run_hook "${EMPTY_BIN}:/usr/bin:/bin"
  assert_same "0" "$?"
  assert_same "" "$(cat "${STDOUT_FILE}")"
  assert_same "" "$(cat "${STDERR_FILE}")"
  assert_same "" "$(cat "${CALLS_FILE}")"
}

function test_hook_exits_zero_silently_when_snippets_yml_absent() {
  require_chezmoi || return 0
  rm -rf "${XDG_CONFIG_DIR}/snipstop"
  render_hook
  run_hook
  assert_same "0" "$?"
  assert_same "" "$(cat "${STDOUT_FILE}")"
  assert_same "" "$(cat "${STDERR_FILE}")"
  assert_same "" "$(cat "${CALLS_FILE}")"
}

function test_hook_passes_exact_vscode_flags_and_writes_cache_output() {
  require_chezmoi || return 0
  require_lua || return 0
  printf 'snippets:\n  demo:\n    body: hello\n' >"${XDG_CONFIG_DIR}/snipstop/snippets.yml"
  render_hook
  run_hook
  assert_same "0" "$?"

  local expected_out="${XDG_CACHE_DIR}/nvim/snipstop/snippets.code-snippets"
  assert_hook_export_args "${expected_out}"
  assert_file_exists "${expected_out}"
}

function test_hook_resolves_cargo_bin_fallback_when_not_on_path() {
  require_chezmoi || return 0
  require_lua || return 0
  mkdir -p "${HOME_DIR}/.cargo/bin"
  cp "${FAKE_BIN}/snipstop" "${HOME_DIR}/.cargo/bin/snipstop"
  printf 'snippets:\n  demo:\n    body: hello\n' >"${XDG_CONFIG_DIR}/snipstop/snippets.yml"

  render_hook
  run_hook "${EMPTY_BIN}:/usr/bin:/bin"
  assert_same "0" "$?"

  local expected_out="${XDG_CACHE_DIR}/nvim/snipstop/snippets.code-snippets"
  assert_hook_export_args "${expected_out}"
}

function test_hook_writes_empty_json_object_on_empty_catalog() {
  require_chezmoi || return 0
  FAKE_CATALOG_EMPTY=1
  printf 'snippets: {}\n' >"${XDG_CONFIG_DIR}/snipstop/snippets.yml"

  render_hook
  run_hook
  assert_same "0" "$?"
  local expected_out="${XDG_CACHE_DIR}/nvim/snipstop/snippets.code-snippets"
  assert_same "{}" "$(tr -d '\n' <"${expected_out}")"
}
