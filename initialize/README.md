# ReARM Initialize Action

GitHub Action to initialize ReARM release flow. This action checks for changes since the last release, creates a pending release if needed, and synchronizes branches with ReARM.

## Features

- Detects changes since the last release using git diff
- Creates pending releases with automatic or manual versioning
- Synchronizes branch information with ReARM
- Supports component creation on-the-fly
- Works with monorepos via `repo_path` parameter
- Outputs SCE (Source Code Entry) data for use with the finalize action
- Optional invisible/trojan-source character scan over changed files; fails the build on any finding (`enable_invisible_char_check`)
- Optionally sends the repository's GitHub custom properties to ReARM (`sync_custom_properties`); see [Repository custom properties](#repository-custom-properties)

## Prerequisites

- ReARM CLI must be pre-installed and available as `rearm` command
- `jq` must be available for JSON parsing
- Repository must be checked out (preferably with `fetch-depth: 0` for full history)

## Inputs

| Input | Description | Required | Default |
|-------|-------------|----------|---------|
| `rearm_api_key` | ReARM API Key | Yes | - |
| `rearm_api_id` | ReARM API Key ID | Yes | - |
| `rearm_api_url` | ReARM API URL | No | `https://demo.rearmhq.com` |
| `repo_path` | Repository path relative to workspace root | No | `.` |
| `branch` | Branch name (defaults to current branch) | No | `${{ github.ref }}` |
| `version` | Version to use (if not provided, obtained from ReARM) | No | - |
| `component` | Component UUID | No | - |
| `create_component` | Create component if it doesn't exist | No | `false` |
| `create_component_version_schema` | Version schema for new component | No | `semver` |
| `create_component_branch_version_schema` | Branch version schema for new component | No | `semver` |
| `create_component_name` | Display name for the new component. Only used with `create_component` when `component` is not set to a name. If empty, ReARM derives the name from the VCS URI. If `component` is a name, leave this empty: that name is used, and a different value is refused. Requires an organization-wide read-write API key. | No | - |
| `perspective` | Perspective UUID to create the component in. Only used with `create_component`. See [Perspective-scoped API keys](#perspective-scoped-api-keys). ReARM Pro only. | No | - |
| `allow_rebuild` | Allow rebuild of existing version | No | `false` |
| `enable_invisible_char_check` | Scan files changed since the previous release for invisible/trojan-source characters with [anti-trojan-source](https://www.npmjs.com/package/anti-trojan-source). Fails the build on any finding. See [Invisible Character Check](#invisible-character-check). | No | `false` |
| `sync_custom_properties` | Send this repository's GitHub custom property values to ReARM (`true` or `false`). Runs after the release initialization, on the default branch and on schedule runs. See [Repository custom properties](#repository-custom-properties). | No | `false` |
| `custom_properties_include` | Send only the custom properties whose name matches one of these globs, one per line or comma-separated. Default: every property. | No | - |
| `sync_custom_properties_refs` | Further refs on which the sync runs too, as globs on the full ref name (for example `refs/tags/v*`), one per line or comma-separated. Never applies to pull request events. | No | - |
| `sync_custom_properties_fatal` | Fail the job when the sync fails (`true` or `false`). Default `false`: a failure is a warning and the job goes on. | No | `false` |

## Outputs

| Output | Description |
|--------|-------------|
| `do_build` | Whether a build is needed (`true` or `false`) |
| `last_commit` | Last commit from previous release |
| `full_version` | Full version string |
| `short_version` | Docker-tag-safe version string |
| `build_start` | Build start timestamp (ISO 8601) |
| `commit_list` | Base64 encoded list of commits for SCE (for finalize action) |
| `sce_commit` | SCE commit hash (for finalize action) |
| `sce_commit_message` | SCE commit message (for finalize action) |
| `sce_commit_date` | SCE commit date (for finalize action) |
| `sce_vcs_uri` | SCE VCS URI (for finalize action) |
| `custom_properties_result` | Result of the custom properties sync: `SKIPPED`, `CHANGED`, `UNCHANGED`, `STALE` or `FAILED`; empty when `sync_custom_properties` is `false` |
| `custom_properties_source` | Source ReARM stored the properties under (`CI_KEY` or `CI_FEDERATED`) when the result is `CHANGED` or `UNCHANGED` |

## Environment Variables

The action also sets the following environment variables for subsequent steps:

- `REARM_DO_BUILD` - Whether a build is needed
- `REARM_LAST_COMMIT` - Last commit from previous release
- `REARM_FULL_VERSION` - Full version string
- `REARM_SHORT_VERSION` - Docker-tag-safe version string
- `REARM_BUILD_START` - Build start timestamp
- `REARM_BUILD_LIFECYCLE` - Set to `REJECTED` initially (for failure handling)

## Usage

### Basic Usage

```yaml
name: Build and Release

on:
  push:
    branches: [main]

jobs:
  build:
    runs-on: ubuntu-latest
    steps:
      - name: Checkout
        uses: actions/checkout@v4
        with:
          fetch-depth: 0  # Required for full git history

      - name: Setup ReARM CLI
        # Add your ReARM CLI installation step here

      - name: Initialize ReARM Release
        id: init
        uses: relizaio/rearm-actions/initialize@main
        with:
          rearm_api_key: ${{ secrets.REARM_API_KEY }}
          rearm_api_id: ${{ secrets.REARM_API_ID }}

      - name: Build
        if: steps.init.outputs.do_build == 'true'
        run: |
          echo "Building version ${{ steps.init.outputs.full_version }}"
          # Your build commands here
```

### With Component UUID

```yaml
      - name: Initialize ReARM Release
        id: init
        uses: relizaio/rearm-actions/initialize@main
        with:
          rearm_api_key: ${{ secrets.REARM_API_KEY }}
          rearm_api_id: ${{ secrets.REARM_API_ID }}
          component: "your-component-uuid-here"
```

### With Manual Version

```yaml
      - name: Initialize ReARM Release
        id: init
        uses: relizaio/rearm-actions/initialize@main
        with:
          rearm_api_key: ${{ secrets.REARM_API_KEY }}
          rearm_api_id: ${{ secrets.REARM_API_ID }}
          version: "1.2.3"
```

### Auto-Create Component

```yaml
      - name: Initialize ReARM Release
        id: init
        uses: relizaio/rearm-actions/initialize@main
        with:
          rearm_api_key: ${{ secrets.REARM_API_KEY }}
          rearm_api_id: ${{ secrets.REARM_API_ID }}
          create_component: "true"
          create_component_version_schema: "semver"
```

#### Perspective-scoped API keys

`create_component` on its own requires an API key with organization-wide write
permission. ReARM authorizes the creation against the whole organization, so a
FREEFORM key scoped to a single perspective is rejected with `Not authorized` —
the perspective is *not* inferred from the key.

If your key is perspective-scoped, pass the perspective explicitly. The new
component is then created inside it, and the key only needs `WRITE` on that
perspective:

```yaml
          create_component: "true"
          perspective: ${{ vars.REARM_PERSPECTIVE }}
```

The value is ignored once the component exists, so it is safe to leave set on
every build. Perspectives are a ReARM Pro concept; omit this on ReARM CE.

### Monorepo Usage

```yaml
      - name: Initialize ReARM Release for Service A
        id: init-service-a
        uses: relizaio/rearm-actions/initialize@main
        with:
          rearm_api_key: ${{ secrets.REARM_API_KEY }}
          rearm_api_id: ${{ secrets.REARM_API_ID }}
          repo_path: "services/service-a"
          component: "service-a-component-uuid"
```

### Using Environment Variables

```yaml
      - name: Initialize ReARM Release
        id: init
        uses: relizaio/rearm-actions/initialize@main
        with:
          rearm_api_key: ${{ secrets.REARM_API_KEY }}
          rearm_api_id: ${{ secrets.REARM_API_ID }}

      - name: Use Version in Subsequent Steps
        if: env.REARM_DO_BUILD == 'true'
        run: |
          echo "Full version: $REARM_FULL_VERSION"
          echo "Short version: $REARM_SHORT_VERSION"
          docker build -t myimage:$REARM_SHORT_VERSION .
```

## Repository custom properties

With `sync_custom_properties: 'true'`, initialize reads this repository's GitHub custom property values after the
release initialization and sends them to ReARM with `rearm setproperties`. The values replace the set that the
repository's CI wrote before, every component of the repository gets them, and property patterns of feature sets can
then match them. An empty read (the repository has no property values left) clears the set.

```yaml
name: Build and Release

on:
  push:
    branches: [main]
  schedule:
    - cron: '17 3 * * *'

permissions:
  contents: read

jobs:
  build:
    runs-on: ubuntu-latest
    steps:
      - uses: actions/checkout@v4
        with:
          fetch-depth: 0
      - uses: relizaio/rearm-actions/setup-cli@<ref>
      - name: Initialize ReARM Release
        id: init
        uses: relizaio/rearm-actions/initialize@<ref>
        with:
          rearm_api_key: ${{ secrets.REARM_API_KEY }}
          rearm_api_id: ${{ secrets.REARM_API_ID }}
          sync_custom_properties: 'true'
```

**It needs a ReARM CLI release with `setproperties`.** Until setup-cli installs such a release by default, set
setup-cli's `version` and `digest` to one (the release and the new default are announced with it). An older CLI gives
a warning that names this, and nothing is sent.

**When it runs.** The sync step runs after initialize succeeded, whether or not a build is needed (`do_build`):
- on the default branch (`push`, `workflow_dispatch`) and on `schedule` runs;
- on other refs only when they match a glob in `sync_custom_properties_refs`, for example `refs/tags/v*` for a
  pipeline that releases only from tags (`*` also matches `/`);
- never on pull request events (`pull_request`, `pull_request_target` and the other `pull_request*` events), whatever
  `sync_custom_properties_refs` says, and never for a repository of a personal account (only organization repositories
  have custom properties). Each skip is a notice, never a failure.

Runs of the default branch's workflows that others can start, such as `workflow_run` after a fork pull request's
workflow, or `issue_comment`, are default-branch runs and do run (see "What accepting each source trusts" below).

**Permissions.** None beyond the job's default `GITHUB_TOKEN`: `permissions: {}` is enough for the read (add
`id-token: write` for `rearm_auth: github-oidc`). The values are read with the REST API
(`GET /repos/{owner}/{repo}/properties/values`, at `GITHUB_API_URL`, so GitHub Enterprise Server and ghe.com work too)
when the step runs, never from the event payload, so a re-run sends the current values.

Re-running an older run. The sync step runs only when initialize succeeds, and on a re-run initialize keeps its
release rule: when the run's commit already has a ReARM release on the branch and is no longer the commit of the
branch's latest release (a newer commit was released since), initialize stops with an error such as
`Commit <sha> already has version <version> on branch <branch>; pass --rebuild to reuse it`, and no property is sent.
This is initialize's release rule, not the sync step's. Such a re-run reaches the sync step only with
`allow_rebuild: true`, and a re-run uses the workflow file of its own commit, so the input must already be set there.
To send the current values, re-run the run of the newest commit instead, start a new run on the default branch
(`workflow_dispatch`, when the workflow has it) or wait for the next `schedule` run. `allow_rebuild: true` lets every
run of the workflow, not only re-runs, reuse a commit's existing release and build it again: set it only where
rebuilding releases is wanted, never just to send properties.

**Which source ReARM stores.** ReARM decides the source; the action never sends one and reports the one ReARM answered
(`custom_properties_source`):
- with an API key, every write is `CI_KEY`;
- with `rearm_auth: github-oidc`, a default-branch or schedule run under a trust rule granting READ_WRITE or more is
  `CI_FEDERATED`, when ReARM's base branch of every component of the repository is the GitHub default branch; otherwise
  it is `CI_KEY`, and the step adds a notice;
- with `rearm_auth: github-oidc`, a run on another branch or tag (matched by `sync_custom_properties_refs`) is `CI_KEY`
  under a trust rule that admits every ref, kept apart from the `CI_FEDERATED` set, which it does not change; under a
  trust rule that admits only the default branch, the login is refused and nothing is written.

**What accepting each source trusts.**
- `CI_KEY` trusts every job that holds a ReARM credential with write on the repository's components, on any branch.
  When the same key makes releases on every branch (as these actions do), the branch gate of this step only prevents
  accidental writes: such a job can call the CLI with any values, with or without this action. So accepting `CI_KEY`
  in a pattern trusts everyone who can push a branch or edit the workflow.
- Main-only writes need that no other branch holds a key that can write the set. Any key that can make this
  repository's ReARM releases can write it (an organization read-write key, a key with write on every component, or
  the component key of a single-component repository). So with keys, main-only writes mean that no other branch makes
  ReARM releases with a key, except in a monorepo whose other branches hold only keys without write on every component
  (component keys, or RBAC keys scoped to some components). A second key for the default branch narrows nothing while
  other branches keep their release key.
- Once no other branch holds a key, the default branch's job can keep its key in a GitHub environment. Create the
  environment before the first run; under its deployment branches choose "Selected branches and tags" with a rule
  naming the default branch (not "Protected branches only", which lets in every protected branch, and every branch when
  none is protected); and delete any repository secrets of the same names. Environment secrets and deployment branch
  limits on private or internal repositories need a GitHub plan that offers them (GitHub Pro, Team or Enterprise); on
  GitHub Free they exist only for public repositories.
- The route that is main-only without stopping releases on other branches is `rearm_auth: github-oidc` with a trust
  rule granting READ_WRITE or more and a pattern that accepts only `CI_FEDERATED`: other refs then write a separate
  `CI_KEY` set (a trust rule admitting every ref) or nothing (a trust rule admitting only the default branch).
- `CI_FEDERATED` trusts the default branch's writers, whoever may change the base branch in ReARM, and any code that
  the default branch's workflows run in a job with `id-token: write`, including `workflow_run` and `issue_comment` runs
  started by others: such runs pass the gate, and ReARM stores them as `CI_FEDERATED` because it refuses only pull
  request events. A workflow that runs pull request code or artifacts in a job holding a ReARM credential or
  `id-token: write` hands that code a writer of the set. GitHub's guidance on such workflows applies; this action
  cannot make such a workflow safe.
- The values themselves are whatever the GitHub organization (and repository admins, where a property lets them) set.

**Monorepos.** The credential needs write on every component of the repository: an organization read-write key, a
FREEFORM key or a federated identity with write on each, or a component key only when its component is the
repository's only one. Several jobs may sync the same repository; the write is the same.

**Filtering.** `custom_properties_include` keeps only the properties whose name matches one of its globs. A glob that
matches no property is a warning from the CLI, and when nothing is left the set is cleared.

**Failures.** By default a failure (a failed read, a refused write, no CLI or no jq) is a warning with a remedy and the
job goes on; `sync_custom_properties_fatal: 'true'` fails the job instead. A write refused because ReARM already holds
a newer read is a notice, never a failure. The outputs `custom_properties_result` (`SKIPPED`, `CHANGED`, `UNCHANGED`,
`STALE` or `FAILED`) and `custom_properties_source` let later steps act on the result.

**Never put a secret in a custom property.** The values are stored in ReARM, readable by everyone who can read the
repository's components, and they appear in the CLI's result.

**Prerequisites.** jq (as for the rest of initialize) and curl 7.76 or later (the read uses `--fail-with-body`).
GitHub-hosted runners have both; on an older self-hosted runner the step warns with curl exit 2.

## How It Works

1. **Check for Changes**: Calls `rearm getlatestrelease` to get the last release commit, then uses `git diff` to check for changes since that commit.

2. **Create Pending Release**: If changes are detected:
   - If `version` input is provided: Uses `rearm addrelease` with the specified version
   - If no version provided: Uses `rearm getversion` to obtain a version from ReARM

3. **Sync Branches**: Calls `rearm syncbranches` to synchronize branch information with ReARM.

4. **Set Outputs**: Sets both step outputs and environment variables for use in subsequent steps, including SCE data for the finalize action.

5. **Sync Repository Custom Properties** (optional): If `sync_custom_properties` is `true`, reads this repository's GitHub custom property values and sends them to ReARM. See [Repository custom properties](#repository-custom-properties).

6. **Invisible Character Check** (optional): If `enable_invisible_char_check` is `true` and `do_build` resolved to `true`, scans changed source files and fails the build on any finding. See [Invisible Character Check](#invisible-character-check).

## Invisible Character Check

When `enable_invisible_char_check` is `true`, the action runs [anti-trojan-source](https://www.npmjs.com/package/anti-trojan-source) over source files and fails the build on any finding (bidi controls, zero-width characters, homoglyph confusables, etc. — see [trojansource.codes](https://trojansource.codes/)).

File selection reuses the same diff used to populate `commit_list` and resolve `do_build`:

- If a previous release exists and its commit is reachable locally, only files **added or modified** in `last_commit..github.sha` (scoped to `repo_path`) are scanned.
- Otherwise (first build, or shallow checkout where `last_commit` isn't reachable) all tracked files under `repo_path` are scanned. Use `fetch-depth: 0` in your checkout step to keep scans diff-scoped.
- The step is skipped when `do_build` is `false` (no changes since the last release in `repo_path`).
- Binary files (images, fonts, favicons, etc.) are filtered out before scanning using a NUL-byte heuristic, so they don't produce false positives on raw byte sequences.

```yaml
- name: Initialize ReARM Release
  id: init
  uses: relizaio/rearm-actions/initialize@main
  with:
    rearm_api_key: ${{ secrets.REARM_API_KEY }}
    rearm_api_id: ${{ secrets.REARM_API_ID }}
    enable_invisible_char_check: 'true'
```

Requires Node.js available on the runner (pre-installed on GitHub-hosted runners; install separately on self-hosted).

## Notes

- Use `fetch-depth: 0` in your checkout step to ensure full git history is available
- The action sets `REARM_BUILD_LIFECYCLE=REJECTED` initially - update this to `DRAFT` or `ASSEMBLED` before calling the finalize action on success
- If no previous release exists, the action assumes a build is needed
- Pass the SCE outputs (`commit_list`, `sce_commit`, `sce_commit_message`, `sce_commit_date`, `sce_vcs_uri`) to the finalize action