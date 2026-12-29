#!/bin/bash

################################################################################
# Tests for the alertctl shim that execs the fleet checkout's fleet/alertctl.  #
################################################################################

SCRIPT="$PWD/home/bin/executable_alertctl"

function set_up() {
  TEST_TMP="$(mktemp -d)"
  TEST_HOME="$TEST_TMP/home"
  mkdir -p "$TEST_HOME"
}

function tear_down() {
  python3 -c 'import shutil,sys; shutil.rmtree(sys.argv[1])' "$TEST_TMP"
}

function write_fake_tool() {
  local repo="$1"
  mkdir -p "$repo/fleet"
  cat >"$repo/fleet/alertctl" <<'EOF'
#!/bin/bash
printf 'fake alertctl:'
printf ' [%s]' "$@"
printf '\n'
exit 7
EOF
  chmod +x "$repo/fleet/alertctl"
}

function test_execs_default_checkout_with_arguments_and_exit_code() {
  write_fake_tool "$TEST_HOME/projects/github/bbugyi200/fleet"

  local output rc
  output="$(env -u FLEET_REPO HOME="$TEST_HOME" "$SCRIPT" diff athena --json 'two words' 2>&1)"
  rc=$?

  assert_equals 7 "$rc"
  assert_equals "fake alertctl: [diff] [athena] [--json] [two words]" "$output"
}

function test_fleet_repo_overrides_default_checkout() {
  write_fake_tool "$TEST_TMP/elsewhere"

  local output rc
  output="$(HOME="$TEST_HOME" FLEET_REPO="$TEST_TMP/elsewhere" "$SCRIPT" hosts 2>&1)"
  rc=$?

  assert_equals 7 "$rc"
  assert_equals "fake alertctl: [hosts]" "$output"
}

function test_missing_checkout_gives_friendly_error() {
  local output rc
  output="$(env -u FLEET_REPO HOME="$TEST_HOME" "$SCRIPT" status 2>&1)"
  rc=$?

  assert_equals 2 "$rc"
  assert_contains "no fleet checkout with fleet/alertctl at $TEST_HOME/projects/github/bbugyi200/fleet" "$output"
  assert_contains "https://github.com/bugyi-life/fleet" "$output"
  assert_contains "set FLEET_REPO" "$output"
}
