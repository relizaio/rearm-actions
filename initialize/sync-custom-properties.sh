#!/usr/bin/env bash
# Sends this repository's GitHub custom property values to ReARM with `rearm setproperties`.
# Run by the sync-custom-properties step of initialize/action.yaml; every input arrives through the
# step's env (CP_*). Bash 3.2 compatible. Source it to test the cp_* functions: cp_main runs only when
# the file is executed.

set -o pipefail

readonly CP_TITLE='ReARM custom properties'
readonly CP_PREFIX='ReARM custom properties: '

# gate values (cp_gate)
readonly CP_GATE_RUN='RUN'
readonly CP_GATE_SKIP_PULL_REQUEST='SKIP_PULL_REQUEST'
readonly CP_GATE_SKIP_PERSONAL='SKIP_PERSONAL'
readonly CP_GATE_SKIP_REF='SKIP_REF'

# verdicts (cp_interpret)
readonly CP_VERDICT_CHANGED='CHANGED'
readonly CP_VERDICT_UNCHANGED='UNCHANGED'
readonly CP_VERDICT_STALE='STALE'
readonly CP_VERDICT_FAILED='FAILED'
readonly CP_VERDICT_CLI_TOO_OLD='CLI_TOO_OLD'
readonly CP_VERDICT_REFUSED_LOCALLY='REFUSED_LOCALLY'
readonly CP_VERDICT_UNEXPECTED='UNEXPECTED'

# step results (output custom_properties_result)
readonly CP_RESULT_SKIPPED='SKIPPED'
readonly CP_RESULT_CHANGED='CHANGED'
readonly CP_RESULT_UNCHANGED='UNCHANGED'
readonly CP_RESULT_STALE='STALE'
readonly CP_RESULT_FAILED='FAILED'

# annotation levels
readonly CP_LEVEL_NONE=''
readonly CP_LEVEL_NOTICE='notice'
readonly CP_LEVEL_WARNING='warning'
readonly CP_LEVEL_ERROR='error'

# the CLI's JSON values
readonly CP_JSON_OK='OK'
readonly CP_JSON_FAILED='FAILED'
readonly CP_SOURCE_CI_FEDERATED='CI_FEDERATED'
readonly CP_AUTH_KEY='key'
readonly CP_AUTH_GITHUB_OIDC='github-oidc'

readonly CP_STALE_TEXT='set of this repository was observed later'
readonly CP_TOO_OLD_TEXT='unknown command "setproperties"'

readonly CP_MSG_BAD_VALUE='sync_custom_properties must be true or false; the sync was skipped.'
readonly CP_MSG_SKIP_PULL_REQUEST='Skipped: repository custom properties are not synced from pull request events (a pull request from a fork has no ReARM credentials, and a pull request run is not the default branch).'
readonly CP_MSG_SKIP_PERSONAL='Skipped: this repository belongs to a personal account, and only organization repositories have custom properties.'
readonly CP_MSG_NO_CLI='The ReARM CLI (rearm) is not on PATH: add relizaio/rearm-actions/setup-cli before initialize. Nothing was sent.'
readonly CP_MSG_NO_JQ="jq is not on PATH; it is needed to read the ReARM CLI's result. Nothing was sent."
readonly CP_MSG_NO_TOKEN='No GitHub token is available to read the custom properties. Nothing was sent.'
readonly CP_MSG_API_URL='GITHUB_API_URL is not an https URL; the custom properties were not read. Nothing was sent.'
readonly CP_MSG_READ_REMEDY="Nothing was sent to ReARM. The job's GITHUB_TOKEN reads them with no extra permission; check that the repository belongs to an organization and, on GitHub Enterprise Server, that the server has the repository custom properties API."
readonly CP_MSG_READ_CURL2_REMEDY='Nothing was sent to ReARM. curl exit 2 usually means curl is too old: the read needs curl 7.76 or later (for --fail-with-body).'
readonly CP_MSG_STALE="Not written: ReARM already holds properties of this repository observed later than this run's read (written by a newer run, or by another workflow or branch with a ReARM credential for this repository)."
readonly CP_MSG_CLI_TOO_OLD="The ReARM CLI on PATH has no setproperties command: this needs a ReARM CLI release that has it (set setup-cli's version and digest to such a release). Nothing was sent."
readonly CP_MSG_REFUSED_LOCALLY='The ReARM CLI refused the input before sending it (exit code 2); see the setproperties line above. Nothing was sent.'

CP_ARGS=()
CP_FATAL_ON=0
CP_OUT_ERROR=''
CP_OUT_OUTCOME=''
CP_OUT_SOURCE=''
CP_OUT_SOURCE_TEXT=''
CP_OUT_URI=''
CP_VERDICT=''
CP_TMP_FILES=()

# cp_log_safe <text>: every byte outside 0x20-0x7E becomes '?', every '##' becomes '#~#' and every '::'
# becomes ':~:', repeated until none is left (D14).
cp_log_safe() {
  local s pat rep
  s=$(printf '%s' "$1" | LC_ALL=C tr -c '\040-\176' '?')
  pat='##'
  rep='#~#'
  while [[ $s == *"$pat"* ]]; do
    s=${s//$pat/$rep}
  done
  pat='::'
  rep=':~:'
  while [[ $s == *"$pat"* ]]; do
    s=${s//$pat/$rep}
  done
  printf '%s\n' "$s"
}

# cp_gh_escape <text>: annotation data escaping, '%' to '%25' (after cp_log_safe, which removed CR and LF).
cp_gh_escape() {
  local s pat rep
  s=$1
  pat='%'
  rep='%25'
  s=${s//$pat/$rep}
  printf '%s\n' "$s"
}

# cp_split_list <text>: one item per line; split on LF and commas, each piece trimmed of spaces, tabs
# and CR at both ends; empty pieces and pieces starting with '#' skipped.
cp_split_list() {
  local text nl tab cr piece
  text=$1
  nl=$'\n'
  tab=$'\t'
  cr=$'\r'
  text=${text//,/$nl}
  while IFS= read -r piece || [ -n "$piece" ]; do
    while :; do
      case "$piece" in
        ' '*|"$tab"*|"$cr"*) piece=${piece#?} ;;
        *) break ;;
      esac
    done
    while :; do
      case "$piece" in
        *' '|*"$tab"|*"$cr") piece=${piece%?} ;;
        *) break ;;
      esac
    done
    case "$piece" in
      ''|'#'*) ;;
      *) printf '%s\n' "$piece" ;;
    esac
  done <<EOF
$text
EOF
}

# cp_gate: the default-branch gate (D11). Prints RUN, SKIP_PULL_REQUEST, SKIP_PERSONAL or SKIP_REF.
cp_gate() {
  local glob globs
  case "$GITHUB_EVENT_NAME" in
    pull_request*)
      printf '%s\n' "$CP_GATE_SKIP_PULL_REQUEST"
      return 0
      ;;
  esac
  if [ "$CP_OWNER_TYPE" = 'User' ]; then
    printf '%s\n' "$CP_GATE_SKIP_PERSONAL"
    return 0
  fi
  if [ "$GITHUB_EVENT_NAME" = 'schedule' ]; then
    printf '%s\n' "$CP_GATE_RUN"
    return 0
  fi
  if [ -n "$CP_DEFAULT_BRANCH" ] && [ "$GITHUB_REF" = "refs/heads/$CP_DEFAULT_BRANCH" ]; then
    printf '%s\n' "$CP_GATE_RUN"
    return 0
  fi
  globs=$(cp_split_list "$CP_REFS")
  if [ -n "$globs" ]; then
    while IFS= read -r glob; do
      # the glob is a pattern on the right of ==: an expanded $(...) in it is text, never a command
      if [ -n "$glob" ] && [[ $GITHUB_REF == $glob ]]; then
        printf '%s\n' "$CP_GATE_RUN"
        return 0
      fi
    done <<EOF
$globs
EOF
  fi
  printf '%s\n' "$CP_GATE_SKIP_REF"
}

# cp_auth_mode: rearm_auth when given, else key when a key is given, else github-oidc (D9).
cp_auth_mode() {
  if [ -n "$CP_REARM_AUTH" ]; then
    printf '%s\n' "$CP_REARM_AUTH"
  elif [ -n "$CP_REARM_API_KEY" ]; then
    printf '%s\n' "$CP_AUTH_KEY"
  else
    printf '%s\n' "$CP_AUTH_GITHUB_OIDC"
  fi
}

# cp_build_args <file> <observedAt>: fills CP_ARGS per D9; every value-carrying flag is one --name=value.
cp_build_args() {
  local file observed glob globs
  file=$1
  observed=$2
  CP_ARGS=("--uri=$CP_REARM_API_URL")
  if [ -n "$CP_REARM_API_ID" ]; then
    CP_ARGS+=("--apikeyid=$CP_REARM_API_ID")
  fi
  CP_ARGS+=("--auth=$(cp_auth_mode)")
  if [ -n "$CP_REARM_ORG" ]; then
    CP_ARGS+=("--org=$CP_REARM_ORG")
  fi
  CP_ARGS+=(setproperties "--vcsuri=$CP_VCS_URI" "--propertiesfile=$file" '--propertiesformat=github-rest' "--observedat=$observed")
  globs=$(cp_split_list "$CP_INCLUDE")
  if [ -n "$globs" ]; then
    while IFS= read -r glob; do
      CP_ARGS+=("--include-key=$glob")
    done <<EOF
$globs
EOF
  fi
  CP_ARGS+=(--allow-empty)
}

# cp_json_string <file> <field>: the field's value when it is a string, else nothing.
cp_json_string() {
  jq -r --arg f "$2" '.[$f] | if type == "string" then . else empty end' "$1" 2>/dev/null
}

# cp_interpret <exit code> <stdout file> <stderr file>: the verdict of D12. Prints it, sets CP_VERDICT and
# CP_OUT_ERROR, CP_OUT_OUTCOME, CP_OUT_SOURCE (only when it matches ^[A-Z_]{1,40}$), CP_OUT_SOURCE_TEXT
# (as answered) and CP_OUT_URI from the JSON (empty when absent).
cp_interpret() {
  local code out err valid result
  code=$1
  out=$2
  err=$3
  CP_OUT_ERROR=''
  CP_OUT_OUTCOME=''
  CP_OUT_SOURCE=''
  CP_OUT_SOURCE_TEXT=''
  CP_OUT_URI=''
  result=''
  valid=0
  if [ -s "$out" ] && jq -e 'type == "object"' "$out" >/dev/null 2>&1; then
    valid=1
    result=$(cp_json_string "$out" result)
    CP_OUT_ERROR=$(cp_json_string "$out" error)
    CP_OUT_OUTCOME=$(cp_json_string "$out" outcome)
    CP_OUT_SOURCE_TEXT=$(cp_json_string "$out" source)
    CP_OUT_URI=$(cp_json_string "$out" repositoryUri)
    if printf '%s' "$CP_OUT_SOURCE_TEXT" | LC_ALL=C grep -Eqx '[A-Z_]{1,40}'; then
      CP_OUT_SOURCE=$CP_OUT_SOURCE_TEXT
    fi
  fi
  CP_VERDICT=$CP_VERDICT_UNEXPECTED
  if [ "$code" = '0' ] && [ "$valid" = 1 ] && [ "$result" = "$CP_JSON_OK" ]; then
    case "$CP_OUT_OUTCOME" in
      "$CP_VERDICT_CHANGED") CP_VERDICT=$CP_VERDICT_CHANGED ;;
      "$CP_VERDICT_UNCHANGED") CP_VERDICT=$CP_VERDICT_UNCHANGED ;;
    esac
  elif [ "$code" = '1' ] && [ "$valid" = 1 ] && [ "$result" = "$CP_JSON_FAILED" ]; then
    case "$CP_OUT_ERROR" in
      *"$CP_STALE_TEXT"*) CP_VERDICT=$CP_VERDICT_STALE ;;
      *) CP_VERDICT=$CP_VERDICT_FAILED ;;
    esac
  elif [ "$code" = '1' ] && [ "$valid" = 0 ] && [ -f "$err" ] && grep -qF -- "$CP_TOO_OLD_TEXT" "$err"; then
    CP_VERDICT=$CP_VERDICT_CLI_TOO_OLD
  elif [ "$code" = '2' ]; then
    CP_VERDICT=$CP_VERDICT_REFUSED_LOCALLY
  fi
  printf '%s\n' "$CP_VERDICT"
}

# cp_finish <result> <failed: 0|1> <annotation level> <text>: writes the step outputs, prints the
# annotation and returns the step's exit code (D13). A failure is a warning, or an error with exit 1 when
# sync_custom_properties_fatal is true. <text> holds only fixed text and cp_log_safe output.
cp_finish() {
  local result failed level text source
  result=$1
  failed=$2
  level=$3
  text=$4
  source=''
  case "$result" in
    "$CP_RESULT_CHANGED"|"$CP_RESULT_UNCHANGED") source=$CP_OUT_SOURCE ;;
  esac
  if [ -n "$GITHUB_OUTPUT" ]; then
    {
      printf 'result=%s\n' "$result"
      printf 'source=%s\n' "$source"
    } >> "$GITHUB_OUTPUT"
  fi
  if [ "$failed" = 1 ]; then
    if [ "$CP_FATAL_ON" = 1 ]; then
      level=$CP_LEVEL_ERROR
    else
      level=$CP_LEVEL_WARNING
    fi
  fi
  if [ -n "$level" ]; then
    printf '::%s title=%s::%s\n' "$level" "$CP_TITLE" "$(cp_gh_escape "$text")"
  fi
  if [ "$failed" = 1 ] && [ "$CP_FATAL_ON" = 1 ]; then
    return 1
  fi
  return 0
}

cp_fail() {
  cp_finish "$CP_RESULT_FAILED" 1 "$CP_LEVEL_WARNING" "$1"
}

cp_cleanup() {
  local f
  for f in "${CP_TMP_FILES[@]}"; do
    [ -n "$f" ] && rm -f -- "$f"
  done
}

cp_mktemp() {
  mktemp "${RUNNER_TEMP:-/tmp}/rearm-props.XXXXXX"
}

# cp_unset_rearm_env: removes every variable whose name starts with REARM_ in any case (D10).
cp_unset_rearm_env() {
  local v
  for v in $(compgen -e); do
    case "$v" in
      [Rr][Ee][Aa][Rr][Mm]_*) unset "$v" ;;
    esac
  done
}

cp_main() {
  local enabled fatal gate text body out err observed url code crc rc g globs include_text default_text line

  # 1. the input value
  enabled=$(printf '%s' "$CP_ENABLED" | tr 'A-Z' 'a-z')
  fatal=$(printf '%s' "$CP_FATAL" | tr 'A-Z' 'a-z')
  if [ "$fatal" = 'true' ]; then
    CP_FATAL_ON=1
  fi
  if [ "$enabled" != 'true' ]; then
    cp_fail "$CP_MSG_BAD_VALUE"
    return $?
  fi

  # 2. the gate
  gate=$(cp_gate)
  case "$gate" in
    "$CP_GATE_SKIP_PULL_REQUEST")
      cp_finish "$CP_RESULT_SKIPPED" 0 "$CP_LEVEL_NOTICE" "$CP_MSG_SKIP_PULL_REQUEST"
      return $?
      ;;
    "$CP_GATE_SKIP_PERSONAL")
      cp_finish "$CP_RESULT_SKIPPED" 0 "$CP_LEVEL_NOTICE" "$CP_MSG_SKIP_PERSONAL"
      return $?
      ;;
    "$CP_GATE_SKIP_REF")
      default_text=''
      if [ -n "$CP_DEFAULT_BRANCH" ]; then
        default_text=" ($(cp_log_safe "$CP_DEFAULT_BRANCH"))"
      fi
      text="Skipped: $(cp_log_safe "$GITHUB_REF") is not the default branch$default_text and matches no sync_custom_properties_refs pattern; properties are synced from the default branch and from schedule runs."
      cp_finish "$CP_RESULT_SKIPPED" 0 "$CP_LEVEL_NOTICE" "$text"
      return $?
      ;;
  esac

  # 3. the CLI and jq
  if ! command -v rearm >/dev/null 2>&1; then
    cp_fail "$CP_MSG_NO_CLI"
    return $?
  fi
  if ! command -v jq >/dev/null 2>&1; then
    cp_fail "$CP_MSG_NO_JQ"
    return $?
  fi

  # 4. the token and the API URL
  if [ -z "$CP_GITHUB_TOKEN" ]; then
    cp_fail "$CP_MSG_NO_TOKEN"
    return $?
  fi
  case "$GITHUB_API_URL" in
    https://*) ;;
    *)
      cp_fail "$CP_MSG_API_URL"
      return $?
      ;;
  esac

  # 5. temporary files, removed on exit
  trap cp_cleanup EXIT
  body=$(cp_mktemp) && CP_TMP_FILES+=("$body") \
    && out=$(cp_mktemp) && CP_TMP_FILES+=("$out") \
    && err=$(cp_mktemp) && CP_TMP_FILES+=("$err")
  if [ $? -ne 0 ]; then
    cp_fail 'Could not create a temporary file under RUNNER_TEMP. Nothing was sent.'
    return $?
  fi

  # 6. the time of the read
  observed=$(date -u +%Y-%m-%dT%H:%M:%SZ)

  # 7. the read; the token goes to curl on its standard input only
  url="$GITHUB_API_URL/repos/$GITHUB_REPOSITORY/properties/values"
  printf '%s\n' "$CP_PREFIX$(cp_log_safe "reading $url")"
  code=$(printf 'header = "Authorization: Bearer %s"\n' "$CP_GITHUB_TOKEN" | curl --config - \
    --silent --show-error --fail-with-body --proto =https --max-time 30 --retry 2 --retry-delay 2 \
    --max-filesize 1048576 -H 'Accept: application/vnd.github+json' -H 'X-GitHub-Api-Version: 2022-11-28' \
    -o "$body" -w '%{http_code}' "$url")
  crc=$?
  unset CP_GITHUB_TOKEN
  case "$code" in
    [0-9][0-9][0-9]) ;;
    *) code='000' ;;
  esac

  # 8. only curl exit 0 with status 200 is sent
  if [ "$crc" -ne 0 ] || [ "$code" != '200' ]; then
    if [ "$code" = '000' ] || [ "$code" = '200' ]; then
      if [ "$crc" -eq 2 ]; then
        cp_fail "Could not read this repository's custom properties from GitHub (curl exit 2). $CP_MSG_READ_CURL2_REMEDY"
        return $?
      fi
      cp_fail "Could not read this repository's custom properties from GitHub (curl exit $crc). $CP_MSG_READ_REMEDY"
      return $?
    fi
    cp_fail "Could not read this repository's custom properties from GitHub (HTTP $code). $CP_MSG_READ_REMEDY"
    return $?
  fi

  # 9. the write
  cp_unset_rearm_env
  cp_build_args "$body" "$observed"
  include_text=''
  globs=$(cp_split_list "$CP_INCLUDE")
  if [ -n "$globs" ]; then
    while IFS= read -r g; do
      if [ -n "$include_text" ]; then
        include_text="$include_text, "
      fi
      include_text="$include_text$(cp_log_safe "$g")"
    done <<EOF
$globs
EOF
  else
    include_text='every property'
  fi
  printf '%s\n' "${CP_PREFIX}sending to ReARM (include: $include_text)"
  if [ -n "$CP_REARM_API_KEY" ]; then
    REARM_APIKEY="$CP_REARM_API_KEY" rearm "${CP_ARGS[@]}" >"$out" 2>"$err"
    rc=$?
  else
    rearm "${CP_ARGS[@]}" >"$out" 2>"$err"
    rc=$?
  fi

  # 10. the CLI's lines, then the verdict
  while IFS= read -r line || [ -n "$line" ]; do
    if [ -n "$line" ]; then
      cp_log_safe "$line"
    fi
  done < "$err"
  cp_interpret "$rc" "$out" "$err" >/dev/null
  case "$CP_VERDICT" in
    "$CP_VERDICT_CHANGED"|"$CP_VERDICT_UNCHANGED")
      printf '%s\n' "$CP_PREFIX$(cp_log_safe "$CP_OUT_OUTCOME"), source $(cp_log_safe "$CP_OUT_SOURCE_TEXT"), repository $(cp_log_safe "$CP_OUT_URI")"
      if [ "$(cp_auth_mode)" = "$CP_AUTH_GITHUB_OIDC" ] && [ "$CP_OUT_SOURCE_TEXT" != "$CP_SOURCE_CI_FEDERATED" ]; then
        text="Stored as $(cp_log_safe "$CP_OUT_SOURCE_TEXT"), not CI_FEDERATED: ReARM stores CI_FEDERATED only for this repository's own identity under a trust rule granting READ_WRITE or more, writing from the base branch of every component, outside a pull request event."
        cp_finish "$CP_VERDICT" 0 "$CP_LEVEL_NOTICE" "$text"
        return $?
      fi
      cp_finish "$CP_VERDICT" 0 "$CP_LEVEL_NONE" ''
      return $?
      ;;
    "$CP_VERDICT_STALE")
      cp_finish "$CP_RESULT_STALE" 0 "$CP_LEVEL_NOTICE" "$CP_MSG_STALE"
      return $?
      ;;
    "$CP_VERDICT_FAILED")
      cp_fail "ReARM did not write the repository properties: $(cp_log_safe "$CP_OUT_ERROR")"
      return $?
      ;;
    "$CP_VERDICT_CLI_TOO_OLD")
      cp_fail "$CP_MSG_CLI_TOO_OLD"
      return $?
      ;;
    "$CP_VERDICT_REFUSED_LOCALLY")
      cp_fail "$CP_MSG_REFUSED_LOCALLY"
      return $?
      ;;
  esac
  cp_fail "The ReARM CLI exited with code $rc without a setproperties result; see its lines above."
}

if [ "${BASH_SOURCE[0]}" = "$0" ]; then
  cp_main
  exit $?
fi
