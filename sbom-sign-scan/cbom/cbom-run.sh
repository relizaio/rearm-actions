#!/usr/bin/env bash
# sbom-sign-scan crypto run (input cbom): scans the repository path for cryptography with the pinned
# cdxgen, checks the result, cuts it to the cryptographic assets, pre-checks it for secret material and
# writes it to CBOM_OUT.
# Environment: CBOM_TYPE (java, js or go), CBOM_SBOM_TYPE (source_code_sbom_type), CBOM_VERSION,
# CBOM_OUT, CBOM_STOP_TOKEN (32 hex characters), RUNNER_TEMP. Working directory: the repository path.
# Exit 0: CBOM_OUT holds the final file and a notice was printed. Exit 1: CBOM_OUT does not exist and
# exactly one error annotation was printed. No other status.
set -euo pipefail

CBOM_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd -P)"

# Reasons (the first word of every error annotation).
readonly R_BAD_TYPE=BAD_TYPE
readonly R_TOOL_MISSING=TOOL_MISSING
readonly R_GO_ARCH_UNSUPPORTED=GO_ARCH_UNSUPPORTED
readonly R_PLUGINS_DOWNLOAD_FAILED=PLUGINS_DOWNLOAD_FAILED
readonly R_PLUGINS_CHECKSUM_MISMATCH=PLUGINS_CHECKSUM_MISMATCH
readonly R_CDXGEN_UNAVAILABLE=CDXGEN_UNAVAILABLE
readonly R_DOCKERFILE_MISSING=DOCKERFILE_MISSING
readonly R_DOCKER_BUILD_FAILED=DOCKER_BUILD_FAILED
readonly R_DOCKER_OUTPUT_MISSING=DOCKER_OUTPUT_MISSING
readonly R_ENGINE_FAILED=ENGINE_FAILED
readonly R_SCAN_FAILED=SCAN_FAILED
readonly R_SECRET_MATERIAL=SECRET_MATERIAL
readonly R_INTERNAL=INTERNAL

# Checks (the part after the slash for ENGINE_FAILED and SCAN_FAILED). The others come from checks.jq.
readonly C_EXIT_STATUS=EXIT_STATUS
readonly C_TIMEOUT=TIMEOUT
readonly C_NO_OUTPUT=NO_OUTPUT
readonly C_NOT_JSON=NOT_JSON
readonly C_OK=OK

# Run modes.
readonly MODE_HOST=HOST
readonly MODE_DOCKERFILE=DOCKERFILE

readonly SENTENCE_END='The release is recorded without a CRYPTOGRAPHY entry.'

# Step 1: the stop-commands token, out of the environment of everything started below.
stop_token="${CBOM_STOP_TOKEN:-}"
unset CBOM_STOP_TOKEN
cbom_out="${CBOM_OUT:-}"
annotated=false
region_open=false
reached_end=false
work=''
docker_name=''

close_region() {
  if [[ "${region_open}" == true ]]; then
    echo "::${stop_token}::"
    region_open=false
  fi
}

docker_cleanup() {
  if [[ -n "${docker_name}" ]]; then
    docker rm "${docker_name}" >/dev/null 2>&1 || true
    docker rmi "${docker_name}" >/dev/null 2>&1 || true
    docker_name=''
  fi
}

# fail <REASON[/CHECK]> <sentence>: prints the one error annotation and ends the run with 1.
fail() {
  close_region
  echo "::error title=CBOM not attached::$1: $2 ${SENTENCE_END}"
  annotated=true
  exit 1
}

on_exit() {
  local status=$?
  set +e
  close_region
  docker_cleanup
  if [[ "${reached_end}" != true && -n "${cbom_out}" ]]; then rm -f -- "${cbom_out}" 2>/dev/null; fi
  if [[ -n "${work}" ]]; then rm -rf -- "${work}" 2>/dev/null; fi
  if [[ ${status} -ne 0 ]]; then
    if [[ "${annotated}" != true ]]; then
      echo "::error title=CBOM not attached::${R_INTERNAL}: the crypto step failed unexpectedly. ${SENTENCE_END}"
    fi
    exit 1
  fi
  exit 0
}
trap on_exit EXIT
trap 'exit 1' TERM INT HUP

if [[ ! "${stop_token}" =~ ^[0-9a-f]{32}$ ]]; then
  fail "${R_INTERNAL}" 'the crypto step failed unexpectedly.'
fi
if [[ -z "${cbom_out}" ]]; then
  fail "${R_INTERNAL}" 'the crypto step failed unexpectedly.'
fi

work="$(mktemp -d "${RUNNER_TEMP:-/tmp}/cbom.XXXXXXXX")"

# shellcheck source=context/cbom-config.sh
source "${CBOM_DIR}/context/cbom-config.sh"

# Step 2: the type.
cbom_type="${CBOM_TYPE:-}"
case "${cbom_type}" in
  java|js|go) ;;
  *) fail "${R_BAD_TYPE}" 'cbom_type must be java, js or go.' ;;
esac

# Step 4 (needed by step 3): the run mode.
if [[ "${cbom_type}" == 'java' && "${CBOM_SBOM_TYPE:-}" == 'custom' ]]; then
  mode="${MODE_DOCKERFILE}"
else
  mode="${MODE_HOST}"
fi

# Step 3: the tools.
tools=(jq curl sha256sum tar timeout)
if [[ "${mode}" == "${MODE_DOCKERFILE}" ]]; then tools+=(docker); fi
if [[ "${cbom_type}" == 'go' ]]; then tools+=(go); fi
for tool in "${tools[@]}"; do
  if ! command -v "${tool}" >/dev/null 2>&1; then
    fail "${R_TOOL_MISSING}" "a tool the crypto scan needs is not on the runner: ${tool}."
  fi
done
jq_version="$(jq --version 2>/dev/null)" || jq_version=''
if [[ "${jq_version}" =~ ^jq-([0-9]+)\.([0-9]+) ]]; then
  jq_major="${BASH_REMATCH[1]}"
  jq_minor="${BASH_REMATCH[2]}"
  if (( jq_major < 1 || (jq_major == 1 && jq_minor < 6) )); then
    fail "${R_TOOL_MISSING}" 'a tool the crypto scan needs is not on the runner: jq.'
  fi
else
  fail "${R_TOOL_MISSING}" 'a tool the crypto scan needs is not on the runner: jq.'
fi

# Step 5: the plugins package (Go only).
plugins_env=()
if [[ "${cbom_type}" == 'go' ]]; then
  if [[ "$(uname -m)" != 'x86_64' ]]; then
    fail "${R_GO_ARCH_UNSUPPORTED}" 'the Go crypto scan runs on amd64 runners only.'
  fi
  if ! curl -fsSL -o "${work}/plugins.tgz" "${CBOM_PLUGINS_URL_AMD64}"; then
    fail "${R_PLUGINS_DOWNLOAD_FAILED}" 'the cdxgen plugins package could not be downloaded or is incomplete.'
  fi
  if ! (cd "${work}" && echo "${CBOM_PLUGINS_SHA256_AMD64}  plugins.tgz" | sha256sum -c --quiet - >/dev/null 2>&1); then
    fail "${R_PLUGINS_CHECKSUM_MISMATCH}" 'the cdxgen plugins package does not have the pinned sha256.'
  fi
  if ! tar -xzf "${work}/plugins.tgz" --no-same-owner -C "${work}" 2>/dev/null \
      || [[ ! -f "${work}/package/plugins/golem/golem-linux-amd64" ]]; then
    fail "${R_PLUGINS_DOWNLOAD_FAILED}" 'the cdxgen plugins package could not be downloaded or is incomplete.'
  fi
  plugins_env=(CDXGEN_PLUGINS_DIR="${work}/package/plugins")
fi

# Step 6: the binary (mode HOST): a private copy of the cdxgen on PATH when it has the pinned sha256,
# else a fresh pinned download. The copy is what is checked and what is run.
scan_env=()
if [[ "${mode}" == "${MODE_HOST}" ]]; then
  case "$(uname -m)" in
    x86_64) pinned_sha256="${CBOM_CDXGEN_SHA256_AMD64}" ;;
    aarch64|arm64) pinned_sha256="${CBOM_CDXGEN_SHA256_ARM64}" ;;
    *) fail "${R_CDXGEN_UNAVAILABLE}" 'cdxgen could not be installed.' ;;
  esac
  mkdir -m 700 "${work}/bin"
  found="$(type -P cdxgen 2>/dev/null)" || found=''
  if [[ -n "${found}" ]]; then
    if cp -- "${found}" "${work}/bin/cdxgen" 2>/dev/null && chmod 0755 "${work}/bin/cdxgen"; then
      copy_sha256="$(sha256sum "${work}/bin/cdxgen" | cut -d ' ' -f 1)" || copy_sha256=''
      if [[ "${copy_sha256}" != "${pinned_sha256}" ]]; then rm -f -- "${work}/bin/cdxgen"; fi
    else
      rm -f -- "${work}/bin/cdxgen"
    fi
  fi
  if [[ ! -f "${work}/bin/cdxgen" ]]; then
    if ! bash "${CBOM_DIR}/context/install-cdxgen.sh" "${work}/bin"; then
      fail "${R_CDXGEN_UNAVAILABLE}" 'cdxgen could not be installed.'
    fi
  fi
  mkdir -m 700 "${work}/scratch"
  scan_env=(CBOM_CDXGEN="${work}/bin/cdxgen" CBOM_SCRATCH="${work}/scratch")
fi

engine_location() {
  case "${cbom_type}" in
    java) echo "${CBOM_ENGINE_LOCATION_JAVA}" ;;
    js) echo "${CBOM_ENGINE_LOCATION_JS}" ;;
    go) echo "${CBOM_ENGINE_LOCATION_GO}" ;;
  esac
}

# check_file <ENGINE|SCAN> <file> [scan status]: prints OK or the first failing check.
check_file() {
  local role="$1" file="$2" status="${3:-0}" result
  if [[ ${status} -eq 124 || ${status} -eq 137 ]]; then echo "${C_TIMEOUT}"; return; fi
  if [[ ${status} -ne 0 ]]; then echo "${C_EXIT_STATUS}"; return; fi
  if [[ ! -s "${file}" ]]; then echo "${C_NO_OUTPUT}"; return; fi
  result="$(jq -n -r -f "${CBOM_DIR}/checks.jq" --arg type "${cbom_type}" --arg role "${role}" \
    --arg cdxgen "${CBOM_CDXGEN_VERSION}" --arg golem "${CBOM_PLUGINS_VERSION}" \
    --arg name "${CBOM_ENGINE_ASSET_NAME}" --arg location "$(engine_location)" "${file}" 2>/dev/null)" \
    || result="${C_NOT_JSON}"
  if [[ ! "${result}" =~ ^[A-Z_]+$ ]]; then result="${C_NOT_JSON}"; fi
  echo "${result}"
}

engine_sentence='the scan of the bundled sample did not give the known result, so the scanner cannot be trusted on this runner.'
scan_sentence='the crypto scan of the project failed.'

# Step 7: everything cdxgen and docker print goes inside a stop-commands region.
echo "::stop-commands::${stop_token}"
region_open=true

if [[ "${mode}" == "${MODE_HOST}" ]]; then
  # Step 8: engine scan of the bundled sample, its checks, then the project scan.
  cp -R -- "${CBOM_DIR}/context/sample/${cbom_type}" "${work}/sample"
  engine_status=0
  env "${scan_env[@]}" "${plugins_env[@]}" timeout --signal=TERM --kill-after=30 "${CBOM_ENGINE_TIMEOUT_SECONDS}" \
    bash "${CBOM_DIR}/context/cbom-scan.sh" "${cbom_type}" "${work}/sample" "${work}/engine.json" || engine_status=$?
  check="$(check_file ENGINE "${work}/engine.json" "${engine_status}")"
  if [[ "${check}" != "${C_OK}" ]]; then fail "${R_ENGINE_FAILED}/${check}" "${engine_sentence}"; fi
  scan_status=0
  env "${scan_env[@]}" "${plugins_env[@]}" timeout --signal=TERM --kill-after=30 "${CBOM_SCAN_TIMEOUT_SECONDS}" \
    bash "${CBOM_DIR}/context/cbom-scan.sh" "${cbom_type}" . "${work}/raw.json" || scan_status=$?
  check="$(check_file SCAN "${work}/raw.json" "${scan_status}")"
  if [[ "${check}" != "${C_OK}" ]]; then fail "${R_SCAN_FAILED}/${check}" "${scan_sentence}"; fi
else
  # Step 9: the caller's Dockerfile.cbom, with the action's context as the named context cbom-sample.
  if [[ ! -f ./Dockerfile.cbom ]]; then
    fail "${R_DOCKERFILE_MISSING}" 'Dockerfile.cbom was not found in the repository path.'
  fi
  image_tag="$(od -An -N8 -tx1 /dev/urandom | tr -d ' \n')"
  if [[ ! "${image_tag}" =~ ^[0-9a-f]{16}$ ]]; then fail "${R_INTERNAL}" 'the crypto step failed unexpectedly.'; fi
  docker_name="cbom-scan-${image_tag}"
  build_status=0
  timeout --signal=TERM --kill-after=30 "${CBOM_DOCKER_TIMEOUT_SECONDS}" \
    docker buildx build --load --build-context cbom-sample="${CBOM_DIR}/context" \
    --build-arg VERSION="${CBOM_VERSION:-}" -f Dockerfile.cbom -t "${docker_name}" . || build_status=$?
  if [[ ${build_status} -ne 0 ]]; then
    fail "${R_DOCKER_BUILD_FAILED}" 'the build of Dockerfile.cbom failed or timed out.'
  fi
  if ! docker create --name "${docker_name}" "${docker_name}" /cbom-none >/dev/null \
      || ! docker cp "${docker_name}:/cbom/engine-check.json" "${work}/engine.json" \
      || ! docker cp "${docker_name}:/cbom/cbom.json" "${work}/raw.json"; then
    fail "${R_DOCKER_OUTPUT_MISSING}" 'the image built from Dockerfile.cbom lacks /cbom/engine-check.json or /cbom/cbom.json.'
  fi
  docker_cleanup
  # Step 10, mode DOCKERFILE: both files exist now.
  check="$(check_file ENGINE "${work}/engine.json")"
  if [[ "${check}" != "${C_OK}" ]]; then fail "${R_ENGINE_FAILED}/${check}" "${engine_sentence}"; fi
  check="$(check_file SCAN "${work}/raw.json")"
  if [[ "${check}" != "${C_OK}" ]]; then fail "${R_SCAN_FAILED}/${check}" "${scan_sentence}"; fi
fi
close_region

# Step 11: Go filter, the cut, the secret pre-check.
cut_input="${work}/raw.json"
go_line=''
if [[ "${cbom_type}" == 'go' ]]; then
  go_counts="$(jq -r -f "${CBOM_DIR}/go-filter.jq" --arg count 1 "${work}/raw.json")" \
    || fail "${R_INTERNAL}" 'the crypto step failed unexpectedly.'
  if [[ ! "${go_counts}" =~ ^([0-9]+)\ ([0-9]+)$ ]]; then fail "${R_INTERNAL}" 'the crypto step failed unexpectedly.'; fi
  go_line="CBOM: Go filter dropped ${BASH_REMATCH[1]} of ${BASH_REMATCH[2]} related-crypto-material components"
  jq -f "${CBOM_DIR}/go-filter.jq" "${work}/raw.json" > "${work}/filtered.json" \
    || fail "${R_INTERNAL}" 'the crypto step failed unexpectedly.'
  cut_input="${work}/filtered.json"
fi
jq -f "${CBOM_DIR}/crypto-only.jq" "${cut_input}" > "${work}/final.json" \
  || fail "${R_INTERNAL}" 'the crypto step failed unexpectedly.'
secret_result="$(jq -r -f "${CBOM_DIR}/secret-check.jq" --arg format annotation "${work}/final.json")" \
  || fail "${R_INTERNAL}" 'the crypto step failed unexpectedly.'
if [[ ! "${secret_result}" =~ ^([0-9]+)$'\t'(.*)$ ]]; then fail "${R_INTERNAL}" 'the crypto step failed unexpectedly.'; fi
secret_count="${BASH_REMATCH[1]}"
secret_list="${BASH_REMATCH[2]}"
if [[ "${secret_count}" -gt 0 ]]; then
  fail "${R_SECRET_MATERIAL}" "the scan output holds secret key material: ${secret_count} finding(s): ${secret_list}."
fi
asset_count="$(jq '.components | length' "${work}/final.json")" || fail "${R_INTERNAL}" 'the crypto step failed unexpectedly.'

# Step 12: the final file.
mv -f -- "${work}/final.json" "${cbom_out}"
reached_end=true
if [[ -n "${go_line}" ]]; then echo "${go_line}"; fi
if [[ "${asset_count}" -eq 0 ]]; then
  echo "::notice title=CBOM::attached: scanned, none found (cbom_type ${cbom_type}, ${mode})"
else
  echo "::notice title=CBOM::attached: ${asset_count} cryptographic assets (cbom_type ${cbom_type}, ${mode})"
fi
exit 0
