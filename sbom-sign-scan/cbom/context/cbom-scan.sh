#!/usr/bin/env bash
# The one cdxgen crypto command of the sbom-sign-scan crypto run.
# Usage: cbom-scan.sh <java|js|go> <source dir> <output file>
# Environment: CBOM_CDXGEN (absolute path of the cdxgen binary, must have the pinned sha256),
# CBOM_SCRATCH (absolute path of a directory owned by the user, not writable by group or others),
# CBOM_VERSION (optional, passed as --project-version), CDXGEN_PLUGINS_DIR (required for go).
# Exits 2 without starting anything when a check fails; otherwise exits with cdxgen's status.
# Prints nothing of its own.
set -euo pipefail

cbom_scan_dir="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd -P)"
# shellcheck source=cbom-config.sh
source "${cbom_scan_dir}/cbom-config.sh"

if [[ $# -ne 3 ]]; then exit 2; fi
scan_type="$1"
source_dir="$2"
output_file="$3"

case "${scan_type}" in
  java|js|go) ;;
  *) exit 2 ;;
esac

if [[ "${scan_type}" == 'go' && -z "${CDXGEN_PLUGINS_DIR:-}" ]]; then exit 2; fi

# The binary: an absolute path of a regular file with the pinned sha256 of this architecture.
cdxgen_bin="${CBOM_CDXGEN:-}"
if [[ "${cdxgen_bin}" != /* || ! -f "${cdxgen_bin}" ]]; then exit 2; fi
case "$(uname -m)" in
  x86_64) pinned_sha256="${CBOM_CDXGEN_SHA256_AMD64}" ;;
  aarch64|arm64) pinned_sha256="${CBOM_CDXGEN_SHA256_ARM64}" ;;
  *) exit 2 ;;
esac
actual_sha256="$(sha256sum "${cdxgen_bin}" 2>/dev/null | cut -d ' ' -f 1)" || exit 2
if [[ "${actual_sha256}" != "${pinned_sha256}" ]]; then exit 2; fi

# The scratch directory: absolute, existing, owned by the user, no write bit for group or others.
scratch="${CBOM_SCRATCH:-}"
if [[ "${scratch}" != /* || ! -d "${scratch}" || ! -O "${scratch}" ]]; then exit 2; fi
scratch_mode="$(stat -c %a "${scratch}" 2>/dev/null)" || exit 2
if [[ ! "${scratch_mode}" =~ ^[0-7]{3,4}$ ]]; then exit 2; fi
group_digit="${scratch_mode: -2:1}"
other_digit="${scratch_mode: -1:1}"
if (( (group_digit & 2) != 0 || (other_digit & 2) != 0 )); then exit 2; fi

if [[ "${output_file}" != /* ]]; then output_file="${PWD}/${output_file}"; fi

caxa_dir="$(mktemp -d "${scratch}/caxa.XXXXXXXX" 2>/dev/null)" || exit 2
cleanup() {
  local status=$?
  rm -rf "${caxa_dir}" 2>/dev/null || true
  exit "${status}"
}
trap cleanup EXIT

cd "${source_dir}" || exit 2

args=(. -t "${scan_type}")
if [[ "${scan_type}" == 'js' ]]; then args+=(--no-install-deps); fi
args+=(--include-crypto --evidence --deep --spec-version 1.6 --no-include-formulation)
for pattern in "${CBOM_EXCLUDES[@]}" "${CBOM_OUTPUT_EXCLUDES[@]}"; do
  args+=(--exclude "${pattern}")
done
if [[ -n "${CBOM_VERSION:-}" ]]; then args+=(--project-version "${CBOM_VERSION}"); fi
args+=(-o "${output_file}")

unset_args=(-u ACTIONS_ID_TOKEN_REQUEST_TOKEN -u ACTIONS_ID_TOKEN_REQUEST_URL -u CAXA_PREFETCH_APP -u NODE_COMPILE_CACHE)
if [[ "${scan_type}" == 'java' ]]; then unset_args+=(-u GITHUB_ACTIONS); fi
if [[ "${scan_type}" != 'go' ]]; then unset_args+=(-u CDXGEN_PLUGINS_DIR); fi

status=0
env "${unset_args[@]}" FETCH_LICENSE=false CAXA_TEMP_DIR="${caxa_dir}" CAXA_PREFETCH=0 \
  "${cdxgen_bin}" "${args[@]}" || status=$?
exit "${status}"
