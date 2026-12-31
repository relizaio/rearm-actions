# ReARM SBOM Generator Action

GitHub Action that generates SBOMs, performs signing, and runs CodeQL analysis. Outputs artifact JSON for use with the ReARM finalize action.

This action performs SBOM generation and signing, and runs CodeQL analysis. It outputs the generated artifact JSON and PURL for use with the [finalize](../finalize) action.

## Outputs

| Output | Description |
|--------|-------------|
| `scearts` | Source Code Entry artifacts JSON array |
| `odelartsjson` | Output Deliverable artifacts JSON array |
| `purl` | Package URL for the deliverable (only for CONTAINER type) |

## Inputs

### Required

| Input | Description |
|-------|-------------|
| `image_full_name` | Full name of the Docker image with registry prefix |
| `image_digest` | SHA 256 digest of the image artifact |
| `rearm_short_version` | Docker and filesystem safe version from ReARM for this release |
| `rearm_full_version` | Version obtained from ReARM for this release |

### Optional

| Input | Default | Description |
|-------|---------|-------------|
| `deliverable_type` | `CONTAINER` | Type of artifact created by this release [CONTAINER, FILE] |
| `enable_sbom` | `false` | Generates SBOM and stores it along with the artifact |
| `source_code_sbom_type` | `none` | Source code SBOM type: npm, helm, custom, other, none |
| `disable_maven_search` | `false` | Set `SEARCH_MAVEN_ORG=false` for the container SBOM cdxgen run, skipping search.maven.org lookups for jars missing pom metadata (avoids stalls when Maven search is slow or unavailable) |
| `registry_username` | | Username for image registry |
| `registry_password` | | Password for image registry |
| `registry_host` | | Host for image registry (null for DockerHub) |
| `repo_path` | `.` | Repository path relative to workspace root |
| `enable_public_cosign_sigstore` | `false` | Sign deliverables and SBOMs using public sigstore via cosign |
| `enable_codeql` | `false` | Enable CodeQL analysis |
| `codeql_language` | `none` | Language to analyze with CodeQL, use 'custom' for Dockerfile.sarif |
| `enable_securesbom` | `false` | Enable SecureSBOM signing by ShiftLeftCyber |
| `securesbom_signing_mode` | `sbom` | SecureSBOM signing mode: `sbom` for detached SBOM signing, `digest` for local digest signing without uploading the SBOM |
| `securesbom_pub_key_id` | | Public key id for SecureSBOM |
| `securesbom_host` | | SecureSBOM host |
| `securesbom_api_key` | | SecureSBOM API key |
| `cbom` | `false` | Also scan the source for cryptography and attach the result as a separate CRYPTOGRAPHY BOM entry. A failed crypto scan leaves the entry out and never fails the step. See [Crypto scan (CBOM)](#crypto-scan-cbom) |
| `cbom_type` | | Language of the crypto scan: `java`, `js` or `go`. Required when `cbom` is `true`. With `java` and `source_code_sbom_type: custom` the scan follows `Dockerfile.cbom` |

## Usage

```yaml
- name: Generate SBOMs
  id: sbom
  uses: relizaio/rearm-actions/sbom-sign-scan@main
  with:
    image_full_name: ${{ env.IMAGE_FULL_NAME }}
    image_digest: ${{ env.IMAGE_DIGEST }}
    rearm_short_version: ${{ steps.init.outputs.short_version }}
    rearm_full_version: ${{ steps.init.outputs.full_version }}
    enable_sbom: 'true'
    source_code_sbom_type: 'npm'
    registry_username: ${{ secrets.DOCKER_USERNAME }}
    registry_password: ${{ secrets.DOCKER_PASSWORD }}
    enable_public_cosign_sigstore: 'true'
    enable_codeql: 'true'
    codeql_language: 'javascript'

- name: Finalize Release
  uses: relizaio/rearm-actions/finalize@main
  with:
    rearm_api_id: ${{ secrets.REARM_API_ID }}
    rearm_api_key: ${{ secrets.REARM_API_KEY }}
    image_full_name: ${{ env.IMAGE_FULL_NAME }}
    image_digest: ${{ env.IMAGE_DIGEST }}
    rearm_build_start: ${{ steps.init.outputs.build_start }}
    rearm_short_version: ${{ steps.init.outputs.short_version }}
    rearm_full_version: ${{ steps.init.outputs.full_version }}
    rearm_build_lifecycle: 'ASSEMBLED'
    scearts: ${{ steps.sbom.outputs.scearts }}
    odelartsjson: ${{ steps.sbom.outputs.odelartsjson }}
    purl: ${{ steps.sbom.outputs.purl }}
```

## Source Code SBOM Types

- `npm` - Uses cyclonedx-npm for Node.js projects
- `helm` - Uses cdxgen for Helm charts
- `other` - Uses cdxgen with auto-detection
- `custom` - Builds Dockerfile.sbom, expects output in /sbom/sbom.json
- `none` - Skip source code SBOM generation

## CodeQL Languages

Supports standard CodeQL languages (javascript, python, java, etc.) or use `custom` to build Dockerfile.sarif with expected output in /sarif/results.sarif.

## PURL Generation

For `CONTAINER` deliverable type, this action generates a Package URL (PURL) using the `url2purl-cli` tool. The PURL is output for use with the finalize action to set deliverable identifiers.

## SecureSBOM Integration

When `enable_securesbom` is `true`, SBOM signing defaults to SecureSBOM detached signing through the v2 signing API (`/api/v2/sbom/sign`). The SBOM file remains unchanged, the detached SecureSBOM signature is attached as a `SIGNATURE` artifact, and the public key artifact is retrieved from `/api/v1/keys` by `securesbom_pub_key_id`.

Set `securesbom_signing_mode: digest` when the full SBOM cannot or should not be sent to SecureSBOM. In digest mode, the action computes a base64-encoded raw SHA-256 digest locally, sends only that digest to `/api/v1/digest/sign`, leaves the SBOM file unchanged, and attaches the returned detached signature as a `SIGNATURE` artifact alongside the SecureSBOM public key. Digest signature artifacts include `io.reliza.securesbom.hash_algorithm=sha256` and, when returned by the API, `io.reliza.securesbom.signature_algorithm`.

```yaml
- name: Generate SBOMs with SecureSBOM digest signing
  uses: relizaio/rearm-actions/sbom-sign-scan@main
  with:
    image_full_name: ${{ env.IMAGE_FULL_NAME }}
    image_digest: ${{ env.IMAGE_DIGEST }}
    rearm_short_version: ${{ steps.init.outputs.short_version }}
    rearm_full_version: ${{ steps.init.outputs.full_version }}
    enable_sbom: 'true'
    enable_securesbom: 'true'
    securesbom_signing_mode: digest
    securesbom_pub_key_id: ${{ secrets.SECURE_SBOM_KEY_ID }}
    securesbom_host: ${{ vars.SECURE_SBOM_HOST }}
    securesbom_api_key: ${{ secrets.SECURE_SBOM_API_KEY }}
```

Digest signatures verify the exact SBOM file bytes used to compute the digest. Any downstream formatting, canonicalization, or regeneration of the SBOM after signing will change the digest and invalidate the detached signature.

Security note: SecureSBOM API calls fail the action on non-2xx responses, parse JSON responses with `jq` before writing artifacts, require a detached signature value in the signing response, and require the returned key `id` to match `securesbom_pub_key_id` before exporting `public_key`. Digest mode reduces SBOM disclosure to SecureSBOM, but the API still receives the key id and digest, and the API key must continue to be stored as a secret.

## Crypto scan (CBOM)

With `cbom: 'true'` the action runs a second cdxgen scan of the repository path, after the SBOM calls, and attaches
its result as one more `scearts` entry:

```json
{"bomFormat": "CYCLONEDX","type": "BOM","inventoryTypes": ["CRYPTOGRAPHY"],"filePath": "./cbom.cdx.bom.json"}
```

The entry is signed like the source SBOM (cosign, SecureSBOM). The SBOM entry is not changed. The scripts are in
[`cbom/`](cbom); pins, limits and excludes are in [`cbom/context/cbom-config.sh`](cbom/context/cbom-config.sh).

**What runs.** cdxgen 13.12.0 with `-t <cbom_type> --include-crypto --evidence --deep --spec-version 1.6
--no-include-formulation` (`js` adds `--no-install-deps`), `FETCH_LICENSE=false`, and `--project-version` set to
`rearm_full_version`. Before the project, the same command scans a small bundled sample that calls SHA-256 through
the standard library; when that scan does not find it, the project is not scanned. The output is checked for a
failed scan, cut to the top-level cryptographic assets (plus a root cut to `type`, `group`, `name`, `version`, `purl`
and `bom-ref`, and the dependencies between them), and pre-checked for secret key material. The result is what one
scanner sees in the source; it is a partial view, not a complete inventory.

**Which binary.** Only a cdxgen binary with the pinned sha256 is started. A `cdxgen` found on `PATH` (for example
the one the SBOM step installed) is copied into the run's work directory and used when the copy has the pinned
sha256; a binary with other bytes is ignored and the pinned one is downloaded from the cdxgen GitHub release
instead. The binary unpacks itself into a fresh directory of the run for every scan (`CAXA_TEMP_DIR`, under
`RUNNER_TEMP`) and not into the shared `/tmp/caxa`; that needs a few hundred megabytes of disk under `RUNNER_TEMP`
per scan, removed after each scan.

**Excludes.** Sixteen `--exclude` patterns, read against the repository path:

- `ci/**`, `src/test/**`, `test/**`, `**/testdata/**`, `**/*_test.go`: test and CI code.
- `*-cosign.sig`, `*-cosign.cert`, `*-cosign.sigpl`, `*-securesbom-*`, `fs.cdx.bom.json`, `docker.cdx.bom*.json`,
  `cbom.cdx.bom.json`, `docker-*.tar`, `codeql-results/**`, `commit-signature.bin`, `commit-signed-payload.bin`:
  the files this action writes into the repository path (signatures, certificates and public keys of the signing,
  BOM files, the image tar, CodeQL results, the commit signature pair). They are build identities, not project
  cryptography. These patterns have no `**/` part, so only files directly in the repository path are left out;
  the known cost is that a project file directly in the repository path whose name matches one of them (for
  example `my-securesbom-client.ts`) is not scanned. Files that other steps of the job write into the repository
  path are scanned: the scan sees the tree as the job left it.

**Go.** The Go scan needs golem from the cdxgen plugins package 4.7.2 (pinned by sha256, downloaded from
`registry.npmjs.org`) and runs on amd64 runners only. A filter drops related-crypto-material components that have
no `algorithmRef`, no `value` and a bare identifier as name (identifiers golem reports as key material), unless a
component that stays refers to them, and prints how many it dropped.

**Dockerfile mode** (`cbom_type: java` with `source_code_sbom_type: custom`). The runner has no JDK for the project,
so the action builds the caller's `Dockerfile.cbom` (beside `Dockerfile.sbom` in the repository path):

```
docker buildx build --load --build-context cbom-sample=<action>/cbom/context --build-arg VERSION=<rearm_full_version> -f Dockerfile.cbom -t <tag> .
```

The named context `cbom-sample` holds `cbom-scan.sh` (the one scan command), `install-cdxgen.sh` (the pinned
installer), `cbom-config.sh` and the samples. The final stage of the image must hold two raw cdxgen outputs:
`/cbom/engine-check.json`, from `cbom-scan.sh java <a copy of sample/java> /cbom/engine-check.json`, and
`/cbom/cbom.json`, from `cbom-scan.sh java <the project> /cbom/cbom.json`, where the project directory is the copy of
the build context root (the repository path), so that the excludes apply. Both scans get the installed binary in
`CBOM_CDXGEN` and a directory of mode 0700, owned by the user that runs the scans, in `CBOM_SCRATCH`. No other build
argument, secret or mount is passed; the runner needs Docker with buildx. The action checks and cuts both files on
the host. [`cbom/Dockerfile.cbom.sample`](cbom/Dockerfile.cbom.sample) shows the contract; the action cannot see
how an image made the two files, so a Dockerfile.cbom is trusted like Dockerfile.sbom.

**Runner needs.** jq 1.6 or later, curl, tar and coreutils (`sha256sum`, `timeout`); for `go` an amd64 runner with
the Go toolchain; for Dockerfile mode Docker with buildx. Hosts contacted beyond the SBOM run: `github.com` and its
release asset host (the cdxgen binary, when the SBOM step did not install it, and inside a Dockerfile.cbom),
`registry.npmjs.org` (`go` only), and whatever the project's own build tooling contacts (Maven repositories, the Go
module proxy and checksum database, a Go toolchain download when `go.mod` asks for another toolchain).

**Known limit.** For `java` cdxgen takes the root version from `pom.xml`, not from `--project-version`; the pom is
not edited for the crypto scan, so the root of the CBOM carries the pom's version text. The release the entry is
attached to identifies it.

**When the entry is left out.** Whatever fails, the step ends as it would with `cbom` off, without the
CRYPTOGRAPHY entry, and with exactly one annotation `CBOM not attached` that names the reason:

| Reason | Meaning |
|--------|---------|
| `BAD_TYPE` | `cbom_type` is not `java`, `js` or `go` |
| `TOOL_MISSING` | a tool the scan needs is not on the runner (named in the annotation) |
| `GO_ARCH_UNSUPPORTED` | `go` on a runner that is not amd64 |
| `PLUGINS_DOWNLOAD_FAILED` | the plugins package could not be downloaded or lacks golem |
| `PLUGINS_CHECKSUM_MISMATCH` | the plugins package does not have the pinned sha256 |
| `CDXGEN_UNAVAILABLE` | the pinned cdxgen could not be installed |
| `DOCKERFILE_MISSING` | Dockerfile mode without `Dockerfile.cbom` |
| `DOCKER_BUILD_FAILED` | the build of `Dockerfile.cbom` failed or timed out |
| `DOCKER_OUTPUT_MISSING` | the image lacks `/cbom/engine-check.json` or `/cbom/cbom.json` |
| `ENGINE_FAILED/<check>` | the scan of the bundled sample did not find SHA-256 where it is |
| `SCAN_FAILED/<check>` | the scan of the project failed: `EXIT_STATUS`, `TIMEOUT`, `NO_OUTPUT`, `NOT_JSON`, `NOT_CYCLONEDX`, `TOOL_VERSION`, `EVIDENCE_STATUS` (an atom failure mark), `GOLEM_MISSING` (`go`), `NO_COMPONENTS` (`java`), `NESTING` |
| `SECRET_MATERIAL` | the output holds secret key material; rule names and JSON pointers are printed, never a value |
| `SIGN_FAILED` | signing the CBOM failed |
| `INTERNAL` | anything else, with the exit status when the crypto script did not end normally |

A scan that finds nothing uploads an empty CBOM (`"components": []`) and says `scanned, none found`.
