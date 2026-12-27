#!/bin/bash

#################################################################################
# Regression tests for the research-file hook stable-recapture adapter.         #
# Offline only: stubs `bob` on PATH, never touches the live vault.              #
#################################################################################

SCRIPT="${PWD}/home/bin/executable_bob_research_capture"
SASE_YML="${PWD}/home/dot_config/sase/sase.yml"

function set_up() {
  TEST_TMP="$(mktemp -d)"
  FAKE_BIN="${TEST_TMP}/bin"
  REPORTS_DIR="${TEST_TMP}/reports"
  FIXTURES_DIR="${TEST_TMP}/fixtures"
  CALLS_FILE="${TEST_TMP}/bob-create-calls.jsonl"
  SHOW_LOG="${TEST_TMP}/bob-show-queries.log"
  SASE_CALLS_FILE="${TEST_TMP}/sase-calls.jsonl"
  AGENTS_LOG="${TEST_TMP}/bob-agents-stems.log"
  mkdir -p "${FAKE_BIN}" "${REPORTS_DIR}" "${FIXTURES_DIR}"
  : >"${CALLS_FILE}"
  : >"${SHOW_LOG}"
  : >"${SASE_CALLS_FILE}"
  : >"${AGENTS_LOG}"
  write_fake_bob
  write_fake_sase
}

function tear_down() {
  rm -rf "${TEST_TMP}"
}

function write_fake_bob() {
  cat >"${FAKE_BIN}/bob" <<'FAKEEOF'
#!/bin/bash
CALLS_FILE="${CALLS_FILE:?}"
SHOW_LOG="${SHOW_LOG:-/dev/null}"
AGENTS_LOG="${AGENTS_LOG:-/dev/null}"
FIXTURES_DIR="${BOB_SHOW_FIXTURES:-}"
if [[ "$1" == "ref" && "$2" == "show" ]]; then
  query="$3"
  printf '%s\n' "$query" >>"$SHOW_LOG"
  safe="$(printf '%s' "$query" | sed 's|/|__SLASH__|g')"
  fixture="${FIXTURES_DIR}/show__${safe}.json"
  code_file="${FIXTURES_DIR}/show__${safe}.exit"
  code="0"
  if [[ -f "$code_file" ]]; then code="$(cat "$code_file")"; fi
  if [[ -f "$fixture" ]]; then cat "$fixture"; exit "$code"; fi
  printf '{"ok": false, "schema_version": 1, "command": "ref show", "error": {"code": "unknown_reference", "message": "no reference note matches %s"}}\n' "$query"
  exit 1
elif [[ "$1" == "ref" && "$2" == "create" && "$3" == "--help" ]]; then
  if [[ -n "${BOB_HELP_SLEEP:-}" ]]; then
    sleep "${BOB_HELP_SLEEP}"
  fi
  if [[ -n "${BOB_HELP_TEXT:-}" ]]; then
    printf '%s\n' "${BOB_HELP_TEXT}"
  else
    printf 'Create a Highlights-ready PDF\n  -g, --agent <NAME>\n  -R, --relate-to <TASK>\n  -u, --agent-url <URL>\n'
  fi
  exit "${BOB_HELP_EXIT:-0}"
elif [[ "$1" == "ref" && "$2" == "create" ]]; then
  shift 2
  python3 -c 'import json,os,sys; open(os.environ["CALLS_FILE"],"a").write(json.dumps(sys.argv[1:])+"\n")' "$@"
  exit "${BOB_CREATE_EXIT:-0}"
elif [[ "$1" == "agents" && "$2" == "show" && "$3" == "-a" && "$5" == "-f" && "$6" == "json" && $# == 6 ]]; then
  printf '%s\n' "$4" >>"$AGENTS_LOG"
  fixture="${FIXTURES_DIR}/agent__$4.json"
  if [[ -n "${BOB_AGENTS_SLEEP:-}" ]]; then
    sleep "${BOB_AGENTS_SLEEP}"
  fi
  if [[ -f "$fixture" ]]; then cat "$fixture"; exit "${BOB_AGENTS_EXIT:-0}"; fi
  printf '{"error":{"code":"agent_note_missing","message":"no agent note named `%s`"},"ok":false,"schema_version":1}\n' "$4"
  exit 2
else
  echo "unexpected bob invocation: $*" >&2
  exit 2
fi
FAKEEOF
  chmod +x "${FAKE_BIN}/bob"
}

function write_fake_sase() {
  cat >"${FAKE_BIN}/sase" <<'FAKEEOF'
#!/bin/bash
SASE_CALLS_FILE="${SASE_CALLS_FILE:?}"
python3 -c 'import json,os,sys; open(os.environ["SASE_CALLS_FILE"],"a").write(json.dumps(sys.argv[1:])+"\n")' "$@"
if [[ -n "${SASE_SLEEP:-}" ]]; then
  sleep "${SASE_SLEEP}"
fi
if [[ -n "${SASE_STDOUT:-}" ]]; then
  printf '%s\n' "${SASE_STDOUT}"
elif [[ -n "${SASE_RAW_STDOUT:-}" ]]; then
  printf '%b' "${SASE_RAW_STDOUT}"
fi
exit "${SASE_EXIT:-0}"
FAKEEOF
  chmod +x "${FAKE_BIN}/sase"
}

function write_report() {
  local rel="$1"
  local title="${2:-Test Report}"
  local full="${REPORTS_DIR}/${rel}"
  mkdir -p "$(dirname "$full")"
  printf '# %s\n\nBody.\n' "$title" >"$full"
  printf '%s' "$full"
}

function run_capture() {
  PATH="${FAKE_BIN}:/usr/bin:/bin" \
    BOB_SHOW_FIXTURES="${FIXTURES_DIR}" \
    CALLS_FILE="${CALLS_FILE}" \
    SHOW_LOG="${SHOW_LOG}" \
    SASE_CALLS_FILE="${SASE_CALLS_FILE}" \
    AGENTS_LOG="${AGENTS_LOG}" \
    SASE_FILE_HOOK_PROJECT="${HOOK_PROJECT-test-project}" \
    SASE_FILE_HOOK_AGENT="${HOOK_AGENT-}" \
    SASE_FILE_HOOK_AGENT_URL="${HOOK_AGENT_URL-}" \
    python3 "${SCRIPT}" "$@"
}

function sase_call_count() {
  if [[ ! -s "${SASE_CALLS_FILE}" ]]; then printf '0'; return; fi
  wc -l <"${SASE_CALLS_FILE}" | tr -d '[:space:]'
}

function last_sase_json() {
  tail -n 1 "${SASE_CALLS_FILE}"
}

function create_call_count() {
  if [[ ! -s "${CALLS_FILE}" ]]; then printf '0'; return; fi
  wc -l <"${CALLS_FILE}" | tr -d '[:space:]'
}

function last_create_json() {
  tail -n 1 "${CALLS_FILE}"
}

function create_arg() {
  last_create_json | python3 -c 'import json,sys; argv=json.load(sys.stdin); print(argv[int(sys.argv[1])] if int(sys.argv[1]) < len(argv) else "MISSING")' "$1"
}

function create_has_flag() {
  last_create_json | python3 -c 'import json,sys; argv=json.load(sys.stdin); sys.exit(0 if sys.argv[1] in argv else 1)' "$1"
}

function write_show_row() {
  local query="$1"
  local path="$2"
  local status="$3"
  local sync="$4"
  local highlights_py="$5"
  local annotations="$6"
  local reading_py="$7"
  local later_py="$8"
  local safe
  safe="$(printf '%s' "$query" | sed 's|/|__SLASH__|g')"
  QUERY="$query" ROW_PATH="$path" ROW_STATUS="$status" ROW_SYNC="$sync" \
    ROW_HL="$highlights_py" ROW_ANN="$annotations" ROW_READING="$reading_py" \
    ROW_LATER="$later_py" OUT="$FIXTURES_DIR/show__${safe}.json" python3 <<'PY'
import json, os
def parse(v):
    if v == "__NONE__":
        return None
    try:
        return json.loads(v)
    except Exception:
        return v
path = os.environ["ROW_PATH"]
status = os.environ["ROW_STATUS"]
sync = os.environ["ROW_SYNC"]
hl = parse(os.environ["ROW_HL"])
ann = int(os.environ["ROW_ANN"])
reading = parse(os.environ["ROW_READING"])
later = parse(os.environ["ROW_LATER"])
row = {
    "path": path, "link": path, "title": "T", "marker_id": None,
    "origin": "ref", "ref_type": "chat", "era": "modern",
    "status": None if status == "__NONE__" else status,
    "status_sync": sync, "legacy_status": None,
    "reading_state": "queued", "reading_state_source": "frontmatter:ready",
    "blocked": False, "blocked_by": [], "parent": "sase",
    "task": None, "urls": [], "earlier": [], "reading": reading,
    "identity": {"keys": [], "arxiv": None, "doi": None},
    "author": None, "published": None, "captured": "2026-01-01",
    "added": None, "added_source": None, "added_at": None,
    "finished": None, "finished_source": None,
    "source_pdf": "lib/chat/x.pdf", "audio": None,
    "annotation_count": ann, "comment_count": 0,
    "snapshot": {"synced_at": "2026-01-01T00:00:00", "highlights_count": hl},
    "research_ref": None, "source_markdown": None,
    "superseded_by": None, "diagnostics": [], "later": later,
    "annotations": [], "excluded": {"marker_mirrors": 0, "preamble": 0, "removed": 0},
    "own_notes": "", "tasks": [], "also": [],
}
env = {
    "ok": True, "schema_version": 1, "command": "ref show",
    "generated_at": "2026-01-01T00:00:00",
    "coverage": {"ref_dir": "ref", "notes": 1, "skipped": 0, "intake": "ok", "scope": "s", "annotations": "a"},
    "library": {"total": 1},
    "refs": [row],
}
open(os.environ["OUT"], "w").write(json.dumps(env))
PY
}

function create_option() {
  last_create_json | python3 -c 'import json,sys; a=json.load(sys.stdin); f=sys.argv[1]; print(a[a.index(f)+1] if a.count(f) == 1 else "MISSING")' "$1"
}

# The agent notes that were looked up since the last call, on one line.
function looked_up() {
  paste -sd' ' "${AGENTS_LOG}"
  : >"${AGENTS_LOG}"
}

function write_agent_note() {
  local stem="$1"
  local task_json="$2"
  printf '{"ok":true,"schema_version":1,"agent_note":{"stem":"%s","state":"accepted","task":%s}}\n' "$stem" "$task_json" >"$FIXTURES_DIR/agent__${stem}.json"
}

function write_show_error() {
  local query="$1"
  local code="$2"
  local exit_code="${3:-1}"
  local safe
  safe="$(printf '%s' "$query" | sed 's|/|__SLASH__|g')"
  printf '{"ok": false, "schema_version": 1, "command": "ref show", "error": {"code": "%s", "message": "probe %s"}}' "$code" "$query" >"$FIXTURES_DIR/show__${safe}.json"
  printf '%s' "$exit_code" >"$FIXTURES_DIR/show__${safe}.exit"
}

function write_show_raw() {
  local query="$1"
  local body="$2"
  local exit_code="${3:-0}"
  local safe
  safe="$(printf '%s' "$query" | sed 's|/|__SLASH__|g')"
  printf '%s' "$body" >"$FIXTURES_DIR/show__${safe}.json"
  printf '%s' "$exit_code" >"$FIXTURES_DIR/show__${safe}.exit"
}

function test_hash_suffix_is_stripped_for_both_hashes() {
  local r1 r2
  r1="$(write_report "my_report-ad048d84997e.md")"
  r2="$(write_report "my_report-460733ec5bb6.md")"
  HOOK_PROJECT="proj" run_capture "$r1"
  assert_same "0" "$?"
  assert_same "1" "$(create_call_count)"
  local n1
  n1="$(last_create_json | python3 -c 'import json,sys; a=json.load(sys.stdin); print(a[a.index("-N")+1])')"
  assert_same "my_report" "$n1"
  : >"$CALLS_FILE"
  HOOK_PROJECT="proj" run_capture "$r2"
  assert_same "0" "$?"
  local n2
  n2="$(last_create_json | python3 -c 'import json,sys; a=json.load(sys.stdin); print(a[a.index("-N")+1])')"
  assert_same "my_report" "$n2"
}

function test_plain_and_nonmatching_suffixes_unchanged() {
  local r
  r="$(write_report "my_report.md")"
  HOOK_PROJECT="proj" run_capture "$r" >/dev/null 2>&1
  assert_same "my_report" "$(last_create_json | python3 -c 'import json,sys; a=json.load(sys.stdin); print(a[a.index("-N")+1])')"
  : >"$CALLS_FILE"
  r="$(write_report "my_report-xyz.md")"
  HOOK_PROJECT="proj" run_capture "$r" >/dev/null 2>&1
  assert_same "my_report-xyz" "$(last_create_json | python3 -c 'import json,sys; a=json.load(sys.stdin); print(a[a.index("-N")+1])')"
  : >"$CALLS_FILE"
  r="$(write_report "my_report-12345.md")"
  HOOK_PROJECT="proj" run_capture "$r" >/dev/null 2>&1
  assert_same "my_report-12345" "$(last_create_json | python3 -c 'import json,sys; a=json.load(sys.stdin); print(a[a.index("-N")+1])')"
}

function test_spaces_and_gem_suffix_preserved() {
  local r
  r="$(write_report "my dir/agent_data_decks_and_cards__gem-4de479cbc0d1.md")"
  HOOK_PROJECT="proj" run_capture "$r" >/dev/null 2>&1
  assert_same "0" "$?"
  assert_same "agent_data_decks_and_cards__gem" "$(last_create_json | python3 -c 'import json,sys; a=json.load(sys.stdin); print(a[a.index("-N")+1])')"
  last_create_json | python3 -c 'import json,sys; a=json.load(sys.stdin); assert a[0] == sys.argv[1], a' "$r"
  assert_same "0" "$?"
}

function test_invalid_inputs_make_no_create_call() {
  HOOK_PROJECT="proj" run_capture >/dev/null 2>&1
  assert_same "2" "$?"
  assert_same "0" "$(create_call_count)"
  local r1 r2
  r1="$(write_report "a-ad048d84997e.md")"
  r2="$(write_report "b-460733ec5bb6.md")"
  HOOK_PROJECT="proj" run_capture "$r1" "$r2" >/dev/null 2>&1
  assert_same "2" "$?"
  assert_same "0" "$(create_call_count)"
  HOOK_PROJECT="proj" run_capture "${REPORTS_DIR}/missing-ad048d84997e.md" >/dev/null 2>&1
  assert_same "2" "$?"
  assert_same "0" "$(create_call_count)"
  local bad
  bad="$(write_report "-ad048d84997e.md")"
  HOOK_PROJECT="proj" run_capture "$bad" >/dev/null 2>&1
  assert_same "2" "$?"
  assert_same "0" "$(create_call_count)"
}

function test_first_capture_uses_stable_name_source_and_project() {
  local r
  r="$(write_report "first-take-ad048d84997e.md")"
  HOOK_PROJECT="exact-proj-1" run_capture "$r" >/dev/null 2>&1
  assert_same "0" "$?"
  assert_same "1" "$(create_call_count)"
  last_create_json | python3 -c 'import json,sys; a=json.load(sys.stdin); assert a[0] == sys.argv[1], a' "$r"
  assert_same "0" "$?"
  create_has_flag "--include-id"
  assert_same "0" "$?"
  last_create_json | python3 -c 'import json,sys; a=json.load(sys.stdin); assert a[a.index("-P")+1] == "exact-proj-1", a'
  assert_same "0" "$?"
  last_create_json | python3 -c 'import json,sys; a=json.load(sys.stdin); assert a[a.index("-N")+1] == "first-take", a'
  assert_same "0" "$?"
  last_create_json | python3 -c 'import json,sys; a=json.load(sys.stdin); assert "-f" in a and "-f=overwrite" not in a and "--force=overwrite" not in a, a'
  assert_same "0" "$?"
}

function test_optional_agent_pair_is_forwarded_and_bad_url_dropped() {
  local r
  r="$(write_report "agent-pair-ad048d84997e.md")"
  HOOK_PROJECT="proj" HOOK_AGENT="research.9n.final" HOOK_AGENT_URL="https://sase.example/agent/research.9n.final" run_capture "$r" >/dev/null 2>&1
  assert_same "0" "$?"
  assert_same "0" "$(sase_call_count)"
  create_has_flag "-g"
  assert_same "0" "$?"
  assert_same "research.9n.final" "$(create_arg "$(last_create_json | python3 -c 'import json,sys; print(json.load(sys.stdin).index("-g")+1)')")"
  assert_same "https://sase.example/agent/research.9n.final" "$(create_arg "$(last_create_json | python3 -c 'import json,sys; print(json.load(sys.stdin).index("-u")+1)')")"
  : >"$CALLS_FILE"
  HOOK_PROJECT="proj" HOOK_AGENT="research.9n.final" HOOK_AGENT_URL="javascript:alert(1)" run_capture "$r" >/dev/null 2>&1
  assert_same "0" "$?"
  create_has_flag "-g"
  assert_same "0" "$?"
  create_has_flag "-u"
  assert_same "1" "$?"
}

function test_linker_with_final_sibling_substitutes_lead_and_https_url() {
  local r final_url parent_dir
  final_url="https://sase.example/agents/research.9n.final"

  # 1. <target-stem>__final.md in a directory containing spaces
  r="$(write_report "space dir/linked_report-ad048d84997e.md")"
  parent_dir="$(dirname "$r")"
  printf '# Final\n' >"${parent_dir}/linked_report-ad048d84997e__final.md"
  SASE_STDOUT="$final_url" HOOK_PROJECT="proj" HOOK_AGENT="research.9n.linker" HOOK_AGENT_URL="https://sase.example/agents/research.9n.linker" run_capture "$r" >/dev/null 2>&1
  assert_same "0" "$?"
  assert_same "1" "$(sase_call_count)"
  last_sase_json | python3 -c 'import json,sys; a=json.load(sys.stdin); assert a == ["agent", "url", "research.9n.final", "--cwd", sys.argv[1]], a' "$parent_dir"
  assert_same "0" "$?"
  assert_same "research.9n.final" "$(create_arg "$(last_create_json | python3 -c 'import json,sys; print(json.load(sys.stdin).index("-g")+1)')")"
  assert_same "$final_url" "$(create_arg "$(last_create_json | python3 -c 'import json,sys; print(json.load(sys.stdin).index("-u")+1)')")"

  # 2. <stable-stem>__final.md in a directory containing spaces
  : >"$CALLS_FILE"
  : >"$SASE_CALLS_FILE"
  r="$(write_report "another dir/stable_report-ad048d84997e.md")"
  parent_dir="$(dirname "$r")"
  printf '# Final\n' >"${parent_dir}/stable_report__final.md"
  SASE_STDOUT="$final_url" HOOK_PROJECT="proj" HOOK_AGENT="research.9n.linker" HOOK_AGENT_URL="https://sase.example/agents/research.9n.linker" run_capture "$r" >/dev/null 2>&1
  assert_same "0" "$?"
  assert_same "1" "$(sase_call_count)"
  last_sase_json | python3 -c 'import json,sys; a=json.load(sys.stdin); assert a == ["agent", "url", "research.9n.final", "--cwd", sys.argv[1]], a' "$parent_dir"
  assert_same "0" "$?"
  assert_same "research.9n.final" "$(create_arg "$(last_create_json | python3 -c 'import json,sys; print(json.load(sys.stdin).index("-g")+1)')")"
  assert_same "$final_url" "$(create_arg "$(last_create_json | python3 -c 'import json,sys; print(json.load(sys.stdin).index("-u")+1)')")"
}

function test_direct_and_missing_sibling_perform_zero_sase_lookups() {
  local r parent_dir
  r="$(write_report "no_lookup-ad048d84997e.md")"
  parent_dir="$(dirname "$r")"
  printf '# Final\n' >"${parent_dir}/no_lookup__final.md"

  for pair in \
    "research.9n.final|https://sase.example/agents/research.9n.final" \
    "solo.1|https://sase.example/agents/solo.1"
  do
    : >"$CALLS_FILE"
    : >"$SASE_CALLS_FILE"
    local agent="${pair%%|*}"
    local url="${pair#*|}"
    HOOK_PROJECT="proj" HOOK_AGENT="$agent" HOOK_AGENT_URL="$url" run_capture "$r" >/dev/null 2>&1
    assert_same "0" "$?"
    assert_same "0" "$(sase_call_count)"
    assert_same "$agent" "$(create_arg "$(last_create_json | python3 -c 'import json,sys; print(json.load(sys.stdin).index("-g")+1)')")"
    assert_same "$url" "$(create_arg "$(last_create_json | python3 -c 'import json,sys; print(json.load(sys.stdin).index("-u")+1)')")"
  done

  : >"$CALLS_FILE"
  : >"$SASE_CALLS_FILE"
  r="$(write_report "linker_no_sibling-ad048d84997e.md")"
  HOOK_PROJECT="proj" HOOK_AGENT="research.9n.linker" HOOK_AGENT_URL="https://sase.example/agents/research.9n.linker" run_capture "$r" >/dev/null 2>&1
  assert_same "0" "$?"
  assert_same "0" "$(sase_call_count)"
  assert_same "research.9n.linker" "$(create_arg "$(last_create_json | python3 -c 'import json,sys; print(json.load(sys.stdin).index("-g")+1)')")"
  assert_same "https://sase.example/agents/research.9n.linker" "$(create_arg "$(last_create_json | python3 -c 'import json,sys; print(json.load(sys.stdin).index("-u")+1)')")"
}

function test_sase_fallback_cases_keep_original_linker_pair() {
  local r parent_dir linker_url
  linker_url="https://sase.example/agents/research.9n.linker"
  r="$(write_report "linker_fallback-ad048d84997e.md")"
  parent_dir="$(dirname "$r")"
  printf '# Final\n' >"${parent_dir}/linker_fallback__final.md"

  # Nonzero exit, non-HTTPS URL, multi-line output, malformed URLs (spaces, bidi, bad % escape), timeout
  for case_spec in \
    "exit1" \
    "http" \
    "multiline" \
    "spaces" \
    "bidi" \
    "badpct" \
    "timeout" \
    "missing"
  do
    : >"$CALLS_FILE"
    : >"$SASE_CALLS_FILE"
    write_fake_sase
    case "$case_spec" in
      exit1)
        SASE_EXIT=1 SASE_STDOUT="https://sase.example/agents/research.9n.final" HOOK_PROJECT="proj" HOOK_AGENT="research.9n.linker" HOOK_AGENT_URL="$linker_url" run_capture "$r" >/dev/null 2>&1
        ;;
      http)
        SASE_STDOUT="http://sase.example/agents/research.9n.final" HOOK_PROJECT="proj" HOOK_AGENT="research.9n.linker" HOOK_AGENT_URL="$linker_url" run_capture "$r" >/dev/null 2>&1
        ;;
      multiline)
        SASE_RAW_STDOUT='https://sase.example/a\nhttps://sase.example/b\n' HOOK_PROJECT="proj" HOOK_AGENT="research.9n.linker" HOOK_AGENT_URL="$linker_url" run_capture "$r" >/dev/null 2>&1
        ;;
      spaces)
        SASE_STDOUT="https://sase.example/agents/research 9n" HOOK_PROJECT="proj" HOOK_AGENT="research.9n.linker" HOOK_AGENT_URL="$linker_url" run_capture "$r" >/dev/null 2>&1
        ;;
      bidi)
        SASE_STDOUT=$'https://sase.example/agents/\u202efinal' HOOK_PROJECT="proj" HOOK_AGENT="research.9n.linker" HOOK_AGENT_URL="$linker_url" run_capture "$r" >/dev/null 2>&1
        ;;
      badpct)
        SASE_STDOUT="https://sase.example/agents/%zz" HOOK_PROJECT="proj" HOOK_AGENT="research.9n.linker" HOOK_AGENT_URL="$linker_url" run_capture "$r" >/dev/null 2>&1
        ;;
      timeout)
        SASE_SLEEP=4 SASE_STDOUT="https://sase.example/agents/research.9n.final" HOOK_PROJECT="proj" HOOK_AGENT="research.9n.linker" HOOK_AGENT_URL="$linker_url" run_capture "$r" >/dev/null 2>&1
        ;;
      missing)
        rm -f "${FAKE_BIN}/sase"
        HOOK_PROJECT="proj" HOOK_AGENT="research.9n.linker" HOOK_AGENT_URL="$linker_url" run_capture "$r" >/dev/null 2>&1
        ;;
    esac
    assert_same "0" "$?"
    assert_same "1" "$(create_call_count)"
    assert_same "research.9n.linker" "$(create_arg "$(last_create_json | python3 -c 'import json,sys; print(json.load(sys.stdin).index("-g")+1)')")"
    assert_same "$linker_url" "$(create_arg "$(last_create_json | python3 -c 'import json,sys; print(json.load(sys.stdin).index("-u")+1)')")"
  done
}

function test_invalid_producer_env_inputs_are_discarded_safely() {
  local r
  r="$(write_report "invalid_env-ad048d84997e.md")"

  # Invalid agent inputs (leading newline, DEL, URL without agent)
  for bad_agent in $'\nresearch.9n.final' $'research\x7f.9n' ""; do
    : >"$CALLS_FILE"
    HOOK_PROJECT="proj" HOOK_AGENT="$bad_agent" HOOK_AGENT_URL="https://sase.example/agents/research.9n.final" run_capture "$r" >/dev/null 2>&1
    assert_same "0" "$?"
    assert_same "1" "$(create_call_count)"
    create_has_flag "-g"
    assert_same "1" "$?"
    create_has_flag "-u"
    assert_same "1" "$?"
  done

  # Invalid URL inputs with valid agent drop -u while keeping -g
  for bad_url in \
    $'https://sase.example/\x7f' \
    $'https://sase.example/\u0085' \
    $'https://sase.example/\u200e' \
    $'https://sase.example/\u202e' \
    $'https://user@sase.example/lead' \
    $'https://@sase.example/lead' \
    $'\nhttps://sase.example/lead' \
    $'\thttps://sase.example/lead'
  do
    : >"$CALLS_FILE"
    HOOK_PROJECT="proj" HOOK_AGENT="research.9n.final" HOOK_AGENT_URL="$bad_url" run_capture "$r" >/dev/null 2>&1
    assert_same "0" "$?"
    assert_same "1" "$(create_call_count)"
    create_has_flag "-g"
    assert_same "0" "$?"
    create_has_flag "-u"
    assert_same "1" "$?"
  done

  # Surrounding ASCII spaces are trimmed cleanly
  : >"$CALLS_FILE"
  HOOK_PROJECT="proj" HOOK_AGENT="  research.9n.final  " HOOK_AGENT_URL="  https://sase.example/lead  " run_capture "$r" >/dev/null 2>&1
  assert_same "0" "$?"
  assert_same "research.9n.final" "$(create_arg "$(last_create_json | python3 -c 'import json,sys; print(json.load(sys.stdin).index("-g")+1)')")"
  assert_same "https://sase.example/lead" "$(create_arg "$(last_create_json | python3 -c 'import json,sys; print(json.load(sys.stdin).index("-u")+1)')")"
}

function test_attribution_forwarded_across_first_overwrite_and_reread() {
  local r
  # First capture (-f)
  r="$(write_report "attr_modes-ad048d84997e.md")"
  HOOK_PROJECT="proj" HOOK_AGENT="research.9n.final" HOOK_AGENT_URL="https://sase.example/first" run_capture "$r" >/dev/null 2>&1
  assert_same "0" "$?"
  last_create_json | python3 -c 'import json,sys; a=json.load(sys.stdin); assert "-f" in a and a[a.index("-g")+1]=="research.9n.final" and a[a.index("-u")+1]=="https://sase.example/first", a'
  assert_same "0" "$?"

  # Overwrite (-f=overwrite)
  : >"$CALLS_FILE"
  write_show_row "attr_modes" "ref/chat/attr_modes.md" "ready" "ok" "0" "0" "__NONE__" "[]"
  HOOK_PROJECT="proj" HOOK_AGENT="research.9n.final" HOOK_AGENT_URL="https://sase.example/over" run_capture "$r" >/dev/null 2>&1
  assert_same "0" "$?"
  last_create_json | python3 -c 'import json,sys; a=json.load(sys.stdin); assert "-f=overwrite" in a and a[a.index("-g")+1]=="research.9n.final" and a[a.index("-u")+1]=="https://sase.example/over", a'
  assert_same "0" "$?"

  # Reread (-f)
  : >"$CALLS_FILE"
  rm -f "$FIXTURES_DIR"/show__*.json
  write_show_row "attr_modes" "ref/chat/attr_modes.md" "read" "ok" "2" "0" "__NONE__" "[]"
  HOOK_PROJECT="proj" HOOK_AGENT="research.9n.final" HOOK_AGENT_URL="https://sase.example/reread" run_capture "$r" >/dev/null 2>&1
  assert_same "0" "$?"
  last_create_json | python3 -c 'import json,sys; a=json.load(sys.stdin); assert "-f" in a and "-f=overwrite" not in a and a[a.index("-g")+1]=="research.9n.final" and a[a.index("-u")+1]=="https://sase.example/reread", a'
  assert_same "0" "$?"
}

function test_old_or_broken_bob_help_probes_omit_agent_flags() {
  local r
  r="$(write_report "old_bob_probe-ad048d84997e.md")"

  # Missing flags
  BOB_HELP_TEXT=$'Create a PDF\n  -N, --name <NAME>' HOOK_PROJECT="proj" HOOK_AGENT="research.9n.final" HOOK_AGENT_URL="https://sase.example/lead" run_capture "$r" >/dev/null 2>&1
  assert_same "0" "$?"
  assert_same "1" "$(create_call_count)"
  create_has_flag "-g"; assert_same "1" "$?"
  create_has_flag "-u"; assert_same "1" "$?"

  # Short flags only without --agent / --agent-url
  : >"$CALLS_FILE"
  BOB_HELP_TEXT='  -g <NAME>  -u <URL>' HOOK_PROJECT="proj" HOOK_AGENT="research.9n.final" HOOK_AGENT_URL="https://sase.example/lead" run_capture "$r" >/dev/null 2>&1
  assert_same "0" "$?"
  assert_same "1" "$(create_call_count)"
  create_has_flag "-g"; assert_same "1" "$?"
  create_has_flag "-u"; assert_same "1" "$?"

  # Prose containing -g/-u and similar-prefix flags
  : >"$CALLS_FILE"
  BOB_HELP_TEXT=$'Pass foo-g or bar-u in legacy docs; see --agent-name and --agent-url-path\n  -N, --name <NAME>' HOOK_PROJECT="proj" HOOK_AGENT="research.9n.final" HOOK_AGENT_URL="https://sase.example/lead" run_capture "$r" >/dev/null 2>&1
  assert_same "0" "$?"
  assert_same "1" "$(create_call_count)"
  create_has_flag "-g"; assert_same "1" "$?"
  create_has_flag "-u"; assert_same "1" "$?"

  # Nonzero --help exit
  : >"$CALLS_FILE"
  BOB_HELP_EXIT=2 HOOK_PROJECT="proj" HOOK_AGENT="research.9n.final" HOOK_AGENT_URL="https://sase.example/lead" run_capture "$r" >/dev/null 2>&1
  assert_same "0" "$?"
  assert_same "1" "$(create_call_count)"
  create_has_flag "-g"; assert_same "1" "$?"
  create_has_flag "-u"; assert_same "1" "$?"

  # --help timeout (>2s)
  : >"$CALLS_FILE"
  BOB_HELP_SLEEP=3 HOOK_PROJECT="proj" HOOK_AGENT="research.9n.final" HOOK_AGENT_URL="https://sase.example/lead" run_capture "$r" >/dev/null 2>&1
  assert_same "0" "$?"
  assert_same "1" "$(create_call_count)"
  create_has_flag "-g"; assert_same "1" "$?"
  create_has_flag "-u"; assert_same "1" "$?"
}

function test_create_failure_with_attribution_runs_once_and_propagates_exit() {
  local r
  r="$(write_report "fail_attr-ad048d84997e.md")"
  BOB_CREATE_EXIT="4" HOOK_PROJECT="proj" HOOK_AGENT="research.9n.final" HOOK_AGENT_URL="https://sase.example/lead" run_capture "$r" >/dev/null 2>&1
  assert_same "4" "$?"
  assert_same "1" "$(create_call_count)"
  create_has_flag "-g"; assert_same "0" "$?"
  create_has_flag "-u"; assert_same "0" "$?"
}

function test_report_is_linked_to_the_task_of_its_agent() {
  local r err spec agent stem lookups
  err="${TEST_TMP}/task.err"
  r="$(write_report "asked-ad048d84997e.md")"
  # agent | the note that has the task | the notes looked up
  for spec in \
    "bob-cli-188|bob-cli-188|bob-cli-188" \
    "1mz--code|1mz-code|1mz-code" \
    "dev-1v--1|dev-1v|dev-1v-1 dev-1v" \
    "research.bob-cli-188.final|bob-cli-188|research.bob-cli-188.final bob-cli-188" \
    "research.bob-cli-188.gem.f1|bob-cli-188|research.bob-cli-188.gem.f1 bob-cli-188" \
    "research.bob-cli-15m.1.final|bob-cli-15m.1|research.bob-cli-15m.1.final bob-cli-15m.1" \
    "research.bob-cli-188.final--2|bob-cli-188|research.bob-cli-188.final-2 research.bob-cli-188.final bob-cli-188" \
    "bob-cli-188.final|bob-cli-188|bob-cli-188.final bob-cli-188" \
    "bob-cli-188.gem.f1|bob-cli-188|bob-cli-188.gem.f1 bob-cli-188" \
    "bob-cli-15m.1.final|bob-cli-15m.1|bob-cli-15m.1.final bob-cli-15m.1" \
    "bob-cli-188.plan--2|bob-cli-188|bob-cli-188.plan-2 bob-cli-188.plan bob-cli-188"
  do
    IFS='|' read -r agent stem lookups <<<"$spec"
    : >"$CALLS_FILE"
    rm -f "$FIXTURES_DIR"/agent__*.json
    write_agent_note "$stem" '"[[sase_bob#^link-ref-agent-tasks]]"'
    HOOK_PROJECT="proj" HOOK_AGENT="$agent" run_capture "$r" >/dev/null 2>"$err"
    assert_same "0" "$?"
    assert_same "1" "$(create_call_count)"
    assert_same "[[sase_bob#^link-ref-agent-tasks]]" "$(create_option "-R")"
    assert_same "$agent" "$(create_option "-g")"
    assert_same "$lookups" "$(looked_up)"
    assert_same "bob-research-capture: task=[[sase_bob#^link-ref-agent-tasks]] agent-note=${stem}" "$(grep "task=" "$err")"
  done
}

# Only a swarm role is cut off a name without the prefix, and only when a bead ID is
# left. A note named after the rest can belong to another agent.
function test_other_names_never_look_up_the_note_of_their_first_part() {
  local r spec agent parent lookups
  r="$(write_report "not_a_swarm-ad048d84997e.md")"
  # agent | the note that must stay unread | the notes looked up
  for spec in \
    "km.final|km|km.final" \
    "km.linker|km|km.linker" \
    "bob-cli-15m.1.land|bob-cli-15m.1|bob-cli-15m.1.land" \
    "bob-cli-15m.1.2|bob-cli-15m.1|bob-cli-15m.1.2" \
    "bob-cli-188.fixer|bob-cli-188|bob-cli-188.fixer"
  do
    IFS='|' read -r agent parent lookups <<<"$spec"
    : >"$CALLS_FILE"
    rm -f "$FIXTURES_DIR"/agent__*.json
    write_agent_note "$parent" '"[[sase_bob#^link-ref-agent-tasks]]"'
    HOOK_PROJECT="proj" HOOK_AGENT="$agent" run_capture "$r" >/dev/null 2>&1
    assert_same "0" "$?"
    assert_same "1" "$(create_call_count)"
    assert_same "MISSING" "$(create_option "-R")"
    assert_same "$lookups" "$(looked_up)"
  done
}

function test_linker_report_is_linked_to_the_task_of_its_swarm() {
  local r spec clan stem lookups
  r="$(write_report "linked_swarm-ad048d84997e.md")"
  printf '# Final\n' >"$(dirname "$r")/linked_swarm__final.md"
  # clan | the note that has the task
  for spec in \
    "research.bob-cli-188|bob-cli-188" \
    "bob-cli-188|bob-cli-188" \
    "bob-cli-15m.1|bob-cli-15m.1" \
    "km|km.linker"
  do
    IFS='|' read -r clan stem <<<"$spec"
    : >"$CALLS_FILE"
    : >"$SASE_CALLS_FILE"
    rm -f "$FIXTURES_DIR"/agent__*.json
    write_agent_note "$stem" '"[[sase_bob#^link-ref-agent-tasks]]"'
    SASE_STDOUT="https://sase.example/lead" HOOK_PROJECT="proj" HOOK_AGENT="${clan}.linker" run_capture "$r" >/dev/null 2>&1
    assert_same "0" "$?"
    assert_same "1" "$(sase_call_count)"
    assert_same "${clan}.final" "$(create_option "-g")"
    assert_same "https://sase.example/lead" "$(create_option "-u")"
    assert_same "[[sase_bob#^link-ref-agent-tasks]]" "$(create_option "-R")"
    lookups="${clan}.linker"
    if [[ "$stem" != "$lookups" ]]; then lookups+=" ${stem}"; fi
    assert_same "$lookups" "$(looked_up)"
  done
}

function test_report_without_a_task_is_captured_once_without_a_link() {
  local r err spec body reason
  err="${TEST_TMP}/task.err"
  r="$(write_report "unasked-ad048d84997e.md")"
  # what `bob agents show` prints | why there is no task
  for spec in \
    "|no agent note" \
    'not json|bob agents show failed' \
    '[]|bob agents show failed' \
    '{"ok":true,"schema_version":2,"agent_note":{"task":"[[a#^b]]"}}|bob agents show failed' \
    '{"ok":false,"schema_version":1,"error":{"code":"agent_note_damaged"}}|bob agents show failed' \
    '{"ok":true,"schema_version":1,"agent_note":{"task":null}}|agent note solo.1 names no task' \
    '{"ok":true,"schema_version":1,"agent_note":{}}|agent note solo.1 names no task' \
    '{"ok":true,"schema_version":1,"agent_note":{"task":"sase_bob"}}|agent note solo.1 names no task' \
    '{"ok":true,"schema_version":1,"agent_note":{"task":"[[a#^b]]\\n"}}|agent note solo.1 names no task' \
    '{"ok":true,"schema_version":1,"agent_note":{"task":["[[a#^b]]"]}}|agent note solo.1 names no task'
  do
    body="${spec%|*}"
    reason="${spec##*|}"
    : >"$CALLS_FILE"
    rm -f "$FIXTURES_DIR"/agent__*.json
    if [[ -n "$body" ]]; then printf '%s\n' "$body" >"$FIXTURES_DIR/agent__solo.1.json"; fi
    HOOK_PROJECT="proj" HOOK_AGENT="solo.1" run_capture "$r" >/dev/null 2>"$err"
    assert_same "0" "$?"
    assert_same "1" "$(create_call_count)"
    assert_same "MISSING" "$(create_option "-R")"
    assert_same "solo.1" "$(create_option "-g")"
    assert_same "solo.1" "$(looked_up)"
    assert_same "bob-research-capture: task=none (${reason})" "$(grep "task=" "$err")"
  done

  # A failing or hanging lookup
  write_agent_note "solo.1" '"[[a#^b]]"'
  : >"$CALLS_FILE"
  BOB_AGENTS_EXIT=2 HOOK_PROJECT="proj" HOOK_AGENT="solo.1" run_capture "$r" >/dev/null 2>"$err"
  assert_same "0" "$?"
  assert_same "1" "$(create_call_count)"
  assert_same "MISSING" "$(create_option "-R")"
  : >"$CALLS_FILE"
  BOB_AGENTS_SLEEP=4 HOOK_PROJECT="proj" HOOK_AGENT="solo.1" run_capture "$r" >/dev/null 2>"$err"
  assert_same "0" "$?"
  assert_same "1" "$(create_call_count)"
  assert_same "MISSING" "$(create_option "-R")"
  assert_contains "task=none (bob agents show timed out)" "$(cat "$err")"

  # No agent, or none that bob would take
  : >"${AGENTS_LOG}"
  for agent in "" $'research\x7f.9n'; do
    : >"$CALLS_FILE"
    HOOK_PROJECT="proj" HOOK_AGENT="$agent" run_capture "$r" >/dev/null 2>&1
    assert_same "0" "$?"
    assert_same "1" "$(create_call_count)"
    assert_same "MISSING" "$(create_option "-R")"
    assert_same "" "$(looked_up)"
  done
}

function test_only_a_capture_that_adds_a_task_looks_one_up() {
  local r
  r="$(write_report "modes-ad048d84997e.md")"
  write_agent_note "solo.1" '"[[sase_bob#^ask]]"'
  write_show_row "modes" "ref/chat/modes.md" "read" "ok" "2" "0" "__NONE__" "[]"
  HOOK_PROJECT="proj" HOOK_AGENT="solo.1" run_capture "$r" >/dev/null 2>&1
  assert_same "0" "$?"
  assert_same "[[sase_bob#^ask]]" "$(create_option "-R")"
  assert_same "solo.1" "$(looked_up)"

  : >"$CALLS_FILE"
  write_show_row "modes" "ref/chat/modes.md" "ready" "ok" "0" "0" "__NONE__" "[]"
  HOOK_PROJECT="proj" HOOK_AGENT="solo.1" run_capture "$r" >/dev/null 2>&1
  assert_same "0" "$?"
  last_create_json | python3 -c 'import json,sys; a=json.load(sys.stdin); assert "-f=overwrite" in a, a'
  assert_same "0" "$?"
  assert_same "MISSING" "$(create_option "-R")"
  assert_same "solo.1" "$(create_option "-g")"
  assert_same "" "$(looked_up)"
}

function test_bob_without_relate_to_looks_no_task_up() {
  local r
  r="$(write_report "older-ad048d84997e.md")"
  write_agent_note "solo.1" '"[[sase_bob#^ask]]"'
  BOB_HELP_TEXT=$'  -g, --agent <NAME>\n  -u, --agent-url <URL>\n  --relate-to-path' HOOK_PROJECT="proj" HOOK_AGENT="solo.1" run_capture "$r" >/dev/null 2>&1
  assert_same "0" "$?"
  assert_same "solo.1" "$(create_option "-g")"
  assert_same "MISSING" "$(create_option "-R")"
  assert_same "" "$(looked_up)"
}

function test_create_that_fails_with_a_task_is_not_retried() {
  local r
  r="$(write_report "fail_task-ad048d84997e.md")"
  write_agent_note "solo.1" '"[[sase_bob#^ask]]"'
  BOB_CREATE_EXIT="4" HOOK_PROJECT="proj" HOOK_AGENT="solo.1" run_capture "$r" >/dev/null 2>&1
  assert_same "4" "$?"
  assert_same "1" "$(create_call_count)"
  assert_same "[[sase_bob#^ask]]" "$(create_option "-R")"
}

function test_missing_project_makes_no_writes() {
  local r
  r="$(write_report "proj-missing-ad048d84997e.md")"
  HOOK_PROJECT="" run_capture "$r" >/dev/null 2>&1
  assert_same "2" "$?"
  assert_same "0" "$(create_call_count)"
  unset HOOK_PROJECT
  PATH="${FAKE_BIN}:/usr/bin:/bin" BOB_SHOW_FIXTURES="${FIXTURES_DIR}" CALLS_FILE="${CALLS_FILE}" SHOW_LOG="${SHOW_LOG}" SASE_FILE_HOOK_PROJECT="" python3 "${SCRIPT}" "$r" >/dev/null 2>&1
  assert_same "2" "$?"
  assert_same "0" "$(create_call_count)"
  HOOK_PROJECT="  "
  run_capture "$r" >/dev/null 2>&1
  assert_same "2" "$?"
  assert_same "0" "$(create_call_count)"
}

function test_ready_zero_unannotated_selects_overwrite() {
  local r
  r="$(write_report "ready-zero-ad048d84997e.md")"
  write_show_row "ready-zero" "ref/chat/ready-zero.md" "ready" "ok" "0" "0" "__NONE__" "[]"
  HOOK_PROJECT="proj" run_capture "$r" >/dev/null 2>&1
  assert_same "0" "$?"
  last_create_json | python3 -c 'import json,sys; a=json.load(sys.stdin); assert "-f=overwrite" in a, a'
  assert_same "0" "$?"
  last_create_json | python3 -c 'import json,sys; a=json.load(sys.stdin); assert a[a.index("-N")+1] == "ready-zero", a'
  assert_same "0" "$?"
}

function test_nonready_and_annotated_select_reread() {
  local statuses=("next" "wip" "read" "abandoned")
  local s r
  for s in "${statuses[@]}"; do
    : >"$CALLS_FILE"
    rm -f "$FIXTURES_DIR"/show__*.json
    r="$(write_report "lane-${s}-ad048d84997e.md")"
    write_show_row "lane-${s}" "ref/chat/lane-${s}.md" "$s" "ok" "0" "0" "__NONE__" "[]"
    HOOK_PROJECT="proj" run_capture "$r" >/dev/null 2>&1
    assert_same "0" "$?"
    last_create_json | python3 -c 'import json,sys; a=json.load(sys.stdin); assert "-f" in a and "-f=overwrite" not in a, a'
    assert_same "0" "$?"
  done
  : >"$CALLS_FILE"
  rm -f "$FIXTURES_DIR"/show__*.json
  r="$(write_report "positive-hl-ad048d84997e.md")"
  write_show_row "positive-hl" "ref/chat/positive-hl.md" "ready" "ok" "3" "0" "__NONE__" "[]"
  HOOK_PROJECT="proj" run_capture "$r" >/dev/null 2>&1
  assert_same "0" "$?"
  last_create_json | python3 -c 'import json,sys; a=json.load(sys.stdin); assert "-f=overwrite" not in a, a'
  assert_same "0" "$?"
  for hl in "null" "true" "false" '"0"'; do
    : >"$CALLS_FILE"
    rm -f "$FIXTURES_DIR"/show__*.json
    r="$(write_report "unknown-hl-ad048d84997e.md")"
    write_show_row "unknown-hl" "ref/chat/unknown-hl.md" "ready" "ok" "$hl" "0" "__NONE__" "[]"
    HOOK_PROJECT="proj" run_capture "$r" >/dev/null 2>&1
    assert_same "0" "$?"
    last_create_json | python3 -c 'import json,sys; a=json.load(sys.stdin); assert "-f=overwrite" not in a, a'
    assert_same "0" "$?"
  done
  : >"$CALLS_FILE"
  rm -f "$FIXTURES_DIR"/show__*.json
  r="$(write_report "annotated-ad048d84997e.md")"
  write_show_row "annotated" "ref/chat/annotated.md" "ready" "ok" "0" "2" "__NONE__" "[]"
  HOOK_PROJECT="proj" run_capture "$r" >/dev/null 2>&1
  assert_same "0" "$?"
  last_create_json | python3 -c 'import json,sys; a=json.load(sys.stdin); assert "-f=overwrite" not in a, a'
  assert_same "0" "$?"
  : >"$CALLS_FILE"
  rm -f "$FIXTURES_DIR"/show__*.json
  r="$(write_report "conflict-ad048d84997e.md")"
  write_show_row "conflict" "ref/chat/conflict.md" "conflict" "conflict" "0" "0" "__NONE__" "[]"
  HOOK_PROJECT="proj" run_capture "$r" >/dev/null 2>&1
  assert_same "0" "$?"
  last_create_json | python3 -c 'import json,sys; a=json.load(sys.stdin); assert "-f=overwrite" not in a, a'
  assert_same "0" "$?"
}

function test_family_v2_overwrite_and_reread() {
  local r
  r="$(write_report "fam-root-ad048d84997e.md" "Fam")"
  write_show_row "fam-root" "ref/chat/fam-root.md" "read" "ok" "5" "1" "1" '["ref/chat/fam-root__v2.md"]'
  write_show_row "ref/chat/fam-root__v2.md" "ref/chat/fam-root__v2.md" "ready" "ok" "0" "0" "2" "[]"
  HOOK_PROJECT="proj" run_capture "$r" >/dev/null 2>&1
  assert_same "0" "$?"
  last_create_json | python3 -c 'import json,sys; a=json.load(sys.stdin); assert "-f=overwrite" in a and a[a.index("-N")+1] == "fam-root__v2", a'
  assert_same "0" "$?"
  rm -f "$FIXTURES_DIR"/show__*.json
  : >"$CALLS_FILE"
  : >"$SHOW_LOG"
  r="$(write_report "fam2-root-460733ec5bb6.md" "Fam2")"
  write_show_row "fam2-root" "ref/chat/fam2-root.md" "wip" "ok" "0" "0" "1" '["ref/chat/fam2-root__v2.md"]'
  write_show_row "ref/chat/fam2-root__v2.md" "ref/chat/fam2-root__v2.md" "read" "ok" "4" "0" "2" "[]"
  HOOK_PROJECT="proj" run_capture "$r" >/dev/null 2>&1
  assert_same "0" "$?"
  last_create_json | python3 -c 'import json,sys; a=json.load(sys.stdin); assert "-f" in a and "-f=overwrite" not in a, a'
  assert_same "0" "$?"
  last_create_json | python3 -c 'import json,sys; a=json.load(sys.stdin); assert "__v3" not in a[a.index("-N")+1], a'
  assert_same "0" "$?"
}

function test_version_looking_name_without_lineage_stays_standalone() {
  local r
  r="$(write_report "plain__v2.md" "Plain")"
  write_show_row "plain__v2" "ref/chat/plain__v2.md" "ready" "ok" "0" "0" "__NONE__" "[]"
  HOOK_PROJECT="proj" run_capture "$r" >/dev/null 2>&1
  assert_same "0" "$?"
  last_create_json | python3 -c 'import json,sys; a=json.load(sys.stdin); assert a[a.index("-N")+1] == "plain__v2", a'
  assert_same "0" "$?"
  last_create_json | python3 -c 'import json,sys; a=json.load(sys.stdin); assert not any("__v3" in x for x in a), a'
  assert_same "0" "$?"
}

function test_lookup_failures_make_no_create_call() {
  local r
  r="$(write_report "ambig-ad048d84997e.md")"
  write_show_error "ambig" "ambiguous_reference"
  HOOK_PROJECT="proj" run_capture "$r" >/dev/null 2>&1
  assert_same "1" "$?"
  assert_same "0" "$(create_call_count)"
  rm -f "$FIXTURES_DIR"/show__*.json "$FIXTURES_DIR"/show__*.exit
  write_show_error "gone" "missing_ref_dir"
  r="$(write_report "gone-ad048d84997e.md")"
  HOOK_PROJECT="proj" run_capture "$r" >/dev/null 2>&1
  assert_same "1" "$?"
  assert_same "0" "$(create_call_count)"
  rm -f "$FIXTURES_DIR"/show__*.json "$FIXTURES_DIR"/show__*.exit
  write_show_raw "badjson" "not json at all" "0"
  r="$(write_report "badjson-ad048d84997e.md")"
  HOOK_PROJECT="proj" run_capture "$r" >/dev/null 2>&1
  assert_same "1" "$?"
  assert_same "0" "$(create_call_count)"
  rm -f "$FIXTURES_DIR"/show__*.json "$FIXTURES_DIR"/show__*.exit
  printf '{"ok": true, "schema_version": 999, "command": "ref show", "refs": []}' >"$FIXTURES_DIR/show__schemabad.json"
  r="$(write_report "schemabad-ad048d84997e.md")"
  HOOK_PROJECT="proj" run_capture "$r" >/dev/null 2>&1
  assert_same "1" "$?"
  assert_same "0" "$(create_call_count)"
  rm -f "$FIXTURES_DIR"/show__*.json "$FIXTURES_DIR"/show__*.exit
  write_show_row "vanish" "ref/chat/vanish.md" "ready" "ok" "0" "0" "1" '["ref/chat/vanish__v2.md"]'
  r="$(write_report "vanish-ad048d84997e.md")"
  HOOK_PROJECT="proj" run_capture "$r" >/dev/null 2>&1
  assert_same "1" "$?"
  assert_same "0" "$(create_call_count)"
}

function test_create_failure_keeps_exit_and_no_fallback() {
  local r
  r="$(write_report "failmode-ad048d84997e.md")"
  BOB_CREATE_EXIT="3" HOOK_PROJECT="proj" run_capture "$r" >/dev/null 2>&1
  assert_same "3" "$?"
  assert_same "1" "$(create_call_count)"
  unset BOB_CREATE_EXIT
}

function test_metachars_stay_single_literal_arguments() {
  local dir="we;ird \$(echo hi) \`id\`"
  local r
  r="$(write_report "${dir}/meta-ad048d84997e.md")"
  HOOK_PROJECT='proj; rm -rf $HOME $(id)' run_capture "$r" >/dev/null 2>&1
  assert_same "0" "$?"
  last_create_json | python3 -c 'import json,sys; a=json.load(sys.stdin); assert a[0] == sys.argv[1], repr(a)' "$r"
  assert_same "0" "$?"
  last_create_json | python3 -c 'import json,sys; a=json.load(sys.stdin); assert a[a.index("-P")+1] == "proj; rm -rf $HOME $(id)", repr(a)'
  assert_same "0" "$?"
}

function test_canonical_month_dir_reports_are_captured() {
  local r
  r="$(write_report "202610/topic/topic.md")"
  HOOK_PROJECT="proj" run_capture "$r" >/dev/null 2>&1
  assert_same "0" "$?"
  assert_same "1" "$(create_call_count)"
  last_create_json | python3 -c 'import json,sys; a=json.load(sys.stdin); assert a[a.index("-N")+1] == "topic", a'
  assert_same "0" "$?"
  : >"$CALLS_FILE"
  r="$(write_report "202610/solo_report.md")"
  HOOK_PROJECT="proj" run_capture "$r" >/dev/null 2>&1
  assert_same "0" "$?"
  assert_same "1" "$(create_call_count)"
  last_create_json | python3 -c 'import json,sys; a=json.load(sys.stdin); assert a[a.index("-N")+1] == "solo_report", a'
  assert_same "0" "$?"
}

function test_non_canonical_month_dir_markdown_is_skipped() {
  local rel r err
  err="${TEST_TMP}/skip.err"
  for rel in \
    "202610/topic/topic__final_assets/README.md" \
    "202610/topic/topic__cld_assets/test.md" \
    "202610/topic/acceptance.md" \
    "202610/topic/pdfkit_table_selection_report_drafts.md"
  do
    : >"$CALLS_FILE"
    : >"$err"
    r="$(write_report "$rel")"
    HOOK_PROJECT="proj" run_capture "$r" >/dev/null 2>"$err"
    assert_same "0" "$?"
    assert_same "0" "$(create_call_count)"
    assert_contains "bob-research-capture: skip:" "$(cat "$err")"
    assert_contains "is not a research report" "$(cat "$err")"
  done
}

function test_hook_command_and_provider_use_intact() {
  assert_contains "sase-research-artifacts@research-highlights" "$(cat "$SASE_YML")"
  assert_contains "command: bob_research_capture" "$(cat "$SASE_YML")"
  if grep -q "bob ref create --include-id" "$SASE_YML"; then
    printf 'old hook command still present\n' >&2
    return 1
  fi
  local block
  block="$(python3 - "$SASE_YML" <<'PY'
import sys
text = open(sys.argv[1]).read()
start = text.index("file_hooks:")
end = text.index("github_orgs:")
print(text[start:end])
PY
)"
  assert_contains "use: sase-research-artifacts@research-highlights" "$block"
  if printf '%s' "$block" | grep -q "producers:"; then return 1; fi
  if printf '%s' "$block" | grep -q "path_globs:"; then return 1; fi
  if printf '%s' "$block" | grep -q "ops:"; then return 1; fi
}

# END HELPERS
