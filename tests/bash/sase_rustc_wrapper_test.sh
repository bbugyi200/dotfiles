#!/bin/bash

#################################################################################
# Tests for the Athena rustc wrapper. Fake compilers and sccache record argv    #
# and exit status; Poseidon health is injected through test-only env vars.      #
#################################################################################

WRAPPER="${PWD}/home/bin/executable_sase-rustc-wrapper"

function set_up() {
  TEST_TMP="$(mktemp -d)"
  FAKE_BIN="${TEST_TMP}/bin"
  COMPILER_CALLS="${TEST_TMP}/compiler_calls.txt"
  SCCACHE_CALLS="${TEST_TMP}/sccache_calls.txt"
  CLIPPY_CALLS="${TEST_TMP}/clippy_calls.txt"
  mkdir -p "${FAKE_BIN}" "${TEST_TMP}/poseidon/sccache"
  chmod +x "${WRAPPER}"
  ln -s /usr/bin/dirname "${FAKE_BIN}/dirname"
  ln -s /usr/bin/pwd "${FAKE_BIN}/pwd"

  # Agents export both, and tests may run inside one.
  unset CARGO_TARGET_DIR CARGO_BUILD_BUILD_DIR POSEIDON_SCCACHE_ENABLED
  export POSEIDON_FAKE_LISTENING=1

  WRAPPER_OUT="${TEST_TMP}/wrapper.out"
  WRAPPER_ERR="${TEST_TMP}/wrapper.err"

  cat >"${FAKE_BIN}/rustc" <<EOF
#!/bin/bash
echo 1 >>"${COMPILER_CALLS}.n"
{
  printf '%s\n' "\$@"
} >>"${COMPILER_CALLS}"
echo "\$@" >>"${COMPILER_CALLS}.env"
{
  echo "CARGO_INCREMENTAL=\${CARGO_INCREMENTAL-unset}"
  echo "CARGO_TARGET_DIR=\${CARGO_TARGET_DIR-unset}"
  echo "CARGO_BUILD_BUILD_DIR=\${CARGO_BUILD_BUILD_DIR-unset}"
} >>"${COMPILER_CALLS}.cenv"
if [[ -n "\${FAKE_COMPILER_STDOUT+x}" ]]; then
  printf '%s' "\${FAKE_COMPILER_STDOUT}"
fi
if [[ -n "\${FAKE_COMPILER_STDERR+x}" ]]; then
  printf '%s' "\${FAKE_COMPILER_STDERR}" >&2
fi
exit "\${FAKE_COMPILER_EXIT:-0}"
EOF
  chmod +x "${FAKE_BIN}/rustc"

  cat >"${FAKE_BIN}/clippy-driver" <<EOF
#!/bin/bash
echo 1 >>"${CLIPPY_CALLS}.n"
{
  printf '%s\n' "\$@"
} >>"${CLIPPY_CALLS}"
echo "\$@" >>"${CLIPPY_CALLS}.env"
if [[ "\$1" == */* && -x "\$1" ]]; then
  compiler="\$1"
  shift
  exec "\$compiler" "\$@"
fi
exit "\${FAKE_COMPILER_EXIT:-0}"
EOF
  chmod +x "${FAKE_BIN}/clippy-driver"

  cat >"${FAKE_BIN}/sccache" <<EOF
#!/bin/bash
echo 1 >>"${SCCACHE_CALLS}.n"
{
  printf '%s\n' "\$@"
} >>"${SCCACHE_CALLS}"
{
  env | awk -F= '/^SCCACHE_|^AWS_/ {print}' | sort
  echo "CARGO_INCREMENTAL=\${CARGO_INCREMENTAL-unset}"
  echo "TMPDIR=\${TMPDIR-unset}"
  echo "CARGO_TARGET_DIR=\${CARGO_TARGET_DIR-unset}"
  echo "CARGO_BUILD_BUILD_DIR=\${CARGO_BUILD_BUILD_DIR-unset}"
  echo "CARGO_PROFILE_DEV_DEBUG=\${CARGO_PROFILE_DEV_DEBUG-unset}"
} >>"${SCCACHE_CALLS}.env"
if [[ -n "\${FAKE_SCCACHE_STDOUT+x}" ]]; then
  printf '%s' "\${FAKE_SCCACHE_STDOUT}"
fi
if [[ -n "\${FAKE_SCCACHE_STDERR+x}" ]]; then
  printf '%s' "\${FAKE_SCCACHE_STDERR}" >&2
fi
if [[ -n "\${FAKE_SCCACHE_EXIT+x}" ]]; then
  exit "\${FAKE_SCCACHE_EXIT}"
fi
compiler="\$1"
shift
exec "\$compiler" "\$@"
EOF
  chmod +x "${FAKE_BIN}/sccache"
}

function tear_down() {
  rm -rf "${TEST_TMP}"
}

function count_lines() {
  local file="$1"
  if [[ ! -f "${file}" ]]; then
    printf '0'
    return
  fi
  wc -l <"${file}" | tr -d '[:space:]'
}

function run_wrapper() {
  WRAPPER_RC=0
  : >"${WRAPPER_OUT}"
  : >"${WRAPPER_ERR}"
  PATH="${WRAPPER_PATH:-${FAKE_BIN}:${PATH}}" \
    POSEIDON_MOUNT="${TEST_TMP}/poseidon" \
    POSEIDON_SCCACHE_DIR="${TEST_TMP}/poseidon/sccache" \
    POSEIDON_SCCACHE_CONF="${TEST_TMP}/sccache.conf" \
    POSEIDON_SCCACHE_SOCK="${TEST_TMP}/poseidon/sccache/sccache.sock" \
    /bin/bash "${WRAPPER}" "${WRAPPER_COMPILER:-${FAKE_BIN}/rustc}" --crate-name demo src/lib.rs "$@" \
    >"${WRAPPER_OUT}" 2>"${WRAPPER_ERR}" || WRAPPER_RC=$?
}

function run_wrapper_clippy_chain() {
  WRAPPER_RC=0
  : >"${WRAPPER_OUT}"
  : >"${WRAPPER_ERR}"
  PATH="${WRAPPER_PATH:-${FAKE_BIN}:${PATH}}" \
    POSEIDON_MOUNT="${TEST_TMP}/poseidon" \
    POSEIDON_SCCACHE_DIR="${TEST_TMP}/poseidon/sccache" \
    POSEIDON_SCCACHE_CONF="${TEST_TMP}/sccache.conf" \
    POSEIDON_SCCACHE_SOCK="${TEST_TMP}/poseidon/sccache/sccache.sock" \
    /bin/bash "${WRAPPER}" "${FAKE_BIN}/clippy-driver" "${FAKE_BIN}/rustc" --crate-name demo src/lib.rs "$@" \
    >"${WRAPPER_OUT}" 2>"${WRAPPER_ERR}" || WRAPPER_RC=$?
}

function run_healthy_wrapper() {
  POSEIDON_FAKE_MOUNTED=1 \
    POSEIDON_FAKE_UUID=e0d96fde-be60-4f3b-bed7-3e9700060fdb \
    POSEIDON_FAKE_AVAIL=200000000000 \
    POSEIDON_FAKE_USED_PCT=1 \
    run_wrapper "$@"
}

function test_runs_real_compiler_when_mount_is_missing() {
  POSEIDON_FAKE_MOUNTED=0 run_wrapper
  assert_same "0" "${WRAPPER_RC}"
  assert_file_exists "${COMPILER_CALLS}"
  assert_file_not_exists "${SCCACHE_CALLS}"
  assert_contains "--crate-name" "$(cat "${COMPILER_CALLS}")"
}

function test_runs_real_compiler_when_uuid_mismatches() {
  POSEIDON_FAKE_MOUNTED=1 POSEIDON_FAKE_UUID=deadbeef run_wrapper
  assert_same "0" "${WRAPPER_RC}"
  assert_file_not_exists "${SCCACHE_CALLS}"
}

function test_runs_real_compiler_when_volume_is_a_symlink() {
  POSEIDON_FAKE_SYMLINK=1 POSEIDON_FAKE_MOUNTED=1 \
    POSEIDON_FAKE_UUID=e0d96fde-be60-4f3b-bed7-3e9700060fdb run_wrapper
  assert_same "0" "${WRAPPER_RC}"
  assert_file_not_exists "${SCCACHE_CALLS}"
}

function test_runs_real_compiler_at_80_percent() {
  POSEIDON_FAKE_MOUNTED=1 \
    POSEIDON_FAKE_UUID=e0d96fde-be60-4f3b-bed7-3e9700060fdb \
    POSEIDON_FAKE_AVAIL=50000000000 \
    POSEIDON_FAKE_USED_PCT=80 \
    run_wrapper
  assert_same "0" "${WRAPPER_RC}"
  assert_file_not_exists "${SCCACHE_CALLS}"
}

function test_runs_real_compiler_below_32g_floor() {
  POSEIDON_FAKE_MOUNTED=1 \
    POSEIDON_FAKE_UUID=e0d96fde-be60-4f3b-bed7-3e9700060fdb \
    POSEIDON_FAKE_AVAIL=30000000000 \
    POSEIDON_FAKE_USED_PCT=10 \
    run_wrapper
  assert_same "0" "${WRAPPER_RC}"
  assert_file_not_exists "${SCCACHE_CALLS}"
}

function test_uses_sccache_when_poseidon_is_healthy() {
  POSEIDON_FAKE_MOUNTED=1 \
    POSEIDON_FAKE_UUID=e0d96fde-be60-4f3b-bed7-3e9700060fdb \
    POSEIDON_FAKE_AVAIL=200000000000 \
    POSEIDON_FAKE_USED_PCT=1 \
    run_wrapper
  assert_same "0" "${WRAPPER_RC}"
  assert_file_exists "${SCCACHE_CALLS}"
  assert_contains "--crate-name" "$(cat "${COMPILER_CALLS}")"
  assert_same "1" "$(count_lines "${SCCACHE_CALLS}.n")"
  assert_same "1" "$(count_lines "${COMPILER_CALLS}.n")"
}

function test_propagates_compiler_failure() {
  FAKE_COMPILER_EXIT=3 \
    POSEIDON_FAKE_MOUNTED=1 \
    POSEIDON_FAKE_UUID=e0d96fde-be60-4f3b-bed7-3e9700060fdb \
    POSEIDON_FAKE_AVAIL=200000000000 \
    POSEIDON_FAKE_USED_PCT=1 \
    run_wrapper
  assert_same "3" "${WRAPPER_RC}"
  assert_same "1" "$(count_lines "${SCCACHE_CALLS}.n")"
  assert_same "1" "$(count_lines "${COMPILER_CALLS}.n")"
}

function test_normalizes_sccache_env_and_drops_remote_backend() {
  POSEIDON_FAKE_MOUNTED=1 \
    POSEIDON_FAKE_UUID=e0d96fde-be60-4f3b-bed7-3e9700060fdb \
    POSEIDON_FAKE_AVAIL=200000000000 \
    POSEIDON_FAKE_USED_PCT=1 \
    SCCACHE_BUCKET=other SCCACHE_DIR=/tmp/wrong AWS_SECRET_ACCESS_KEY=secret \
    run_wrapper
  assert_file_exists "${SCCACHE_CALLS}.env"
  assert_contains "SCCACHE_DIR=${TEST_TMP}/poseidon/sccache" "$(cat "${SCCACHE_CALLS}.env")"
  assert_contains "SCCACHE_IGNORE_SERVER_IO_ERROR=1" "$(cat "${SCCACHE_CALLS}.env")"
  assert_contains "TMPDIR=${TEST_TMP}/poseidon/sccache/tmp" "$(cat "${SCCACHE_CALLS}.env")"
  assert_not_contains "SCCACHE_BUCKET=other" "$(cat "${SCCACHE_CALLS}.env")"
  assert_not_contains "AWS_SECRET_ACCESS_KEY" "$(cat "${SCCACHE_CALLS}.env")"
}

function test_falls_back_when_sccache_is_missing() {
  rm -f "${FAKE_BIN}/sccache"
  POSEIDON_FAKE_MOUNTED=1 \
    POSEIDON_FAKE_UUID=e0d96fde-be60-4f3b-bed7-3e9700060fdb \
    POSEIDON_FAKE_AVAIL=200000000000 \
    POSEIDON_FAKE_USED_PCT=1 \
    WRAPPER_PATH="${FAKE_BIN}" \
    run_wrapper
  assert_same "0" "${WRAPPER_RC}"
  assert_file_exists "${COMPILER_CALLS}"
  assert_file_not_exists "${SCCACHE_CALLS}"
}

function test_metadata_incremental_runs_direct_skipping_sccache() {
  POSEIDON_FAKE_MOUNTED=1 \
    POSEIDON_FAKE_UUID=e0d96fde-be60-4f3b-bed7-3e9700060fdb \
    POSEIDON_FAKE_AVAIL=200000000000 \
    POSEIDON_FAKE_USED_PCT=1 \
    run_wrapper --emit=metadata "-Cincremental=${TEST_TMP}/inc"
  assert_same "0" "${WRAPPER_RC}"
  assert_file_exists "${COMPILER_CALLS}"
  assert_file_not_exists "${SCCACHE_CALLS}"
  assert_contains "incremental" "$(cat "${COMPILER_CALLS}")"
  assert_contains "--emit=metadata" "$(cat "${COMPILER_CALLS}")"
}

function test_metadata_incremental_two_word_flag_runs_direct() {
  POSEIDON_FAKE_MOUNTED=1 \
    POSEIDON_FAKE_UUID=e0d96fde-be60-4f3b-bed7-3e9700060fdb \
    POSEIDON_FAKE_AVAIL=200000000000 \
    POSEIDON_FAKE_USED_PCT=1 \
    run_wrapper --emit=metadata -C "incremental=${TEST_TMP}/inc"
  assert_same "0" "${WRAPPER_RC}"
  assert_file_exists "${COMPILER_CALLS}"
  assert_file_not_exists "${SCCACHE_CALLS}"
  assert_contains "incremental" "$(cat "${COMPILER_CALLS}")"
}

function test_codegen_incremental_strips_flag_before_sccache() {
  POSEIDON_FAKE_MOUNTED=1 \
    POSEIDON_FAKE_UUID=e0d96fde-be60-4f3b-bed7-3e9700060fdb \
    POSEIDON_FAKE_AVAIL=200000000000 \
    POSEIDON_FAKE_USED_PCT=1 \
    run_wrapper --emit=link "-Cincremental=${TEST_TMP}/inc"
  assert_same "0" "${WRAPPER_RC}"
  assert_file_exists "${SCCACHE_CALLS}"
  assert_file_exists "${COMPILER_CALLS}"
  assert_not_contains "incremental" "$(cat "${SCCACHE_CALLS}")"
  assert_not_contains "incremental" "$(cat "${COMPILER_CALLS}")"
  assert_contains "--emit=link" "$(cat "${COMPILER_CALLS}")"
}

function test_codegen_incremental_two_word_flag_is_stripped() {
  POSEIDON_FAKE_MOUNTED=1 \
    POSEIDON_FAKE_UUID=e0d96fde-be60-4f3b-bed7-3e9700060fdb \
    POSEIDON_FAKE_AVAIL=200000000000 \
    POSEIDON_FAKE_USED_PCT=1 \
    run_wrapper --emit=link -C "incremental=${TEST_TMP}/inc"
  assert_same "0" "${WRAPPER_RC}"
  assert_file_exists "${SCCACHE_CALLS}"
  assert_not_contains "incremental" "$(cat "${SCCACHE_CALLS}")"
  assert_not_contains "incremental" "$(cat "${COMPILER_CALLS}")"
}

function test_metadata_without_incremental_still_uses_sccache() {
  POSEIDON_FAKE_MOUNTED=1 \
    POSEIDON_FAKE_UUID=e0d96fde-be60-4f3b-bed7-3e9700060fdb \
    POSEIDON_FAKE_AVAIL=200000000000 \
    POSEIDON_FAKE_USED_PCT=1 \
    run_wrapper --emit=metadata
  assert_same "0" "${WRAPPER_RC}"
  assert_file_exists "${SCCACHE_CALLS}"
  assert_contains "--emit=metadata" "$(cat "${COMPILER_CALLS}")"
}

function test_clippy_driver_metadata_incremental_runs_direct() {
  POSEIDON_FAKE_MOUNTED=1 \
    POSEIDON_FAKE_UUID=e0d96fde-be60-4f3b-bed7-3e9700060fdb \
    POSEIDON_FAKE_AVAIL=200000000000 \
    POSEIDON_FAKE_USED_PCT=1 \
    WRAPPER_COMPILER="${FAKE_BIN}/clippy-driver" \
    run_wrapper --emit=metadata "-Cincremental=${TEST_TMP}/inc"
  assert_same "0" "${WRAPPER_RC}"
  assert_file_not_exists "${SCCACHE_CALLS}"
  assert_file_exists "${CLIPPY_CALLS}.env"
  assert_contains "incremental" "$(cat "${CLIPPY_CALLS}")"
}

function test_sccache_path_forces_cargo_incremental_off() {
  # Real sccache refuses even `rustc -vV` probes when CARGO_INCREMENTAL=1
  # is exported, so the cache leg must force it off.
  POSEIDON_FAKE_MOUNTED=1 \
    POSEIDON_FAKE_UUID=e0d96fde-be60-4f3b-bed7-3e9700060fdb \
    POSEIDON_FAKE_AVAIL=200000000000 \
    POSEIDON_FAKE_USED_PCT=1 \
    CARGO_INCREMENTAL=1 \
    run_wrapper
  assert_same "0" "${WRAPPER_RC}"
  assert_file_exists "${SCCACHE_CALLS}"
  assert_contains "CARGO_INCREMENTAL=0" "$(cat "${SCCACHE_CALLS}.env")"
}

function test_codegen_incremental_env_is_off_before_sccache() {
  POSEIDON_FAKE_MOUNTED=1 \
    POSEIDON_FAKE_UUID=e0d96fde-be60-4f3b-bed7-3e9700060fdb \
    POSEIDON_FAKE_AVAIL=200000000000 \
    POSEIDON_FAKE_USED_PCT=1 \
    CARGO_INCREMENTAL=1 \
    run_wrapper --emit=link "-Cincremental=${TEST_TMP}/inc"
  assert_same "0" "${WRAPPER_RC}"
  assert_file_exists "${SCCACHE_CALLS}"
  assert_not_contains "incremental" "$(cat "${SCCACHE_CALLS}")"
  assert_contains "CARGO_INCREMENTAL=0" "$(cat "${SCCACHE_CALLS}.env")"
}

function test_metadata_direct_preserves_cargo_incremental_env() {
  POSEIDON_FAKE_MOUNTED=1 \
    POSEIDON_FAKE_UUID=e0d96fde-be60-4f3b-bed7-3e9700060fdb \
    POSEIDON_FAKE_AVAIL=200000000000 \
    POSEIDON_FAKE_USED_PCT=1 \
    CARGO_INCREMENTAL=1 \
    run_wrapper --emit=metadata "-Cincremental=${TEST_TMP}/inc"
  assert_same "0" "${WRAPPER_RC}"
  assert_file_not_exists "${SCCACHE_CALLS}"
  assert_contains "CARGO_INCREMENTAL=1" "$(cat "${COMPILER_CALLS}.cenv")"
}

function test_clippy_driver_chain_metadata_incremental_runs_direct() {
  POSEIDON_FAKE_MOUNTED=1 \
    POSEIDON_FAKE_UUID=e0d96fde-be60-4f3b-bed7-3e9700060fdb \
    POSEIDON_FAKE_AVAIL=200000000000 \
    POSEIDON_FAKE_USED_PCT=1 \
    run_wrapper_clippy_chain --emit=metadata "-Cincremental=${TEST_TMP}/inc"
  assert_same "0" "${WRAPPER_RC}"
  assert_file_not_exists "${SCCACHE_CALLS}"
  assert_file_exists "${CLIPPY_CALLS}"
  assert_contains "incremental" "$(cat "${CLIPPY_CALLS}")"
  assert_file_exists "${COMPILER_CALLS}"
  assert_contains "incremental" "$(cat "${COMPILER_CALLS}")"
}

function test_falls_back_on_sccache_transport_failure() {
  FAKE_SCCACHE_EXIT=2 \
    FAKE_SCCACHE_STDERR="sccache: error: error communicating with server: Connection reset by peer" \
    FAKE_COMPILER_STDOUT="uncached-ok" \
    run_healthy_wrapper
  assert_same "0" "${WRAPPER_RC}"
  assert_same "1" "$(count_lines "${SCCACHE_CALLS}.n")"
  assert_same "1" "$(count_lines "${COMPILER_CALLS}.n")"
  assert_same "uncached-ok" "$(cat "${WRAPPER_OUT}")"
  assert_not_contains "sccache: error:" "$(cat "${WRAPPER_ERR}")"
}

function test_falls_back_on_sccache_fatal_server_failure() {
  FAKE_SCCACHE_EXIT=254 \
    FAKE_SCCACHE_STDERR="sccache: encountered fatal error"$'\n'"sccache: error: Failed to create temp dir /missing: No such file or directory" \
    FAKE_COMPILER_STDOUT="fatal-fallback" \
    run_healthy_wrapper
  assert_same "0" "${WRAPPER_RC}"
  assert_same "1" "$(count_lines "${SCCACHE_CALLS}.n")"
  assert_same "1" "$(count_lines "${COMPILER_CALLS}.n")"
  assert_same "fatal-fallback" "$(cat "${WRAPPER_OUT}")"
  assert_not_contains "sccache: error:" "$(cat "${WRAPPER_ERR}")"
  assert_not_contains "encountered fatal error" "$(cat "${WRAPPER_ERR}")"
}

function test_uncached_retry_propagates_compiler_failure() {
  FAKE_SCCACHE_EXIT=254 \
    FAKE_SCCACHE_STDOUT="sccache-out" \
    FAKE_SCCACHE_STDERR="sccache: error: Failed to create temp dir" \
    FAKE_COMPILER_EXIT=7 \
    FAKE_COMPILER_STDOUT="compiler-out" \
    FAKE_COMPILER_STDERR="compiler-err" \
    run_healthy_wrapper
  assert_same "7" "${WRAPPER_RC}"
  assert_same "1" "$(count_lines "${SCCACHE_CALLS}.n")"
  assert_same "1" "$(count_lines "${COMPILER_CALLS}.n")"
  assert_same "compiler-out" "$(cat "${WRAPPER_OUT}")"
  assert_same "compiler-err" "$(cat "${WRAPPER_ERR}")"
  assert_not_contains "sccache-out" "$(cat "${WRAPPER_OUT}")"
  assert_not_contains "sccache: error:" "$(cat "${WRAPPER_ERR}")"
}

function test_compiler_json_quoting_sccache_marker_does_not_retry() {
  local json='{"message":"cannot find value x","rendered":"error: sccache: error: Failed to create temp dir"}'
  FAKE_COMPILER_EXIT=1 \
    FAKE_COMPILER_STDERR="${json}" \
    run_healthy_wrapper --error-format=json
  assert_same "1" "${WRAPPER_RC}"
  assert_same "1" "$(count_lines "${SCCACHE_CALLS}.n")"
  assert_same "1" "$(count_lines "${COMPILER_CALLS}.n")"
  assert_same "${json}" "$(cat "${WRAPPER_ERR}")"
}

function test_cached_success_passes_sccache_output_through() {
  FAKE_SCCACHE_EXIT=0 \
    FAKE_SCCACHE_STDOUT="cached-stdout" \
    FAKE_SCCACHE_STDERR="cached-stderr" \
    run_healthy_wrapper
  assert_same "0" "${WRAPPER_RC}"
  assert_same "1" "$(count_lines "${SCCACHE_CALLS}.n")"
  assert_same "0" "$(count_lines "${COMPILER_CALLS}.n")"
  assert_same "cached-stdout" "$(cat "${WRAPPER_OUT}")"
  assert_same "cached-stderr" "$(cat "${WRAPPER_ERR}")"
}

function test_pins_durable_tmpdir_on_cache_volume() {
  run_healthy_wrapper
  assert_same "0" "${WRAPPER_RC}"
  assert_directory_exists "${TEST_TMP}/poseidon/sccache/tmp"
  assert_contains "TMPDIR=${TEST_TMP}/poseidon/sccache/tmp" "$(cat "${SCCACHE_CALLS}.env")"
  assert_contains "SCCACHE_IGNORE_SERVER_IO_ERROR=1" "$(cat "${SCCACHE_CALLS}.env")"
}

function test_runs_real_compiler_when_durable_tmpdir_uncreatable() {
  rm -rf "${TEST_TMP}/poseidon/sccache"
  touch "${TEST_TMP}/poseidon/sccache"
  FAKE_COMPILER_STDOUT="no-cache-tmp" \
    run_healthy_wrapper
  assert_same "0" "${WRAPPER_RC}"
  assert_same "0" "$(count_lines "${SCCACHE_CALLS}.n")"
  assert_same "1" "$(count_lines "${COMPILER_CALLS}.n")"
  assert_same "no-cache-tmp" "$(cat "${WRAPPER_OUT}")"
}

function test_per_agent_dirs_are_hidden_from_sccache() {
  CARGO_TARGET_DIR=/agent/target CARGO_BUILD_BUILD_DIR=/agent/build \
    CARGO_PROFILE_DEV_DEBUG=line-tables-only \
    run_healthy_wrapper
  assert_same "0" "${WRAPPER_RC}"
  assert_contains "CARGO_TARGET_DIR=unset" "$(cat "${SCCACHE_CALLS}.env")"
  assert_contains "CARGO_BUILD_BUILD_DIR=unset" "$(cat "${SCCACHE_CALLS}.env")"
  # Settings that change the output still reach the key.
  assert_contains "CARGO_PROFILE_DEV_DEBUG=line-tables-only" "$(cat "${SCCACHE_CALLS}.env")"
}

function test_uncached_fallback_keeps_per_agent_dirs() {
  FAKE_SCCACHE_EXIT=2 \
    FAKE_SCCACHE_STDERR="sccache: error: Timed out waiting for server startup" \
    CARGO_TARGET_DIR=/agent/target CARGO_BUILD_BUILD_DIR=/agent/build \
    run_healthy_wrapper
  assert_same "0" "${WRAPPER_RC}"
  assert_same "1" "$(count_lines "${SCCACHE_CALLS}.n")"
  assert_same "1" "$(count_lines "${COMPILER_CALLS}.n")"
  assert_contains "CARGO_TARGET_DIR=/agent/target" "$(cat "${COMPILER_CALLS}.cenv")"
  assert_contains "CARGO_BUILD_BUILD_DIR=/agent/build" "$(cat "${COMPILER_CALLS}.cenv")"
}

function test_direct_metadata_unit_keeps_per_agent_dirs() {
  CARGO_TARGET_DIR=/agent/target CARGO_BUILD_BUILD_DIR=/agent/build \
    run_healthy_wrapper --emit=metadata "-Cincremental=${TEST_TMP}/inc"
  assert_file_not_exists "${SCCACHE_CALLS}"
  assert_contains "CARGO_TARGET_DIR=/agent/target" "$(cat "${COMPILER_CALLS}.cenv")"
  assert_contains "CARGO_BUILD_BUILD_DIR=/agent/build" "$(cat "${COMPILER_CALLS}.cenv")"
}

function test_switch_skips_the_cache() {
  POSEIDON_SCCACHE_ENABLED=0 run_healthy_wrapper
  assert_same "0" "${WRAPPER_RC}"
  assert_file_not_exists "${SCCACHE_CALLS}"
  assert_same "1" "$(count_lines "${COMPILER_CALLS}.n")"
}

function test_runs_real_compiler_when_no_server_listens() {
  POSEIDON_FAKE_LISTENING=0 run_healthy_wrapper
  assert_same "0" "${WRAPPER_RC}"
  assert_file_not_exists "${SCCACHE_CALLS}"
  assert_same "1" "$(count_lines "${COMPILER_CALLS}.n")"
}

function test_client_cannot_start_its_own_server() {
  local log opened=no
  run_healthy_wrapper
  log="$(sed -n 's/^SCCACHE_ERROR_LOG=//p' "${SCCACHE_CALLS}.env")"
  assert_not_empty "${log}"
  # A server started by the client opens this log first and exits if it cannot.
  if (: >>"${log}") 2>/dev/null; then
    opened=yes
  fi
  assert_same "no" "${opened}"
}
