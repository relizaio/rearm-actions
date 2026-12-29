#!/usr/bin/env bash
# Tests of initialize/sync-custom-properties.sh and its step in initialize/action.yaml.
# Run from the repository root: bash test/sync-custom-properties.test.sh
# Prints "ok <id>", "not ok <id>: <why>" or "skip <id>: <why>" per cell; exits non-zero when a cell fails.
# Needs bash, jq, python3 (with PyYAML for T-1135, and to find a closed port for 4.3), coreutils and git.
# The cells of 4.3 run the real ReARM CLI named by REARM_CLI_LOCAL_BINARY (a build of rearm-cli
# 2026-12-custom-props at 3bd29c607 or later); without it they are skipped.

ROOT=$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)
SCRIPT="$ROOT/initialize/sync-custom-properties.sh"
ACTION="$ROOT/initialize/action.yaml"
FIX="$ROOT/test/fixtures"
BASE_COMMIT='1b570d7944f30ae8bd5c4e6b13deec66bbe86922'
BASH_BIN=${BASH:-/bin/bash}
SYSTEM_PATH='/usr/bin:/bin'

FAILS=0
T=$(mktemp -d "${TMPDIR:-/tmp}/cp-test.XXXXXX")
trap 'rm -rf "$T"' EXIT

pass() { printf 'ok %s\n' "$1"; }
fail() { printf 'not ok %s: %s\n' "$1" "$2"; FAILS=$((FAILS + 1)); }
skip() { printf 'skip %s: %s\n' "$1" "$2"; }

# cell <id> <why> <command...>: ok when the command succeeds.
cell() {
  local id why
  id=$1
  why=$2
  shift 2
  if "$@"; then pass "$id"; else fail "$id" "$why"; fi
}

# ---------- helpers ----------

# nul_list <file>: prints a NUL-separated record one element per line.
nul_list() { tr '\0' '\n' < "$1"; }

# failed_json <error>: the CLI's FAILED JSON (CPROP-10 3.6 field order) with that error.
failed_json() {
  jq -n --arg e "$1" '{vcsUri: "https://github.com/acme/shop", component: null,
    observedAt: "2026-12-28T12:00:00.000Z", includeKeys: [], allowEmpty: true,
    properties: [{key: "team", value: "core"}, {key: "tier", value: "V-SECRET-77"}],
    result: "FAILED", error: $e, outcome: null, source: null, repositoryUri: null}'
}

# lines_equal <file> <expected line>...: the file holds exactly these lines.
lines_equal() {
  local file
  file=$1
  shift
  [ "$(cat "$file")" = "$(printf '%s\n' "$@")" ]
}

contains() { grep -qF -- "$2" "$1"; }
not_contains() { ! grep -qF -- "$2" "$1"; }

# ---------- 4.1 functions, the script sourced ----------

sourced() { ( . "$SCRIPT"; "$@" ); }

t1101() {
  local got
  got=$(sourced cp_split_list $'team\n tier , env*\r\n#x\n,,\n')
  [ "$got" = $'team\ntier\nenv*' ]
}
cell T-1101 'cp_split_list did not give team, tier, env*' t1101

t1102() {
  [ -z "$(sourced cp_split_list '')" ] && [ -z "$(sourced cp_split_list $'  ,\n# a\n\t')" ]
}
cell T-1102 'cp_split_list printed something for an empty list' t1102

t1103() {
  local ok=0
  check_safe() {
    local got
    got=$(sourced cp_log_safe "$1")
    if [ "$got" != "$2" ]; then
      printf '  cp_log_safe %q gave %q, want %q\n' "$1" "$got" "$2" >&2
      ok=1
    fi
  }
  check_safe '::warning::x' ':~:warning:~:x'
  check_safe 'a##[error]b' 'a#~#[error]b'
  check_safe '###' '#~#~#'
  check_safe ':::' ':~:~:'
  check_safe $'a\rb\nc\007d\177e' 'a?b?c?d?e'
  check_safe "$(printf '\303\251')" '??'
  check_safe 'https://x/y' 'https://x/y'
  return $ok
}
cell T-1103 'cp_log_safe output differs' t1103

cell T-1104 'cp_gh_escape did not escape %' test "$(sourced cp_gh_escape '50% a')" = '50%25 a'

gate() {
  env GITHUB_EVENT_NAME="$1" GITHUB_REF="$2" CP_DEFAULT_BRANCH="$3" CP_OWNER_TYPE="$4" CP_REFS="$5" \
    "$BASH_BIN" -c '. "$1"; cp_gate' cp-test "$SCRIPT"
}
t1105() {
  local ok=0 got want
  check_gate() {
    want=$1
    shift
    got=$(gate "$@")
    if [ "$got" != "$want" ]; then
      printf '  cp_gate %s gave %s, want %s\n' "$*" "$got" "$want" >&2
      ok=1
    fi
  }
  check_gate RUN push refs/heads/main main Organization ''
  check_gate RUN schedule refs/heads/main '' '' ''
  check_gate RUN workflow_dispatch refs/heads/main main Organization ''
  check_gate SKIP_REF push refs/heads/feature/x main Organization ''
  check_gate RUN push refs/tags/v1.2 main Organization 'refs/tags/v*'
  check_gate RUN push refs/heads/release/1 main Organization $'refs/heads/release/*, refs/tags/v*'
  check_gate SKIP_PULL_REQUEST pull_request refs/pull/3/merge main Organization 'refs/pull/*'
  check_gate SKIP_PULL_REQUEST pull_request_target refs/heads/main main Organization ''
  check_gate SKIP_PERSONAL push refs/heads/main main User ''
  check_gate SKIP_REF push refs/heads/main '' Organization ''
  check_gate SKIP_REF merge_group refs/heads/gh-readonly-queue/main/pr-1-ab main Organization ''
  check_gate SKIP_REF push refs/heads/x main Organization "*\$(touch $T/pwn)*"
  if [ -e "$T/pwn" ]; then
    echo '  the refs glob ran a command' >&2
    ok=1
  fi
  return $ok
}
cell T-1105 'cp_gate verdicts differ' t1105

# args_of <env assignments...>: prints CP_ARGS of cp_build_args F 2026-12-28T12:00:00Z, one per line.
args_of() {
  env CP_REARM_API_KEY='K-SECRET-1' CP_REARM_API_ID='K-ID-1' CP_REARM_API_URL='U' CP_REARM_AUTH='' \
    CP_REARM_ORG='' CP_VCS_URI='V' CP_INCLUDE='' "$@" \
    "$BASH_BIN" -c '. "$1"; cp_build_args F 2026-12-28T12:00:00Z; printf "%s\n" "${CP_ARGS[@]}"' cp-test "$SCRIPT"
}
REST_ARGS='setproperties
--vcsuri=V
--propertiesfile=F
--propertiesformat=github-rest
--observedat=2026-12-28T12:00:00Z'

t1106() {
  local got want
  got=$(args_of CP_INCLUDE=$'team\n-x')
  want="--uri=U
--apikeyid=K-ID-1
--auth=key
$REST_ARGS
--include-key=team
--include-key=-x
--allow-empty"
  [ "$got" = "$want" ] && [ "$(printf '%s\n' "$got" | wc -l | tr -d ' ')" = 11 ] \
    && ! printf '%s' "$got" | grep -qF 'K-SECRET-1'
}
cell T-1106 'CP_ARGS differs from D9' t1106

t1107() {
  [ "$(args_of CP_REARM_API_KEY='' CP_REARM_API_ID='')" = "--uri=U
--auth=github-oidc
$REST_ARGS
--allow-empty" ] \
  && [ "$(args_of CP_REARM_API_KEY='' CP_REARM_API_ID='' CP_REARM_ORG='O-1')" = "--uri=U
--auth=github-oidc
--org=O-1
$REST_ARGS
--allow-empty" ] \
  && [ "$(args_of CP_REARM_AUTH='github-oidc')" = "--uri=U
--apikeyid=K-ID-1
--auth=github-oidc
$REST_ARGS
--allow-empty" ] \
  && [ "$(args_of CP_REARM_AUTH='session')" = "--uri=U
--apikeyid=K-ID-1
--auth=session
$REST_ARGS
--allow-empty" ]
}
cell T-1107 'CP_ARGS for the auth modes differ' t1107

# interpret <exit> <stdout file> <stderr text>: prints "verdict|error|source|uri".
interpret() {
  printf '%s' "$3" > "$T/int.err"
  "$BASH_BIN" -c '. "$1"; shift; cp_interpret "$1" "$2" "$3" > "$4"; printf "%s|%s|%s|%s\n" "$(cat "$4")" "$CP_OUT_ERROR" "$CP_OUT_SOURCE" "$CP_OUT_URI"' \
    cp-test "$SCRIPT" "$1" "$2" "$T/int.err" "$T/int.v"
}
STALE_ERROR='ReARM refused the write: observedAt: the stored CI_KEY set of this repository was observed later; nothing was written'

t1108() {
  local ok=0
  : > "$T/empty"
  failed_json "$STALE_ERROR" > "$T/stale.json"
  failed_json 'ReARM answered Not authorized: x' > "$T/na.json"
  expect() {
    if [ "$1" != "$2" ]; then
      printf '  got %s, want %s\n' "$1" "$2" >&2
      ok=1
    fi
  }
  expect "$(interpret 0 "$FIX/ok.json" '')" 'CHANGED||CI_KEY|github.com/acme/shop'
  expect "$(interpret 0 "$FIX/ok-unchanged-federated.json" '')" 'UNCHANGED||CI_FEDERATED|github.com/acme/shop'
  expect "$(interpret 1 "$T/stale.json" '')" "STALE|$STALE_ERROR||"
  expect "$(interpret 1 "$T/na.json" '')" 'FAILED|ReARM answered Not authorized: x||'
  expect "$(interpret 1 "$T/empty" 'Error: unknown command "setproperties" for "rearm"')" 'CLI_TOO_OLD|||'
  expect "$(interpret 2 "$T/empty" 'setproperties: --include-key "[" is not a valid pattern')" 'REFUSED_LOCALLY|||'
  return $ok
}
cell T-1108 'cp_interpret verdicts differ' t1108

t1109() {
  local ok=0
  printf 'not json\n' > "$T/notjson"
  : > "$T/empty"
  failed_json 'e' > "$T/failed.json"
  expect() {
    if [ "$1" != "$2" ]; then
      printf '  got %s, want %s\n' "$1" "$2" >&2
      ok=1
    fi
  }
  expect "$(interpret 0 "$T/notjson" '' | cut -d'|' -f1)" UNEXPECTED
  expect "$(interpret 0 "$T/failed.json" '' | cut -d'|' -f1)" UNEXPECTED
  expect "$(interpret 1 "$T/empty" 'boom' | cut -d'|' -f1)" UNEXPECTED
  expect "$(interpret 3 "$FIX/ok.json" '' | cut -d'|' -f1)" UNEXPECTED
  expect "$(interpret 0 "$FIX/ok-bad-source.json" '')" 'CHANGED|||github.com/acme/shop'
  return $ok
}
cell T-1109 'cp_interpret did not answer UNEXPECTED, or kept a bad source' t1109

# ---------- 4.2 the script as a process, fakes on PATH ----------

D="$T/fakes"
REC="$T/rec"
mkdir -p "$D" "$REC"

cat > "$D/curl" <<'EOF'
#!/bin/bash
: > "$FAKE_REC/curl.argv"
for a in "$@"; do printf '%s\0' "$a" >> "$FAKE_REC/curl.argv"; done
cat > "$FAKE_REC/curl.stdin"
out=''
prev=''
for a in "$@"; do
  if [ "$prev" = '-o' ]; then out=$a; fi
  prev=$a
done
if [ -n "$out" ] && [ -n "$FAKE_CURL_BODY" ]; then cat "$FAKE_CURL_BODY" > "$out"; fi
printf '%s' "$FAKE_CURL_CODE"
exit "$FAKE_CURL_EXIT"
EOF

cat > "$D/rearm" <<'EOF'
#!/bin/bash
: > "$FAKE_REC/rearm.argv"
for a in "$@"; do printf '%s\0' "$a" >> "$FAKE_REC/rearm.argv"; done
: > "$FAKE_REC/rearm.env"
: > "$FAKE_REC/rearm.token"
for v in $(compgen -e); do
  lower=$(printf '%s' "$v" | tr 'A-Z' 'a-z')
  case "$lower" in
    rearm_*|cp_*) printf '%s=%s\0' "$v" "${!v}" >> "$FAKE_REC/rearm.env" ;;
  esac
  case "${!v}" in
    *GH-TOKEN-1*) printf '%s\0' "$v" >> "$FAKE_REC/rearm.token" ;;
  esac
done
for a in "$@"; do
  case "$a" in
    --propertiesfile=*) cp "${a#--propertiesfile=}" "$FAKE_REC/rearm.file" ;;
  esac
done
touch "$FAKE_REC/rearm.called"
if [ -n "$FAKE_REARM_STDOUT" ]; then cat "$FAKE_REARM_STDOUT"; fi
if [ -n "$FAKE_REARM_STDERR" ]; then cat "$FAKE_REARM_STDERR" >&2; fi
exit "$FAKE_REARM_EXIT"
EOF

cat > "$D/date" <<'EOF'
#!/bin/bash
if [ "$#" -eq 2 ] && [ "$1" = '-u' ] && [ "$2" = '+%Y-%m-%dT%H:%M:%SZ' ]; then
  printf '2026-12-28T12:00:00Z\n'
  exit 0
fi
exit 1
EOF
# set_shebang <file>...: the fakes run with the bash under test (macOS, Alpine: no /bin/bash of that version).
set_shebang() {
  local f
  for f in "$@"; do
    { printf '#!%s\n' "$BASH_BIN"; tail -n +2 "$f"; } > "$f.tmp" && mv "$f.tmp" "$f" && chmod +x "$f"
  done
}
set_shebang "$D/curl" "$D/rearm" "$D/date"

D_NO_REARM="$T/fakes-no-rearm"
mkdir -p "$D_NO_REARM"
cp "$D/curl" "$D/date" "$D_NO_REARM/"

RUNNER_TMP="$T/runner-temp"
OUT_FILE="$T/github-output"
STEP_OUT="$T/step.out"
STEP_RC=0

# run_step [VAR=value...]: runs the script as the step does; output in $STEP_OUT, exit in $STEP_RC.
run_step() {
  rm -rf "$REC" "$RUNNER_TMP"
  mkdir -p "$REC" "$RUNNER_TMP"
  : > "$OUT_FILE"
  env -i \
    HOME="$T/home" \
    PATH="$D:$SYSTEM_PATH" \
    FAKE_REC="$REC" \
    FAKE_CURL_BODY="$FIX/rest-two.json" FAKE_CURL_CODE='200' FAKE_CURL_EXIT='0' \
    FAKE_REARM_STDOUT="$FIX/ok.json" FAKE_REARM_STDERR="$T/cli-ok.err" FAKE_REARM_EXIT='0' \
    GITHUB_OUTPUT="$OUT_FILE" RUNNER_TEMP="$RUNNER_TMP" \
    GITHUB_EVENT_NAME='push' GITHUB_REF='refs/heads/main' \
    GITHUB_API_URL='https://api.github.example' GITHUB_REPOSITORY='acme/shop' \
    CP_ENABLED='true' CP_FATAL='false' CP_INCLUDE='' CP_REFS='' \
    CP_REARM_API_KEY='K-SECRET-1' CP_REARM_API_ID='K-ID-1' CP_REARM_API_URL='http://127.0.0.1:9' \
    CP_REARM_AUTH='' CP_REARM_ORG='' CP_GITHUB_TOKEN='GH-TOKEN-1' \
    CP_VCS_URI='https://github.com/acme/shop' CP_DEFAULT_BRANCH='main' CP_OWNER_TYPE='Organization' \
    REARM_AUTH='session' REARM_API_KEY='other' REARM_APIKEY='other2' rearm_component='c' REARM_URI='x' \
    "$@" \
    "$BASH_BIN" "$SCRIPT" > "$STEP_OUT" 2>&1
  STEP_RC=$?
}

printf '%s\n' 'setproperties: github.com/acme/shop: CHANGED, source CI_KEY, 2 properties' > "$T/cli-ok.err"
: > "$T/cli-empty"

curl_called() { [ -e "$REC/curl.argv" ]; }
rearm_called() { [ -e "$REC/rearm.called" ]; }
output_is() { lines_equal "$OUT_FILE" "result=$1" "source=$2"; }

# shows the step output on a failed cell
explain() { sed 's/^/  | /' "$STEP_OUT" >&2; }

T1110_ARGV="--uri=http://127.0.0.1:9
--apikeyid=K-ID-1
--auth=key
setproperties
--vcsuri=https://github.com/acme/shop
--propertiesfile=@P@
--propertiesformat=github-rest
--observedat=2026-12-28T12:00:00Z
--allow-empty"

# check_t1110_run: the expectations of T-1110 on the last run.
check_t1110_run() {
  local why='' argv p rearm_env
  [ "$STEP_RC" = 0 ] || why="$why exit $STEP_RC;"
  curl_called || { echo '  curl not called' >&2; return 1; }
  argv=$(nul_list "$REC/curl.argv")
  for want in --config - --fail-with-body --proto =https --max-filesize 1048576; do
    printf '%s\n' "$argv" | grep -qxF -- "$want" || why="$why curl argv lacks $want;"
  done
  [ "$(printf '%s\n' "$argv" | tail -n 1)" = 'https://api.github.example/repos/acme/shop/properties/values' ] \
    || why="$why curl argv does not end with the URL;"
  printf '%s\n' "$argv" | grep -qF 'GH-TOKEN-1' && why="$why token on curl argv;"
  printf '%s\n' "$argv" | grep -qxF -- '--insecure' && why="$why --insecure;"
  printf '%s\n' "$argv" | grep -qE -- '^-[^-]*k' && why="$why -k bundle;"
  [ "$(cat "$REC/curl.stdin"; printf x)" = "$(printf 'header = "Authorization: Bearer GH-TOKEN-1"\nx')" ] \
    || why="$why curl stdin differs;"
  rearm_called || { echo "  rearm not called;$why" >&2; return 1; }
  argv=$(nul_list "$REC/rearm.argv")
  p=$(printf '%s\n' "$argv" | sed -n 's/^--propertiesfile=//p')
  case "$p" in
    "$RUNNER_TMP"/*) ;;
    *) why="$why properties file $p not under RUNNER_TEMP;" ;;
  esac
  [ "$argv" = "${T1110_ARGV/@P@/$p}" ] || why="$why rearm argv differs: $(printf '%s' "$argv" | tr '\n' ' ');"
  cmp -s "$REC/rearm.file" "$FIX/rest-two.json" || why="$why the file differs from rest-two.json;"
  rearm_env=$(nul_list "$REC/rearm.env" | grep -iE '^rearm_')
  [ "$rearm_env" = 'REARM_APIKEY=K-SECRET-1' ] || why="$why rearm env: $(printf '%s' "$rearm_env" | tr '\n' ' ');"
  [ -s "$REC/rearm.token" ] && why="$why a variable holds the token: $(nul_list "$REC/rearm.token" | tr '\n' ' ');"
  output_is CHANGED CI_KEY || why="$why GITHUB_OUTPUT: $(tr '\n' ' ' < "$OUT_FILE");"
  contains "$STEP_OUT" 'ReARM custom properties: CHANGED, source CI_KEY, repository github.com/acme/shop' \
    || why="$why no result line;"
  contains "$STEP_OUT" 'setproperties: github.com/acme/shop: CHANGED, source CI_KEY, 2 properties' || why="$why no CLI line;"
  for bad in V-SECRET-77 K-SECRET-1 GH-TOKEN-1 ::warning ::error; do
    contains "$STEP_OUT" "$bad" && why="$why output holds $bad;"
  done
  ls "$RUNNER_TMP" | grep -q '^rearm-props\.' && why="$why temporary files left;"
  if [ -n "$why" ]; then
    printf '  %s\n' "$why" >&2
    explain
    return 1
  fi
  return 0
}

t1110() { run_step; check_t1110_run; }
cell T-1110 'the default run differs' t1110

t1111() {
  run_step CP_INCLUDE=$'team, tier\n#c'
  [ "$(nul_list "$REC/rearm.argv" | tail -n 3)" = $'--include-key=team\n--include-key=tier\n--allow-empty' ] \
    && contains "$STEP_OUT" 'ReARM custom properties: sending to ReARM (include: team, tier)' || { explain; return 1; }
}
cell T-1111 'include list not passed' t1111

t1112() {
  printf '[]' > "$T/rest-empty.json"
  run_step FAKE_CURL_BODY="$T/rest-empty.json"
  rearm_called && [ "$(nul_list "$REC/rearm.argv" | tail -n 2)" = $'--observedat=2026-12-28T12:00:00Z\n--allow-empty' ] \
    && [ "$(cat "$REC/rearm.file")" = '[]' ] || { explain; return 1; }
}
cell T-1112 'an empty read was not sent with --allow-empty' t1112

READ_404='Could not read this repository'"'"'s custom properties from GitHub (HTTP 404).'
t1113() {
  run_step FAKE_CURL_BODY="$FIX/rest-not-found.json" FAKE_CURL_CODE=404 FAKE_CURL_EXIT=22
  ! rearm_called && [ "$STEP_RC" = 0 ] && output_is FAILED '' \
    && [ "$(grep -c "^::warning title=ReARM custom properties::$READ_404" "$STEP_OUT")" = 1 ] || { explain; return 1; }
  run_step FAKE_CURL_BODY="$FIX/rest-not-found.json" FAKE_CURL_CODE=404 FAKE_CURL_EXIT=22 CP_FATAL=TRUE
  ! rearm_called && [ "$STEP_RC" = 1 ] && output_is FAILED '' \
    && [ "$(grep -c "^::error title=ReARM custom properties::$READ_404" "$STEP_OUT")" = 1 ] || { explain; return 1; }
}
cell T-1113 'a 404 read was not a FAILED warning, or fatal not an error' t1113

t1114() {
  run_step FAKE_CURL_BODY='' FAKE_CURL_CODE=000 FAKE_CURL_EXIT=6
  ! rearm_called && [ "$STEP_RC" = 0 ] \
    && contains "$STEP_OUT" "::warning title=ReARM custom properties::Could not read this repository's custom properties from GitHub (curl exit 6). Nothing was sent to ReARM. The job's GITHUB_TOKEN reads them with no extra permission; check that the repository belongs to an organization and, on GitHub Enterprise Server, that the server has the repository custom properties API." \
    || { explain; return 1; }
  run_step FAKE_CURL_BODY='' FAKE_CURL_CODE=000 FAKE_CURL_EXIT=2
  ! rearm_called && [ "$STEP_RC" = 0 ] \
    && contains "$STEP_OUT" "::warning title=ReARM custom properties::Could not read this repository's custom properties from GitHub (curl exit 2). Nothing was sent to ReARM. curl exit 2 usually means curl is too old: the read needs curl 7.76 or later (for --fail-with-body)." \
    && not_contains "$STEP_OUT" 'belongs to an organization' || { explain; return 1; }
}
cell T-1114 'curl failures were not reported as designed' t1114

t1115() {
  run_step GITHUB_EVENT_NAME=pull_request GITHUB_REF=refs/pull/3/merge CP_REFS='refs/pull/*' CP_FATAL=true
  ! curl_called && ! rearm_called && [ "$STEP_RC" = 0 ] && output_is SKIPPED '' \
    && lines_equal "$STEP_OUT" '::notice title=ReARM custom properties::Skipped: repository custom properties are not synced from pull request events (a pull request from a fork has no ReARM credentials, and a pull request run is not the default branch).' \
    || { explain; return 1; }
}
cell T-1115 'a pull request run was not skipped with the notice' t1115

t1116() {
  run_step GITHUB_REF=refs/heads/feature/x
  ! curl_called && [ "$STEP_RC" = 0 ] && output_is SKIPPED '' \
    && lines_equal "$STEP_OUT" '::notice title=ReARM custom properties::Skipped: refs/heads/feature/x is not the default branch (main) and matches no sync_custom_properties_refs pattern; properties are synced from the default branch and from schedule runs.' \
    || { explain; return 1; }
}
cell T-1116 'another ref was not skipped with the notice' t1116

t1117() {
  run_step CP_OWNER_TYPE=User
  ! curl_called && [ "$STEP_RC" = 0 ] \
    && lines_equal "$STEP_OUT" '::notice title=ReARM custom properties::Skipped: this repository belongs to a personal account, and only organization repositories have custom properties.' \
    || { explain; return 1; }
}
cell T-1117 'a personal repository was not skipped with the notice' t1117

BAD_VALUE='sync_custom_properties must be true or false; the sync was skipped.'
t1118() {
  run_step CP_ENABLED=yes
  ! curl_called && [ "$STEP_RC" = 0 ] && output_is FAILED '' \
    && lines_equal "$STEP_OUT" "::warning title=ReARM custom properties::$BAD_VALUE" || { explain; return 1; }
  run_step CP_ENABLED=yes CP_FATAL=true
  ! curl_called && [ "$STEP_RC" = 1 ] \
    && lines_equal "$STEP_OUT" "::error title=ReARM custom properties::$BAD_VALUE" || { explain; return 1; }
  run_step CP_ENABLED=TRUE
  check_t1110_run
}
cell T-1118 'the input value check differs' t1118

t1119() {
  run_step PATH="$D_NO_REARM:$SYSTEM_PATH"
  ! curl_called && [ "$STEP_RC" = 0 ] && output_is FAILED '' \
    && lines_equal "$STEP_OUT" '::warning title=ReARM custom properties::The ReARM CLI (rearm) is not on PATH: add relizaio/rearm-actions/setup-cli before initialize. Nothing was sent.' \
    || { explain; return 1; }
}
cell T-1119 'no CLI was not reported' t1119

t1120() {
  printf '%s\n' 'Error: unknown command "setproperties" for "rearm"' > "$T/too-old.err"
  run_step FAKE_REARM_STDOUT="$T/cli-empty" FAKE_REARM_STDERR="$T/too-old.err" FAKE_REARM_EXIT=1
  [ "$STEP_RC" = 0 ] && output_is FAILED '' \
    && contains "$STEP_OUT" "::warning title=ReARM custom properties::The ReARM CLI on PATH has no setproperties command: this needs a ReARM CLI release that has it (set setup-cli's version and digest to such a release). Nothing was sent." \
    || { explain; return 1; }
}
cell T-1120 'an old CLI was not reported' t1120

t1121() {
  failed_json "$STALE_ERROR" > "$T/stale.json"
  run_step FAKE_REARM_STDOUT="$T/stale.json" FAKE_REARM_STDERR="$T/cli-empty" FAKE_REARM_EXIT=1 CP_FATAL=true
  [ "$STEP_RC" = 0 ] && output_is STALE '' \
    && contains "$STEP_OUT" "::notice title=ReARM custom properties::Not written: ReARM already holds properties of this repository observed later than this run's read (written by a newer run, or by another workflow or branch with a ReARM credential for this repository)." \
    && not_contains "$STEP_OUT" '::warning' && not_contains "$STEP_OUT" '::error' || { explain; return 1; }
}
cell T-1121 'a stale answer was not a notice' t1121

NA_TEXT='ReARM did not write the repository properties: ReARM answered Not authorized: the credential may not write'
t1122() {
  failed_json 'ReARM answered Not authorized: the credential may not write' > "$T/na.json"
  run_step FAKE_REARM_STDOUT="$T/na.json" FAKE_REARM_STDERR="$T/cli-empty" FAKE_REARM_EXIT=1
  [ "$STEP_RC" = 0 ] && output_is FAILED '' \
    && contains "$STEP_OUT" "::warning title=ReARM custom properties::$NA_TEXT" || { explain; return 1; }
  run_step FAKE_REARM_STDOUT="$T/na.json" FAKE_REARM_STDERR="$T/cli-empty" FAKE_REARM_EXIT=1 CP_FATAL=true
  [ "$STEP_RC" = 1 ] && contains "$STEP_OUT" "::error title=ReARM custom properties::$NA_TEXT" || { explain; return 1; }
}
cell T-1122 'a failed write was not a warning, or fatal not an error' t1122

t1123() {
  printf '%s\n' 'setproperties: --include-key "[" is not a valid pattern' > "$T/refused.err"
  run_step FAKE_REARM_STDOUT="$T/cli-empty" FAKE_REARM_STDERR="$T/refused.err" FAKE_REARM_EXIT=2
  [ "$STEP_RC" = 0 ] && output_is FAILED '' \
    && grep -qxF 'setproperties: --include-key "[" is not a valid pattern' "$STEP_OUT" \
    && contains "$STEP_OUT" '::warning title=ReARM custom properties::The ReARM CLI refused the input before sending it (exit code 2); see the setproperties line above. Nothing was sent.' \
    || { explain; return 1; }
}
cell T-1123 'a local refusal was not reported' t1123

t1124() {
  printf '%s\n' 'setproperties: x ::set-output name=a::b' '::add-mask::y' '##[error]z' > "$T/hostile.err"
  failed_json 'e ::error::boom ##[warning]w' > "$T/hostile.json"
  run_step FAKE_REARM_STDOUT="$T/hostile.json" FAKE_REARM_STDERR="$T/hostile.err" FAKE_REARM_EXIT=1
  [ "$(grep -c '^::' "$STEP_OUT")" = 1 ] && [ "$(grep -c '^::warning title=ReARM custom properties::' "$STEP_OUT")" = 1 ] \
    && not_contains "$STEP_OUT" '##[' \
    && contains "$STEP_OUT" 'setproperties: x :~:set-output name=a:~:b' && contains "$STEP_OUT" ':~:add-mask:~:y' \
    && contains "$STEP_OUT" '#~#[error]z' && contains "$STEP_OUT" 'e :~:error:~:boom #~#[warning]w' || { explain; return 1; }
}
cell T-1124 'hostile CLI text reached the log as a command' t1124

STORED_AS='::notice title=ReARM custom properties::Stored as CI_KEY, not CI_FEDERATED: ReARM stores CI_FEDERATED only for this repository'"'"'s own identity under a trust rule granting READ_WRITE or more, writing from the base branch of every component, outside a pull request event.'
t1125() {
  run_step CP_REARM_API_KEY='' CP_REARM_API_ID=''
  [ "$(nul_list "$REC/rearm.argv" | head -n 3)" = $'--uri=http://127.0.0.1:9\n--auth=github-oidc\nsetproperties' ] \
    && ! nul_list "$REC/rearm.env" | grep -q '^REARM_APIKEY=' && [ "$STEP_RC" = 0 ] \
    && grep -qxF "$STORED_AS" "$STEP_OUT" && output_is CHANGED CI_KEY || { explain; return 1; }
  run_step CP_REARM_API_KEY='' CP_REARM_API_ID='' FAKE_REARM_STDOUT="$FIX/ok-federated.json"
  [ "$STEP_RC" = 0 ] && not_contains "$STEP_OUT" 'Stored as' && output_is CHANGED CI_FEDERATED || { explain; return 1; }
}
cell T-1125 'the github-oidc run differs' t1125

t1126() {
  run_step GITHUB_API_URL='http://api.github.example'
  ! curl_called && ! rearm_called \
    && lines_equal "$STEP_OUT" '::warning title=ReARM custom properties::GITHUB_API_URL is not an https URL; the custom properties were not read. Nothing was sent.' \
    || { explain; return 1; }
  run_step CP_GITHUB_TOKEN=''
  ! curl_called && ! rearm_called \
    && lines_equal "$STEP_OUT" '::warning title=ReARM custom properties::No GitHub token is available to read the custom properties. Nothing was sent.' \
    || { explain; return 1; }
}
cell T-1126 'a missing token or a non-https API URL was not refused' t1126

t1127() {
  local include
  include='$(touch '"$T"'/pwn1)`touch '"$T"'/pwn2`;x'
  run_step CP_INCLUDE="$include" CP_REFS='*$(touch '"$T"'/pwn3)*'
  [ ! -e "$T/pwn1" ] && [ ! -e "$T/pwn2" ] && [ ! -e "$T/pwn3" ] \
    && nul_list "$REC/rearm.argv" | grep -qxF -- "--include-key=$include" || { explain; return 1; }
}
cell T-1127 'an input value ran as shell code' t1127

# ---------- 4.3 the real CLI ----------

real_cli_ok=1
if [ -z "$REARM_CLI_LOCAL_BINARY" ]; then
  real_cli_ok=0
  for id in T-1130 T-1131 T-1132 T-1133; do skip "$id" 'REARM_CLI_LOCAL_BINARY not set'; done
elif [ ! -x "$REARM_CLI_LOCAL_BINARY" ]; then
  real_cli_ok=0
  for id in T-1130 T-1131 T-1132 T-1133; do fail "$id" "REARM_CLI_LOCAL_BINARY $REARM_CLI_LOCAL_BINARY is not executable"; done
fi

if [ "$real_cli_ok" = 1 ]; then
  D2="$T/fakes-real"
  mkdir -p "$D2" "$T/real-home"
  cp "$D/curl" "$D/date" "$D2/"
  printf 'auth: session\n' > "$T/real-home/.rearm.yaml"
  cat > "$D2/rearm" <<'EOF'
#!/bin/bash
"$REAL_REARM" "$@" > "$FAKE_REC/real.stdout"
rc=$?
cat "$FAKE_REC/real.stdout"
printf '%s' "$rc" > "$FAKE_REC/real.exit"
exit "$rc"
EOF
  set_shebang "$D2/rearm"
  PORT=$(python3 -c 'import socket; s=socket.socket(); s.bind(("127.0.0.1", 0)); print(s.getsockname()[1]); s.close()')
  REAL_URL="http://127.0.0.1:$PORT"

  run_real() {
    run_step PATH="$D2:$SYSTEM_PATH" HOME="$T/real-home" REAL_REARM="$REARM_CLI_LOCAL_BINARY" \
      CP_REARM_API_URL="$REAL_URL" FAKE_CURL_BODY="$FIX/rest-three.json" "$@"
  }

  t1130() {
    run_real CP_INCLUDE='team,lang'
    [ "$(cat "$REC/real.exit")" = 1 ] \
      && jq -e '.vcsUri == "https://github.com/acme/shop" and .observedAt == "2026-12-28T12:00:00.000Z"
        and .includeKeys == ["team","lang"] and .allowEmpty == true
        and .properties == [{"key":"team","value":"core"},{"key":"lang","value":"java"},{"key":"lang","value":"ts"}]
        and .result == "FAILED" and (.error | startswith("the call to ReARM failed: "))
        and (.error | contains("connection refused"))' "$REC/real.stdout" >/dev/null \
      && grep -q '^::warning title=ReARM custom properties::ReARM did not write the repository properties: .*connection refused' "$STEP_OUT" \
      && not_contains "$STEP_OUT" 'browser-login' && [ "$STEP_RC" = 0 ] || { explain; return 1; }
  }
  cell T-1130 'the real CLI did not take the argv and environment' t1130

  t1131() {
    run_real CP_INCLUDE='nomatch'
    [ "$(cat "$REC/real.exit")" = 1 ] && jq -e '.properties == [] and .allowEmpty == true' "$REC/real.stdout" >/dev/null \
      && contains "$STEP_OUT" 'setproperties: --include-key "nomatch" matches no property of the input' || { explain; return 1; }
  }
  cell T-1131 'the real CLI did not warn about an unmatched include glob' t1131

  t1132() {
    run_real FAKE_CURL_BODY="$FIX/rest-not-found.json"
    [ "$(cat "$REC/real.exit")" = 2 ] && [ ! -s "$REC/real.stdout" ] \
      && contains "$STEP_OUT" 'setproperties: --propertiesfile is not a github-rest document: an object, not an array (a GitHub error answer?); nothing was sent' \
      && contains "$STEP_OUT" '::warning title=ReARM custom properties::The ReARM CLI refused the input before sending it (exit code 2)' \
      || { explain; return 1; }
  }
  cell T-1132 'the real CLI did not refuse an error object' t1132

  t1133() {
    local rc
    env -i HOME="$T/real-home" PATH="$SYSTEM_PATH" REARM_APIKEY='K-SECRET-1' REARM_AUTH='session' \
      "$REARM_CLI_LOCAL_BINARY" "--uri=$REAL_URL" --apikeyid=K-ID-1 setproperties \
      --vcsuri=https://github.com/acme/shop "--propertiesfile=$FIX/rest-three.json" --propertiesformat=github-rest \
      --observedat=2026-12-28T12:00:00Z --include-key=team --include-key=lang --allow-empty \
      > "$T/t1133.out" 2> "$T/t1133.err"
    rc=$?
    [ "$rc" = 1 ] && [ ! -s "$T/t1133.out" ] \
      && [ "$(cat "$T/t1133.err")" = 'Error: no browser-login session on file; run `rearm login`' ] \
      || { printf '  exit %s, stderr %s\n' "$rc" "$(cat "$T/t1133.err")" >&2; return 1; }
  }
  cell T-1133 'without --auth the real CLI did not switch to the session (control)' t1133
fi

# ---------- 4.4 repository checks ----------

t1135() {
  python3 - "$ACTION" <<'EOF'
import sys
import yaml
with open(sys.argv[1]) as f:
    doc = yaml.safe_load(f)
want_inputs = {
    'sync_custom_properties': 'false',
    'custom_properties_include': '',
    'sync_custom_properties_refs': '',
    'sync_custom_properties_fatal': 'false',
}
for name, default in want_inputs.items():
    i = doc['inputs'].get(name)
    assert i is not None, name
    assert i.get('default') == default, (name, i.get('default'))
    assert i.get('required') is False, name
want_outputs = {
    'custom_properties_result': '${{ steps.sync-custom-properties.outputs.result }}',
    'custom_properties_source': '${{ steps.sync-custom-properties.outputs.source }}',
}
for name, value in want_outputs.items():
    assert doc['outputs'][name]['value'] == value, name
ids = [s.get('id') for s in doc['runs']['steps']]
i = ids.index('initialize')
assert ids[i + 1] == 'sync-custom-properties', ids
EOF
}
cell T-1135 'initialize/action.yaml lacks the inputs, outputs or step order' t1135

t1136() {
  awk '/^    - id: sync-custom-properties$/ { on = 1; print; next }
       on && /^    - / { exit }
       on { print }' "$ACTION" > "$T/step.yaml"
  cmp -s "$T/step.yaml" "$FIX/sync-step.yaml"
}
cell T-1136 'the step block differs from test/fixtures/sync-step.yaml' t1136

t1137() {
  local why=''
  "$BASH_BIN" -n "$SCRIPT" || why="$why bash -n;"
  for s in '${{' GITHUB_EVENT_PATH github-event 'set -x' xtrace mapfile readarray 'declare -A' ',,}' '^^}' --component; do
    grep -qF -- "$s" "$SCRIPT" && why="$why contains $s;"
  done
  grep -nE -- '--apikey([^i]|$)' "$SCRIPT" && why="$why --apikey;"
  grep -nE -- "(^|[[:space:]\"'(])-k" "$SCRIPT" && why="$why -k;"
  grep -qF -- '--apikeyid=' "$SCRIPT" || why="$why no --apikeyid=;"
  [ -z "$why" ] || { printf '  %s\n' "$why" >&2; return 1; }
}
cell T-1137 'the script holds a forbidden form' t1137

if git -C "$ROOT" cat-file -e "$BASE_COMMIT^{commit}" 2>/dev/null; then
  cell T-1138 'setup-cli differs from main' git -C "$ROOT" diff --quiet "$BASE_COMMIT" -- setup-cli

  t1139() {
    local f
    git -C "$ROOT" diff -U0 "$BASE_COMMIT" | grep '^+' | grep -v '^+++ ' > "$T/added.txt"
    if LC_ALL=C grep -n "$(printf '[\200-\377]')" "$T/added.txt" >&2; then
      return 1
    fi
    for f in $(git -C "$ROOT" ls-files --others --exclude-standard); do
      if LC_ALL=C grep -n "$(printf '[\200-\377]')" "$ROOT/$f" >&2; then
        return 1
      fi
    done
    return 0
  }
  cell T-1139 'a new or added line holds a byte above 0x7F' t1139
else
  fail T-1138 "commit $BASE_COMMIT is not in this clone"
  fail T-1139 "commit $BASE_COMMIT is not in this clone"
fi

t1143() {
  local readme why=''
  readme="$ROOT/initialize/README.md"
  for name in sync_custom_properties custom_properties_include sync_custom_properties_refs sync_custom_properties_fatal \
    custom_properties_result custom_properties_source; do
    [ "$(grep -c "^| \`$name\` |" "$readme")" = 1 ] || why="$why no table row for $name;"
  done
  awk '/^## Repository custom properties$/ { seen = 1 } /^## How It Works$/ { exit !seen }' "$readme" \
    || why="$why no Repository custom properties section before How It Works;"
  awk '/^### \[Initialize\]/ { on = 1; next } on && /^###/ { exit } on { print }' "$ROOT/README.md" \
    | grep -qF 'sync_custom_properties' || why="$why root README Initialize entry;"
  [ -z "$why" ] || { printf '  %s\n' "$why" >&2; return 1; }
}
cell T-1143 'the README lacks rows or the section (the tester reads the section text)' t1143

if [ "$FAILS" -ne 0 ]; then
  printf '%s cell(s) failed\n' "$FAILS"
  exit 1
fi
printf 'all cells passed\n'
