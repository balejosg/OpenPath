# OpenPath Promotion Contract v2

> Status: maintained
> Applies to: OpenPath release producers and downstream consumers
> Last verified: 2026-12-14
> Source of truth: the v2 contract published on the OpenPath `gh-pages` branch

Promotion Contract v2 is the one authoritative answer to the question "which
OpenPath artifact set is valid for this exact OpenPath commit?". A consumer may
use OpenPath only when the contract at the exact URL below exists:

```text
https://raw.githubusercontent.com/balejosg/openpath/gh-pages/promotion-contracts/v2/<FULL_OPENPATH_SHA>.json
```

There is no branch, latest, current, or ancestor fallback. A missing contract
for the requested SHA means that SHA is not promoted for v2 consumption.

## Contract shape

The canonical serializer emits this field order and two-space JSON indentation:

```json
{
  "schemaVersion": 2,
  "openpathSha": "<40 lowercase hex characters>",
  "openpathVersion": "<VERSION>",
  "interfaces": {
    "wrapperIntegration": 1,
    "windowsOfflineInstaller": 1,
    "readiness": 1
  },
  "components": {
    "linuxAgent": {
      "sourceSha": "<40 lowercase hex characters>",
      "inputsSha256": "<64 lowercase hex characters>",
      "packageName": "openpath-dnsmasq",
      "packageVersion": "<Packages Version>",
      "aptSuite": "stable",
      "filename": "<exact Packages Filename>",
      "sha256": "<physical .deb SHA-256>"
    },
    "windowsOfflineInstaller": {
      "sourceSha": "<40 lowercase hex characters>",
      "inputsSha256": "<64 lowercase hex characters>",
      "version": "<VERSION at sourceSha>",
      "releaseTag": "scripts-v<version>-<git-short-sha>",
      "templateAsset": "OpenPath-Windows-Setup-Template.exe",
      "templateSha256": "<physical template SHA-256>",
      "payloadManifestAsset": "payload-manifest.json",
      "payloadManifestSha256": "<physical manifest SHA-256>"
    },
    "browserPolicy": {
      "sourceSha": "<40 lowercase hex characters>",
      "inputsSha256": "<64 lowercase hex characters>",
      "firefoxExtensionVersion": "<manifest version>",
      "browserPolicySpecSha256": "<physical policy spec SHA-256>"
    }
  }
}
```

`sourceSha` identifies the commit that produced that component. It may be an
ancestor of `openpathSha` when OpenPath has proved that the component inputs
are unchanged. The public interface numbers are protocol versions, not product
versions:

- `wrapperIntegration` covers the generic promotion-contract consumption
  boundary.
- `windowsOfflineInstaller` covers the template, trailer, payload manifest,
  sidecar, and download/verification expectations.
- `readiness` covers the public readiness contract consumed by platform
  integrations.

Increment an interface number only for an incompatible public-contract change.
No downstream product, tenant, institution, deployment, or service name belongs
in this schema.

## Deterministic and immutable bytes

`scripts/openpath-promotion-contract.mjs` is the canonical v2 validator and
serializer. It rejects unknown fields, volatile metadata, malformed hashes,
unsupported interface versions, and a Windows tag that is not a prefix of its
component `sourceSha`.

The authoritative JSON contains no timestamps, workflow IDs, runner IDs,
attempts, or publication metadata. CI evidence may contain those values outside
the contract. Identical logical inputs therefore produce identical bytes.

Publication uses only the exact SHA path:

```text
missing file                         -> create
existing file with identical bytes  -> success, idempotent
existing file with different bytes  -> fail closed
```

The publisher opens a new file with exclusive creation and never replaces an
existing contract. Corrections require a new OpenPath commit and a new SHA-keyed
contract.

## Canonical release-input fingerprints

`scripts/openpath-release-inputs.mjs` is the only component-input definition.
It inventories sorted POSIX-relative paths and hashes each path, byte length,
and file bytes with a versioned SHA-256 framing. Directory enumeration order,
file timestamps, and runner identity do not affect the result.

The current inventories are:

- `linuxAgent`: `VERSION`, root package manifests, release/build actions and
  Debian workflows, `linux/debian-package/`, `linux/lib/`,
  `linux/libexec/`, `linux/scripts/runtime/`, the browser-policy spec, and the
  Firefox source/build inputs used by the Debian package.
- `windowsOfflineInstaller`: `VERSION`, root package manifests, the release
  actions/workflow, `windows/` except generated
  `windows/offline-installer/build/`, `runtime/`, and the Firefox
  source/build inputs used by the template.
- `browserPolicy`: `VERSION`, package/build orchestration inputs, the browser
  policy spec, `linux/lib/`, `windows/lib/`, and the Firefox source/build inputs
  that participate in browser-policy behavior.

Generated `node_modules`, extension `dist`, and installer build outputs are not
inventoried as source inputs. Their reproducibility is covered by the source,
build configuration, pins, packaging scripts, and workflow inputs that produce
them. A relevant source, script, manifest, packaging, pin, or orchestration
change therefore changes the corresponding fingerprint; unrelated repository
documentation does not.

## Component inheritance

Inheritance is an OpenPath release decision. The publisher finds the previous
v2 contract only by walking the first-parent history of the requested OpenPath
SHA and looking for an exact SHA-keyed file on `gh-pages`.

For each component independently:

```text
current inputsSha256 == previous inputsSha256
    -> copy the previous complete component, including its sourceSha

current inputsSha256 != previous inputsSha256
    -> inheritance is forbidden
    -> require current physical evidence and a complete current component
```

The top-level `openpathSha` and `openpathVersion` always describe the requested
commit. A first v2 bootstrap has no trusted predecessor and therefore requires
complete physical Linux and Windows evidence plus the current browser-policy
source verification. Consumers never perform this comparison and never search
ancestor contracts themselves.

## Physical provenance checks

The publisher verifies artifacts, not just mutually consistent metadata.

### Linux

For a changed Linux component, the publisher consumes the existing APT producer
output and v1 package identity, then verifies all of the following:

1. the APT `Release` advertises the selected suite and codename;
2. the matching `openpath-dnsmasq` `Packages` stanza has the exact package,
   version, filename, and SHA-256;
3. the referenced pool file exists at that filename; and
4. the downloaded `.deb` bytes hash to the `Packages` SHA-256.

The v2 component records the exact `Filename` and physical digest. The existing
Firefox managed-extension consistency checks remain in the Debian producer.

### Windows

For a changed Windows component, the publisher verifies this complete chain:

```text
sourceSha
  -> VERSION
  -> exact git short SHA
  -> scripts-v<version>-<short-sha>
  -> tag target
  -> GitHub Release tag
  -> template asset
  -> .sha256 sidecar
  -> template bytes
  -> payload-manifest.json bytes
```

The sidecar must identify the exact template filename and its digest must equal
the digest of the downloaded executable. The payload manifest must be valid
JSON with its supported manifest schema, and its recorded v2 digest is computed
from the downloaded bytes.

The existing Windows build, personalized installer, and real executable E2E
lanes remain the producers and physical target-platform evidence. The v2
workflow consumes their published output; it does not compile a second
installer.

### Browser policy

The publisher reads the exact checked-out Firefox manifest and browser-policy
specification, parses both as JSON, records the manifest version, and hashes the
physical policy-spec bytes. The browser-policy fingerprint covers the source and
platform policy modules that produce the behavior.

## Orchestration and migration

`.github/workflows/publish-promotion-contract.yml` is an explicit
`workflow_dispatch`/`workflow_call` aggregator for an exact OpenPath SHA. It:

1. checks out the requested SHA with full history and checks out `gh-pages`;
2. requires the existing CI, E2E, and installer-contract summaries for that
   exact SHA;
3. calculates canonical fingerprints and resolves the first-parent predecessor;
4. verifies only changed components, consuming the existing APT and Windows
   release producers;
5. builds the deterministic v2 object in Node;
6. writes only `promotion-contracts/v2/<FULL_SHA>.json`; and
7. commits/pushes that exact file to `gh-pages`.

The workflow contains no Debian or NSIS packager. It cannot publish before the
physical verification steps succeed.

The existing v1 contract remains in parallel at
`promotion-contracts/<FULL_SHA>.json` with its existing fields and meaning.
The reusable Debian publisher continues producing v1 during the migration
window. v1 is not silently reinterpreted as v2; a consumer must explicitly
request the exact v2 path once it migrates.

`release-scripts.yml` now treats tag publication as:

```text
tag absent                       -> create at exact SHA, push, verify remote
tag present at exact SHA         -> idempotent success
tag present at a different SHA  -> hard failure
```

When a GitHub Release already exists for the tag, every authoritative release
asset is downloaded and compared byte-for-byte with the newly built local
asset before the release action is skipped. Missing, inaccessible, or
incompatible assets fail closed.

### Release train (every main push)

`release-scripts.yml` runs the promotion chain inside the same `Release
Installation Scripts` run for its exact SHA. The train runs on every push to
`main` (no path filter), so each main SHA a downstream wrapper may pin gets its
exact-SHA v2 contract without an operator dispatch. A manual
`workflow_dispatch` on `main` runs the same train, for example to retry a SHA
whose push run failed:

```text
resolve-release-reuse
  -> same-run Windows qualification (or verified ancestor reuse)
  -> release (immutable scripts-v<version>-<short-sha> tag + GitHub prerelease)
  -> Release Scripts Success
  -> Resolve Promotion State (idempotency guard)
  -> Build Prerelease Package (skipped when the ancestor package is reused)
  -> Publish Prerelease to APT Repository (APT unstable + v1 contract)
  -> Publish Promotion Contract v2
  -> Dispatch WEDU Captive Portal Lab (skipped when WEDU is inherited)
```

- `resolve-release-reuse` is the first job of every push run. It computes the
  canonical fingerprints and walks the first-parent history for the newest
  ancestor with a v2 contract on `gh-pages`. It emits
  `reuse_windows_release=true` only when all of the following hold:
  `windowsOfflineInstaller` and `browserPolicy` fingerprints are identical to
  that ancestor, the ancestor has a green `Release Scripts Success` check-run,
  the Windows component `sourceSha` has a green `WEDU captive portal lab`
  check-run, the release tag resolves to that `sourceSha`, and the published
  template, sidecar and payload manifest still hash to the contracted values.
  Any doubt, error, `404`, or `workflow_dispatch` `force_rebuild: true` emits
  `false`; the full Windows train then runs unchanged. `reuse_linux_deb=true`
  additionally requires an identical `linuxAgent` fingerprint plus the
  contracted `.deb` still present in `gh-pages/apt` with its advertised
  `Release` suite, `Packages` version, filename and physical SHA-256.
- When `reuse_windows_release=true`, the five Windows qualification jobs are
  skipped and `release` downloads the verified template assets from
  `reuse_source_tag` instead of rebuilding them. It still creates the immutable
  tag and prerelease for the exact SHA and still runs the same
  `require-release-quality-gate.mjs` (`CI Success`, `E2E Summary`,
  `Installer Contracts Success`) for `github.sha`. `Release Scripts Success`
  accepts a skipped Windows job only for the `reuse_windows_release=true`
  path; `release` must always succeed. The reuse path recreates
  `windows-personalized-exe` from the verified template with the canonical E2E
  config and uploads it next to the `windows-offline-template` artifact, so
  `windows-first-visit-lab.yml` still resolves the newest successful
  `release-scripts` run without lag.
- The v2 contract for the reused SHA is still published under its own exact
  path. Because the publisher inherits unchanged components, its
  `windowsOfflineInstaller` and `linuxAgent` entries keep the verified
  ancestor `sourceSha` and `releaseTag`; the top-level `openpathSha` is the new
  commit. Consumers read the component `sourceSha`/`releaseTag`, so they
  download the exact ancestor artifacts verified by the contract.
- `Resolve Promotion State` marks WEDU as inherited when
  `reuse_windows_release=true` and the Windows source SHA still has green WEDU
  evidence; `Dispatch WEDU Captive Portal Lab` is then skipped. When
  `reuse_linux_deb=true`, `Build Prerelease Package` and the APT publish are
  skipped and `Publish Promotion Contract v2` runs directly on the inherited
  Linux component.
- `publish-promotion-contract.yml` remains available standalone
  (`workflow_dispatch`) and is also invoked by `release-scripts.yml` through
  `workflow_call` with `openpath_sha: ${{ github.sha }}`. Its concurrency
  group is declared at the job level so it serializes in both invocation
  modes.
- A workflow-level `concurrency` group keys push runs on the ref with
  `cancel-in-progress: true`, so a newer push supersedes an older push train
  once the cancellation-safe Proxmox cleanup releases the borrowed VM and lock.
  Manual `workflow_dispatch` runs get their own `run_id` group and neither
  cancel nor get cancelled. Do not dispatch the same SHA again while its
  dispatch run is in flight.
- `Resolve Promotion State` inspects the exact-SHA v2 contract and WEDU
  evidence. An already published v2 contract skips the APT/v2 republication,
  so re-dispatching a promoted SHA publishes nothing new; a completed green
  `WEDU captive portal lab` check-run skips the WEDU dispatch.
- The APT publish runs inside the release run because the `github-pages`
  environment only allows the `main` and `gh-pages` refs to deploy, and the
  APT publisher deploys Pages. The run ref is `main` and its `github.sha` is
  the exact SHA, so the v1 contract is keyed to that SHA.
- APT publishes (`openpath-apt-publish`) and v2 publishes
  (`openpath-promotion-contract-v2`) serialize across runs. GitHub keeps only
  one pending job per concurrency group, so in a burst of pushes an
  intermediate SHA's publish can be replaced by a newer one; dispatch that SHA
  manually if it is ever needed.
- `ci.yml` cancels the superseded run when a newer push reaches `main`. The
  superseded SHA then has no green `CI Success`, so `Watch Release Quality`
  cancels its train and that SHA is never published; a train whose quality gate
  already passed is not affected. To publish a superseded SHA anyway, re-run all
  jobs of its `CI` run and then of its release run. A re-run joins the same
  concurrency group, so wait until no other `main` CI run is in flight or it is
  cancelled. `e2e-tests.yml` has no workflow-level concurrency group:
  change detection and Linux lanes start immediately, and only the physical
  full Windows client lane (`windows-student-policy`) serializes same-ref runs
  with `cancel-in-progress: false`.
- A release run whose Windows Desktop Survival, PolicyConverter contrast or
  build job failed can be re-run with only its failed jobs. Each evidence is
  validated against the attempt of the run that produced it, so evidence that
  passed in an earlier attempt stays valid for the same run, SHA and binaries.
- The WEDU lab is dispatched on the immutable `scripts-v<version>-<short-sha>`
  tag, so its check-run lands on the exact SHA without needing Pages access.
- `scripts/require-release-quality-gate.mjs` prefers the current run
  (`GITHUB_RUN_ID`) and accepts a completed required job inside that
  in-progress run. This is what lets the in-run v2 publish observe
  `Release Scripts Success` before the whole run finishes. Runs other than the
  current one still require the whole run to complete before their summary
  jobs are trusted.

## Local verification

Focused coverage is registered in the repository contract suite:

```bash
node --test tests/openpath-promotion-contract.test.mjs \
  tests/openpath-release-inputs.test.mjs \
  tests/openpath-promotion-publisher.test.mjs \
  tests/openpath-release-assets.test.mjs \
  tests/openpath-release-reuse.test.mjs
npm run test:repo-config
```

The physical Windows executable E2E remains a required CI/Windows-runner lane;
the Node tests prove contract rejection and provenance rules but are not a
substitute for executing the real `.exe`.
