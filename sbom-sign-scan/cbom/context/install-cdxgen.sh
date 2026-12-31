#!/usr/bin/env bash
# Downloads the pinned cdxgen binary of this architecture and installs it as <target dir>/cdxgen
# (mode 0755). A checksum mismatch exits 1 and leaves nothing in the target directory. No sudo.
# Usage: install-cdxgen.sh <target dir>
set -euo pipefail

install_dir_self="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd -P)"
# shellcheck source=cbom-config.sh
source "${install_dir_self}/cbom-config.sh"

if [[ $# -ne 1 ]]; then echo "usage: install-cdxgen.sh <target dir>" >&2; exit 1; fi
target_dir="$1"

case "$(uname -m)" in
  x86_64) arch=amd64; pinned_sha256="${CBOM_CDXGEN_SHA256_AMD64}" ;;
  aarch64|arm64) arch=arm64; pinned_sha256="${CBOM_CDXGEN_SHA256_ARM64}" ;;
  *) echo "install-cdxgen: unsupported architecture" >&2; exit 1 ;;
esac

download_dir="$(mktemp -d)"
trap 'rm -rf "${download_dir}"' EXIT

curl -fsSL -o "${download_dir}/cdxgen" "${CBOM_CDXGEN_URL_BASE}/v${CBOM_CDXGEN_VERSION}/cdxgen-linux-${arch}"
(cd "${download_dir}" && echo "${pinned_sha256}  cdxgen" | sha256sum -c --quiet - >/dev/null)
mkdir -p "${target_dir}"
install -m 0755 "${download_dir}/cdxgen" "${target_dir}/cdxgen"
