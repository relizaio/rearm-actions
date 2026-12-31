#!/usr/bin/env bash
# Offline tests of the sbom-sign-scan crypto run (inputs cbom, cbom_type).
# Run from the repository root: bash test/cbom.test.sh
# Needs bash, jq (1.6 or later), python3 with PyYAML, coreutils, tar, gzip and git. No network, no
# cdxgen, no docker: cdxgen, docker, curl, go, cosign (and where a case says so uname, od and jq) are
# stub scripts first on PATH. Prints one line "ok <id>" or "not ok <id>: <why>" per case and exits
# with a status other than 0 when a case fails.
set -uo pipefail

ROOT="$(pwd -P)"
CBOM_SRC="${ROOT}/sbom-sign-scan/cbom"
FIX="${ROOT}/sbom-sign-scan/testdata/cbom"
TFIX="${ROOT}/test/fixtures/cbom"
ACTION_YAML="${ROOT}/sbom-sign-scan/action.yaml"
BASE_COMMIT=4cf8e7c4c

if [[ ! -f "${CBOM_SRC}/cbom-run.sh" ]]; then
  echo "run from the repository root: bash test/cbom.test.sh" >&2
  exit 2
fi

T="$(mktemp -d)"
trap 'chmod -R u+w "${T}" 2>/dev/null; rm -rf "${T}"' EXIT

failures=0
passes=0

# run_case <id> <function> [args]: runs the function in a subshell; it prints its reason and returns
# non-zero on failure.
run_case() {
  local id="$1" out status
  shift
  out="$( ( set -uo pipefail; "$@" ) 2>&1 )"
  status=$?
  if [[ ${status} -eq 0 ]]; then
    echo "ok ${id}"
    passes=$((passes + 1))
  else
    echo "not ok ${id}: $(printf '%s' "${out}" | tail -n 3 | tr '\n' ' ')"
    failures=$((failures + 1))
  fi
}

die() { echo "$*"; exit 1; }

# expect <description> <command...>: fails the case when the command fails.
expect() {
  local what="$1"
  shift
  "$@" >/dev/null 2>&1 || die "${what}"
}

new_token() { od -An -N16 -tx1 /dev/urandom | tr -d ' \n'; }

# ---------------------------------------------------------------------------------------------
# System tools: a directory of links to the tools the scripts and stubs use, so that PATH can be
# built without jq, go, docker or curl where a case asks for it.
# ---------------------------------------------------------------------------------------------
SYSBIN="${T}/sysbin"
mkdir -p "${SYSBIN}"
for tool in bash sh env cat sed grep mktemp rm cp mv chmod mkdir stat sha256sum cut tr od tar gzip \
            timeout uname dirname basename pwd sleep ls head tail wc find date kill printf readlink \
            install touch sort uniq tee jq python3 git openssl base64 awk true false id cmp diff xargs \
            seq ln du; do
  if p="$(type -P "${tool}")"; then ln -s "${p}" "${SYSBIN}/${tool}"; fi
done
REAL_JQ="$(type -P jq)"

# PATH without one tool of SYSBIN: a copy of the directory without that link.
sysbin_without() {
  local dir="${T}/sysbin-without-$1"
  if [[ ! -d "${dir}" ]]; then
    mkdir -p "${dir}"
    for l in "${SYSBIN}"/*; do
      [[ "$(basename "${l}")" == "$1" ]] && continue
      ln -s "$(readlink "${l}")" "${dir}/$(basename "${l}")"
    done
  fi
  echo "${dir}"
}

# ---------------------------------------------------------------------------------------------
# Stubs. Each finds its log and its plan through environment variables the test sets.
# ---------------------------------------------------------------------------------------------
STUBS="${T}/stubs"
mkdir -p "${STUBS}"

# cdxgen stub. Log: CDXGEN_STUB_LOG. Plan: CDXGEN_STUB_PLAN, one line per call (the last line repeats):
#   <fixture file, - for no output, EMPTY for an empty file> <exit status> <sleep seconds> [WRITE]
# WRITE: also write a file into the directory CAXA_TEMP_DIR names.
cat > "${STUBS}/cdxgen-template" <<'STUB'
#!/usr/bin/env bash
log="${CDXGEN_STUB_LOG:-/dev/null}"
n=$(( $(grep -c '^CALL' "${log}" 2>/dev/null || true) + 1 ))
{
  echo "CALL ${n}"
  echo "zero=$0"
  echo "cwd=$(pwd -P)"
  gp="$(awk '/^PPid:/{print $2}' "/proc/${PPID}/status" 2>/dev/null)"
  echo "gpcomm=$(cat "/proc/${gp}/comm" 2>/dev/null)"
  for a in "$@"; do printf 'arg=%s\n' "${a}"; done
  for v in FETCH_LICENSE ACTIONS_ID_TOKEN_REQUEST_TOKEN ACTIONS_ID_TOKEN_REQUEST_URL GITHUB_ACTIONS \
           CDXGEN_PLUGINS_DIR CAXA_TEMP_DIR CAXA_PREFETCH TMPDIR CAXA_PREFETCH_APP NODE_COMPILE_CACHE \
           CBOM_STOP_TOKEN INPUTS_SECURESBOM_API_KEY PATH; do
    if [[ -n "${!v+x}" ]]; then echo "env:${v}=set:${!v}"; else echo "env:${v}=unset"; fi
  done
  if [[ -n "${CAXA_TEMP_DIR:-}" && -d "${CAXA_TEMP_DIR}" ]]; then
    echo "caxa_mode=$(stat -c %a "${CAXA_TEMP_DIR}")"
    echo "caxa_entries=$(ls -A "${CAXA_TEMP_DIR}" | wc -l)"
  fi
  echo "END"
} >> "${log}"
plan_line=''
if [[ -n "${CDXGEN_STUB_PLAN:-}" && -f "${CDXGEN_STUB_PLAN}" ]]; then
  plan_line="$(sed -n "${n}p" "${CDXGEN_STUB_PLAN}")"
  if [[ -z "${plan_line}" ]]; then plan_line="$(tail -n 1 "${CDXGEN_STUB_PLAN}")"; fi
fi
read -r fixture status pause extra <<< "${plan_line:-- 0 0}"
out=''
prev=''
for a in "$@"; do
  if [[ "${prev}" == '-o' ]]; then out="${a}"; fi
  prev="${a}"
done
if [[ "${extra:-}" == 'WRITE' && -n "${CAXA_TEMP_DIR:-}" ]]; then echo x > "${CAXA_TEMP_DIR}/written-by-stub"; fi
if [[ "${pause:-0}" != 0 ]]; then sleep "${pause}"; fi
if [[ -n "${out}" ]]; then
  case "${fixture:--}" in
    -) ;;
    EMPTY) : > "${out}" ;;
    *) cp "${fixture}" "${out}" ;;
  esac
fi
exit "${status:-0}"
STUB
chmod +x "${STUBS}/cdxgen-template"
mkdir -p "${STUBS}/cdxgen-right" "${STUBS}/cdxgen-other"
cp "${STUBS}/cdxgen-template" "${STUBS}/cdxgen-right/cdxgen"
# The stub of other bytes: the same stub with one comment line added, logging to CDXGEN_STUB_LOG2.
sed -e '2i # other bytes' -e 's/CDXGEN_STUB_LOG/CDXGEN_STUB_LOG2/' "${STUBS}/cdxgen-template" > "${STUBS}/cdxgen-other/cdxgen"
chmod +x "${STUBS}/cdxgen-right/cdxgen" "${STUBS}/cdxgen-other/cdxgen"
STUB_SHA="$(sha256sum "${STUBS}/cdxgen-right/cdxgen" | cut -d ' ' -f 1)"
OTHER_SHA="$(sha256sum "${STUBS}/cdxgen-other/cdxgen" | cut -d ' ' -f 1)"

# Common stubs: curl, docker, go, cosign (always first on PATH).
mkdir -p "${STUBS}/common"
# curl stub. Log: CURL_STUB_LOG. Map: CURL_STUB_MAP, lines "<url glob> <file|FAIL>"; no match: exit 22.
cat > "${STUBS}/common/curl" <<'STUB'
#!/usr/bin/env bash
log="${CURL_STUB_LOG:-/dev/null}"
out=''
url=''
prev=''
headers=()
for a in "$@"; do
  case "${prev}" in
    -o) out="${a}" ;;
    --header|-H) headers+=("${a%%:*}:$([[ -n "${a#*:}" && "${a#*:}" != ' ' ]] && echo nonempty || echo empty)") ;;
  esac
  case "${a}" in http://*|https://*) url="${a}" ;; esac
  prev="${a}"
done
{
  echo "curl url=${url}"
  for h in "${headers[@]}"; do echo "curl header=${h}"; done
  if [[ -n "${CBOM_STOP_TOKEN+x}" ]]; then echo "curl token=set"; else echo "curl token=unset"; fi
} >> "${log}"
if [[ -n "${CURL_STUB_MAP:-}" && -f "${CURL_STUB_MAP}" ]]; then
  while read -r pattern file; do
    # shellcheck disable=SC2053
    if [[ "${url}" == ${pattern} ]]; then
      if [[ "${file}" == 'FAIL' ]]; then exit 22; fi
      if [[ -n "${out}" ]]; then cp "${file}" "${out}"; else cat "${file}"; fi
      exit 0
    fi
  done < "${CURL_STUB_MAP}"
fi
exit 22
STUB
# docker stub. Log: DOCKER_STUB_LOG. DOCKER_STUB_BUILD="<exit> <sleep>", DOCKER_STUB_CREATE_EXIT,
# DOCKER_STUB_ENGINE and DOCKER_STUB_RAW: files docker cp delivers (FAIL or empty: cp fails).
cat > "${STUBS}/common/docker" <<'STUB'
#!/usr/bin/env bash
log="${DOCKER_STUB_LOG:-/dev/null}"
{
  printf 'docker'
  for a in "$@"; do printf ' %s' "${a}"; done
  printf '\n'
  if [[ -n "${CBOM_STOP_TOKEN+x}" ]]; then echo "docker token=set"; else echo "docker token=unset"; fi
} >> "${log}"
case "$1" in
  buildx)
    read -r status pause <<< "${DOCKER_STUB_BUILD:-0 0}"
    if [[ "${pause:-0}" != 0 ]]; then sleep "${pause}"; fi
    exit "${status:-0}" ;;
  create) exit "${DOCKER_STUB_CREATE_EXIT:-0}" ;;
  cp)
    src="$2"; dst="$3"
    case "${src}" in
      *:/cbom/engine-check.json) file="${DOCKER_STUB_ENGINE:-FAIL}" ;;
      *:/cbom/cbom.json) file="${DOCKER_STUB_RAW:-FAIL}" ;;
      *) file=FAIL ;;
    esac
    if [[ "${file}" == FAIL ]]; then exit 1; fi
    cp "${file}" "${dst}" ;;
  rm|rmi) exit 0 ;;
  *) exit 0 ;;
esac
STUB
# go stub: logs and exits GO_STUB_EXIT (default 0).
cat > "${STUBS}/common/go" <<'STUB'
#!/usr/bin/env bash
echo "go $*" >> "${GO_STUB_LOG:-/dev/null}"
if [[ -n "${CBOM_STOP_TOKEN+x}" ]]; then echo "go token=set" >> "${GO_STUB_LOG:-/dev/null}"; fi
exit "${GO_STUB_EXIT:-0}"
STUB
# cosign stub: sign-blob writes the two files; fails when COSIGN_FAIL_CBOM=1 and the last argument
# is ./cbom.cdx.bom.json.
cat > "${STUBS}/common/cosign" <<'STUB'
#!/usr/bin/env bash
echo "cosign $*" >> "${COSIGN_STUB_LOG:-/dev/null}"
last="${!#}"
if [[ "${COSIGN_FAIL_CBOM:-0}" == 1 && "${last}" == './cbom.cdx.bom.json' ]]; then exit 1; fi
prev=''
for a in "$@"; do
  case "${prev}" in
    --output-signature|--output-certificate) echo stub > "${a}" ;;
  esac
  prev="${a}"
done
exit 0
STUB
chmod +x "${STUBS}/common/"*

# uname stub (only on PATH where a case asks): answers UNAME_STUB_M for -m.
mkdir -p "${STUBS}/uname"
cat > "${STUBS}/uname/uname" <<STUB
#!/usr/bin/env bash
if [[ "\$1" == '-m' ]]; then echo "\${UNAME_STUB_M}"; else exec "$(type -P uname)" "\$@"; fi
STUB
chmod +x "${STUBS}/uname/uname"

# jq stub that fails only when called with crypto-only.jq.
mkdir -p "${STUBS}/jq-fail-cut"
cat > "${STUBS}/jq-fail-cut/jq" <<STUB
#!/usr/bin/env bash
for a in "\$@"; do case "\${a}" in *crypto-only.jq) echo "jq: error: stub" >&2; exit 5 ;; esac; done
exec "${REAL_JQ}" "\$@"
STUB
chmod +x "${STUBS}/jq-fail-cut/jq"

# The plugins archive of the tests: package/plugins/golem/golem-linux-amd64 and a manifest.
mkdir -p "${T}/plugins-src/package/plugins/golem" "${T}/plugins-nogolem/package/plugins"
echo 'not a binary' > "${T}/plugins-src/package/plugins/golem/golem-linux-amd64"
echo '{}' > "${T}/plugins-src/package/plugins/plugins-manifest.json"
echo '{}' > "${T}/plugins-nogolem/package/plugins/plugins-manifest.json"
tar -czf "${T}/plugins.tgz" -C "${T}/plugins-src" package
tar -czf "${T}/plugins-nogolem.tgz" -C "${T}/plugins-nogolem" package
PLUGINS_SHA="$(sha256sum "${T}/plugins.tgz" | cut -d ' ' -f 1)"
PLUGINS_NOGOLEM_SHA="$(sha256sum "${T}/plugins-nogolem.tgz" | cut -d ' ' -f 1)"

# make_cbom_copy <dir> [sed expressions for cbom-config.sh...]: a copy of sbom-sign-scan/cbom with the
# real cbom-config.sh, the two cdxgen sha256 values replaced by the stub's, then the given edits.
make_cbom_copy() {
  local dir="$1"
  shift
  mkdir -p "${dir}"
  cp -R "${CBOM_SRC}/." "${dir}/"
  sed -i -e "s/^CBOM_CDXGEN_SHA256_AMD64=.*/CBOM_CDXGEN_SHA256_AMD64=${STUB_SHA}/" \
         -e "s/^CBOM_CDXGEN_SHA256_ARM64=.*/CBOM_CDXGEN_SHA256_ARM64=${STUB_SHA}/" \
         -e "s/^CBOM_PLUGINS_SHA256_AMD64=.*/CBOM_PLUGINS_SHA256_AMD64=${PLUGINS_SHA}/" \
         "${dir}/context/cbom-config.sh"
  local e
  for e in "$@"; do sed -i -e "${e}" "${dir}/context/cbom-config.sh"; done
}
TESTCBOM="${T}/cbom-test"
make_cbom_copy "${TESTCBOM}" 's/^CBOM_ENGINE_TIMEOUT_SECONDS=.*/CBOM_ENGINE_TIMEOUT_SECONDS=2/' \
  's/^CBOM_SCAN_TIMEOUT_SECONDS=.*/CBOM_SCAN_TIMEOUT_SECONDS=2/' \
  's/^CBOM_DOCKER_TIMEOUT_SECONDS=.*/CBOM_DOCKER_TIMEOUT_SECONDS=2/'

# ---------------------------------------------------------------------------------------------
# Raw outputs built from test/fixtures/cbom/engine-base.cdx.json.
# ---------------------------------------------------------------------------------------------
RAW="${T}/raw"
mkdir -p "${RAW}"
engine_location_of() {
  case "$1" in java) echo src/main/java/sample/EngineCheck.java ;; js) echo src/engineCheck.ts ;; go) echo main.go ;; esac
}
for ty in java js go; do
  loc="$(engine_location_of "${ty}")"
  jq --arg loc "${loc}" '(.. | objects | select(has("location")) | .location) = $loc
                         | .metadata.properties[0].value = $loc' "${TFIX}/engine-base.cdx.json" > "${RAW}/engine-${ty}.json"
  # A scan file: the same with the asset at another location.
  jq '.components[1].evidence.occurrences[0].location = "app/Crypto.src"' "${RAW}/engine-${ty}.json" > "${RAW}/scan-${ty}.json"
done
# variant <base> <name> <jq filter>: writes ${RAW}/<name>.json
variant() { jq "$3" "$1" > "${RAW}/$2.json"; }

# refs_resolve <file>: every ref, dependsOn and provides value, and every value at the reference
# places of the Go filter, is the root's bom-ref or the bom-ref of an existing component.
REFS_JQ='
def all: (.components? // [])[]? | objects | (., all);
def arr: if type == "array" then .[] else empty end;
([.metadata.component["bom-ref"]] + [all | .["bom-ref"]] | map(select(. != null))) as $known
| [ (.dependencies // [])[] | (.ref, (.dependsOn // [])[], (.provides // [])[]) ,
    ( all | (.cryptoProperties? // {}) | objects
      | ( .relatedCryptoMaterialProperties.algorithmRef?, .relatedCryptoMaterialProperties.securedBy.algorithmRef?,
          .certificateProperties.signatureAlgorithmRef?, .certificateProperties.subjectPublicKeyRef?,
          (.protocolProperties.cipherSuites? | arr | .algorithms? | arr), (.protocolProperties.cryptoRefArray? | arr),
          (.protocolProperties.ikev2TransformTypes? | objects | .[] | arr) ) | strings ) ]
| map(select(. as $r | $known | index([$r]) | not)) | length == 0'
refs_resolve() { jq -e "${REFS_JQ}" "$1" >/dev/null; }

# ============================================================================================
# 4.1 Scripts and data
# ============================================================================================

case_4_1_1() {
  local yaml_vals cfg_vals
  yaml_vals="$(python3 - "${ACTION_YAML}" <<'PY'
import re, sys, yaml
doc = yaml.safe_load(open(sys.argv[1], encoding='utf-8'))
step = [s for s in doc['runs']['steps'] if s.get('id') == 'install-cdxgen'][0]
run = step['run']
ver = re.search(r'CDXGEN_VERSION="v([^"]+)"', run).group(1)
shas = re.findall(r'CDXGEN_SHA256="([0-9a-f]{64})"', run)
print(ver, shas[0], shas[1])
PY
)" || die "cannot read the install-cdxgen step"
  cfg_vals="$(bash -c 'source "$1"; echo "${CBOM_CDXGEN_VERSION} ${CBOM_CDXGEN_SHA256_AMD64} ${CBOM_CDXGEN_SHA256_ARM64}"' _ "${CBOM_SRC}/context/cbom-config.sh")"
  [[ "${yaml_vals}" == "${cfg_vals}" ]] || die "cdxgen pins differ: action.yaml '${yaml_vals}' config '${cfg_vals}'"
  local plugins
  plugins="$(bash -c 'source "$1"; echo "${CBOM_PLUGINS_VERSION} ${CBOM_PLUGINS_SHA256_AMD64} ${CBOM_PLUGINS_URL_AMD64}"' _ "${CBOM_SRC}/context/cbom-config.sh")"
  [[ "${plugins}" == "4.7.2 893b810d21ba63e78aa8b86a5d19d030569f52d424ce6cebd221991a03d225a5 https://registry.npmjs.org/@cdxgen/cdxgen-plugins-bin-linux-amd64/-/cdxgen-plugins-bin-linux-amd64-4.7.2.tgz" ]] \
    || die "plugins pin differs: ${plugins}"
}
run_case 4.1.1-config-pins-equal-action-yaml case_4_1_1

case_4_1_2() {
  local n=0 path sha actual
  while read -r path sha; do
    actual="$(sha256sum "${FIX}/${path}" | cut -d ' ' -f 1)" || die "missing ${path}"
    [[ "${actual}" == "${sha}" ]] || die "sha256 of ${path} differs from the manifest"
    n=$((n + 1))
  done < <(jq -r '.files[] | select(.in | index("ACTIONS")) | "\(.path) \(.sha256)"' "${FIX}/manifest.json")
  [[ ${n} -eq 23 ]] || die "expected 23 ACTIONS files, found ${n}"
}
run_case 4.1.2-manifest-sha256 case_4_1_2

case_4_1_3() {
  local f n=0
  for f in "${FIX}"/scanner/*.cdx.json "${FIX}"/curated/*.cdx.json; do
    jq -r -f "${CBOM_SRC}/rows.jq" "${f}" | cmp -s - "${f%.cdx.json}.expected.tsv" || die "rows differ for ${f#"${FIX}/"}"
    n=$((n + 1))
  done
  [[ ${n} -eq 7 ]] || die "expected 7 fixtures, found ${n}"
}
run_case 4.1.3-rows-equal-expected-tsv case_4_1_3

case_4_1_4() {
  jq -n '{bomFormat: "CycloneDX", specVersion: "1.6", components: [
    {type: "cryptographic-asset", name: "a\tb\\c\u00e9\ud83d\ude00",
     evidence: {occurrences: [{location: "f\u00e9.go", line: 10}, {location: "f\u00e9.go"}, {location: "f\u00e9.go", line: 2}]}},
    {type: "library", name: "not-crypto", evidence: {occurrences: [{location: "x.go", line: 1}]}}]}' > "${T}/enc.json"
  printf 'file\tline\tname\n%s\t\t%s\n%s\t2\t%s\n%s\t10\t%s\n' \
    'f\u00e9.go' 'a\u0009b\u005cc\u00e9\ud83d\ude00' 'f\u00e9.go' 'a\u0009b\u005cc\u00e9\ud83d\ude00' \
    'f\u00e9.go' 'a\u0009b\u005cc\u00e9\ud83d\ude00' > "${T}/enc.expected.tsv"
  jq -r -f "${CBOM_SRC}/rows.jq" "${T}/enc.json" | cmp -s - "${T}/enc.expected.tsv" \
    || die "encoding or order differs: $(jq -r -f "${CBOM_SRC}/rows.jq" "${T}/enc.json" | tr '\n\t' '|>')"
}
run_case 4.1.4-rows-encoding-and-order case_4_1_4

case_4_1_5() {
  local f
  for f in "${FIX}"/scanner/*.cdx.json; do
    diff -q <(jq -S . "${f}") <(jq -f "${CBOM_SRC}/crypto-only.jq" "${f}" | jq -S .) >/dev/null \
      || die "the cut changed ${f#"${FIX}/"}"
  done
}
run_case 4.1.5-cut-of-cut-fixture-unchanged case_4_1_5

case_4_1_6() {
  jq -f "${CBOM_SRC}/crypto-only.jq" "${TFIX}/raw-like.cdx.json" > "${T}/cut6.json" || die "jq failed"
  jq -e '(keys_unsorted == ["bomFormat","specVersion","serialNumber","version","metadata","components","dependencies"])' "${T}/cut6.json" >/dev/null || die "top-level keys"
  jq -e --slurpfile in "${TFIX}/raw-like.cdx.json" '.components == [$in[0].components[] | select(.type == "cryptographic-asset")] and (.components | length) == 3' "${T}/cut6.json" >/dev/null || die "assets not unchanged"
  jq -e '.metadata.component | keys_unsorted == ["type","group","name","version","purl","bom-ref"]' "${T}/cut6.json" >/dev/null || die "root keys"
  jq -e '.metadata | has("properties") or has("authors") | not' "${T}/cut6.json" >/dev/null || die "metadata.properties or authors kept"
  jq -e '.metadata | keys_unsorted == ["timestamp","tools","lifecycles","component"]' "${T}/cut6.json" >/dev/null || die "metadata keys"
  jq -e '([.metadata.component["bom-ref"]] + [.components[]["bom-ref"]]) as $k
         | [.dependencies[] | .ref, (.dependsOn // [])[], (.provides // [])[]] | all(. as $r | $k | index([$r]))' "${T}/cut6.json" >/dev/null || die "a reference outside the kept set"
  jq -e '.dependencies[] | select(.ref == "crypto/protocol/tls@1.3") | .dependsOn == ["crypto/algorithm/aes-256-gcm@2.16.840.1.101.3.4.1.46"]' "${T}/cut6.json" >/dev/null || die "asset entry dependsOn"
  jq -e '[.dependencies[] | select(.ref == "pkg:generic/lib-one@1.0.0")] | length == 0' "${T}/cut6.json" >/dev/null || die "library entry kept"
  jq -e '.dependencies[] | select(.ref == "pkg:generic/example/sample-root@1.0.0") | (has("dependsOn") | not) and (.provides | length) == 2' "${T}/cut6.json" >/dev/null || die "root entry"
}
run_case 4.1.6-cut-of-raw-like case_4_1_6

case_4_1_7() {
  jq -f "${CBOM_SRC}/crypto-only.jq" "${TFIX}/libraries-only.cdx.json" > "${T}/cut7.json" || die "jq failed"
  jq -e '.components == []' "${T}/cut7.json" >/dev/null || die "components not []"
  jq -e '(.dependencies | length) <= 1 and all(.dependencies[]; keys_unsorted == ["ref"] and .ref == "pkg:npm/adder@1.0.0")' "${T}/cut7.json" >/dev/null || die "dependencies"
  jq -e 'keys_unsorted == ["bomFormat","specVersion","serialNumber","version","metadata","components","dependencies"]' "${T}/cut7.json" >/dev/null || die "keys"
}
run_case 4.1.7-cut-of-crypto-free-is-empty-cbom case_4_1_7

case_4_1_8() {
  jq -f "${CBOM_SRC}/crypto-only.jq" "${TFIX}/raw-like.cdx.json" \
    | jq -e '.components[] | select(.name == "SHA-256") | .properties | any(.name == "cdx:crypto:pqc:status")' >/dev/null \
    || die "verdict property removed"
}
run_case 4.1.8-verdict-property-kept case_4_1_8

case_4_1_9() {
  local f="${FIX}/scanner/rearm-cli.cdxgen13120.crypto.unfiltered.cdx.json"
  jq -f "${CBOM_SRC}/go-filter.jq" "${f}" > "${T}/go9.json" || die "jq failed"
  jq -r -f "${CBOM_SRC}/rows.jq" "${T}/go9.json" | cmp -s - "${FIX}/scanner/rearm-cli.cdxgen13120.crypto.expected.tsv" || die "rows differ"
  [[ "$(jq '.components | length' "${f}")" -eq 86 && "$(jq '.components | length' "${T}/go9.json")" -eq 6 ]] || die "not 86 -> 6"
  [[ "$(jq -r --arg count 1 -f "${CBOM_SRC}/go-filter.jq" "${f}")" == '80 81' ]] || die "counts not '80 81'"
  refs_resolve "${T}/go9.json" || die "a reference does not resolve"
}
run_case 4.1.9-go-filter-on-benchmark case_4_1_9

case_4_1_10() {
  jq -f "${CBOM_SRC}/go-filter.jq" "${FIX}/secret/go-key-literal.cdx.json" > "${T}/go10.json" || die "jq failed"
  jq -e '[.components[].name] == ["signingKey"]' "${T}/go10.json" >/dev/null || die "signingKey not kept alone"
  refs_resolve "${T}/go10.json" || die "a reference does not resolve"
  local hits rule ptr
  hits="$(jq -r -f "${CBOM_SRC}/secret-check.jq" "${T}/go10.json")" || die "secret-check failed"
  [[ "$(printf '%s\n' "${hits}" | grep -c .)" -eq 1 ]] || die "not exactly one hit"
  rule="${hits%%$'\t'*}"
  ptr="${hits#*$'\t'}"
  echo "pointer: ${ptr}"
  [[ "${rule}" == TYPE_VALUE ]] || die "rule ${rule}"
  jq -e --arg p "${ptr}" '($p | ltrimstr("/") | split("/") | map(tonumber? // .)) as $path
    | (.components[$path[1]].name == "signingKey") and ($path == ["components", $path[1], "cryptoProperties", "relatedCryptoMaterialProperties", "value"])
    and (getpath($path) != null)' "${T}/go10.json" >/dev/null || die "pointer does not resolve to the value of signingKey"
}
run_case 4.1.10-go-filter-keeps-key-literal-then-caught case_4_1_10

case_4_1_11() {
  jq -n '{bomFormat: "CycloneDX", specVersion: "1.6",
    metadata: {component: {name: "root", "bom-ref": "root"}},
    components: [
      {type: "cryptographic-asset", name: "dropMe", "bom-ref": "r1",
       cryptoProperties: {assetType: "related-crypto-material", relatedCryptoMaterialProperties: {type: "key", securedBy: {algorithmRef: "r9"}}}},
      {type: "cryptographic-asset", name: "keepAlg", "bom-ref": "r2",
       cryptoProperties: {assetType: "related-crypto-material", relatedCryptoMaterialProperties: {algorithmRef: "r6"}}},
      {type: "cryptographic-asset", name: "keepVal", "bom-ref": "r3",
       cryptoProperties: {assetType: "related-crypto-material", relatedCryptoMaterialProperties: {value: "public-value"}}},
      {type: "cryptographic-asset", name: "api key", "bom-ref": "r4", cryptoProperties: {assetType: "related-crypto-material"}},
      {type: "cryptographic-asset", name: "9key", "bom-ref": "r5", cryptoProperties: {assetType: "related-crypto-material"}},
      {type: "cryptographic-asset", name: "algoName", "bom-ref": "r6", cryptoProperties: {assetType: "algorithm"}},
      {type: "cryptographic-asset", name: "referred", "bom-ref": "r7", cryptoProperties: {assetType: "related-crypto-material"}},
      {type: "cryptographic-asset", name: "TLS", "bom-ref": "r8", cryptoProperties: {assetType: "protocol", protocolProperties: {cryptoRefArray: ["r7"]}}},
      {type: "cryptographic-asset", name: "onlyByDropped", "bom-ref": "r9", cryptoProperties: {assetType: "related-crypto-material"}}
    ],
    dependencies: [
      {ref: "root", dependsOn: ["r1", "r9"], provides: ["r1", "r2"]},
      {ref: "r1", dependsOn: ["r6"]},
      {ref: "r8", dependsOn: ["r1"], provides: ["r9"]}
    ]}' > "${T}/go11.json"
  jq -f "${CBOM_SRC}/go-filter.jq" "${T}/go11.json" > "${T}/go11.out" || die "jq failed"
  local names
  names="$(jq -c '[.components[].name]' "${T}/go11.out")"
  [[ "${names}" == '["keepAlg","keepVal","api key","9key","algoName","referred","TLS"]' ]] || die "kept ${names}"
  jq -e '.dependencies == [{ref: "root", provides: ["r2"]}, {ref: "r8"}]' "${T}/go11.out" >/dev/null \
    || die "dependencies $(jq -c .dependencies "${T}/go11.out")"
  refs_resolve "${T}/go11.out" || die "a reference does not resolve"
}
run_case 4.1.11-go-filter-conditions case_4_1_11

case_4_1_12() {
  local path got want n=0
  while read -r path; do
    got="$(jq -r -f "${CBOM_SRC}/secret-check.jq" "${FIX}/${path}" | sort)" || die "secret-check failed on ${path}"
    want="$(jq -r --arg p "${path}" '.secretCases[] | select(.path == $p) | .paths[] | "\(.rule)\t\(.pointer)"' "${FIX}/manifest.json" | sort)"
    [[ "${got}" == "${want}" ]] || die "pairs differ for ${path}"
    n=$((n + 1))
  done < <(jq -r '.secretCases[] | select(.cycloneDx) | .path' "${FIX}/manifest.json")
  [[ ${n} -eq 7 ]] || die "expected 7 CycloneDX cases, found ${n}"
  [[ -z "$(jq -r -f "${CBOM_SRC}/secret-check.jq" "${FIX}/secret/bare-pem-header.cdx.json")" ]] || die "bare-pem-header hit"
  [[ -z "$(jq -r -f "${CBOM_SRC}/secret-check.jq" "${FIX}/secret/public-material.cdx.json")" ]] || die "public-material hit"
}
run_case 4.1.12-secret-check-against-manifest case_4_1_12

# string_hits <string>: the hits of secret-check.jq on a document whose one description is the string.
string_hits() {
  jq -n --arg s "$1" '{bomFormat: "CycloneDX", specVersion: "1.6", components: [{type: "library", name: "x", description: $s}]}' \
    | jq -r -f "${CBOM_SRC}/secret-check.jq"
}
# type_hits <jq expression for type> <jq expression for value>
type_hits() {
  jq -n "{bomFormat: \"CycloneDX\", specVersion: \"1.6\", components: [{type: \"cryptographic-asset\", name: \"m\",
    cryptoProperties: {assetType: \"related-crypto-material\", relatedCryptoMaterialProperties: {type: $1, value: $2}}}]}" \
    | jq -r -f "${CBOM_SRC}/secret-check.jq"
}
rep() { local s=''; local i; for ((i = 0; i < $2; i++)); do s+="$1"; done; printf '%s' "${s}"; }

case_4_1_13() {
  local VP=$'TYPE_VALUE\t/components/0/cryptoProperties/relatedCryptoMaterialProperties/value'
  local DP=$'\t/components/0/description'
  local H='-----BEGIN PRIVATE KEY-----'
  local r
  [[ "$(type_hits '" Private-Key "' '"x"')" == "${VP}" ]] || die "trimmed type"
  [[ "$(type_hits '"\u00a0private-key\ufeff"' '"x"')" == "${VP}" ]] || die "type with U+00A0 and U+FEFF"
  [[ -z "$(type_hits '"public-key"' '"x"')" ]] || die "public-key hit"
  [[ -z "$(type_hits '"secret-key"' '""')" ]] || die "empty value hit"
  [[ -z "$(type_hits '"secret-key"' 'null')" ]] || die "null value hit"
  [[ "$(type_hits '"secret-key"' '0')" == "${VP}" ]] || die "value 0"
  [[ "$(type_hits '"secret-key"' '{}')" == "${VP}" ]] || die "value {}"
  r="$(type_hits '"key"' "\"${H}$(rep A 40)\"")"
  [[ "${r}" == "${VP}" ]] || die "TYPE_VALUE must win: ${r}"
  [[ -z "$(string_hits "-----BEGIN rsa PRIVATE KEY-----$(rep A 40)")" ]] || die "lower-case label hit"
  [[ -z "$(string_hits "${H}$(rep A 39)")" ]] || die "39 characters hit"
  [[ "$(string_hits "${H}$(rep A 40)")" == "PEM_PRIVATE_KEY${DP}" ]] || die "40 characters"
  [[ "$(string_hits "-----BEGIN PRIVATE KEY-----BEGIN PRIVATE KEY-----$(rep A 40)")" == "PEM_PRIVATE_KEY${DP}" ]] || die "shared dashes"
  [[ "$(string_hits '{"kty":"EC","d":"TESTONLY-d"}')" == "JWK_PRIVATE${DP}" ]] || die "JWK with d"
  [[ -z "$(string_hits '{"kty":"EC","d":""}')" ]] || die "JWK with empty d hit"
  [[ "$(string_hits '{"keys":[{"kty":"EC","x":"y"},{"kty":"EC","d":"TESTONLY-d"}]}')" == "JWK_PRIVATE${DP}" ]] || die "keys array"
  [[ "$(string_hits "{\"kty\":\"EC\",\"d\":\"TESTONLY-d\",\"pad\":\"$(rep A 70000)\"}")" == "JWK_PRIVATE${DP}" ]] || die "70000 characters"
  r="$(string_hits '{ not json }' 2>&1)" || die "error on { not json }"
  [[ -z "${r}" ]] || die "{ not json } hit"
  [[ "$(string_hits "{\"kty\":\"EC\",\"d\":\"TESTONLY-d\",\"n\":$(rep '[' 300)$(rep ']' 300)}")" == "JWK_PRIVATE${DP}" ]] || die "300 levels"
  [[ "$(string_hits "{\"kty\":\"EC\",\"d\":\"TESTONLY-d\",\"n\":$(rep '[' 20000)$(rep ']' 20000)}")" == "JWK_PRIVATE${DP}" ]] || die "20000 levels"
  [[ "$(string_hits "{\"kty\":\"EC\",\"\\u0064\":\"TESTONLY-d\",\"n\":$(rep '[' 300)$(rep ']' 300)}")" == "JWK_PRIVATE${DP}" ]] || die "escaped d, 300 levels"
  [[ "$(string_hits '{"kty":"EC","d":"TESTONLY-d"} {}')" == "JWK_PRIVATE${DP}" ]] || die "trailing value"
  [[ -z "$(string_hits '{"kty":"EC",,}')" ]] || die "unreadable without d hit"
  [[ -z "$(string_hits '{"a":"\u0064"}')" ]] || die "readable escape hit"
  [[ -z "$(string_hits 'x {"kty":"EC","d":"y"} [[')" ]] || die "not a candidate hit"
}
run_case 4.1.13-secret-check-edges case_4_1_13

# chk <type> <role> <file>: the check result as cbom-run.sh computes it for a file.
chk() {
  local ty="$1" role="$2" file="$3" r
  if [[ ! -s "${file}" ]]; then echo NO_OUTPUT; return; fi
  r="$(jq -n -r -f "${CBOM_SRC}/checks.jq" --arg type "${ty}" --arg role "${role}" --arg cdxgen 13.12.0 \
       --arg golem 4.7.2 --arg name SHA-256 --arg location "$(engine_location_of "${ty}")" "${file}" 2>/dev/null)" || r=NOT_JSON
  echo "${r}"
}
want_chk() { local got; got="$(chk "$1" "$2" "$3")"; [[ "${got}" == "$4" ]] || die "$1 $2 $(basename "$3"): got ${got}, want $4"; }

case_4_1_14() {
  local E="${RAW}/engine-js.json" G="${RAW}/engine-go.json" J="${RAW}/engine-java.json"
  echo '[]' > "${RAW}/array.json"; want_chk js SCAN "${RAW}/array.json" NOT_JSON
  echo 'not json' > "${RAW}/notjson.json"; want_chk js SCAN "${RAW}/notjson.json" NOT_JSON
  : > "${RAW}/empty.json"; want_chk js SCAN "${RAW}/empty.json" NO_OUTPUT
  variant "${E}" bomformat '.bomFormat = "SPDX"'; want_chk js SCAN "${RAW}/bomformat.json" NOT_CYCLONEDX
  variant "${E}" spec15 '.specVersion = "1.5"'; want_chk js SCAN "${RAW}/spec15.json" NOT_CYCLONEDX
  variant "${E}" compobj '.components = {}'; want_chk js SCAN "${RAW}/compobj.json" NOT_CYCLONEDX
  variant "${E}" tool13110 '.metadata.tools.components[0].version = "13.11.0"'; want_chk js SCAN "${RAW}/tool13110.json" TOOL_VERSION
  variant "${E}" notools 'del(.metadata.tools)'; want_chk js SCAN "${RAW}/notools.json" TOOL_VERSION
  variant "${E}" evroot '.metadata.component.properties += [{name: "cdx:evinx:evidenceStatus", value: "java:no-evidence"}]'
  want_chk js SCAN "${RAW}/evroot.json" EVIDENCE_STATUS
  variant "${E}" evmeta 'del(.metadata.component) | .metadata.properties += [{name: "cdx:evinx:evidenceStatus", value: "npm:atom-failed"}]'
  want_chk js SCAN "${RAW}/evmeta.json" EVIDENCE_STATUS
  variant "${G}" nogolem '.metadata.component.properties = []'; want_chk go SCAN "${RAW}/nogolem.json" GOLEM_MISSING
  variant "${G}" golem471 '.metadata.component.properties[0].value = "4.7.1"'; want_chk go SCAN "${RAW}/golem471.json" GOLEM_MISSING
  want_chk js SCAN "${RAW}/nogolem.json" OK
  variant "${J}" nocomp '.components = []'; want_chk java SCAN "${RAW}/nocomp.json" NO_COMPONENTS
  variant "${J}" absentcomp 'del(.components)'; want_chk java SCAN "${RAW}/absentcomp.json" NO_COMPONENTS
  variant "${E}" nocompjs '.components = []'; want_chk js SCAN "${RAW}/nocompjs.json" OK
  local r; r="$(chk java ENGINE "${RAW}/nocomp.json")"; [[ "${r}" != NO_COMPONENTS ]] || die "NO_COMPONENTS raised for ENGINE"
  variant "${E}" nested '.components[0].components = [.components[1]] | .components |= [.[0]]'; want_chk js SCAN "${RAW}/nested.json" NESTING
  variant "${E}" children '.components[1].components = [{type: "library", name: "child"}]'; want_chk js SCAN "${RAW}/children.json" NESTING
  variant "${E}" wrongname '.components[1].name = "MD5"'; want_chk js ENGINE "${RAW}/wrongname.json" NO_FINDING
  variant "${E}" protocol '.components[1].cryptoProperties.assetType = "protocol"'; want_chk js ENGINE "${RAW}/protocol.json" NO_FINDING
  variant "${E}" otherloc '.components[1].evidence.occurrences[0].location = "src/other.ts"'; want_chk js ENGINE "${RAW}/otherloc.json" NO_FINDING
  want_chk js ENGINE "${RAW}/nested.json" NESTING
  local ty
  for ty in java js go; do
    want_chk "${ty}" ENGINE "${RAW}/engine-${ty}.json" OK
    want_chk "${ty}" SCAN "${RAW}/scan-${ty}.json" OK
  done
}
run_case 4.1.14-checks case_4_1_14

# ---------------------------------------------------------------------------------------------
# 4.1 case 15: cbom-scan.sh
# ---------------------------------------------------------------------------------------------
SCANCTX="${TESTCBOM}/context"
SCAN_SRC="${T}/scan-src"
mkdir -p "${SCAN_SRC}"
SCAN_SRC="$(cd "${SCAN_SRC}" && pwd -P)"

# expected_args <type> <version or empty> <output>
expected_args() {
  local ty="$1" ver="$2" out="$3"
  printf '%s\n' . -t "${ty}"
  if [[ "${ty}" == js ]]; then printf '%s\n' --no-install-deps; fi
  printf '%s\n' --include-crypto --evidence --deep --spec-version 1.6 --no-include-formulation
  local p
  for p in 'ci/**' 'src/test/**' 'test/**' '**/testdata/**' '**/*_test.go' \
           '*-cosign.sig' '*-cosign.cert' '*-cosign.sigpl' '*-securesbom-*' 'fs.cdx.bom.json' \
           'docker.cdx.bom*.json' 'cbom.cdx.bom.json' 'docker-*.tar' 'codeql-results/**' 'commit-signature.bin' \
           'commit-signed-payload.bin'; do
    printf '%s\n' --exclude "${p}"
  done
  if [[ -n "${ver}" ]]; then printf '%s\n' --project-version "${ver}"; fi
  printf '%s\n' -o "${out}"
}
# logged_args <log> <call number>
logged_args() { awk -v n="$2" '/^CALL /{c=$2} c==n && /^arg=/{sub(/^arg=/, ""); print}' "$1"; }
# logged <log> <call number> <key>: the value of key= (or env:NAME=) in that call
logged() { awk -v n="$2" -v k="$3=" '/^CALL /{c=$2} c==n && index($0, k)==1 {print substr($0, length(k)+1)}' "$1"; }
calls() { grep -c '^CALL' "$1" 2>/dev/null || true; }

new_scratch() { local d; d="$(mktemp -d "${T}/scratch.XXXXXX")"; chmod 700 "${d}"; echo "${d}"; }

# scan <type> [env assignments...]: runs the copy's cbom-scan.sh on SCAN_SRC with the right stub.
# Sets LOG, LOG2, OUT, STATUS, OUTPUT.
scan() {
  local ty="$1"
  shift
  LOG="$(mktemp "${T}/log.XXXXXX")"; LOG2="$(mktemp "${T}/log2.XXXXXX")"; OUT="${T}/scan-out-${RANDOM}.json"
  STATUS=0
  OUTPUT="$(env CDXGEN_STUB_LOG="${LOG}" CDXGEN_STUB_LOG2="${LOG2}" PATH="${STUBS}/common:${SYSBIN}" \
            CBOM_CDXGEN="${STUBS}/cdxgen-right/cdxgen" CBOM_SCRATCH="$(new_scratch)" "$@" \
            bash "${SCANCTX}/cbom-scan.sh" "${ty}" "${SCAN_SRC}" "${OUT}" 2>&1)" || STATUS=$?
}

case_4_1_15_args() {
  local ty ver
  for ty in java js go; do
    for ver in '' '1.2.3-rc.1'; do
      scan "${ty}" CBOM_VERSION="${ver}" CDXGEN_PLUGINS_DIR=/plugins
      [[ ${STATUS} -eq 0 ]] || die "${ty}: status ${STATUS}"
      [[ "$(calls "${LOG}")" -eq 1 ]] || die "${ty}: not one call"
      diff <(logged_args "${LOG}" 1) <(expected_args "${ty}" "${ver}" "${OUT}") >/dev/null || die "${ty} '${ver}': argument list differs"
      [[ "$(logged "${LOG}" 1 cwd)" == "${SCAN_SRC}" ]] || die "${ty}: working directory"
    done
  done
  # A decoy cbom-config.sh in the working directory changes nothing.
  mkdir -p "${T}/decoy-cwd"
  printf '%s\n' "CBOM_EXCLUDES=('decoy/**')" "CBOM_OUTPUT_EXCLUDES=()" > "${T}/decoy-cwd/cbom-config.sh"
  LOG="$(mktemp "${T}/log.XXXXXX")"
  (cd "${T}/decoy-cwd" && env CDXGEN_STUB_LOG="${LOG}" PATH="${STUBS}/common:${SYSBIN}" CBOM_CDXGEN="${STUBS}/cdxgen-right/cdxgen" \
     CBOM_SCRATCH="$(new_scratch)" bash "${SCANCTX}/cbom-scan.sh" js "${SCAN_SRC}" "${T}/decoy-out.json") || die "decoy run failed"
  diff <(logged_args "${LOG}" 1) <(expected_args js '' "${T}/decoy-out.json") >/dev/null || die "decoy config was read"
}
run_case 4.1.15a-scan-arguments case_4_1_15_args

case_4_1_15_env() {
  local ty
  for ty in java js go; do
    scan "${ty}" ACTIONS_ID_TOKEN_REQUEST_TOKEN=t ACTIONS_ID_TOKEN_REQUEST_URL=u GITHUB_ACTIONS=true CDXGEN_PLUGINS_DIR=/plugins FETCH_LICENSE=true
    [[ ${STATUS} -eq 0 ]] || die "${ty}: status ${STATUS}"
    [[ "$(logged "${LOG}" 1 env:FETCH_LICENSE)" == set:false ]] || die "${ty}: FETCH_LICENSE"
    [[ "$(logged "${LOG}" 1 env:ACTIONS_ID_TOKEN_REQUEST_TOKEN)" == unset ]] || die "${ty}: OIDC token reached cdxgen"
    [[ "$(logged "${LOG}" 1 env:ACTIONS_ID_TOKEN_REQUEST_URL)" == unset ]] || die "${ty}: OIDC URL reached cdxgen"
    case "${ty}" in
      java) [[ "$(logged "${LOG}" 1 env:GITHUB_ACTIONS)" == unset ]] || die "java: GITHUB_ACTIONS set" ;;
      *) [[ "$(logged "${LOG}" 1 env:GITHUB_ACTIONS)" == set:true ]] || die "${ty}: GITHUB_ACTIONS not passed" ;;
    esac
    case "${ty}" in
      go) [[ "$(logged "${LOG}" 1 env:CDXGEN_PLUGINS_DIR)" == set:/plugins ]] || die "go: CDXGEN_PLUGINS_DIR" ;;
      *) [[ "$(logged "${LOG}" 1 env:CDXGEN_PLUGINS_DIR)" == unset ]] || die "${ty}: CDXGEN_PLUGINS_DIR reached cdxgen" ;;
    esac
  done
  scan go
  [[ ${STATUS} -eq 2 && "$(calls "${LOG}")" -eq 0 ]] || die "go without CDXGEN_PLUGINS_DIR: status ${STATUS}"
  scan rust
  [[ ${STATUS} -eq 2 && "$(calls "${LOG}")" -eq 0 ]] || die "type rust: status ${STATUS}"
  echo '- 3 0' > "${T}/plan-exit3"
  scan js CDXGEN_STUB_PLAN="${T}/plan-exit3"
  [[ ${STATUS} -eq 3 ]] || die "stub status 3 gave ${STATUS}"
}
run_case 4.1.15b-scan-environment case_4_1_15_env

case_4_1_15_binary() {
  local P="${STUBS}/cdxgen-other:${STUBS}/common:${SYSBIN}"
  scan js PATH="${P}"
  [[ ${STATUS} -eq 0 && "$(calls "${LOG}")" -eq 1 && "$(calls "${LOG2}")" -eq 0 ]] || die "right stub by CBOM_CDXGEN: status ${STATUS}"
  local v
  mkdir -p "${T}/dotcwd" && cp "${STUBS}/cdxgen-right/cdxgen" "${T}/dotcwd/cdxgen"
  for v in UNSET '' cdxgen ./cdxgen "${T}/does-not-exist" "${STUBS}/cdxgen-right" "${STUBS}/cdxgen-other/cdxgen"; do
    LOG="$(mktemp "${T}/log.XXXXXX")"; LOG2="$(mktemp "${T}/log2.XXXXXX")"
    STATUS=0
    if [[ "${v}" == UNSET ]]; then
      OUTPUT="$(cd "${T}/dotcwd" && env -u CBOM_CDXGEN CDXGEN_STUB_LOG="${LOG}" CDXGEN_STUB_LOG2="${LOG2}" PATH="${P}" CBOM_SCRATCH="$(new_scratch)" \
                bash "${SCANCTX}/cbom-scan.sh" js "${SCAN_SRC}" "${T}/o.json" 2>&1)" || STATUS=$?
    else
      OUTPUT="$(cd "${T}/dotcwd" && env CDXGEN_STUB_LOG="${LOG}" CDXGEN_STUB_LOG2="${LOG2}" PATH="${P}" CBOM_SCRATCH="$(new_scratch)" CBOM_CDXGEN="${v}" \
                bash "${SCANCTX}/cbom-scan.sh" js "${SCAN_SRC}" "${T}/o.json" 2>&1)" || STATUS=$?
    fi
    [[ ${STATUS} -eq 2 ]] || die "CBOM_CDXGEN='${v}': status ${STATUS}"
    [[ -z "${OUTPUT}" ]] || die "CBOM_CDXGEN='${v}': printed something"
    [[ "$(calls "${LOG}")" -eq 0 && "$(calls "${LOG2}")" -eq 0 ]] || die "CBOM_CDXGEN='${v}': a stub was called"
  done
  scan js PATH="${STUBS}/uname:${P}" UNAME_STUB_M=riscv64
  [[ ${STATUS} -eq 2 && "$(calls "${LOG}")" -eq 0 && "$(calls "${LOG2}")" -eq 0 ]] || die "riscv64: status ${STATUS}"
  local ctx_arm="${T}/ctx-arm64" ctx_amd="${T}/ctx-amd64"
  make_cbom_copy "${ctx_arm}" "s/^CBOM_CDXGEN_SHA256_AMD64=.*/CBOM_CDXGEN_SHA256_AMD64=${OTHER_SHA}/"
  make_cbom_copy "${ctx_amd}" "s/^CBOM_CDXGEN_SHA256_ARM64=.*/CBOM_CDXGEN_SHA256_ARM64=${OTHER_SHA}/"
  local save="${SCANCTX}"
  SCANCTX="${ctx_arm}/context"
  scan js PATH="${STUBS}/uname:${P}" UNAME_STUB_M=aarch64
  [[ ${STATUS} -eq 0 && "$(calls "${LOG}")" -eq 1 ]] || die "aarch64 with the arm64 pin: status ${STATUS}"
  SCANCTX="${ctx_amd}/context"
  scan js PATH="${STUBS}/uname:${P}" UNAME_STUB_M=aarch64
  [[ ${STATUS} -eq 2 && "$(calls "${LOG}")" -eq 0 ]] || die "aarch64 with the amd64 pin only: status ${STATUS}"
  SCANCTX="${save}"
}
run_case 4.1.15c-scan-binary-check case_4_1_15_binary

case_4_1_15_caxa() {
  local decoy="${T}/caxa-decoy" tmpd="${T}/caxa-tmpdir" scr caxa st
  mkdir -p "${decoy}" "${tmpd}"; echo marker > "${decoy}/marker"
  for st in 0 3; do
    echo "- ${st} 0" > "${T}/plan-caxa"
    scr="$(new_scratch)"
    LOG="$(mktemp "${T}/log.XXXXXX")"
    STATUS=0
    env CDXGEN_STUB_LOG="${LOG}" CDXGEN_STUB_PLAN="${T}/plan-caxa" PATH="${STUBS}/common:${SYSBIN}" CBOM_CDXGEN="${STUBS}/cdxgen-right/cdxgen" \
        CBOM_SCRATCH="${scr}" CAXA_TEMP_DIR="${decoy}" CAXA_PREFETCH=1 CAXA_PREFETCH_APP="${decoy}" NODE_COMPILE_CACHE="${decoy}" TMPDIR="${tmpd}" \
        bash "${SCANCTX}/cbom-scan.sh" js "${SCAN_SRC}" "${T}/o.json" >/dev/null 2>&1 || STATUS=$?
    [[ ${STATUS} -eq ${st} ]] || die "status ${STATUS}, want ${st}"
    caxa="$(logged "${LOG}" 1 env:CAXA_TEMP_DIR)"
    [[ "${caxa}" =~ ^set:${scr}/caxa\.[A-Za-z0-9]{8}$ ]] || die "CAXA_TEMP_DIR ${caxa}"
    [[ "$(logged "${LOG}" 1 caxa_mode)" == 700 ]] || die "mode $(logged "${LOG}" 1 caxa_mode)"
    [[ "$(logged "${LOG}" 1 caxa_entries)" == 0 ]] || die "entries at start"
    [[ "$(logged "${LOG}" 1 env:CAXA_PREFETCH)" == set:0 ]] || die "CAXA_PREFETCH"
    [[ "$(logged "${LOG}" 1 env:CAXA_PREFETCH_APP)" == unset ]] || die "CAXA_PREFETCH_APP"
    [[ "$(logged "${LOG}" 1 env:NODE_COMPILE_CACHE)" == unset ]] || die "NODE_COMPILE_CACHE"
    [[ "$(logged "${LOG}" 1 env:TMPDIR)" == "set:${tmpd}" ]] || die "TMPDIR"
    [[ "$(ls -A "${decoy}")" == marker ]] || die "decoy changed"
    [[ -z "$(ls -A "${scr}")" ]] || die "scratch not empty after status ${st}"
  done
  # Two calls in a row get two directories; a stub writing into its directory leaves nothing.
  echo '- 0 0 WRITE' > "${T}/plan-write"
  scr="$(new_scratch)"
  LOG="$(mktemp "${T}/log.XXXXXX")"
  local i
  for i in 1 2; do
    env CDXGEN_STUB_LOG="${LOG}" CDXGEN_STUB_PLAN="${T}/plan-write" PATH="${STUBS}/common:${SYSBIN}" CBOM_CDXGEN="${STUBS}/cdxgen-right/cdxgen" \
        CBOM_SCRATCH="${scr}" bash "${SCANCTX}/cbom-scan.sh" js "${SCAN_SRC}" "${T}/o.json" >/dev/null 2>&1 || die "call ${i} failed"
  done
  [[ "$(logged "${LOG}" 1 env:CAXA_TEMP_DIR)" != "$(logged "${LOG}" 2 env:CAXA_TEMP_DIR)" ]] || die "same directory twice"
  [[ -z "$(ls -A "${scr}")" ]] || die "scratch not empty after a writing stub"
  # Unsafe scratch directories.
  local bad v
  echo file > "${T}/scratch-file"
  mkdir -p "${T}/scratch-770" "${T}/scratch-707"; chmod 770 "${T}/scratch-770"; chmod 707 "${T}/scratch-707"
  for v in UNSET '' scratch "${T}/no-such-dir" "${T}/scratch-file" "${T}/scratch-770" "${T}/scratch-707"; do
    LOG="$(mktemp "${T}/log.XXXXXX")"
    STATUS=0
    if [[ "${v}" == UNSET ]]; then
      OUTPUT="$(env -u CBOM_SCRATCH CDXGEN_STUB_LOG="${LOG}" PATH="${STUBS}/common:${SYSBIN}" CBOM_CDXGEN="${STUBS}/cdxgen-right/cdxgen" \
                bash "${SCANCTX}/cbom-scan.sh" js "${SCAN_SRC}" "${T}/o.json" 2>&1)" || STATUS=$?
    else
      OUTPUT="$(cd "${T}" && env CDXGEN_STUB_LOG="${LOG}" PATH="${STUBS}/common:${SYSBIN}" CBOM_CDXGEN="${STUBS}/cdxgen-right/cdxgen" \
                CBOM_SCRATCH="${v}" bash "${SCANCTX}/cbom-scan.sh" js "${SCAN_SRC}" "${T}/o.json" 2>&1)" || STATUS=$?
    fi
    [[ ${STATUS} -eq 2 && -z "${OUTPUT}" && "$(calls "${LOG}")" -eq 0 ]] || die "CBOM_SCRATCH='${v}': status ${STATUS}"
  done
}
run_case 4.1.15d-scan-extraction-directory case_4_1_15_caxa

case_4_1_16() {
  local tgt="${T}/inst-ok" log map
  log="$(mktemp "${T}/curl.XXXXXX")"; map="${T}/curl-map-right"
  echo "* ${STUBS}/cdxgen-right/cdxgen" > "${map}"
  env PATH="${STUBS}/common:${SYSBIN}" CURL_STUB_LOG="${log}" CURL_STUB_MAP="${map}" bash "${SCANCTX}/install-cdxgen.sh" "${tgt}" >/dev/null 2>&1 || die "install failed"
  [[ "$(stat -c %a "${tgt}/cdxgen")" == 755 ]] || die "mode not 0755"
  grep -qx 'curl url=https://github.com/CycloneDX/cdxgen/releases/download/v13.12.0/cdxgen-linux-amd64' "${log}" || die "URL $(grep url= "${log}")"
  echo "* ${STUBS}/cdxgen-other/cdxgen" > "${T}/curl-map-other"
  mkdir -p "${T}/inst-bad"
  local st=0
  env PATH="${STUBS}/common:${SYSBIN}" CURL_STUB_MAP="${T}/curl-map-other" bash "${SCANCTX}/install-cdxgen.sh" "${T}/inst-bad" >/dev/null 2>&1 || st=$?
  [[ ${st} -eq 1 ]] || die "mismatch status ${st}"
  [[ -z "$(ls -A "${T}/inst-bad")" ]] || die "target not empty after a mismatch"
  LOG="$(mktemp "${T}/log.XXXXXX")"
  env CDXGEN_STUB_LOG="${LOG}" PATH="${STUBS}/common:${SYSBIN}" CBOM_CDXGEN="${tgt}/cdxgen" CBOM_SCRATCH="$(new_scratch)" \
    bash "${SCANCTX}/cbom-scan.sh" js "${SCAN_SRC}" "${T}/o.json" >/dev/null 2>&1 || die "installed file refused by cbom-scan.sh"
  [[ "$(calls "${LOG}")" -eq 1 ]] || die "installed file not started"
}
run_case 4.1.16-install-cdxgen case_4_1_16

case_4_1_17() {
  local files bad
  files="$(cd "${ROOT}" && find sbom-sign-scan/cbom test -type f)"
  bad="$(cd "${ROOT}" && printf '%s\n' "${files}" | xargs env LC_ALL=C grep -lP '[^\x00-\x7F]' 2>/dev/null || true)"
  [[ -z "${bad}" ]] || die "non-ASCII in: ${bad}"
  local p1="set -""x" p2="xtr""ace"
  bad="$(cd "${ROOT}" && printf '%s\n' "${files}" | grep -E '\.sh$|Dockerfile' | xargs grep -lE -e "${p1}" -e "${p2}" 2>/dev/null || true)"
  [[ -z "${bad}" ]] || die "shell tracing in: ${bad}"
}
run_case 4.1.17-ascii-and-no-tracing case_4_1_17

# ============================================================================================
# 4.2 cbom-run.sh with stubs (a copy of cbom/ with a test cbom-config.sh)
# ============================================================================================
END_SENTENCE='The release is recorded without a CRYPTOGRAPHY entry.'
declare -A SENTENCE=(
  [BAD_TYPE]='cbom_type must be java, js or go.'
  [GO_ARCH_UNSUPPORTED]='the Go crypto scan runs on amd64 runners only.'
  [PLUGINS_DOWNLOAD_FAILED]='the cdxgen plugins package could not be downloaded or is incomplete.'
  [PLUGINS_CHECKSUM_MISMATCH]='the cdxgen plugins package does not have the pinned sha256.'
  [CDXGEN_UNAVAILABLE]='cdxgen could not be installed.'
  [DOCKERFILE_MISSING]='Dockerfile.cbom was not found in the repository path.'
  [DOCKER_BUILD_FAILED]='the build of Dockerfile.cbom failed or timed out.'
  [DOCKER_OUTPUT_MISSING]='the image built from Dockerfile.cbom lacks /cbom/engine-check.json or /cbom/cbom.json.'
  [ENGINE_FAILED]='the scan of the bundled sample did not give the known result, so the scanner cannot be trusted on this runner.'
  [SCAN_FAILED]='the crypto scan of the project failed.'
  [INTERNAL]='the crypto step failed unexpectedly.'
)
err_line() {
  local reason="$1" sentence="${2:-}"
  if [[ -z "${sentence}" ]]; then sentence="${SENTENCE[${reason%%/*}]}"; fi
  echo "::error title=CBOM not attached::${reason}: ${sentence} ${END_SENTENCE}"
}

mkdir -p "${STUBS}/common-nogo" "${STUBS}/common-nodocker" "${STUBS}/tar"
for s in curl docker go cosign; do
  [[ "${s}" != go ]] && cp "${STUBS}/common/${s}" "${STUBS}/common-nogo/${s}"
  [[ "${s}" != docker ]] && cp "${STUBS}/common/${s}" "${STUBS}/common-nodocker/${s}"
done
cat > "${STUBS}/tar/tar" <<STUB
#!/usr/bin/env bash
echo "tar \$*" >> "\${TAR_STUB_LOG:-/dev/null}"
exec "$(type -P tar)" "\$@"
STUB
chmod +x "${STUBS}/tar/tar"

TESTCBOM_LONG="${T}/cbom-test-long"
make_cbom_copy "${TESTCBOM_LONG}"
TESTCBOM_NOGOLEM="${T}/cbom-test-nogolem"
make_cbom_copy "${TESTCBOM_NOGOLEM}" "s/^CBOM_PLUGINS_SHA256_AMD64=.*/CBOM_PLUGINS_SHA256_AMD64=${PLUGINS_NOGOLEM_SHA}/"

PLUGINS_URL='https://registry.npmjs.org/@cdxgen/cdxgen-plugins-bin-linux-amd64/-/cdxgen-plugins-bin-linux-amd64-4.7.2.tgz'
CDXGEN_URL='https://github.com/CycloneDX/cdxgen/releases/download/v13.12.0/cdxgen-linux-amd64'
echo "${PLUGINS_URL} ${T}/plugins.tgz" > "${T}/map-plugins"
printf '%s\n' "${PLUGINS_URL} ${T}/plugins.tgz" "${CDXGEN_URL} ${STUBS}/cdxgen-right/cdxgen" > "${T}/map-all"
echo "${PLUGINS_URL} FAIL" > "${T}/map-fail"
echo "${PLUGINS_URL} ${T}/plugins-nogolem.tgz" > "${T}/map-nogolem"

# plan <engine fixture> <engine status> <engine sleep> [<scan fixture> <scan status> <scan sleep>]
plan() {
  local f="${T}/plan-${RANDOM}${RANDOM}"
  echo "$1 $2 $3" > "${f}"
  if [[ $# -gt 3 ]]; then echo "$4 $5 $6" >> "${f}"; fi
  echo "${f}"
}

# runrun [VAR=value...]: runs cbom-run.sh of CBOMCOPY (default TESTCBOM) in a fresh working directory.
# Defaults: CBOM_TYPE=js, CBOM_SBOM_TYPE=npm, the right cdxgen stub on PATH. Sets OUTPUT, STATUS, CWD,
# RT, TOKEN, LOG, LOG2, CLOG, DLOG, GLOG, TLOG.
runrun() {
  CWD="$(mktemp -d "${T}/cwd.XXXXXX")"; CWD="$(cd "${CWD}" && pwd -P)"
  RT="$(mktemp -d "${T}/rt.XXXXXX")"; RT="$(cd "${RT}" && pwd -P)"
  LOG="$(mktemp "${T}/log.XXXXXX")"; LOG2="$(mktemp "${T}/log2.XXXXXX")"; CLOG="$(mktemp "${T}/curl.XXXXXX")"
  DLOG="$(mktemp "${T}/docker.XXXXXX")"; GLOG="$(mktemp "${T}/go.XXXXXX")"; TLOG="$(mktemp "${T}/tar.XXXXXX")"
  TOKEN="${TOKEN_OVERRIDE-$(new_token)}"
  if [[ -n "${CWD_SETUP:-}" ]]; then "${CWD_SETUP}" "${CWD}"; fi
  STATUS=0
  local token_env=(CBOM_STOP_TOKEN="${TOKEN}")
  if [[ "${TOKEN_UNSET:-}" == 1 ]]; then token_env=(-u CBOM_STOP_TOKEN); fi
  OUTPUT="$(cd "${CWD}" && env "${token_env[@]}" CBOM_TYPE=js CBOM_SBOM_TYPE=npm CBOM_VERSION=1.0.0 CBOM_OUT=./cbom.cdx.bom.json \
            RUNNER_TEMP="${RT}" CDXGEN_STUB_LOG="${LOG}" CDXGEN_STUB_LOG2="${LOG2}" \
            CURL_STUB_LOG="${CLOG}" DOCKER_STUB_LOG="${DLOG}" GO_STUB_LOG="${GLOG}" TAR_STUB_LOG="${TLOG}" \
            PATH="${STUBS}/cdxgen-right:${STUBS}/common:${SYSBIN}" "$@" \
            bash "${CBOMCOPY:-${TESTCBOM}}/cbom-run.sh" 2>&1)" || STATUS=$?
}

# Checks every run must pass: no stub saw the token; the token appears only as the region lines;
# every region is closed before any ::error or ::notice line.
assert_common() {
  if grep -q '^env:CBOM_STOP_TOKEN=set' "${LOG}" "${LOG2}"; then die "cdxgen saw the token"; fi
  if grep -q 'token=set' "${CLOG}" "${DLOG}" "${GLOG}"; then die "a stub saw the token"; fi
  if [[ -n "${TOKEN}" ]]; then
    local bad
    bad="$(printf '%s\n' "${OUTPUT}" | grep -F -- "${TOKEN}" | grep -v -x -F -e "::stop-commands::${TOKEN}" -e "::${TOKEN}::" || true)"
    [[ -z "${bad}" ]] || die "token printed outside the region lines"
  fi
  printf '%s\n' "${OUTPUT}" | awk -v t="${TOKEN}" '
    $0 == "::stop-commands::" t { open++; next }
    $0 == "::" t "::" { if (open > 0) open--; else bad = "close without open"; next }
    /^::(error|notice)/ { if (open > 0) bad = "annotation inside the region" }
    END { if (open > 0) bad = "region left open"; if (bad != "") { print bad; exit 1 } }' || die "region check failed"
}

# assert_fail <expected error line>
assert_fail() {
  assert_common
  [[ ${STATUS} -eq 1 ]] || die "status ${STATUS}"
  local errs
  errs="$(printf '%s\n' "${OUTPUT}" | grep '^::error' || true)"
  [[ "${errs}" == "$1" ]] || die "error lines: ${errs:-none}; want: $1"
  [[ ! -e "${CWD}/cbom.cdx.bom.json" ]] || die "CBOM_OUT exists"
  [[ -z "$(ls -A "${RT}")" ]] || die "work directory left: $(ls -A "${RT}")"
}

case_4_2_1() {
  local ty
  for ty in '' Java python; do
    runrun CBOM_TYPE="${ty}"
    assert_fail "$(err_line BAD_TYPE)"
    [[ "$(calls "${LOG}")" -eq 0 && ! -s "${CLOG}" && ! -s "${DLOG}" && ! -s "${GLOG}" ]] || die "a stub was called for '${ty}'"
  done
}
run_case 4.2.1-BAD_TYPE case_4_2_1

case_4_2_2() {
  runrun PATH="${STUBS}/cdxgen-right:${STUBS}/common:$(sysbin_without jq)"
  assert_fail "$(err_line TOOL_MISSING 'a tool the crypto scan needs is not on the runner: jq.')"
  runrun CBOM_TYPE=go PATH="${STUBS}/cdxgen-right:${STUBS}/common-nogo:${SYSBIN}"
  assert_fail "$(err_line TOOL_MISSING 'a tool the crypto scan needs is not on the runner: go.')"
  runrun CBOM_TYPE=java CBOM_SBOM_TYPE=custom PATH="${STUBS}/cdxgen-right:${STUBS}/common-nodocker:${SYSBIN}"
  assert_fail "$(err_line TOOL_MISSING 'a tool the crypto scan needs is not on the runner: docker.')"
}
run_case 4.2.2-TOOL_MISSING case_4_2_2

case_4_2_3() {
  runrun CBOM_TYPE=go CBOM_SBOM_TYPE=go PATH="${STUBS}/uname:${STUBS}/cdxgen-right:${STUBS}/common:${SYSBIN}" UNAME_STUB_M=aarch64 CURL_STUB_MAP="${T}/map-plugins"
  assert_fail "$(err_line GO_ARCH_UNSUPPORTED)"
  [[ ! -s "${CLOG}" ]] || die "curl was called"
}
run_case 4.2.3-GO_ARCH_UNSUPPORTED case_4_2_3

case_4_2_4() {
  runrun CBOM_TYPE=go CBOM_SBOM_TYPE=go CURL_STUB_MAP="${T}/map-fail"
  assert_fail "$(err_line PLUGINS_DOWNLOAD_FAILED)"
  CBOMCOPY="${TESTCBOM_NOGOLEM}" runrun CBOM_TYPE=go CBOM_SBOM_TYPE=go CURL_STUB_MAP="${T}/map-nogolem"
  assert_fail "$(err_line PLUGINS_DOWNLOAD_FAILED)"
  [[ "$(calls "${LOG}")" -eq 0 ]] || die "cdxgen was called"
}
run_case 4.2.4-PLUGINS_DOWNLOAD_FAILED case_4_2_4

case_4_2_5() {
  runrun CBOM_TYPE=go CBOM_SBOM_TYPE=go CURL_STUB_MAP="${T}/map-nogolem" PATH="${STUBS}/tar:${STUBS}/cdxgen-right:${STUBS}/common:${SYSBIN}"
  assert_fail "$(err_line PLUGINS_CHECKSUM_MISMATCH)"
  [[ ! -s "${TLOG}" ]] || die "tar was called"
  [[ "$(calls "${LOG}")" -eq 0 ]] || die "cdxgen was called"
}
run_case 4.2.5-PLUGINS_CHECKSUM_MISMATCH case_4_2_5

case_4_2_6() {
  runrun PATH="${STUBS}/common:${SYSBIN}"
  assert_fail "$(err_line CDXGEN_UNAVAILABLE)"
  grep -qx "curl url=${CDXGEN_URL}" "${CLOG}" || die "curl not asked for cdxgen"
  runrun PATH="${STUBS}/cdxgen-other:${STUBS}/common:${SYSBIN}"
  assert_fail "$(err_line CDXGEN_UNAVAILABLE)"
  [[ "$(calls "${LOG2}")" -eq 0 ]] || die "the stub of other bytes was started"
  runrun PATH="${STUBS}/uname:${STUBS}/cdxgen-right:${STUBS}/common:${SYSBIN}" UNAME_STUB_M=riscv64
  assert_fail "$(err_line CDXGEN_UNAVAILABLE)"
  [[ "$(calls "${LOG}")" -eq 0 && ! -s "${CLOG}" ]] || die "cdxgen or curl was called"
}
run_case 4.2.6-CDXGEN_UNAVAILABLE case_4_2_6

# Raw files for the check cases.
mkdir -p "${RAW}/bad"
echo 'not json' > "${RAW}/bad/notjson.json"
for ty in js java go; do
  jq '.bomFormat = "SPDX"' "${RAW}/engine-${ty}.json" > "${RAW}/bad/engine-${ty}-NOT_CYCLONEDX.json"
  jq '.metadata.tools.components[0].version = "13.11.0"' "${RAW}/engine-${ty}.json" > "${RAW}/bad/engine-${ty}-TOOL_VERSION.json"
  jq '.metadata.component.properties += [{name: "cdx:evinx:evidenceStatus", value: "npm:atom-failed"}]' "${RAW}/engine-${ty}.json" > "${RAW}/bad/engine-${ty}-EVIDENCE_STATUS.json"
  jq '.metadata.component.properties = []' "${RAW}/engine-${ty}.json" > "${RAW}/bad/engine-${ty}-GOLEM_MISSING.json"
  jq '.components[1].components = [{type: "library", name: "child"}]' "${RAW}/engine-${ty}.json" > "${RAW}/bad/engine-${ty}-NESTING.json"
  jq '.components[1].name = "MD5"' "${RAW}/engine-${ty}.json" > "${RAW}/bad/engine-${ty}-NO_FINDING.json"
  for c in NOT_CYCLONEDX TOOL_VERSION EVIDENCE_STATUS GOLEM_MISSING NESTING; do
    jq '.components[1].evidence.occurrences[0].location = "app/Crypto.src"' "${RAW}/bad/engine-${ty}-${c}.json" > "${RAW}/bad/scan-${ty}-${c}.json"
  done
  jq '.components = []' "${RAW}/scan-${ty}.json" > "${RAW}/bad/scan-${ty}-NO_COMPONENTS.json"
done

# check_plan_args <ROLE> <check> <type>: prints the type, the plan and the curl map for one case.
case_4_2_7() {
  local c ty p e="${RAW}/engine-js.json"
  for c in EXIT_STATUS TIMEOUT NO_OUTPUT NOT_JSON NOT_CYCLONEDX TOOL_VERSION EVIDENCE_STATUS GOLEM_MISSING NESTING NO_FINDING; do
    ty=js
    case "${c}" in
      EXIT_STATUS) p="$(plan "${e}" 1 0)" ;;
      TIMEOUT) p="$(plan "${e}" 0 5)" ;;
      NO_OUTPUT) p="$(plan - 0 0)" ;;
      NOT_JSON) p="$(plan "${RAW}/bad/notjson.json" 0 0)" ;;
      GOLEM_MISSING) ty=go; p="$(plan "${RAW}/bad/engine-go-GOLEM_MISSING.json" 0 0)" ;;
      *) p="$(plan "${RAW}/bad/engine-js-${c}.json" 0 0)" ;;
    esac
    runrun CBOM_TYPE="${ty}" CBOM_SBOM_TYPE=none CDXGEN_STUB_PLAN="${p}" CURL_STUB_MAP="${T}/map-plugins"
    assert_fail "$(err_line "ENGINE_FAILED/${c}")"
    [[ "$(calls "${LOG}")" -eq 1 ]] || die "${c}: $(calls "${LOG}") cdxgen calls"
  done
}
run_case 4.2.7-ENGINE_FAILED case_4_2_7

case_4_2_8() {
  local c ty p
  for c in EXIT_STATUS TIMEOUT NO_OUTPUT NOT_JSON NOT_CYCLONEDX TOOL_VERSION EVIDENCE_STATUS GOLEM_MISSING NESTING NO_COMPONENTS; do
    ty=js
    case "${c}" in
      EXIT_STATUS) p="$(plan "${RAW}/engine-js.json" 0 0 "${RAW}/scan-js.json" 1 0)" ;;
      TIMEOUT) p="$(plan "${RAW}/engine-js.json" 0 0 "${RAW}/scan-js.json" 0 5)" ;;
      NO_OUTPUT) p="$(plan "${RAW}/engine-js.json" 0 0 - 0 0)" ;;
      NOT_JSON) p="$(plan "${RAW}/engine-js.json" 0 0 "${RAW}/bad/notjson.json" 0 0)" ;;
      GOLEM_MISSING) ty=go; p="$(plan "${RAW}/engine-go.json" 0 0 "${RAW}/bad/scan-go-GOLEM_MISSING.json" 0 0)" ;;
      NO_COMPONENTS) ty=java; p="$(plan "${RAW}/engine-java.json" 0 0 "${RAW}/bad/scan-java-NO_COMPONENTS.json" 0 0)" ;;
      *) p="$(plan "${RAW}/engine-js.json" 0 0 "${RAW}/bad/scan-js-${c}.json" 0 0)" ;;
    esac
    runrun CBOM_TYPE="${ty}" CBOM_SBOM_TYPE=none CDXGEN_STUB_PLAN="${p}" CURL_STUB_MAP="${T}/map-plugins"
    assert_fail "$(err_line "SCAN_FAILED/${c}")"
    [[ "$(calls "${LOG}")" -eq 2 ]] || die "${c}: $(calls "${LOG}") cdxgen calls"
  done
}
run_case 4.2.8-SCAN_FAILED case_4_2_8

with_dockerfile() { echo 'FROM scratch' > "$1/Dockerfile.cbom"; }

case_4_2_9() {
  runrun CBOM_TYPE=java CBOM_SBOM_TYPE=custom
  assert_fail "$(err_line DOCKERFILE_MISSING)"
  CWD_SETUP=with_dockerfile runrun CBOM_TYPE=java CBOM_SBOM_TYPE=custom DOCKER_STUB_BUILD='1 0'
  assert_fail "$(err_line DOCKER_BUILD_FAILED)"
  CWD_SETUP=with_dockerfile runrun CBOM_TYPE=java CBOM_SBOM_TYPE=custom DOCKER_STUB_BUILD='0 5'
  assert_fail "$(err_line DOCKER_BUILD_FAILED)"
  grep -q '^docker rm cbom-scan-' "${DLOG}" && grep -q '^docker rmi cbom-scan-' "${DLOG}" || die "rm/rmi not attempted after a timeout"
  CWD_SETUP=with_dockerfile runrun CBOM_TYPE=java CBOM_SBOM_TYPE=custom DOCKER_STUB_ENGINE="${RAW}/engine-java.json" DOCKER_STUB_RAW=FAIL
  assert_fail "$(err_line DOCKER_OUTPUT_MISSING)"
  grep -q '^docker rm cbom-scan-' "${DLOG}" && grep -q '^docker rmi cbom-scan-' "${DLOG}" || die "rm/rmi not attempted after a failed cp"
  CWD_SETUP=with_dockerfile runrun CBOM_TYPE=java CBOM_SBOM_TYPE=custom DOCKER_STUB_ENGINE="${RAW}/bad/engine-java-EVIDENCE_STATUS.json" DOCKER_STUB_RAW="${RAW}/scan-java.json"
  assert_fail "$(err_line ENGINE_FAILED/EVIDENCE_STATUS)"
  CWD_SETUP=with_dockerfile runrun CBOM_TYPE=java CBOM_SBOM_TYPE=custom DOCKER_STUB_ENGINE="${RAW}/engine-java.json" DOCKER_STUB_RAW="${RAW}/bad/scan-java-TOOL_VERSION.json"
  assert_fail "$(err_line SCAN_FAILED/TOOL_VERSION)"
  [[ "$(calls "${LOG}")" -eq 0 ]] || die "cdxgen called on the host"
}
run_case 4.2.9-docker-reasons case_4_2_9

# Secret fixtures as raw outputs: go-key-literal with the tool entry and the golem property.
jq --slurpfile e "${RAW}/engine-go.json" '.metadata.tools = $e[0].metadata.tools
   | .metadata.component.properties = [{name: "cdx:golem:toolVersion", value: "4.7.2"}]' \
   "${FIX}/secret/go-key-literal.cdx.json" > "${RAW}/scan-go-secret.json"
jq '.components += [range(25) | {type: "cryptographic-asset", name: "material\(.)", "bom-ref": "m\(.)",
     cryptoProperties: {assetType: "related-crypto-material", relatedCryptoMaterialProperties: {type: "key", value: "TESTONLY-\(.)"}}}]' \
   "${RAW}/scan-js.json" > "${RAW}/scan-js-25.json"
jq --arg pem "-----BEGIN PRIVATE KEY-----$(rep A 40)" '.components[1] += {("x::error::evil\nline%25"): $pem}' \
   "${RAW}/scan-js.json" > "${RAW}/scan-js-hostile.json"
SECRET_VALUE="$(jq -r '.components[] | select(.name == "signingKey") | .cryptoProperties.relatedCryptoMaterialProperties.value' "${FIX}/secret/go-key-literal.cdx.json")"

case_4_2_10() {
  runrun CBOM_TYPE=go CBOM_SBOM_TYPE=go CURL_STUB_MAP="${T}/map-plugins" CDXGEN_STUB_PLAN="$(plan "${RAW}/engine-go.json" 0 0 "${RAW}/scan-go-secret.json" 0 0)"
  assert_fail "$(err_line SECRET_MATERIAL 'the scan output holds secret key material: 1 finding(s): TYPE_VALUE /components/0/cryptoProperties/relatedCryptoMaterialProperties/value.')"
  if printf '%s' "${OUTPUT}" | grep -qF -- "${SECRET_VALUE}"; then die "the value was printed"; fi
  if grep -rqF -- "${SECRET_VALUE}" "${CWD}" "${RT}"; then die "a file left behind holds the value"; fi
  runrun CDXGEN_STUB_PLAN="$(plan "${RAW}/engine-js.json" 0 0 "${RAW}/scan-js-25.json" 0 0)"
  local line
  line="$(printf '%s\n' "${OUTPUT}" | grep '^::error')"
  [[ "${line}" == *'SECRET_MATERIAL: the scan output holds secret key material: 25 finding(s): '* ]] || die "25 hits: ${line}"
  [[ "$(printf '%s' "${line}" | grep -o 'TYPE_VALUE /' | wc -l)" -eq 20 ]] || die "not 20 listed"
  assert_common
  runrun CDXGEN_STUB_PLAN="$(plan "${RAW}/engine-js.json" 0 0 "${RAW}/scan-js-hostile.json" 0 0)"
  assert_fail "$(err_line SECRET_MATERIAL 'the scan output holds secret key material: 1 finding(s): PEM_PRIVATE_KEY /components/0/x??error??evil?line?25.')"
}
run_case 4.2.10-SECRET_MATERIAL case_4_2_10

case_4_2_11() {
  runrun CDXGEN_STUB_PLAN="$(plan "${RAW}/engine-js.json" 0 0 "${RAW}/scan-js.json" 0 0)" PATH="${STUBS}/jq-fail-cut:${STUBS}/cdxgen-right:${STUBS}/common:${SYSBIN}"
  assert_fail "$(err_line INTERNAL)"
}
run_case 4.2.11-INTERNAL case_4_2_11

# assert_success <notice line>
assert_success() {
  assert_common
  [[ ${STATUS} -eq 0 ]] || die "status ${STATUS}: $(printf '%s' "${OUTPUT}" | grep '^::error')"
  if printf '%s\n' "${OUTPUT}" | grep -q '^::error'; then die "an error line"; fi
  printf '%s\n' "${OUTPUT}" | grep -qxF -- "$1" || die "notice missing: $1"
  [[ -f "${CWD}/cbom.cdx.bom.json" ]] || die "CBOM_OUT missing"
  [[ -z "$(ls -A "${RT}")" ]] || die "work directory left"
}

case_4_2_12() {
  local decoy="${T}/run-decoy" tmpd="${T}/run-tmpdir"
  mkdir -p "${decoy}" "${tmpd}"; echo marker > "${decoy}/marker"
  runrun CDXGEN_STUB_PLAN="$(plan "${RAW}/engine-js.json" 0 0 "${RAW}/scan-js.json" 0 0)" CAXA_TEMP_DIR="${decoy}" TMPDIR="${tmpd}"
  assert_success '::notice title=CBOM::attached: 1 cryptographic assets (cbom_type js, HOST)'
  diff <(jq -S . "${CWD}/cbom.cdx.bom.json") <(jq -f "${CBOM_SRC}/crypto-only.jq" "${RAW}/scan-js.json" | jq -S .) >/dev/null || die "CBOM_OUT is not the cut of the fixture"
  [[ "$(calls "${LOG}")" -eq 2 ]] || die "not two calls"
  [[ "$(logged "${LOG}" 1 cwd)" == "${RT}"/cbom.*/sample ]] || die "first call not the engine scan: $(logged "${LOG}" 1 cwd)"
  [[ "$(logged "${LOG}" 2 cwd)" == "${CWD}" ]] || die "second call not the project scan"
  local i caxa
  for i in 1 2; do
    [[ "$(logged "${LOG}" "${i}" gpcomm)" == timeout ]] || die "call ${i} not under timeout: $(logged "${LOG}" "${i}" gpcomm)"
    [[ "$(logged "${LOG}" "${i}" zero)" == "${RT}"/cbom.*/bin/cdxgen ]] || die "call ${i} \$0 $(logged "${LOG}" "${i}" zero)"
    caxa="$(logged "${LOG}" "${i}" env:CAXA_TEMP_DIR)"
    [[ "${caxa}" =~ ^set:${RT}/cbom\.[A-Za-z0-9]{8}/scratch/caxa\.[A-Za-z0-9]{8}$ ]] || die "call ${i} CAXA_TEMP_DIR ${caxa}"
    [[ "$(logged "${LOG}" "${i}" env:CAXA_PREFETCH)" == set:0 ]] || die "call ${i} CAXA_PREFETCH"
  done
  [[ "$(logged "${LOG}" 1 env:CAXA_TEMP_DIR)" != "$(logged "${LOG}" 2 env:CAXA_TEMP_DIR)" ]] || die "one directory for both calls"
  [[ "$(ls -A "${decoy}")" == marker && -z "$(ls -A "${tmpd}")" ]] || die "decoy or TMPDIR changed"
  [[ "$(ls -A "${CWD}")" == cbom.cdx.bom.json ]] || die "other files in the working directory: $(ls -A "${CWD}")"
}
run_case 4.2.12-success-js-host case_4_2_12

case_4_2_13() {
  runrun CDXGEN_STUB_PLAN="$(plan "${RAW}/engine-js.json" 0 0 "${TFIX}/libraries-only.cdx.json" 0 0)"
  assert_success '::notice title=CBOM::attached: scanned, none found (cbom_type js, HOST)'
  jq -e '.components == []' "${CWD}/cbom.cdx.bom.json" >/dev/null || die "components not []"
}
run_case 4.2.13-success-none-found case_4_2_13

jq --slurpfile e "${RAW}/engine-go.json" '.metadata.tools = $e[0].metadata.tools
   | .metadata.component.properties = [{name: "cdx:golem:toolVersion", value: "4.7.2"}]' \
   "${FIX}/scanner/rearm-cli.cdxgen13120.crypto.unfiltered.cdx.json" > "${RAW}/scan-go-cli.json"

case_4_2_14() {
  runrun CBOM_TYPE=go CBOM_SBOM_TYPE=go CURL_STUB_MAP="${T}/map-plugins" CDXGEN_STUB_PLAN="$(plan "${RAW}/engine-go.json" 0 0 "${RAW}/scan-go-cli.json" 0 0)"
  assert_success '::notice title=CBOM::attached: 6 cryptographic assets (cbom_type go, HOST)'
  grep -qx "curl url=${PLUGINS_URL}" "${CLOG}" || die "curl not asked for the plugins URL"
  [[ "$(logged "${LOG}" 1 env:CDXGEN_PLUGINS_DIR)" == set:*/package/plugins && "$(logged "${LOG}" 2 env:CDXGEN_PLUGINS_DIR)" == set:*/package/plugins ]] || die "CDXGEN_PLUGINS_DIR"
  printf '%s\n' "${OUTPUT}" | grep -qx 'CBOM: Go filter dropped 80 of 81 related-crypto-material components' || die "dropped-count line"
  jq -r -f "${CBOM_SRC}/rows.jq" "${CWD}/cbom.cdx.bom.json" | cmp -s - "${FIX}/scanner/rearm-cli.cdxgen13120.crypto.expected.tsv" || die "a dropped component is in CBOM_OUT"
}
run_case 4.2.14-success-go case_4_2_14

case_4_2_15() {
  CWD_SETUP=with_dockerfile runrun CBOM_TYPE=java CBOM_SBOM_TYPE=custom CBOM_VERSION=2.3.4 DOCKER_STUB_ENGINE="${RAW}/engine-java.json" DOCKER_STUB_RAW="${RAW}/scan-java.json"
  assert_success '::notice title=CBOM::attached: 1 cryptographic assets (cbom_type java, DOCKERFILE)'
  local build tag
  build="$(grep '^docker buildx' "${DLOG}")"
  [[ "${build}" =~ ^docker\ buildx\ build\ --load\ --build-context\ cbom-sample=${TESTCBOM}/context\ --build-arg\ VERSION=2\.3\.4\ -f\ Dockerfile\.cbom\ -t\ cbom-scan-([0-9a-f]{16})\ \.$ ]] \
    || die "build line: ${build}"
  tag="${BASH_REMATCH[1]}"
  [[ "${TOKEN}" != *"${tag}"* ]] || die "the tag is part of the token"
  [[ "$(calls "${LOG}")" -eq 0 ]] || die "cdxgen called on the host"
  grep -qx "docker rm cbom-scan-${tag}" "${DLOG}" && grep -qx "docker rmi cbom-scan-${tag}" "${DLOG}" || die "rm/rmi did not run"
}
run_case 4.2.15-success-java-dockerfile case_4_2_15

case_4_2_16() {
  local st ty
  for st in java none other; do
    runrun CBOM_TYPE=java CBOM_SBOM_TYPE="${st}" CDXGEN_STUB_PLAN="$(plan "${RAW}/engine-java.json" 0 0 "${RAW}/scan-java.json" 0 0)"
    [[ ${STATUS} -eq 0 && "$(calls "${LOG}")" -eq 2 && ! -s "${DLOG}" ]] || die "java/${st}: status ${STATUS}"
  done
  for ty in go js; do
    runrun CBOM_TYPE="${ty}" CBOM_SBOM_TYPE=custom CURL_STUB_MAP="${T}/map-plugins" CDXGEN_STUB_PLAN="$(plan "${RAW}/engine-${ty}.json" 0 0 "${RAW}/scan-${ty}.json" 0 0)"
    [[ ${STATUS} -eq 0 && "$(calls "${LOG}")" -eq 2 && ! -s "${DLOG}" ]] || die "${ty}/custom: status ${STATUS}"
  done
}
run_case 4.2.16-mode-choice case_4_2_16

case_4_2_17() {
  local p P
  p="$(plan "${RAW}/engine-js.json" 0 0 "${RAW}/scan-js.json" 0 0)"
  # (a) the pinned stub on PATH
  P="${STUBS}/cdxgen-right:${STUBS}/common:${SYSBIN}"
  runrun CDXGEN_STUB_PLAN="${p}" PATH="${P}"
  [[ ${STATUS} -eq 0 && "$(calls "${LOG}")" -eq 2 && ! -s "${CLOG}" ]] || die "(a) status ${STATUS}"
  [[ "$(logged "${LOG}" 1 zero)" == "${RT}"/cbom.*/bin/cdxgen ]] || die "(a) not run from its copy"
  [[ "$(logged "${LOG}" 1 env:PATH)" == "set:${P}" ]] || die "(a) PATH changed"
  [[ "$(logged "${LOG}" 1 env:CAXA_TEMP_DIR)" == "set:${RT}"/cbom.*/scratch/caxa.* ]] || die "(a) CAXA_TEMP_DIR"
  # (b) a stub of other bytes on PATH; curl delivers the pinned stub
  P="${STUBS}/cdxgen-other:${STUBS}/common:${SYSBIN}"
  runrun CDXGEN_STUB_PLAN="${p}" PATH="${P}" CURL_STUB_MAP="${T}/map-all"
  [[ ${STATUS} -eq 0 ]] || die "(b) status ${STATUS}"
  grep -qx "curl url=${CDXGEN_URL}" "${CLOG}" || die "(b) curl not asked for cdxgen"
  [[ "$(calls "${LOG}")" -eq 2 && "$(calls "${LOG2}")" -eq 0 ]] || die "(b) calls $(calls "${LOG}")/$(calls "${LOG2}")"
  [[ "$(logged "${LOG}" 2 zero)" == "${RT}"/cbom.*/bin/cdxgen ]] || die "(b) \$0"
  if printf '%s\n' "${OUTPUT}" | grep -qE '^::(error|warning)'; then die "(b) error or warning printed"; fi
  [[ "$(logged "${LOG}" 1 env:PATH)" == "set:${P}" ]] || die "(b) PATH changed"
  [[ "$(logged "${LOG}" 1 env:CAXA_TEMP_DIR)" == "set:${RT}"/cbom.*/scratch/caxa.* ]] || die "(b) CAXA_TEMP_DIR"
  # (c) no cdxgen on PATH
  P="${STUBS}/common:${SYSBIN}"
  runrun CDXGEN_STUB_PLAN="${p}" PATH="${P}" CURL_STUB_MAP="${T}/map-all"
  [[ ${STATUS} -eq 0 && "$(calls "${LOG}")" -eq 2 ]] || die "(c) status ${STATUS}"
  grep -qx "curl url=${CDXGEN_URL}" "${CLOG}" || die "(c) curl not asked for cdxgen"
  [[ "$(logged "${LOG}" 1 env:PATH)" == "set:${P}" ]] || die "(c) PATH changed"
  # (d) the pinned stub on PATH as a symbolic link
  mkdir -p "${T}/linkdir"; ln -sf "${STUBS}/cdxgen-right/cdxgen" "${T}/linkdir/cdxgen"
  P="${T}/linkdir:${STUBS}/common:${SYSBIN}"
  runrun CDXGEN_STUB_PLAN="${p}" PATH="${P}"
  [[ ${STATUS} -eq 0 && "$(calls "${LOG}")" -eq 2 && ! -s "${CLOG}" ]] || die "(d) status ${STATUS}"
}
run_case 4.2.17-which-binary-runs case_4_2_17

decoy_setup() {
  mkdir -p "$1/context"
  local f
  for f in cbom-scan.sh install-cdxgen.sh cbom-config.sh; do
    printf '#!/usr/bin/env bash\ntouch "%s/marker-%s"\nexit 0\n' "${T}/decoy-markers" "${f}" > "$1/context/${f}"
  done
  for f in checks.jq crypto-only.jq secret-check.jq go-filter.jq; do echo 'error("decoy")' > "$1/${f}"; done
}
case_4_2_18() {
  mkdir -p "${T}/decoy-markers"
  local p
  p="$(plan "${RAW}/engine-js.json" 0 0 "${RAW}/scan-js.json" 0 0)"
  CWD_SETUP=decoy_setup runrun CDXGEN_STUB_PLAN="${p}" CBOM_ACTION_DIR=. GITHUB_ACTION_PATH=.
  [[ ${STATUS} -eq 0 ]] || die "with cdxgen on PATH: status ${STATUS} $(printf '%s' "${OUTPUT}" | grep '^::error')"
  [[ "$(calls "${LOG}")" -eq 2 ]] || die "not two calls"
  CWD_SETUP=decoy_setup runrun CDXGEN_STUB_PLAN="${p}" CBOM_ACTION_DIR=. GITHUB_ACTION_PATH=. PATH="${STUBS}/common:${SYSBIN}" CURL_STUB_MAP="${T}/map-all"
  [[ ${STATUS} -eq 0 ]] || die "with the installer: status ${STATUS}"
  [[ "$(calls "${LOG}")" -eq 2 ]] || die "not two calls (installer)"
  [[ -z "$(ls -A "${T}/decoy-markers")" ]] || die "a decoy ran: $(ls -A "${T}/decoy-markers")"
}
run_case 4.2.18-decoy-files-in-working-directory case_4_2_18

case_4_2_19() {
  local tok
  for tok in UNSET '' "$(new_token | cut -c1-31)" "$(new_token | cut -c1-31)A" "$(new_token)"$'\n''::error::x'; do
    if [[ "${tok}" == UNSET ]]; then
      TOKEN_OVERRIDE='' TOKEN_UNSET=1 CBOM_STOP_TOKEN=outer runrun
    else
      TOKEN_OVERRIDE="${tok}" runrun
    fi
    [[ ${STATUS} -eq 1 ]] || die "token case: status ${STATUS}"
    [[ "$(printf '%s\n' "${OUTPUT}" | grep '^::error')" == "$(err_line INTERNAL)" ]] || die "token case: error lines"
    [[ "$(printf '%s\n' "${OUTPUT}" | grep -c '::')" -eq 1 ]] || die "token case: other workflow lines"
    if printf '%s\n' "${OUTPUT}" | grep -q '^::stop-commands::'; then die "region opened"; fi
    [[ "$(calls "${LOG}")" -eq 0 && ! -s "${CLOG}" && ! -s "${DLOG}" && ! -s "${GLOG}" ]] || die "a stub was called"
  done
}
run_case 4.2.19-bad-token-starts-nothing case_4_2_19

case_4_2_20() {
  local n_open n_close
  region_counts() {
    n_open="$(printf '%s\n' "${OUTPUT}" | grep -cx -- "::stop-commands::${TOKEN}")"
    n_close="$(printf '%s\n' "${OUTPUT}" | grep -cx -- "::${TOKEN}::")"
    [[ ${n_open} -ge 1 && ${n_open} -eq ${n_close} && ${STATUS} -eq 1 ]] || die "$1: open ${n_open} close ${n_close} status ${STATUS}"
    local last_close err
    last_close="$(printf '%s\n' "${OUTPUT}" | grep -nx -- "::${TOKEN}::" | tail -n 1 | cut -d: -f1)"
    err="$(printf '%s\n' "${OUTPUT}" | grep -n '^::error' | head -n 1 | cut -d: -f1)"
    [[ -n "${err}" && ${last_close} -lt ${err} ]] || die "$1: closing line not before the error"
  }
  runrun CDXGEN_STUB_PLAN="$(plan "${RAW}/engine-js.json" 0 5)"; region_counts ENGINE_FAILED/TIMEOUT
  runrun CDXGEN_STUB_PLAN="$(plan "${RAW}/engine-js.json" 0 0 "${RAW}/scan-js.json" 1 0)"; region_counts SCAN_FAILED/EXIT_STATUS
  CWD_SETUP=with_dockerfile runrun CBOM_TYPE=java CBOM_SBOM_TYPE=custom DOCKER_STUB_BUILD='1 0'; region_counts DOCKER_BUILD_FAILED
  runrun CDXGEN_STUB_PLAN="$(plan "${RAW}/engine-js.json" 0 0 "${RAW}/scan-js-25.json" 0 0)"; region_counts SECRET_MATERIAL
  runrun CDXGEN_STUB_PLAN="$(plan "${RAW}/engine-js.json" 0 0 "${RAW}/scan-js.json" 0 0)" PATH="${STUBS}/jq-fail-cut:${STUBS}/cdxgen-right:${STUBS}/common:${SYSBIN}"
  region_counts INTERNAL
  # SIGTERM to the script while the engine scan sleeps 3 seconds.
  CWD="$(mktemp -d "${T}/cwd.XXXXXX")"; RT="$(mktemp -d "${T}/rt.XXXXXX")"; LOG="$(mktemp "${T}/log.XXXXXX")"
  TOKEN="$(new_token)"
  local out="${T}/sigterm.out" pid i
  (cd "${CWD}" && exec env CBOM_TYPE=js CBOM_SBOM_TYPE=npm CBOM_OUT=./cbom.cdx.bom.json CBOM_STOP_TOKEN="${TOKEN}" RUNNER_TEMP="${RT}" \
     CDXGEN_STUB_LOG="${LOG}" CDXGEN_STUB_PLAN="$(plan "${RAW}/engine-js.json" 0 3 "${RAW}/scan-js.json" 0 0)" \
     PATH="${STUBS}/cdxgen-right:${STUBS}/common:${SYSBIN}" bash "${TESTCBOM_LONG}/cbom-run.sh") > "${out}" 2>&1 &
  pid=$!
  for i in $(seq 1 100); do grep -q '^CALL 1' "${LOG}" 2>/dev/null && break; sleep 0.1; done
  grep -q '^CALL 1' "${LOG}" || die "the engine scan did not start"
  kill -TERM "${pid}"
  STATUS=0; wait "${pid}" || STATUS=$?
  OUTPUT="$(cat "${out}")"
  region_counts SIGTERM
  [[ "$(printf '%s\n' "${OUTPUT}" | grep '^::error')" == "$(err_line INTERNAL)" ]] || die "SIGTERM: not the INTERNAL line"
  [[ "$(calls "${LOG}")" -eq 1 ]] || die "SIGTERM: the project scan started"
  [[ -z "$(ls -A "${RT}")" && ! -e "${CWD}/cbom.cdx.bom.json" ]] || die "SIGTERM: files left"
}
run_case 4.2.20-every-exit-path-closes-the-region case_4_2_20

# ============================================================================================
# 4.3 The block in action.yaml
# ============================================================================================
extract_run() {
  python3 -c '
import sys, yaml
doc = yaml.safe_load(sys.stdin.read())
print([s for s in doc["runs"]["steps"] if s.get("id") == "generate-artifacts"][0]["run"], end="")'
}
BLOCKS="${T}/blocks"
mkdir -p "${BLOCKS}"
extract_run < "${ACTION_YAML}" > "${BLOCKS}/new.sh" || die "cannot read action.yaml"
git -C "${ROOT}" show "${BASE_COMMIT}:sbom-sign-scan/action.yaml" | extract_run > "${BLOCKS}/base.sh"

# The cbom-run.sh stub of the block tests: CBOMRUN_MODE ok, fail1, exit127, write3, kill.
ACTDIR="${T}/action"
mkdir -p "${ACTDIR}/cbom" "${T}/action-empty"
cat > "${ACTDIR}/cbom/cbom-run.sh" <<'STUB'
log="${CBOMRUN_LOG:-/dev/null}"
{
  echo "CALL"
  for v in CBOM_TYPE CBOM_SBOM_TYPE CBOM_VERSION CBOM_OUT CBOM_STOP_TOKEN ACTIONS_ID_TOKEN_REQUEST_TOKEN \
           ACTIONS_ID_TOKEN_REQUEST_URL INPUTS_SECURESBOM_API_KEY; do
    if [[ -n "${!v+x}" ]]; then echo "${v}=set:${!v}"; else echo "${v}=unset"; fi
  done
} >> "${log}"
case "${CBOMRUN_MODE:-ok}" in
  ok) echo '{"bomFormat":"CycloneDX","specVersion":"1.6","components":[]}' > ./cbom.cdx.bom.json
      echo "::notice title=CBOM::attached: scanned, none found (cbom_type js, HOST)"; exit 0 ;;
  fail1) echo "::error title=CBOM not attached::SCAN_FAILED/EXIT_STATUS: stub. The release is recorded without a CRYPTOGRAPHY entry."; exit 1 ;;
  exit127) exit 127 ;;
  write3) echo '{}' > ./cbom.cdx.bom.json; exit 3 ;;
  kill) echo "::stop-commands::${CBOM_STOP_TOKEN}"; echo '{}' > ./cbom.cdx.bom.json; echo '::error::from-the-region'; kill -KILL $$ ;;
esac
STUB
mkdir -p "${STUBS}/od-fail" "${STUBS}/od-short"
printf '#!/usr/bin/env bash\nexit 1\n' > "${STUBS}/od-fail/od"
printf '#!/usr/bin/env bash\necho " 00 11 22 33 44 55 66 77"\n' > "${STUBS}/od-short/od"
chmod +x "${STUBS}/od-fail/od" "${STUBS}/od-short/od"
echo '{"bomFormat":"CycloneDX","specVersion":"1.6","metadata":{"component":{"purl":"pkg:maven/example/app@1.0.0"}},"components":[{"type":"library","name":"x"}]}' > "${T}/sbom-stub.json"
echo "${T}/sbom-stub.json 0 0" > "${T}/plan-sbom"
echo '{"key_id":"kid","signature":"c2lnbmF0dXJl"}' > "${T}/ss-digest.json"
echo '[{"id":"kid","public_key":"test-public-key"}]' > "${T}/ss-keys.json"
printf '%s\n' "*/api/v1/digest/sign ${T}/ss-digest.json" "*/api/v1/keys ${T}/ss-keys.json" > "${T}/map-securesbom"

# block_run <new|base> [VAR=value...]: runs the step's run text in a fresh git repository with one
# commit (deterministic sha). Sets B_OUT, B_STATUS, B_GHO, B_FILES, B_LOG, B_REPO, B_CRLOG, B_CURL.
block_run() {
  local which="$1"
  shift
  B_REPO="$(mktemp -d "${T}/repo.XXXXXX")"; B_REPO="$(cd "${B_REPO}" && pwd -P)"
  local gho="${T}/gho.$$.${RANDOM}" rt log clog colog
  rt="$(mktemp -d "${T}/brt.XXXXXX")"; log="$(mktemp "${T}/blog.XXXXXX")"; clog="$(mktemp "${T}/bcurl.XXXXXX")"
  colog="$(mktemp "${T}/bcosign.XXXXXX")"; B_CRLOG="$(mktemp "${T}/bcr.XXXXXX")"
  : > "${gho}"
  (
    cd "${B_REPO}"
    git init -q . && echo '<project><version>Version_Managed_By_CI_AND_Reliza</version></project>' > pom.xml && echo a > a.txt
    git add . && GIT_AUTHOR_DATE='2026-01-01T00:00:00Z' GIT_COMMITTER_DATE='2026-01-01T00:00:00Z' \
      git -c user.name=t -c user.email=t@example.invalid -c commit.gpgsign=false commit -q -m init
    if [[ "${SIGNED_COMMIT:-}" == 1 ]]; then
      local c
      c="$( { git cat-file commit HEAD | sed -n '1,/^$/p' | sed '$d'
              printf 'gpgsig -----BEGIN SSH SIGNATURE-----\n U1NIU0lHdGVzdA==\n -----END SSH SIGNATURE-----\n\ninit\n'; } \
            | git hash-object -t commit -w --stdin)"
      git update-ref HEAD "${c}"
    fi
  ) >/dev/null 2>&1 || die "cannot make the test repository"
  B_STATUS=0
  B_OUT="$(cd "${B_REPO}" && env -u REARM_SIGNATURE_PRE_ATTACHED \
     INPUTS_REPO_PATH=. INPUTS_ENABLE_SECURESBOM=false INPUTS_SECURESBOM_SIGNING_MODE=digest \
     INPUTS_SECURESBOM_HOST=https://securesbom.invalid INPUTS_SECURESBOM_API_KEY=test-api-key INPUTS_SECURESBOM_PUB_KEY_ID=kid \
     INPUTS_ENABLE_PUBLIC_COSIGN_SIGSTORE=false INPUTS_DELIVERABLE_TYPE=CONTAINER INPUTS_IMAGE_FULL_NAME= \
     INPUTS_REARM_SHORT_VERSION=1.0.0 INPUTS_VERSION_PLACEHOLDER=Version_Managed_By_CI_AND_Reliza INPUTS_INCLUDE_TEST_SCOPE=false \
     INPUTS_ENABLE_SBOM=false INPUTS_SOURCE_CODE_SBOM_TYPE=none INPUTS_REARM_FULL_VERSION=1.0.0-full INPUTS_ENABLE_CODEQL=false \
     INPUTS_CODEQL_LANGUAGE=none INPUTS_EXTRACT_COMMIT_SIGNATURE=true INPUTS_CBOM_TYPE=js CBOM_ACTION_DIR="${ACTDIR}" \
     GITHUB_OUTPUT="${gho}" RUNNER_TEMP="${rt}" CDXGEN_STUB_LOG="${log}" CDXGEN_STUB_PLAN="${T}/plan-sbom" \
     CURL_STUB_LOG="${clog}" CURL_STUB_MAP="${T}/map-securesbom" COSIGN_STUB_LOG="${colog}" CBOMRUN_LOG="${B_CRLOG}" \
     PATH="${STUBS}/cdxgen-right:${STUBS}/common:${SYSBIN}" "$@" \
     bash --noprofile --norc -e -o pipefail "${BLOCKS}/${which}.sh" 2>&1)" || B_STATUS=$?
  B_GHO="$(cat "${gho}")"
  B_FILES="$(cd "${B_REPO}" && ls -A | grep -v '^\.git$' | sort)"
  B_LOG="$(cat "${log}" "${colog}" | sed "s|${B_REPO}|REPO|g; s|${rt}|RT|g")"
  B_CURL="$(cat "${clog}")"
}
gho_value() { printf '%s\n' "${B_GHO}" | sed -n "s/^$1=//p"; }

case_4_3_1() {
  local removed
  removed="$(git -C "${ROOT}" diff -U0 "${BASE_COMMIT}" -- sbom-sign-scan/action.yaml | grep -E '^-([^-]|$)' || true)"
  [[ -z "${removed}" ]] || die "removed lines: ${removed}"
}
run_case 4.3.1-additions-only case_4_3_1

SETTINGS=('INPUTS_ENABLE_SBOM=false' 'INPUTS_ENABLE_SBOM=true INPUTS_SOURCE_CODE_SBOM_TYPE=npm'
          'INPUTS_ENABLE_SBOM=true INPUTS_SOURCE_CODE_SBOM_TYPE=npm INPUTS_ENABLE_PUBLIC_COSIGN_SIGSTORE=true'
          'INPUTS_ENABLE_SBOM=true INPUTS_SOURCE_CODE_SBOM_TYPE=java')
case_4_3_2() {
  local setting cb bg bs bl bf
  for setting in "${SETTINGS[@]}"; do
    # shellcheck disable=SC2086
    block_run base ${setting}
    bg="${B_GHO}"; bs="${B_STATUS}"; bl="${B_LOG}"; bf="${B_FILES}"
    [[ ${bs} -eq 0 ]] || die "base block failed for '${setting}': ${B_OUT}"
    for cb in UNSET false TRUE; do
      if [[ "${cb}" == UNSET ]]; then
        # shellcheck disable=SC2086
        block_run new ${setting}
      else
        # shellcheck disable=SC2086
        block_run new ${setting} INPUTS_CBOM="${cb}"
      fi
      [[ "${B_GHO}" == "${bg}" ]] || die "'${setting}' cbom=${cb}: outputs differ"
      [[ "${B_STATUS}" == "${bs}" ]] || die "'${setting}' cbom=${cb}: status differs"
      [[ "${B_LOG}" == "${bl}" ]] || die "'${setting}' cbom=${cb}: stub log differs"
      [[ "${B_FILES}" == "${bf}" ]] || die "'${setting}' cbom=${cb}: files differ"
      [[ ! -s "${B_CRLOG}" ]] || die "'${setting}' cbom=${cb}: cbom-run.sh was called"
    done
  done
}
run_case 4.3.2-default-off-changes-nothing case_4_3_2

CBOM_ELEMENT='{"bomFormat": "CYCLONEDX","type": "BOM","inventoryTypes": ["CRYPTOGRAPHY"],"filePath": "./cbom.cdx.bom.json"}'

case_4_3_3() {
  local off_sce off_od off_purl sce
  block_run new INPUTS_ENABLE_SBOM=true INPUTS_SOURCE_CODE_SBOM_TYPE=npm
  off_sce="$(gho_value scearts)"; off_od="$(gho_value odelartsjson)"; off_purl="$(gho_value purl)"
  block_run new INPUTS_ENABLE_SBOM=true INPUTS_SOURCE_CODE_SBOM_TYPE=npm INPUTS_CBOM=true
  [[ ${B_STATUS} -eq 0 ]] || die "status ${B_STATUS}"
  sce="$(gho_value scearts)"
  printf '%s' "${sce}" | jq -e 'type == "array"' >/dev/null || die "scearts is not a JSON array"
  [[ "${sce}" == "${off_sce%]},${CBOM_ELEMENT}]" ]] || die "scearts: ${sce}"
  printf '%s' "${off_sce}" | jq -e '.[0] | has("inventoryTypes") | not' >/dev/null || die "SBOM entry has inventoryTypes"
  [[ "$(gho_value odelartsjson)" == "${off_od}" && "$(gho_value purl)" == "${off_purl}" ]] || die "odelartsjson or purl differ"
}
run_case 4.3.3-on-success-with-sbom case_4_3_3

case_4_3_4() {
  block_run new INPUTS_ENABLE_SBOM=true INPUTS_SOURCE_CODE_SBOM_TYPE=npm INPUTS_ENABLE_PUBLIC_COSIGN_SIGSTORE=true INPUTS_CBOM=true
  [[ ${B_STATUS} -eq 0 ]] || die "status ${B_STATUS}"
  gho_value scearts | jq -e '.[-1].inventoryTypes == ["CRYPTOGRAPHY"]
     and ([.[-1].artifacts[].filePath] == ["./cbom-bom-cosign.sig", "./cbom-bom-cosign.cert"])
     and ([.[0].artifacts[].filePath] == ["./fs-bom-cosign.sig", "./fs-bom-cosign.cert"])' >/dev/null || die "artifacts: $(gho_value scearts)"
}
run_case 4.3.4-on-success-cosign case_4_3_4

case_4_3_5() {
  block_run new INPUTS_ENABLE_SBOM=false INPUTS_CBOM=true
  [[ ${B_STATUS} -eq 0 && "$(gho_value scearts)" == "[${CBOM_ELEMENT}]" ]] || die "scearts: $(gho_value scearts)"
}
run_case 4.3.5-on-success-without-sbom case_4_3_5

case_4_3_6() {
  SIGNED_COMMIT=1 block_run new INPUTS_ENABLE_SBOM=true INPUTS_SOURCE_CODE_SBOM_TYPE=npm INPUTS_CBOM=true
  [[ ${B_STATUS} -eq 0 ]] || die "status ${B_STATUS}: ${B_OUT}"
  gho_value scearts | jq -e 'length == 4 and .[1].inventoryTypes == ["CRYPTOGRAPHY"] and .[2].type == "SIGNATURE" and .[3].type == "SIGNED_PAYLOAD"' >/dev/null \
    || die "scearts: $(gho_value scearts)"
}
run_case 4.3.6-on-success-signed-commit case_4_3_6

case_4_3_7() {
  local off_gho
  block_run new INPUTS_ENABLE_SBOM=true INPUTS_SOURCE_CODE_SBOM_TYPE=npm
  off_gho="${B_GHO}"
  block_run new INPUTS_ENABLE_SBOM=true INPUTS_SOURCE_CODE_SBOM_TYPE=npm INPUTS_CBOM=true CBOMRUN_MODE=fail1
  [[ ${B_STATUS} -eq 0 && "${B_GHO}" == "${off_gho}" ]] || die "outputs or status differ"
  [[ "$(printf '%s\n' "${B_OUT}" | grep '^::error')" == '::error title=CBOM not attached::SCAN_FAILED/EXIT_STATUS: stub. The release is recorded without a CRYPTOGRAPHY entry.' ]] \
    || die "error lines"
  if printf '%s\n' "${B_OUT}" | grep -qE '^::[0-9a-f]{32}::$'; then die "a closing token line"; fi
}
run_case 4.3.7-on-run-fails case_4_3_7

case_4_3_8() {
  local off_gho
  block_run new INPUTS_ENABLE_SBOM=true INPUTS_SOURCE_CODE_SBOM_TYPE=npm INPUTS_ENABLE_PUBLIC_COSIGN_SIGSTORE=true
  off_gho="${B_GHO}"
  block_run new INPUTS_ENABLE_SBOM=true INPUTS_SOURCE_CODE_SBOM_TYPE=npm INPUTS_ENABLE_PUBLIC_COSIGN_SIGSTORE=true INPUTS_CBOM=true COSIGN_FAIL_CBOM=1
  [[ ${B_STATUS} -eq 0 && "${B_GHO}" == "${off_gho}" ]] || die "outputs or status differ"
  [[ "$(printf '%s\n' "${B_OUT}" | grep -c '^::error title=CBOM not attached::SIGN_FAILED: signing the CBOM failed; the release is recorded without a CRYPTOGRAPHY entry\.$')" -eq 1 ]] || die "SIGN_FAILED line"
  [[ ! -e "${B_REPO}/cbom.cdx.bom.json" ]] || die "cbom file left"
  gho_value scearts | jq -e '[.[0].artifacts[].filePath] == ["./fs-bom-cosign.sig", "./fs-bom-cosign.cert"]' >/dev/null || die "SBOM signature lost"
}
run_case 4.3.8-on-signing-fails case_4_3_8

case_4_3_9() {
  local t1 t2
  block_run new INPUTS_ENABLE_SBOM=false INPUTS_CBOM=true INPUTS_SOURCE_CODE_SBOM_TYPE=custom INPUTS_CBOM_TYPE=java \
    INPUTS_ENABLE_SECURESBOM=true ACTIONS_ID_TOKEN_REQUEST_TOKEN=oidc ACTIONS_ID_TOKEN_REQUEST_URL=https://oidc.invalid
  [[ ${B_STATUS} -eq 0 ]] || die "status ${B_STATUS}: ${B_OUT}"
  grep -qx 'CBOM_TYPE=set:java' "${B_CRLOG}" && grep -qx 'CBOM_SBOM_TYPE=set:custom' "${B_CRLOG}" \
    && grep -qx 'CBOM_VERSION=set:1.0.0-full' "${B_CRLOG}" && grep -qx 'CBOM_OUT=set:./cbom.cdx.bom.json' "${B_CRLOG}" || die "CBOM_* values"
  grep -qx 'ACTIONS_ID_TOKEN_REQUEST_TOKEN=unset' "${B_CRLOG}" && grep -qx 'ACTIONS_ID_TOKEN_REQUEST_URL=unset' "${B_CRLOG}" \
    && grep -qx 'INPUTS_SECURESBOM_API_KEY=unset' "${B_CRLOG}" || die "a credential reached cbom-run.sh"
  t1="$(sed -n 's/^CBOM_STOP_TOKEN=set://p' "${B_CRLOG}")"
  [[ "${t1}" =~ ^[0-9a-f]{32}$ ]] || die "token"
  printf '%s\n' "${B_CURL}" | grep -q 'curl header=X-API-Key:nonempty' || die "sign_sbom lost the API key"
  printf '%s' "$(gho_value scearts)" | jq -e '.[0].inventoryTypes == ["CRYPTOGRAPHY"] and (.[0].artifacts | length) == 2' >/dev/null || die "SecureSBOM artifacts"
  block_run new INPUTS_ENABLE_SBOM=false INPUTS_CBOM=true
  t2="$(sed -n 's/^CBOM_STOP_TOKEN=set://p' "${B_CRLOG}")"
  [[ "${t2}" =~ ^[0-9a-f]{32}$ && "${t1}" != "${t2}" ]] || die "token does not differ between runs"
}
run_case 4.3.9-run-environment case_4_3_9

case_4_3_10() {
  python3 - "${ACTION_YAML}" "${T}/base-action.yaml" <<'PY' || die "structure"
import sys, yaml
new = yaml.safe_load(open(sys.argv[1], encoding='utf-8'))
base = yaml.safe_load(open(sys.argv[2], encoding='utf-8'))
i = new['inputs']
assert i['cbom'].get('default') == 'false' and i['cbom'].get('required') is False, 'cbom input'
assert i['cbom_type'].get('default') == '' and i['cbom_type'].get('required') is False, 'cbom_type input'
step = [s for s in new['runs']['steps'] if s.get('id') == 'generate-artifacts'][0]
env = step['env']
assert env.get('INPUTS_CBOM') == '${{ inputs.cbom }}', 'INPUTS_CBOM'
assert env.get('INPUTS_CBOM_TYPE') == '${{ inputs.cbom_type }}', 'INPUTS_CBOM_TYPE'
assert env.get('CBOM_ACTION_DIR') == '${{ github.action_path }}', 'CBOM_ACTION_DIR'
ni = [s for s in new['runs']['steps'] if s.get('id') == 'install-cdxgen'][0]
bi = [s for s in base['runs']['steps'] if s.get('id') == 'install-cdxgen'][0]
assert ni['if'] == bi['if'] and ni['run'] == bi['run'], 'install-cdxgen step changed'
PY
}
git -C "${ROOT}" show "${BASE_COMMIT}:sbom-sign-scan/action.yaml" > "${T}/base-action.yaml"
run_case 4.3.10-structure case_4_3_10

# assert_internal <n> [no-token]: cases 11 to 15.
assert_internal() {
  local n="$1" off_gho="$2" mode="${3:-}"
  [[ ${B_STATUS} -eq 0 ]] || die "status ${B_STATUS}"
  [[ "${B_GHO}" == "${off_gho}" ]] || die "outputs differ from the off run"
  [[ ! -e "${B_REPO}/cbom.cdx.bom.json" ]] || die "cbom file left"
  local want="::error title=CBOM not attached::INTERNAL: the crypto step ended with status ${n}. The release is recorded without a CRYPTOGRAPHY entry."
  local tok after
  tok="$(sed -n 's/^CBOM_STOP_TOKEN=set://p' "${B_CRLOG}")"
  if [[ "${mode}" == no-token ]]; then
    after="${B_OUT}"
    if printf '%s\n' "${B_OUT}" | grep -qE '^::[0-9a-f]*::$'; then die "a token line or ::::"; fi
  else
    [[ "${tok}" =~ ^[0-9a-f]{32}$ ]] || die "no token seen by the stub"
    local close_line
    close_line="$(printf '%s\n' "${B_OUT}" | grep -nx -- "::${tok}::" | tail -n 1 | cut -d: -f1)"
    [[ -n "${close_line}" ]] || die "no closing token line"
    after="$(printf '%s\n' "${B_OUT}" | tail -n "+$((close_line + 1))")"
    [[ "$(printf '%s\n' "${after}" | head -n 1)" == "${want}" ]] || die "the line after the closing token is not the annotation"
  fi
  [[ "$(printf '%s\n' "${after}" | grep '^::error')" == "${want}" ]] || die "error lines: $(printf '%s\n' "${after}" | grep '^::error')"
}

case_4_3_11_15() {
  local off_gho tok
  block_run new INPUTS_ENABLE_SBOM=true INPUTS_SOURCE_CODE_SBOM_TYPE=npm
  off_gho="${B_GHO}"
  block_run new INPUTS_ENABLE_SBOM=true INPUTS_SOURCE_CODE_SBOM_TYPE=npm INPUTS_CBOM=true CBOMRUN_MODE=exit127
  assert_internal 127 "${off_gho}" || exit 1
  block_run new INPUTS_ENABLE_SBOM=true INPUTS_SOURCE_CODE_SBOM_TYPE=npm INPUTS_CBOM=true CBOMRUN_MODE=write3
  assert_internal 3 "${off_gho}" || exit 1
  block_run new INPUTS_ENABLE_SBOM=true INPUTS_SOURCE_CODE_SBOM_TYPE=npm INPUTS_CBOM=true CBOMRUN_MODE=kill
  assert_internal 137 "${off_gho}" || exit 1
  tok="$(sed -n 's/^CBOM_STOP_TOKEN=set://p' "${B_CRLOG}")"
  printf '%s\n' "${B_OUT}" | awk -v t="${tok}" '
    $0 == "::stop-commands::" t { if (s == 0) s = 1; next }
    $0 == "::error::from-the-region" { if (s == 1) s = 2; next }
    $0 == "::" t "::" { if (s == 2) s = 3; next }
    /^::error title=CBOM not attached::INTERNAL/ { if (s == 3) s = 4 }
    END { exit (s == 4 ? 0 : 1) }' || die "kill: order of region, closing token and annotation"
  if printf '%s\n' "${B_OUT}" | grep -i 'killed' | grep -qF -- "${tok}"; then die "the Killed line holds the token"; fi
  block_run new INPUTS_ENABLE_SBOM=true INPUTS_SOURCE_CODE_SBOM_TYPE=npm INPUTS_CBOM=true CBOM_ACTION_DIR="${T}/action-empty"
  [[ ${B_STATUS} -eq 0 && "${B_GHO}" == "${off_gho}" ]] || die "missing path: outputs"
  [[ "$(printf '%s\n' "${B_OUT}" | grep '^::error')" == "::error title=CBOM not attached::INTERNAL: the crypto step ended with status 127. The release is recorded without a CRYPTOGRAPHY entry." ]] || die "missing path: annotation"
  printf '%s\n' "${B_OUT}" | grep -B1 '^::error' | head -n 1 | grep -qE '^::[0-9a-f]{32}::$' || die "missing path: no closing token before the annotation"
  block_run new INPUTS_ENABLE_SBOM=true INPUTS_SOURCE_CODE_SBOM_TYPE=npm INPUTS_CBOM=true CBOM_ACTION_DIR=
  [[ ${B_STATUS} -eq 0 && "${B_GHO}" == "${off_gho}" ]] || die "empty CBOM_ACTION_DIR: outputs"
  [[ "$(printf '%s\n' "${B_OUT}" | grep '^::error')" == "::error title=CBOM not attached::INTERNAL: the crypto step ended with status 127. The release is recorded without a CRYPTOGRAPHY entry." ]] || die "empty CBOM_ACTION_DIR: annotation"
  local od
  for od in od-fail od-short; do
    block_run new INPUTS_ENABLE_SBOM=true INPUTS_SOURCE_CODE_SBOM_TYPE=npm INPUTS_CBOM=true PATH="${STUBS}/${od}:${STUBS}/cdxgen-right:${STUBS}/common:${SYSBIN}"
    assert_internal 2 "${off_gho}" no-token || exit 1
    [[ ! -s "${B_CRLOG}" ]] || die "${od}: cbom-run.sh was called"
  done
}
run_case 4.3.11-15-internal-status-annotated-by-block case_4_3_11_15

echo "# ${passes} passed, ${failures} failed"
[[ ${failures} -eq 0 ]]
