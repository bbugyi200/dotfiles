#!/bin/bash

#################################################################################
# Tests for pass_git_sync, the hourly password-store sync and the command       #
# `bob gkeep login` stores its token with. Each test gets a fake HOME, a bare   #
# "GitHub", this machine's store, and another machine's clone. Entries hold     #
# NUL bytes, so Git treats them as binary, like real encrypted entries.         #
#################################################################################

SCRIPT="${PWD}/home/bin/executable_pass_git_sync"
BOB_CONFIG="${PWD}/home/dot_config/bob/config.yml"
TOKEN="dummy-token-not-a-secret"
TOKEN_FILE="gkeep/master_token.gpg"

function set_up() {
  TEST_TMP="$(mktemp -d)"
  TEST_HOME="${TEST_TMP}/home"
  GITHUB="${TEST_TMP}/github.git"
  STORE="${TEST_HOME}/.password-store"
  OTHER="${TEST_TMP}/other"
  LOCK="${TEST_TMP}/lock"
  ERR_FILE="${TEST_TMP}/stderr"
  TOOLS="${TEST_TMP}/tools"
  RUN_LOCK_SECONDS=20
  mkdir -p "${TEST_HOME}/bin" "${TOOLS}"
  # The source file is not executable, and PATH must never reach the deployed
  # pass_git_sync or the real pass. So the runs see only these tools.
  cp "${SCRIPT}" "${TEST_HOME}/bin/pass_git_sync"
  chmod +x "${TEST_HOME}/bin/pass_git_sync"
  local tool path
  for tool in bash sh env git perl flock cat sed wc mkdir cp mv touch sleep; do
    path="$(type -P "${tool}")" && ln -s "${path}" "${TOOLS}/${tool}"
  done
  # The real machines turn on rerere.autoupdate, which can hide a conflict.
  printf '%s\n' '[user]' 'name = Test' 'email = test@example.com' \
    '[rerere]' 'enabled = true' 'autoupdate = true' \
    '[advice]' 'detachedHead = false' >"${TEST_HOME}/.gitconfig"

  t_git init -q --bare -b master "${GITHUB}"
  t_git clone -q "${GITHUB}" "${OTHER}" 2>/dev/null
  t_git -C "${OTHER}" checkout -q -B master
  commit_entry "${OTHER}" "${TOKEN_FILE}" "old"
  t_git -C "${OTHER}" push -q -u origin master
  t_git clone -q "${GITHUB}" "${STORE}"
}

function tear_down() {
  touch "${TEST_HOME}/release" 2>/dev/null
  rm -rf "${TEST_TMP}"
}

function t_git() {
  env -i HOME="${TEST_HOME}" PATH="${PATH}" GIT_CONFIG_NOSYSTEM=1 git "$@"
}

# commit_entry <clone> <file> <text>: commit one binary entry.
function commit_entry() {
  mkdir -p "$(dirname "$1/$2")"
  printf '\000%s\000' "$3" >"$1/$2"
  t_git -C "$1" add "$2"
  t_git -C "$1" commit -q -m "$3"
}

function push_from_other() {
  commit_entry "${OTHER}" "$1" "$2"
  t_git -C "${OTHER}" push -q origin master
}

function tip() {
  t_git -C "$1" rev-parse "${2:-master}"
}

function entry() {
  t_git -C "$1" show "$2:$3" | tr -d '\000'
}

# Runs a command with the environment cron and bob provide; sets RC and OUTPUT.
function run_with_env() {
  env -i HOME="${TEST_HOME}" PATH="${TEST_HOME}/bin:${TOOLS}" GIT_CONFIG_NOSYSTEM=1 \
    LOCK_FILE="${LOCK}" PASS_GIT_SYNC_LOCK_SECONDS="${RUN_LOCK_SECONDS}" \
    "$@" >"${TEST_TMP}/stdout" 2>"${ERR_FILE}"
  RC=$?
  OUTPUT="$(cat "${ERR_FILE}")"
}

function run_sync() {
  run_with_env "${BASH}" "${SCRIPT}" "$@" </dev/null
}

# Runs the exact string from the bob config the way bob does: through `sh -c`,
# with the token on stdin.
function run_store_command() {
  local command
  command="$(sed -n 's/^  token_store_command: //p' "${BOB_CONFIG}")"
  run_with_env sh -c "${command}" < <(printf '%s\n' "${TOKEN}")
}

# A stand-in for pass(1). It keeps what it reads from stdin in ~/received and
# commits a fake encrypted entry. $1 is shell code to run after reading stdin.
function write_pass_stub() {
  cat >"${TEST_HOME}/bin/pass" <<EOM
#!/bin/bash
printf '%s\n' "\$*" >>"\${HOME}/pass_args"
cat >"\${HOME}/received"
$1
cd "\${HOME}/.password-store" || exit 1
mkdir -p gkeep
printf '\\000new from this machine\\000' >${TOKEN_FILE}
git add ${TOKEN_FILE} && git commit -q -m "insert"
EOM
  chmod +x "${TEST_HOME}/bin/pass"
}

function assert_clean_store() {
  assert_empty "$(t_git -C "${STORE}" status --porcelain)"
  assert_same "master" "$(t_git -C "${STORE}" symbolic-ref --short HEAD)"
  assert_directory_not_exists "${STORE}/.git/rebase-merge"
  assert_directory_not_exists "${STORE}/.git/rebase-apply"
}

function assert_even() {
  assert_clean_store
  assert_same "$(tip "${GITHUB}")" "$(tip "${STORE}")"
}

function wait_for_file() {
  local i
  for ((i = 0; i < 200; i++)); do
    [[ -e "$1" ]] && return 0
    sleep 0.1
  done
  return 1
}

# Holds the lock from another process until ~/release exists.
function hold_lock() {
  perl -e '
    use Fcntl qw(:flock);
    open(my $lock, ">>", $ARGV[0]) or die;
    flock($lock, LOCK_EX) or die;
    open(my $held, ">", "$ARGV[1]/held") or die;
    close($held);
    for (1 .. 300) { last if -e "$ARGV[1]/release"; select(undef, undef, undef, 0.1); }
  ' "${LOCK}" "${TEST_HOME}" </dev/null >/dev/null 2>&1 &
  HOLDER_PID=$!
  wait_for_file "${TEST_HOME}/held"
}

#############################
#  Sync                     #
#############################
function test_even_store_stays_even() {
  local before
  before="$(tip "${STORE}")"
  run_sync

  assert_same "0" "${RC}"
  assert_contains "pulled 0, pushed 0" "${OUTPUT}"
  assert_empty "$(cat "${TEST_TMP}/stdout")"
  assert_same "${before}" "$(tip "${STORE}")"
  assert_even
}

function test_behind_store_pulls() {
  push_from_other "a.gpg" "a"
  run_sync

  assert_same "0" "${RC}"
  assert_contains "pulled 1, pushed 0" "${OUTPUT}"
  assert_file_exists "${STORE}/a.gpg"
  assert_even
}

function test_ahead_store_pushes_only_master() {
  commit_entry "${STORE}" "b.gpg" "b"
  t_git -C "${STORE}" branch backup/local
  run_sync

  assert_same "0" "${RC}"
  assert_contains "pulled 0, pushed 1" "${OUTPUT}"
  assert_same "b" "$(entry "${GITHUB}" master b.gpg)"
  assert_same "master" "$(t_git -C "${GITHUB}" for-each-ref --format='%(refname:short)')"
  assert_even
}

function test_diverged_in_different_files_rebases_and_pushes() {
  push_from_other "a.gpg" "a"
  commit_entry "${STORE}" "b.gpg" "b"
  run_sync

  assert_same "0" "${RC}"
  assert_contains "pulled 1, pushed 1" "${OUTPUT}"
  assert_same "a" "$(entry "${GITHUB}" master a.gpg)"
  assert_same "b" "$(entry "${GITHUB}" master b.gpg)"
  assert_even
}

function test_diverged_in_the_same_file_keeps_both_commits() {
  push_from_other "${TOKEN_FILE}" "theirs"
  commit_entry "${STORE}" "${TOKEN_FILE}" "mine"
  local mine theirs
  mine="$(tip "${STORE}")"
  theirs="$(tip "${GITHUB}")"
  run_sync

  assert_same "1" "${RC}"
  assert_contains "CONFLICT" "${OUTPUT}"
  assert_contains "  ${TOKEN_FILE}" "${OUTPUT}"
  assert_contains "git rebase origin/master" "${OUTPUT}"
  assert_clean_store
  assert_same "${mine}" "$(tip "${STORE}")"
  assert_same "${theirs}" "$(tip "${GITHUB}")"
  assert_same "${theirs}" "$(tip "${STORE}" origin/master)"
  assert_same "mine" "$(entry "${STORE}" "${mine}" "${TOKEN_FILE}")"
  assert_same "theirs" "$(entry "${STORE}" "${theirs}" "${TOKEN_FILE}")"
}

# Follows the printed advice for one side; $1 is --ours or --theirs.
function resolve_conflict_as_told() {
  push_from_other "${TOKEN_FILE}" "github"
  commit_entry "${STORE}" "${TOKEN_FILE}" "mine"
  run_sync
  assert_same "1" "${RC}"
  assert_contains "git checkout $1 -- <file> && git add -- <file>" "${OUTPUT}"
  assert_contains "git -c core.editor=true rebase --continue" "${OUTPUT}"

  t_git -C "${STORE}" rebase origin/master >/dev/null 2>&1
  t_git -C "${STORE}" checkout "$1" -- "${TOKEN_FILE}" 2>/dev/null
  t_git -C "${STORE}" add -- "${TOKEN_FILE}"
  t_git -C "${STORE}" -c core.editor=true rebase --continue >/dev/null 2>&1
  run_sync
  assert_same "0" "${RC}"
  assert_even
}

function test_conflict_advice_can_keep_the_github_version() {
  resolve_conflict_as_told --ours
  assert_same "github" "$(entry "${GITHUB}" master "${TOKEN_FILE}")"
}

function test_conflict_advice_can_keep_this_machines_version() {
  resolve_conflict_as_told --theirs
  assert_same "mine" "$(entry "${GITHUB}" master "${TOKEN_FILE}")"
}

# The pre-push hook runs after Git has read GitHub's tip, so another machine
# that pushes from it wins the race.
function write_racing_hook() {
  mkdir -p "${STORE}/.git/hooks"
  printf '%s\n' '#!/bin/sh' \
    "echo x >>'${TEST_TMP}/pushes'" \
    "[ \"\$(wc -l <'${TEST_TMP}/pushes')\" -le $1 ] || exit 0" \
    'unset GIT_DIR GIT_WORK_TREE GIT_INDEX_FILE GIT_PREFIX' \
    "cd '${OTHER}' && echo x >>race.gpg && git add race.gpg &&" \
    'git commit -q -m race && git pull -q --rebase && git push -q origin master' \
    >"${STORE}/.git/hooks/pre-push"
  chmod +x "${STORE}/.git/hooks/pre-push"
}

function test_push_race_repeats_the_cycle_once() {
  commit_entry "${STORE}" "b.gpg" "b"
  write_racing_hook 1
  run_sync

  assert_same "0" "${RC}"
  assert_contains "trying once more" "${OUTPUT}"
  assert_same "2" "$(wc -l <"${TEST_TMP}/pushes" | tr -d ' ')"
  assert_same "b" "$(entry "${GITHUB}" master b.gpg)"
  assert_same "x" "$(entry "${GITHUB}" master race.gpg)"
  assert_even
}

function test_push_race_lost_twice_fails_without_forcing() {
  commit_entry "${STORE}" "b.gpg" "b"
  write_racing_hook 9
  run_sync

  assert_same "1" "${RC}"
  assert_contains "could not push 1 commit(s)" "${OUTPUT}"
  assert_same "2" "$(wc -l <"${TEST_TMP}/pushes" | tr -d ' ')"
  assert_same "$(tip "${OTHER}")" "$(tip "${GITHUB}")"
  assert_clean_store
  assert_same "b" "$(entry "${STORE}" master b.gpg)"
}

function test_unreachable_remote_fails_and_keeps_local_commits() {
  commit_entry "${STORE}" "b.gpg" "b"
  local before
  before="$(tip "${STORE}")"
  t_git -C "${STORE}" remote set-url origin "${TEST_TMP}/missing.git"
  run_sync

  assert_same "1" "${RC}"
  assert_contains "missing.git" "${OUTPUT}"
  assert_contains "could not fetch from origin" "${OUTPUT}"
  assert_same "${before}" "$(tip "${STORE}")"
  assert_clean_store
}

function test_ssh_never_prompts_and_needs_no_agent() {
  t_git -C "${STORE}" remote set-url origin "git@github.invalid:me/store.git"
  # shellcheck disable=SC2016  # the stub expands these
  printf '%s\n' '#!/bin/sh' 'echo "$*" >>"${HOME}/ssh_args"' \
    'echo "Permission denied (publickey)." >&2' 'exit 255' >"${TEST_HOME}/bin/ssh"
  chmod +x "${TEST_HOME}/bin/ssh"
  run_sync

  assert_same "1" "${RC}"
  assert_contains "Permission denied (publickey)." "${OUTPUT}"
  assert_contains "BatchMode=yes" "$(cat "${TEST_HOME}/ssh_args")"
  assert_contains "ConnectTimeout=" "$(cat "${TEST_HOME}/ssh_args")"
}

function test_log_is_appended_to() {
  local log="${TEST_TMP}/job.log"
  printf 'earlier line\n' >"${log}"
  env -i HOME="${TEST_HOME}" PATH="${TEST_HOME}/bin:${TOOLS}" LOCK_FILE="${LOCK}" \
    "${BASH}" "${SCRIPT}" </dev/null >>"${log}" 2>&1

  assert_same "earlier line" "$(head -n 1 "${log}")"
  assert_contains "even with origin/master" "$(tail -n 1 "${log}")"
}

#############################
#  Stores it must not touch #
#############################
function test_existing_rebase_is_left_alone() {
  push_from_other "${TOKEN_FILE}" "theirs"
  commit_entry "${STORE}" "${TOKEN_FILE}" "mine"
  t_git -C "${STORE}" fetch -q
  t_git -C "${STORE}" -c rerere.enabled=false rebase origin/master >/dev/null 2>&1
  local head status
  head="$(tip "${STORE}" HEAD)"
  status="$(t_git -C "${STORE}" status --porcelain)"
  assert_directory_exists "${STORE}/.git/rebase-merge"
  run_sync

  assert_same "1" "${RC}"
  assert_contains "a Git operation is unfinished (rebase-merge)" "${OUTPUT}"
  assert_directory_exists "${STORE}/.git/rebase-merge"
  assert_same "${head}" "$(tip "${STORE}" HEAD)"
  assert_same "${status}" "$(t_git -C "${STORE}" status --porcelain)"
}

function test_dirty_store_is_refused() {
  push_from_other "a.gpg" "a"
  printf 'edited' >"${STORE}/${TOKEN_FILE}"
  local before
  before="$(tip "${STORE}")"
  run_sync

  assert_same "1" "${RC}"
  assert_contains "uncommitted changes" "${OUTPUT}"
  assert_contains "${TOKEN_FILE}" "${OUTPUT}"
  assert_same "${before}" "$(tip "${STORE}")"
  assert_same "edited" "$(cat "${STORE}/${TOKEN_FILE}")"
}

function test_other_branches_are_refused() {
  t_git -C "${STORE}" checkout -q -b topic
  commit_entry "${STORE}" "b.gpg" "b"
  run_sync
  assert_same "1" "${RC}"
  assert_contains "it is on topic, not master" "${OUTPUT}"

  t_git -C "${STORE}" checkout -q --detach
  run_sync
  assert_same "1" "${RC}"
  assert_contains "it is on a detached HEAD, not master" "${OUTPUT}"

  t_git -C "${STORE}" checkout -q master
  t_git -C "${STORE}" branch -q --unset-upstream
  run_sync
  assert_same "1" "${RC}"
  assert_contains "master does not track origin/master" "${OUTPUT}"
  assert_same "master" "$(t_git -C "${GITHUB}" for-each-ref --format='%(refname:short)')"
}

function test_missing_store_fails() {
  rm -rf "${STORE}"
  run_sync
  assert_same "1" "${RC}"
  assert_contains "is not a Git repository" "${OUTPUT}"
}

#############################
#  Lock                     #
#############################
function check_lock_is_waited_for() {
  commit_entry "${STORE}" "b.gpg" "b"
  hold_lock
  (
    sleep 1
    touch "${TEST_HOME}/release"
  ) &
  run_sync
  assert_file_exists "${TEST_HOME}/release"
  assert_same "0" "${RC}"
  assert_even
  wait "${HOLDER_PID}"
}

function check_busy_lock_fails() {
  commit_entry "${STORE}" "b.gpg" "b"
  hold_lock
  RUN_LOCK_SECONDS=1
  run_sync
  touch "${TEST_HOME}/release"

  assert_same "1" "${RC}"
  assert_contains "gave up after 1 seconds" "${OUTPUT}"
  assert_not_same "$(tip "${GITHUB}")" "$(tip "${STORE}")"
  wait "${HOLDER_PID}"
}

function require_flock() {
  if [[ ! -e "${TOOLS}/flock" ]]; then
    bashunit::skip "flock is not installed (the perl lock is tested instead)"
    return 1
  fi
}

function test_held_lock_is_waited_for() {
  require_flock || return 0
  check_lock_is_waited_for
}

function test_held_lock_is_waited_for_without_flock() {
  rm -f "${TOOLS}/flock"
  check_lock_is_waited_for
}

function test_busy_lock_fails() {
  require_flock || return 0
  check_busy_lock_fails
}

function test_busy_lock_fails_without_flock() {
  rm -f "${TOOLS}/flock"
  check_busy_lock_fails
}

#############################
#  --store-gkeep-token      #
#############################
function test_store_command_stores_and_pushes_the_token() {
  push_from_other "a.gpg" "a"
  write_pass_stub ""
  run_store_command

  assert_same "0" "${RC}"
  assert_same "${TOKEN}" "$(cat "${TEST_HOME}/received")"
  assert_same "insert -m -f gkeep/master_token" "$(cat "${TEST_HOME}/pass_args")"
  assert_same "new from this machine" "$(entry "${GITHUB}" master "${TOKEN_FILE}")"
  assert_not_contains "${TOKEN}" "${OUTPUT}$(cat "${TEST_TMP}/stdout")"
  assert_even
}

function test_store_command_stores_locally_when_github_is_unreachable() {
  write_pass_stub ""
  t_git -C "${STORE}" remote set-url origin "${TEST_TMP}/missing.git"
  run_store_command

  assert_same "0" "${RC}"
  assert_same "${TOKEN}" "$(cat "${TEST_HOME}/received")"
  assert_same "new from this machine" "$(entry "${STORE}" master "${TOKEN_FILE}")"
  assert_contains "the token is stored on this machine only" "${OUTPUT}"
  assert_clean_store

  # The hourly job pushes it once GitHub is back.
  t_git -C "${STORE}" remote set-url origin "${GITHUB}"
  run_sync
  assert_same "0" "${RC}"
  assert_same "new from this machine" "$(entry "${GITHUB}" master "${TOKEN_FILE}")"
}

function test_store_command_stores_locally_when_the_store_conflicts() {
  push_from_other "${TOKEN_FILE}" "theirs"
  commit_entry "${STORE}" "${TOKEN_FILE}" "mine"
  write_pass_stub ""
  run_store_command

  assert_same "0" "${RC}"
  assert_contains "CONFLICT" "${OUTPUT}"
  assert_same "new from this machine" "$(entry "${STORE}" master "${TOKEN_FILE}")"
  assert_same "theirs" "$(entry "${GITHUB}" master "${TOKEN_FILE}")"
  assert_clean_store
}

function test_store_command_fails_when_the_insert_fails() {
  write_pass_stub "exit 3"
  local before
  before="$(tip "${STORE}")"
  run_store_command

  assert_same "1" "${RC}"
  assert_contains "pass insert failed (exit 3)" "${OUTPUT}"
  assert_same "${before}" "$(tip "${STORE}")"
  assert_even
}

function test_store_command_leaves_an_unsafe_store_alone() {
  write_pass_stub ""
  printf 'edited' >"${STORE}/${TOKEN_FILE}"
  run_store_command

  assert_same "1" "${RC}"
  assert_contains "the token was not stored" "${OUTPUT}"
  assert_file_not_exists "${TEST_HOME}/pass_args"
}

function test_store_command_fails_when_the_lock_stays_busy() {
  write_pass_stub ""
  hold_lock
  RUN_LOCK_SECONDS=1
  run_store_command
  touch "${TEST_HOME}/release"

  assert_same "1" "${RC}"
  assert_file_not_exists "${TEST_HOME}/pass_args"
  wait "${HOLDER_PID}"
}

# The stub starts the hourly job in the middle of the insert, gives it a second,
# and records what it managed to say before the entry was committed.
function test_store_command_keeps_the_hourly_job_out_of_the_insert() {
  push_from_other "a.gpg" "a"
  # shellcheck disable=SC2016  # the stub expands these
  write_pass_stub '
(
  pass_git_sync </dev/null >/dev/null 2>"${HOME}/cron.err"
  echo "$?" >"${HOME}/cron.rc.tmp"
  mv "${HOME}/cron.rc.tmp" "${HOME}/cron.rc"
) >/dev/null 2>&1 &
sleep 1
cp "${HOME}/cron.err" "${HOME}/cron.err.during_insert"
[ ! -e "${HOME}/cron.rc" ] || touch "${HOME}/cron_ran_during_insert"
'
  run_store_command

  assert_same "0" "${RC}"
  assert_file_exists "${TEST_HOME}/cron.err.during_insert"
  assert_empty "$(cat "${TEST_HOME}/cron.err.during_insert")"
  assert_file_not_exists "${TEST_HOME}/cron_ran_during_insert"
  wait_for_file "${TEST_HOME}/cron.rc"
  assert_same "0" "$(cat "${TEST_HOME}/cron.rc")"
  assert_contains "pulled 0, pushed 0" "$(cat "${TEST_HOME}/cron.err")"
  assert_even
}

#############################
#  Usage                    #
#############################
function test_help_and_unknown_arguments() {
  run_sync --help
  assert_same "0" "${RC}"
  assert_contains "--store-gkeep-token" "$(cat "${TEST_TMP}/stdout")"

  run_sync --bogus
  assert_same "2" "${RC}"
  assert_contains "unknown argument: --bogus" "${OUTPUT}"
}
