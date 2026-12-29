#!/bin/bash

#################################################################################
# Render Athena-only chezmoi templates as if hostname were Mac, Apollo or an   #
# unknown host so only the intended host acquires its Cargo wrapper, and only  #
# Athena and Apollo acquire the queue module both wrappers load.                #
#################################################################################

function render_ignore() {
  local host="$1"
  sed "s/\\.chezmoi\\.hostname/\"${host}\"/g" home/.chezmoiignore |
    chezmoi execute-template
}

function render_cargo() {
  local host="$1"
  sed "s/\\.chezmoi\\.hostname/\"${host}\"/g" home/dot_cargo/config.toml.tmpl |
    chezmoi execute-template
}

function test_apollo_gets_cargo_config_without_poseidon() {
  local rendered
  rendered="$(render_ignore apollo)"
  assert_not_contains ".cargo/config.toml" "${rendered}"
  assert_not_contains "bin/apollo-rustc-wrapper" "${rendered}"
  assert_not_contains "lib/rustc_queue.py" "${rendered}"
  assert_contains "bin/sase-rustc-wrapper" "${rendered}"
  assert_contains "lib/poseidon_cache.sh" "${rendered}"
  assert_contains "poseidon-cache-watch.timer" "${rendered}"
  assert_contains "poseidon-sccache.service" "${rendered}"
  assert_contains "bin/poseidon-sccache-server" "${rendered}"
  assert_contains ".config/sccache/config" "${rendered}"
}

function test_mac_ignores_poseidon_and_apollo_files() {
  local rendered
  rendered="$(render_ignore Kellys-MacBook-Pro)"
  assert_not_contains ".cargo/config.toml" "${rendered}"
  assert_contains "bin/poseidon-cache-watch" "${rendered}"
  assert_contains "sccache" "${rendered}"
  assert_contains "poseidon-cache-watch.timer" "${rendered}"
  assert_contains "poseidon-sccache.service" "${rendered}"
  assert_contains "bin/poseidon-sccache-server" "${rendered}"
  assert_contains "bin/sase-rustc-wrapper" "${rendered}"
  assert_contains "lib/poseidon_cache.sh" "${rendered}"
  assert_contains "bin/apollo-rustc-wrapper" "${rendered}"
  assert_contains "lib/rustc_queue.py" "${rendered}"
}

function test_macbook_renders_the_same_under_either_hostname() {
  assert_same "$(render_ignore Kellys-MacBook-Pro | grep -v '^$')" \
    "$(render_ignore hypnos | grep -v '^$')"
  assert_same "$(render_cargo Kellys-MacBook-Pro)" "$(render_cargo hypnos)"
}

function test_only_the_macbook_gets_its_sase_overlay() {
  local host entry=".config/sase/sase_kellys_mbp.yml"
  for host in Kellys-MacBook-Pro hypnos; do
    assert_not_contains "${entry}" "$(render_ignore "${host}")"
  done
  for host in athena apollo some-other-host; do
    assert_contains "${entry}" "$(render_ignore "${host}")"
  done
}

function test_athena_does_not_ignore_poseidon_files() {
  local rendered
  rendered="$(render_ignore athena)"
  assert_not_contains ".cargo/config.toml" "${rendered}"
  assert_not_contains "bin/sase-rustc-wrapper" "${rendered}"
  assert_not_contains "lib/poseidon_cache.sh" "${rendered}"
  assert_not_contains "poseidon-sccache" "${rendered}"
  assert_not_contains "lib/rustc_queue.py" "${rendered}"
  assert_contains "bin/apollo-rustc-wrapper" "${rendered}"
}

function test_unknown_host_ignores_both_wrappers_and_cargo() {
  local rendered
  rendered="$(render_ignore some-other-host)"
  assert_contains ".cargo/config.toml" "${rendered}"
  assert_contains "bin/sase-rustc-wrapper" "${rendered}"
  assert_contains "lib/poseidon_cache.sh" "${rendered}"
  assert_contains "bin/apollo-rustc-wrapper" "${rendered}"
  assert_contains "lib/rustc_queue.py" "${rendered}"
}

function test_cargo_config_renders_athena_and_mac_configs() {
  local athena apollo mac other
  athena="$(render_cargo athena)"
  apollo="$(render_cargo apollo)"
  mac="$(render_cargo Kellys-MacBook-Pro)"
  other="$(render_cargo some-other-host)"
  assert_contains "build-dir" "${athena}"
  assert_contains "cargo-{workspace-path-hash}" "${athena}"
  assert_contains "sase-rustc-wrapper" "${athena}"
  assert_not_contains "apollo-rustc-wrapper" "${athena}"
  assert_not_contains "target-dir" "${athena}"
  assert_contains "apollo-rustc-wrapper" "${apollo}"
  assert_contains "[build]" "${apollo}"
  assert_not_contains "sase-rustc-wrapper" "${apollo}"
  assert_not_contains "build-dir" "${apollo}"
  assert_not_contains "line-tables-only" "${apollo}"
  assert_contains "line-tables-only" "${mac}"
  assert_not_contains "build-dir" "${mac}"
  assert_not_contains "sase-rustc-wrapper" "${mac}"
  assert_not_contains "apollo-rustc-wrapper" "${mac}"
  assert_equals "" "${other}"
}

function test_only_athena_enables_the_sccache_service() {
  local template="home/.chezmoiscripts/run_onchange_after_enable_poseidon_sccache.sh.tmpl"
  local host rendered
  for host in athena apollo Kellys-MacBook-Pro some-other-host; do
    rendered="$(sed "s/\\.chezmoi\\.hostname/\"${host}\"/g" "${template}" |
      chezmoi --source "${PWD}/home" execute-template)"
    if [[ "${host}" == "athena" ]]; then
      assert_contains "systemctl --user restart poseidon-sccache.service" "${rendered}"
    else
      assert_empty "${rendered}"
    fi
  done
}
