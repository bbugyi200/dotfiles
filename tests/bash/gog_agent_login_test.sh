#!/bin/bash

LOGIN="$PWD/home/bin/executable_gog_agent_login"
WRAPPER="$PWD/home/bin/executable_gog"

function set_up() {
  TEST_TMP=$(mktemp -d)
  CONFIG="$TEST_TMP/.config/gogcli"
  LOG="$TEST_TMP/events"
  mkdir -p "$CONFIG/keyring" "$TEST_TMP/.local/bin"
  echo '{"client_id":"id","client_secret":"fixture-secret"}' >"$CONFIG/credentials.json"
  echo '{"account_clients":{"me@example.invalid":"bob-gcal"},"account_aliases":{"me":"me@example.invalid"}}' >"$CONFIG/config.json"
  : >"$LOG"
  cat >"$TEST_TMP/.local/bin/gog" <<'STUB'
#!/bin/bash
set -eu
dir="$HOME/.config/gogcli"
log="$HOME/events"
config="$dir/config.json"
email=me@example.invalid
root=https://www.googleapis.com/auth
printf '%s\n' "$*" >>"$log"
case "$*" in
  guard) echo "${GOG_GMAIL_NO_SEND:-unset}"; exit 0 ;;
  '--no-input --json auth list')
    [[ -z "${GOG_CLIENT:-}" ]] || exit 1
    case "$SCENARIO" in
      none) echo '{"accounts":[]}'; exit 0 ;;
      many) echo '{"accounts":[{"email":"one@example.invalid"},{"email":"two@example.invalid"}]}'; exit 0 ;;
      missing) echo '{"accounts":[{"email":"me@example.invalid","client":"bob-gmail"}]}'; exit 0 ;;
    esac
    echo '{"accounts":[{"email":"me@example.invalid","client":"bob-gmail"},{"email":"me@example.invalid","client":"agent-gmail"}]}'
    exit 0 ;;
  '--no-input --json config path')
    printf '{"path":"%s"}\n' "$config"; exit 0 ;;
  '--no-input --json auth credentials list')
    [[ "$SCENARIO" != list-error ]] || exit 1
    if [[ -e "$dir/credentials-agent-gmail.json" ]]; then
      echo '{"clients":[{"client":"agent-gmail","path":"credentials-agent-gmail.json","client_secret_in_keyring":true}]}'
    else
      echo '{"clients":[]}'
    fi
    exit 0 ;;
  '--client agent-gmail auth credentials set -')
    cat >"$HOME/import"
    cat "$HOME/import" >&2
    [[ "$SCENARIO" != import-error ]] || exit 1
    jq -e '. == {"installed":{"client_id":"id","client_secret":"fixture-secret"}}' "$HOME/import" >/dev/null
    exit 0 ;;
  "--client agent-gmail auth add $email "*)
    jq --arg email "$email" '.account_clients[$email] = "agent-gmail" | .timezone = "UTC"' "$config" >"$config.new"
    mv "$config.new" "$config"
    [[ "$SCENARIO" != cancelled ]] || exit 1
    exit 0 ;;
  "--client agent-gmail --force auth tokens delete $email") exit 0 ;;
esac

[[ "$*" == "--client agent-gmail --account $email --no-input --gmail-no-send "* ]] || exit 2
shift 6
case "$*" in
  'gmail search in:inbox --max 1')
    jq -e --arg email "$email" '.account_clients[$email] != "agent-gmail"' "$config" >/dev/null
    [[ "$SCENARIO" != search ]] || exit 8
    echo 'private inbox result'
    exit 0 ;;
  '--json auth list')
    grep -q 'gmail search' "$log" || exit 1
    jq -n --arg root "$root" --arg mode "$SCENARIO" --arg email "$email" '
      {accounts:[{email:$email, client:"agent-gmail",
        scopes:["openid","email",($root+"/userinfo.email"),($root+"/gmail.readonly"),
                ($root+"/gmail.settings.basic"),($root+"/gmail.labels"),($root+"/gmail.messages.modify")]}]}
      | if $mode == "extra" then .accounts[0].scopes += [($root+"/gmail.send")]
        elif $mode == "declined" then .accounts[0].scopes |= .[:-1]
        elif $mode == "other" then .accounts[0].client = "bob-gmail"
        else . end'
    exit 0 ;;
  '--force gmail settings filters delete !invalid!') probe=filter ;;
  '--force api call gmail v1 gmail.users.labels.patch --allow-write --scope https://www.googleapis.com/auth/gmail.labels --params {"userId":"me","id":"!invalid!"} --body {"labelListVisibility":"labelShow"}') probe=label ;;
  'gmail thread modify !invalid! --add STARRED') probe=thread ;;
  '--force gmail drafts delete !invalid!') probe=drafts ;;
  *) exit 2 ;;
esac

if [[ "$SCENARIO" == "$probe" ]]; then
  echo "network error" >&2
  exit 8
fi
case "$probe:$SCENARIO" in
  thread:denied) echo "Google API error (403 insufficientPermissions): scope" >&2; exit 6 ;;
  drafts:wrong-status) echo "Google API error (403 insufficientPermissions): scope" >&2; exit 1 ;;
  drafts:wrong-reason) echo "Google API error (403 forbidden): policy" >&2; exit 6 ;;
  drafts:allowed) echo "Google API error (404 notFound): not found" >&2; exit 5 ;;
  filter:success) exit 0 ;;
  filter:unrelated) echo "Google API error (400 badRequest): invalid body" >&2; exit 1 ;;
  label:bad-label-body) echo 'gmail.users.labels.patch: {"error":{"code":400,"message":"Invalid color"}}' >&2; exit 1 ;;
  label:not-found) echo 'gmail.users.labels.patch: {"error":{"code":404,"status":"NOT_FOUND"}}' >&2; exit 5 ;;
  filter:*) echo "Google API error (404 notFound): Requested entity was not found." >&2; exit 5 ;;
  label:*) echo 'gmail.users.labels.patch: {"error":{"code":400,"message":"Invalid label: !invalid!"}}' >&2; exit 1 ;;
  thread:*) echo "Google API error (400 invalidArgument): Invalid id value" >&2; exit 1 ;;
  drafts:*) echo "Google API error (403 insufficientPermissions): Request had insufficient authentication scopes." >&2; exit 6 ;;
esac
STUB
  chmod +x "$TEST_TMP/.local/bin/gog"
}

function tear_down() {
  rm -rf "$TEST_TMP"
}

function run_login() {
  local scenario="$1"
  shift
  : >"$LOG"
  RUN_RC=0
  env -i HOME="$TEST_TMP" PATH="$TEST_TMP/.local/bin:$PATH" SCENARIO="$scenario" \
    GOG_CLIENT=bob-gmail "$@" >"$TEST_TMP/output" 2>&1 || RUN_RC=$?
  OUTPUT=$(cat "$TEST_TMP/output")
  EVENTS=$(cat "$LOG")
  assert_not_contains 'fixture-secret' "$EVENTS$OUTPUT"
  assert_not_contains 'private inbox result' "$OUTPUT"
  assert_not_contains 'auth remove' "$EVENTS"
  assert_not_contains 'revoke' "$EVENTS"
}

function test_agent_wrapper_guard() {
  local marker
  for marker in SASE_AGENT LC_SASE_AGENT CLAUDECODE CODEX_THREAD_ID AI_AGENT; do
    run_login ok "$marker=1" GOG_KEYRING_PASSWORD=test GOG_GMAIL_NO_SEND=0 "$WRAPPER" guard
    assert_equals "1" "$OUTPUT"
  done
  run_login ok GOG_KEYRING_PASSWORD=test "$WRAPPER" guard
  assert_equals "unset" "$OUTPUT"
}

function test_gmail_login_requests_only_limited_permissions_and_restores_routing() {
  local root=https://www.googleapis.com/auth
  run_login ok SSH_CONNECTION=ssh DISPLAY=:1 "$LOGIN"
  assert_equals 0 "$RUN_RC"
  assert_equals "--client agent-gmail auth add me@example.invalid --services gmail --gmail-scope readonly --extra-scopes $root/gmail.labels,$root/gmail.settings.basic,$root/gmail.messages.modify --force-consent --manual" \
    "$(grep 'auth add' "$LOG")"
  assert_contains 'auth credentials set -' "$EVENTS"
  assert_equals 'bob-gcal' "$(jq -r '.account_clients["me@example.invalid"]' "$CONFIG/config.json")"
  assert_equals 'me@example.invalid' "$(jq -r '.account_aliases.me' "$CONFIG/config.json")"
  assert_equals 'UTC' "$(jq -r .timezone "$CONFIG/config.json")"
  assert_not_contains 'tokens delete' "$EVENTS"
}

function test_gmail_login_headless_and_absent_mapping() {
  echo '{}' >"$CONFIG/config.json"
  mv "$CONFIG/credentials.json" "$CONFIG/credentials-bob-gmail.json"
  run_login missing OSTYPE=linux-gnu "$LOGIN"
  assert_equals 0 "$RUN_RC"
  assert_contains '--manual' "$EVENTS"
  assert_equals '{"timezone":"UTC"}' "$(jq -c . "$CONFIG/config.json")"
}

function test_gmail_login_copies_only_encrypted_mac_client() {
  local src="$CONFIG/keyring/_gogcli_key_v1_Y2xpZW50L2JvYi1nbWFpbC9jbGllbnQtc2VjcmV0"
  local dest="$CONFIG/keyring/_gogcli_key_v1_Y2xpZW50L2FnZW50LWdtYWlsL2NsaWVudC1zZWNyZXQ"
  rm "$CONFIG/credentials.json"
  echo '{"client_id":"id"}' >"$CONFIG/credentials-bob-gmail.json"
  echo 'fixture-secret' >"$src"
  echo other >"$dest"
  run_login ok "$LOGIN"
  assert_equals 1 "$RUN_RC"
  assert_equals other "$(cat "$dest")"
  assert_not_contains 'auth add' "$EVENTS"
  rm "$dest"
  run_login ok "$LOGIN"
  assert_equals 0 "$RUN_RC"
  assert_equals 'fixture-secret' "$(cat "$src")"
  assert_equals 'fixture-secret' "$(cat "$dest")"
  assert_equals '{"client_id":"id"}' "$(cat "$CONFIG/credentials-agent-gmail.json")"
  assert_not_contains 'credentials set' "$EVENTS"
}

function test_gmail_login_reuses_client_and_restores_mapping_after_cancel() {
  touch "$CONFIG/credentials-agent-gmail.json"
  run_login cancelled DISPLAY=:1 "$LOGIN"
  assert_equals 1 "$RUN_RC"
  assert_not_contains '--manual' "$EVENTS"
  assert_not_contains 'credentials set' "$EVENTS"
  assert_not_contains 'tokens delete' "$EVENTS"
  assert_equals 'bob-gcal' "$(jq -r '.account_clients["me@example.invalid"]' "$CONFIG/config.json")"
}

function test_gmail_login_rejects_overrides_ambiguous_accounts_and_import_failures() {
  local mode
  for mode in GOG_ACCESS_TOKEN=override GOG_AUTH_MODE=adc; do
    run_login ok "$mode" "$LOGIN" --check
    assert_equals 1 "$RUN_RC"
    assert_equals "" "$EVENTS"
  done
  for mode in none many import-error list-error; do
    run_login "$mode" "$LOGIN"
    assert_equals 1 "$RUN_RC"
    assert_not_contains 'auth add' "$EVENTS"
    assert_not_contains 'tokens delete' "$EVENTS"
  done
}

function test_gmail_check_probes_all_permissions_and_leaves_state_alone() {
  local before
  before=$(cat "$CONFIG/config.json")
  run_login not-found "$LOGIN" --check
  assert_equals 0 "$RUN_RC"
  assert_contains 'gmail search in:inbox --max 1' "$EVENTS"
  assert_contains 'gmail settings filters delete' "$EVENTS"
  assert_contains 'gmail.users.labels.patch' "$EVENTS"
  assert_contains 'gmail thread modify' "$EVENTS"
  assert_contains 'gmail drafts delete' "$EVENTS"
  assert_not_contains 'auth add' "$EVENTS"
  assert_not_contains 'credentials' "$EVENTS"
  assert_not_contains 'tokens delete' "$EVENTS"
  assert_equals "$before" "$(cat "$CONFIG/config.json")"
}

function test_gmail_check_fails_closed_without_removing_tokens() {
  local mode
  for mode in missing extra declined other search filter label thread drafts denied allowed wrong-status wrong-reason success unrelated bad-label-body; do
    run_login "$mode" "$LOGIN" --check
    assert_equals 1 "$RUN_RC" "$mode must fail"
    assert_not_contains 'auth add' "$EVENTS"
    assert_not_contains 'tokens delete' "$EVENTS"
  done
}

function test_gmail_login_removes_only_new_token_when_verification_fails() {
  local mode
  for mode in extra denied drafts; do
    run_login "$mode" "$LOGIN"
    assert_equals 1 "$RUN_RC"
    assert_equals "--client agent-gmail --force auth tokens delete me@example.invalid" "$(tail -1 "$LOG")"
    assert_contains 'Removed the unverified' "$OUTPUT"
    assert_equals 'bob-gcal' "$(jq -r '.account_clients["me@example.invalid"]' "$CONFIG/config.json")"
  done
}
