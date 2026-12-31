# shellcheck shell=bash
# Pins, limits and excludes of the sbom-sign-scan crypto run (input cbom). Sourced by cbom-scan.sh,
# install-cdxgen.sh and cbom-run.sh; assignments only. No environment variable overrides these values.

# cdxgen binary: the same version and sha256 values as the install-cdxgen step of action.yaml.
CBOM_CDXGEN_VERSION=13.12.0
CBOM_CDXGEN_SHA256_AMD64=af5abded6da28661684cb91acc7a726a0aa61573e8fb2b6d18f0bb9a5727a44e
CBOM_CDXGEN_SHA256_ARM64=172909f93e6b721be78e3d2534f14d9900f455aa4dae491ff27ab8fca3f79527
CBOM_CDXGEN_URL_BASE=https://github.com/CycloneDX/cdxgen/releases/download

# cdxgen plugins package (golem, used by the Go scan). amd64 only.
CBOM_PLUGINS_VERSION=4.7.2
CBOM_PLUGINS_SHA256_AMD64=893b810d21ba63e78aa8b86a5d19d030569f52d424ce6cebd221991a03d225a5
CBOM_PLUGINS_URL_AMD64=https://registry.npmjs.org/@cdxgen/cdxgen-plugins-bin-linux-amd64/-/cdxgen-plugins-bin-linux-amd64-4.7.2.tgz

# Source paths left out of the crypto scan.
CBOM_EXCLUDES=('ci/**' 'src/test/**' 'test/**' '**/testdata/**' '**/*_test.go')

# Files action.yaml writes directly into the repository path (signatures, certificates, public keys,
# BOM files, the image tar, CodeQL results, the commit signature pair, this run's own output). No **/
# part on purpose: a project file of the same name in a subdirectory is scanned.
CBOM_OUTPUT_EXCLUDES=('*-cosign.sig' '*-cosign.cert' '*-cosign.sigpl' '*-securesbom-*' 'fs.cdx.bom.json'
  'docker.cdx.bom*.json' 'cbom.cdx.bom.json' 'docker-*.tar' 'codeql-results/**' 'commit-signature.bin'
  'commit-signed-payload.bin')

# Time limits in seconds.
CBOM_ENGINE_TIMEOUT_SECONDS=600
CBOM_SCAN_TIMEOUT_SECONDS=2700
CBOM_DOCKER_TIMEOUT_SECONDS=3300

# What the scan of the bundled sample must find.
CBOM_ENGINE_ASSET_NAME=SHA-256
CBOM_ENGINE_LOCATION_JAVA=src/main/java/sample/EngineCheck.java
CBOM_ENGINE_LOCATION_JS=src/engineCheck.ts
CBOM_ENGINE_LOCATION_GO=main.go
