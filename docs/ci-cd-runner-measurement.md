# CI/CD Runner Measurement

> Status: maintained
> Applies to: OpenPath CI/E2E timing, artifact evidence, and controlled runner follow-up
> Last verified: 2026-12-14
> Source of truth: `docs/ci-cd-runner-measurement.md`

Use this runbook when continuing CI optimization work. It replaces temporary
planning notes as the durable place to record how OpenPath runner timing is
measured.

## Test Portfolio Baseline

The current OpenPath test portfolio follows a practical test pyramid rather
than a pure unit-heavy shape. Source-local unit tests cover API, SPA, shared,
dashboard, and extension logic. Integration and contract tests remain a large
middle layer because endpoint behavior depends on Linux services, Windows
services, browser policy, packaging, and delivery artifacts that unit tests
cannot prove.

Latest tracked-test inventory, excluding fixtures, snapshots, generated
artifacts, and local worktrees:

| Component                  |                  Unit | Integration / contract |                           E2E / target platform |
| -------------------------- | --------------------: | ---------------------: | ----------------------------------------------: |
| API                        | 167 files / 477 cases |    11 files / 30 cases |                       Covered by endpoint flows |
| React SPA                  | 106 files / 736 cases |                      - |                             9 files / 122 cases |
| Shared                     |  11 files / 196 cases |                      - |                                               - |
| Dashboard proxy            |    2 files / 14 cases |                      - |                                               - |
| Firefox extension          |  26 files / 108 cases |    12 files / 46 cases |    Covered by delivery and student-policy flows |
| Linux agent                |                     - |   21 files / 409 cases |   Covered by Linux E2E and student-policy lanes |
| Windows agent              |                     - |   21 files / 214 cases | Covered by Windows E2E and student-policy lanes |
| Repo and release contracts |                     - |     5 files / 70 cases |                              8 files / 81 cases |

The inventory is intentionally file- and case-count based. Use it to spot
portfolio drift, not as an exact assertion count.

## Component Quality-Speed Policy

Use the smallest layer that proves the risk:

- API changes should start with focused Node tests and add integration only
  for database, authentication, token delivery, public request, SSE, or
  cross-route authorization boundaries. Do not turn API-only regressions into
  browser E2E unless the bug crosses into an installed endpoint or browser.
- React SPA changes should keep most behavior in Vitest component, hook, and
  public-surface tests. Playwright should stay focused on smoke, auth, domain
  management, visual, and performance coverage instead of duplicating every UI
  branch.
- Shared and dashboard changes should remain unit-first. Dashboard is allowed a
  small contract surface while it stays a thin proxy, but new route or client
  behavior needs a focused test.
- Firefox extension changes should prefer unit and contract coverage for
  background logic, native-host messaging, manifest policy, and release
  artifacts. Release readiness must prove the managed payload and force-install
  path, not only the existence of browser policy files.
- Linux agent changes should keep BATS as the primary integration layer. Add
  focused BATS tests for pure shell helpers, and reserve APT, installer, and
  student-policy lanes for packaging, service, DNS, firewall, and browser-policy
  risks.
- Windows agent changes should keep Pester as the fast contract layer and use
  Windows Student Policy as the required target-platform proof. Hosted Windows
  Pester is the required Pester gate. The same shards also run on the
  self-hosted runner after every Windows push, outside `CI Success`; see
  [Runner Pester outside CI Success](#runner-pester-outside-ci-success-2026-12-12).

When selecting a first hypothesis-check lane from the shared Linux workspace,
prefer `../scripts/validate-hypothesis.sh openpath windows-direct` over GitHub
workflow fan-out if the question is Windows-targeted and only needs the
runner/platform signal. Reserve `windows-gh` workflow dispatch for
integration-time verification.

Do not expand `.test-allowlist`. It is legacy debt only. When touching an
allowlisted file, either add a focused test or add an explicit `.test-file-map`
entry to an existing split suite.

## What To Measure

For each representative push, record:

- OpenPath commit SHA and workflow run ID.
- Workflow conclusion and total wall-clock time.
- Per-job durations for:
  - `Windows Agent Tests (Pester)`
  - `Windows E2E`
  - `Windows Student Policy`
  - `Linux E2E`
  - `Linux Student Policy`
  - release or package workflows when they are relevant to the change.
- Whether the job waited in queue before starting.
- Runner identity for Windows jobs (`RUNNER_NAME`, `RUNNER_ENVIRONMENT`,
  `RUNNER_OS`) so queue pressure can be separated from test execution time.
- Cache signals from logs, especially npm cache hits and pre-provisioned
  Windows dependency reuse.
- Artifact evidence for diagnostic uploads when the workflow is meant to retain
  artifacts.
- Runner health after the run: runner online, not stuck busy, and reset helper
  completed.

Do not compare a cold runner provisioning sample with a warm steady-state
sample without labeling it as cold or warm.

## GitHub CLI Commands

List current main-branch workflow runs:

```bash
gh run list --repo balejosg/Openpath --branch main --limit 10 \
  --json databaseId,workflowName,headSha,status,conclusion,createdAt,updatedAt
```

Inspect one workflow run:

```bash
gh run view <run-id> --repo balejosg/Openpath \
  --json name,headSha,status,conclusion,createdAt,updatedAt,jobs
```

Compare queued versus executing time for Windows jobs:

```bash
gh run view <run-id> --repo balejosg/Openpath --json jobs \
  --jq '.jobs[] | select(.name | test("Windows")) |
    [.name,.status,.conclusion,.startedAt,.completedAt] | @tsv'
```

Inspect a specific job log for cache and artifact signals:

```bash
gh run view <run-id> --repo balejosg/Openpath --job <job-id> --log \
  | rg -n "Cache hit|Cache restored|Upload .*diagnostics|Artifact|ENOTFOUND|ETIMEDOUT"
```

List retained artifacts:

```bash
gh api repos/balejosg/Openpath/actions/runs/<run-id>/artifacts \
  --jq '.artifacts[] | [.name,.expired,.size_in_bytes,.created_at] | @tsv'
```

## Latest Controlled Windows Baseline

The latest validated OpenPath controlled Windows baseline is:

- Commit: `ecb7a69c` (`ci: restore windows runner before artifact upload`)
- E2E run: `24760799312`
- Workflow conclusion: `success`
- `Windows Student Policy`: `9m45s`
- `Windows E2E`: `3m36s`
- `Linux Student Policy`: `6m44s`
- `Linux E2E (ubuntu-22.04)`: `1m38s`
- `Linux E2E (ubuntu-24.04)`: `1m44s`
- Windows student-policy diagnostic artifact:
  `windows-student-policy-artifacts-24760799312`, retained, `1123977`
  bytes.
- Linux student-policy auto-allow diagnostics now write
  `linux-auto-allow-boundary.json` under
  `tests/e2e/artifacts/linux-student-policy` when SP-006 runs. The artifact
  records `failureBoundary`, ordered `diagnosticPhases`, probe hosts/results,
  remote whitelist, local `/var/lib/openpath/whitelist.txt`, local DNS probes,
  service status, resolver config, and native-host manifest evidence.
- Upload symptom cleared: the Windows diagnostics upload finalized in GitHub
  blob storage without `ENOTFOUND`.

The important implementation detail is the step order in
`.github/workflows/e2e-tests.yml`: `Restore self-hosted Windows runner state`
must run before `Upload Windows student-policy diagnostics`. The reset restores
external DNS before `actions/upload-artifact` contacts GitHub artifact storage.
`tests/repo-config/workflow-contracts.test.mjs` protects that ordering.

## Current Constraint Decision

The current bottleneck is Windows target-platform capacity, not local
pre-commit. The latest measurement set that motivated this decision included:

- OpenPath pre-commit with no staged files: `0.117s`.
- OpenPath `E2E Tests` run `24905419191`: `15m45s` total, with
  `Windows Student Policy` at `11m50s` and `Windows E2E` at `3m37s`.
- OpenPath `CI` run `24905419192`: `16m41s` total, while the Windows Pester
  execution itself was about `52s` and waited behind other Windows work.
- OpenPath prerelease deb/APT run `24906133675`: `7m04s`.
- OpenPath `E2E Tests` run `24923049151` published
  `windows-student-policy-timings.json`; the expensive work was not setup:
  `Build workspaces` was `4.329s`, `Install Selenium dependencies` was
  `1.790s`, and `Ensure test PostgreSQL` was `4.414s`. The two browser passes
  dominated the lane: `Run Selenium student suite (sse)` was `294.908s` and
  `Run Selenium student suite (fallback)` was `266.407s`.

Do not register a second destructive Windows runner process on the same VM while
the host has no spare RAM. That would increase contention on the current
constraint and can corrupt target-platform evidence because the Windows lanes
modify DNS, services, scheduled tasks, browser policy, and client install state.

`test-windows-hosted` is the required Pester input of `CI Success`. It runs the
isolated Pester helper on GitHub-hosted `windows-2025`, with distinct result
paths. `test-windows` runs the same shards on the self-hosted OpenPath Windows
runner; until 2026-12-12 it was a second `CI Success` input, and now it lives in
`windows-runner-pester.yml`.
The earlier hosted advisory samples on runs `24910078474` and `24922725203`
completed Pester and summary steps but stalled during hosted runner
finalization. After the checkpoint restore test stopped leaking real
DNS/firewall/Acrylic side effects, three manual samples on the same workflow
shape and commit `c6e8a98d` reported hosted Pester success without teardown
cancellation: `25110580058`, `25110581352`, and `25110643484`. Hosted Windows was
therefore promoted to a required signal in April 2026.

`tests/e2e/ci/test-windows-virtualbox-bridge.ps1` runs the real `Network.psm1`
against a real VirtualBox on GitHub-hosted `windows-2025`, because the Pester
suites mock the adapter cmdlets and cannot notice a renamed bridge filter. The
weekly `virtualbox-latest.yml` runs it against the latest stable VirtualBox,
outside `CI Success`, and alerts on Telegram when a scheduled run fails; a manual
run can choose `latest` or `pinned`. It does not use a self-hosted runner:
installing VirtualBox would change a shared machine. No duration has been
measured yet.

`test-windows-virtualbox` in `ci.yml` is a `CI Success` input that runs the same
script with the pinned version, only when the bridge-filter module, the script or
`ci.yml` change.

Windows Student Policy keeps full target-platform evidence on the self-hosted
runner, but only the SSE pass runs the full Selenium matrix. The fallback pass
uses the `fallback-propagation` profile to prove the behavior that differs from
SSE: blocked-page request submission, backend approval, manual/update-based
propagation, and blocked-path enforcement in the installed Windows client. This
exploits the current constraint by removing duplicate browser-matrix work while
preserving a required Windows gate.

After run `25130519857`, the constraint stayed inside `Windows Student Policy`:
the job took about `9m26s`, and `windows-student-policy-timings.json` showed
`Run Selenium student suite (sse, full)` at `356.985s` while the already reduced
fallback proof was `46.919s`. The next optimization therefore narrows the SSE
matrix only for high-confidence single-family diffs. `Detect Relevant Changes`
publishes `windows_student_policy_sse_group`, resolved by
`scripts/select-windows-student-policy-sse-group.mjs`; the Windows runner reads
that value through `OPENPATH_WINDOWS_STUDENT_SSE_GROUP` and still defaults to
`full` for mixed, broad, unknown, runner, workflow, lockfile, shared, runtime, or
Windows-client changes.
The selector also publishes `windows_student_policy_sse_reason` so workflow
summaries record whether the lane used a narrow single-family SSE group, full
target-platform coverage, or a cheap release-infrastructure-only route.

Release-infrastructure-only diffs now stay on the `E2E Summary` evidence path
without consuming destructive target-platform runners. The `Detect Relevant
Changes` job publishes `release_infra_only=true` only when the diff is limited
to release workflows, the release quality-gate helper, the SSE and lane
selectors with their catalog, or repo-config contract tests. In that case the
expensive Linux and Windows E2E/student-policy lanes are skipped explicitly;
product, runtime, installer, browser, API, shared, and Selenium changes still
route to the full relevant platform lanes.

Lane routing itself is data: `scripts/lib/ci-lane-catalog.mjs` lists each lane's
paths and examples, and `scripts/select-ci-lanes.mjs` applies them and publishes
the workflow outputs. The workflow steps pass the event, the resolved push diff
base and the manual inputs; they no longer contain inline lane rules. Adding a
lane path is one catalog rule with examples plus the trigger entry that
`tests/ci-lane-trigger-coverage.test.mjs` checks.

## Windows Runner Queue Update - 2026-04-29

Change:

- Promoted `Windows Agent Tests (Pester, hosted)` to a required `CI Success`
  input while keeping the self-hosted `Windows Agent Tests (Pester)` lane as
  the pinned Windows target-platform proof.
- Routed release-infrastructure-only diffs to `E2E Summary` so destructive
  Windows lanes stay reserved for product, runtime, installer, browser, API,
  shared, and Selenium changes.

Before:

- `CI` run `25098824685`: `Windows Agent Tests (Pester)` queue `761s`,
  execution `55s`; `Windows Agent Tests (Pester, hosted advisory)` skipped;
  `CI Success` queue `818s`, execution `3s`.
- `E2E Tests` run `25098824712`: `Windows E2E` queue `534s`, execution `225s`.

After:

- `CI` run `25111008847`: `Windows Agent Tests (Pester)` queue `13s`,
  execution `54s`; `Windows Agent Tests (Pester, hosted)` queue `13s`,
  execution `81s`; `CI Success` queue `163s`, execution `4s`.
- `E2E Tests` run `25111008912`: `E2E Summary` queue `14s`, execution `2s`;
  Windows and Linux target-platform lanes skipped because the diff was
  release-infrastructure-only.

## Pipeline Speed Baseline - 2026-05-01

Current evidence:

- `E2E Tests` run `25210255015` for commit
  `b792a7311c01411d4c1473b9af11d8b2dee8e020` succeeded in `9m00s` wall-clock.
  `Detect Relevant Changes` queued `2s` and executed `9s`; `Windows Student
Policy` queued `13s` and executed `522s`; `Linux Student Policy` queued `13s`
  and executed `459s`; `Windows E2E` and matrix `Linux E2E` were explicitly
  skipped; `E2E Summary` executed after the platform lanes in `3s`.
- `CI` run `25210255027` for the same commit succeeded in `1m32s`
  wall-clock. `Detect Relevant Changes` queued `2s` and executed `7s`;
  `Delivery Contracts (Node)` queued `17s` and executed `64s`; both Windows
  Pester lanes and Linux BATS were explicitly skipped by routing; `CI Success`
  queued behind the required job results for `89s` and executed `2s`.

Decision:

- Keep the current narrow Windows student-policy SSE groups. They already route
  high-confidence single-family request lifecycle, AJAX auto-allow,
  path-blocking, and exemption/schedule diffs without weakening full coverage
  for mixed, workflow, runtime, installer, lockfile, shared, or Windows-client
  changes.
- Do not add another destructive Windows lane or split the current pinned
  runner work. The latest representative run still shows the platform work
  itself dominates; additional concurrency on the same VM would weaken the
  target-platform signal.

Policy:

- Keep short Windows unit coverage on hosted Windows only while repeated hosted
  samples stay stable.
- Keep installed-client, DNS, service, and browser-policy evidence on the
  self-hosted Windows runner.

## Decision Rules

- Optimize from repeated representative samples, not one isolated fast or slow
  run.
- Treat GitHub artifact upload failures separately from endpoint behavior when
  local diagnostic files were created and client tests passed.
- Treat a runner that is offline, stuck busy, or unable to pick up jobs as
  runner infrastructure evidence.
- Treat endpoint install, DNS, policy, or self-update failures as product or
  client evidence unless runner health checks show the runner itself failed.
- Keep self-hosted runner usage restricted to trusted repository workflows.
- Treat hosted Windows cancellation after successful Pester output as runner
  infrastructure evidence. Because hosted is now required, `CI Success` must
  fail on that cancellation instead of accepting the Pester assertions alone.
- Keep the self-hosted Pester lane running on every Windows push even though
  `CI Success` does not wait for it. Hosted proves portable Windows capacity;
  self-hosted proves the pinned target platform. A commit needs a green run of
  both before it is published to the Windows canary ring.
- Return the self-hosted lane to `CI Success` if it catches a product defect that
  the hosted shards and the Windows E2E lanes miss.

## Windows Pester shard rebalance (Phase 8 C1)

Measured self-hosted AppControl shard durations from the progress artifacts
(`windows-pester-progress-*.json`):

| Run           | SHA        | Tag half (`AppControlShardA`)         | Remainder half |
| ------------- | ---------- | ------------------------------------- | -------------- |
| `37772525981` | `355f50de` | 507.2 s                               | 423.6 s        |
| `37738941329` | `2e0ec2d5` | 553.9 s                               | (not measured) |
| `37886766064` | `35e81d83` | killed at 825 s (the 29 tests passed) | 675.5 s        |

Neither half met the 70 % budget target (577.5 s of the 825 s single-file
budget) and the tag half crossed it. The plan now splits the heavy suite into
four measured partitions on shards 1-4 (`AppControlShardA1/A2/B1/B2`, sized
from the per-test times in the same artifacts: 243 s / 258 s / 211 s / 207 s on
a normal day, under half of the target even at the worst observed ~1.6x
slowdown) and spreads the remaining leaf suites over shards 5-6 (six-shard
matrix). Shard counts below six fail closed instead of recreating the
over-budget split, and a file timeout is reported as
`file timed out (<file>, <s>)` instead of the empty-array parameter-binding
error.

## Windows Pester shard budget (2026-11-20)

The remainder shards sit close to the 840 s budget after the Windows watchdog
suite grew. In run `44797149152` (SHA `f05c13bc`) shard 5/6 spent 823 s before
`Windows.Watchdog.Tests.ps1` and the per-file auto timeout clipped that file to
192 s; the suite was killed with `file exceeded 192s and was killed`. The same
file needed 225 s in the last green sample (`44526691212`, SHA `c06283bd`), so
the shard cannot finish inside 840 s once the preceding files slow down by a
few percent.

The self-hosted lane now uses `-TimeoutSeconds 1200` with a 25 min step and a
30 min job timeout, leaving the watchdog file its measured 240 s per-file
allowance. The budget increase does not add tests or relax assertions; it keeps
a genuinely hung file bounded by the per-file timeout.

2026-12-23: raised to `-TimeoutSeconds 1500` with a 30 min step and a 60 min job
timeout, and `-FileTimeoutSeconds 480` pinned, before `win11-pro-full` joined
the pool. On SHA `37064dbd` shard 5/6 took 897 s on `openpath-windows-105` (run
`51256414387`) and 1112 s on `win11-pro-full` (one direct run), where
`Windows.Update.Tests.ps1` used 225 s of its automatic 240 s.

## Runner Pester outside CI Success (2026-12-12)

The single self-hosted Windows runner was the CI constraint. Measured on main
pushes between 2026-12-01 and 2026-12-12:

- The runner was busy `46.6h`. The six self-hosted Pester shards took `29.9h`
  (64 %), one after another. The hosted shards run the same 2,737 tests in
  parallel (compared on run `48863097949`).
- `CI` took `59m` at the median and `86m` at p90. Without the self-hosted shards
  the slowest job finished at `11m` and `13m`.
- `Windows E2E` waited `14m` at the median and `58m` at p90 for the runner, so
  `E2E Tests` took `53m` and `72m`.
- The release quality gate needed more than its 90 minutes in 3 of 34 pushes.

The hosted shards did not miss a known product defect. From 2026-10-15 to
2026-12-12 both lanes reported on 107 run attempts, and only the self-hosted one
failed in 11: 4 runner infrastructure failures (checkout, artifact upload, a
Windows Update reboot), 4 watchdog-suite timeouts, 2 defects in the tests
themselves (fixed in `42afd931` and `1d60e90a`) and 1 without a retained log.
Hosted runs were often cancelled in November, before `32e02804`, so that month
compares less well. In December every test failure of the self-hosted lane except
the one fixed in `1d60e90a` also failed on hosted.

Change: the self-hosted shards moved to `windows-runner-pester.yml`. They still
start on every main push that touches Windows, but one shard queues at a time
(`max-parallel: 2`, one per pool runner), so the E2E jobs take a runner between shards.
`publish-windows-canary.yml` still requires them for the exact commit. Pull
requests no longer reach the self-hosted runner through this lane.

Expected from a replay of the December queue: `CI` at `11m` / `13m`, `E2E Tests`
at `29m` / `36m`, and the runner Pester verdict at `58m` / `68m`, about what it
took before. Measure again after about ten Windows pushes. The change failed if
the `CI` median stays above `15m`.

## Hosted Pester with eight shards (2026-12-13)

With the runner lane outside `CI Success`, hosted shards 5 and 6 set the length
of `CI`. In runs `49083312471`, `49021700520` and `49008179892` it took
`12m`-`13m`, the slower of the two shards finished last each time, and every
other job was done by `6m`. Shards 1-4 took about `1m30s`: each runs one
AppControl partition, while shards 5 and 6 shared the other 74 files.

Change: `ci.yml` runs eight hosted shards, so four of them share those files. A
replay of the per-file times from run `49083312471` puts the slowest at about
`7m`, for a `CI` of about `8m`. The runner lane keeps six shards: it runs one at
a time, so two more would only add job setup.

The same change removes about 150 s of waiting from four tests:
`Windows.ProxmoxWindowsLab` slept through simulated reboots (80 s, two tests),
`Windows.FirstVisitLane` waited out a 45 s measurement that asserted nothing, and
`Windows.Common.Mocked` sent DNS probes without a mock (24 s).

## Hosted Pester shard rebalance with measured weights (2026-12-14)

Eight shards did not fix the spread on their own. Round-robin over the 74
non-AppControl leaf suites still put the heaviest files in the same shard while
shards 1-4 finished their AppControl partition early. Per-shard wall clock from
the `windows-hosted-pester-progress-*.json` artifacts of the last two green
hosted runs:

| Run           | SHA        | Shards 1-4 (AppControl) | Shards 5-8 (remainder)    |
| ------------- | ---------- | ----------------------- | ------------------------- |
| `49251684621` | `cce776fb` | `50 / 40 / 43 / 54 s`   | `422 / 282 / 240 / 212 s` |
| `49256022353` | `dce4b694` | `68 / 71 / 41 / 62 s`   | `440 / 244 / 202 / 233 s` |

Worst measured suites, same two artifacts: `Windows.Decommission` 139 s,
`Windows.Update` 130 s, `Windows.Watchdog` 90 s, `Windows.Installer` 81 s,
`Windows.Update.Recovery` 71 s, `Windows.BrowserBoundaryProbe` 55 s,
`Windows.NativeHostParityProducers` 49 s. Everything else measured under 45 s.

Change: `WindowsPesterShardPlan.psm1` keeps the measured six-shard split for the
self-hosted lane and, for seven or more shards, schedules the same leaf suites
with Longest Processing Time first over a static table of those measured seconds
(default 5 s for a suite that is not measured yet, file name as tie-break). The
four AppControl partitions seed shards 1-4, so a hosted shard can run one tagged
partition and then a few untagged suites; the isolated runner now executes those
as separate runs and merges their NUnit XML into the shard result, keeping the
2,737-test total unchanged. Replaying both artifacts through the new plan puts
every hosted shard at about `181`-`186 s` of measured work (the weights are the
worst case of the two runs, so the real run should be lower).

The plan is still deterministic and fail-closed: shard counts of two to five
throw, both a missing and a duplicated leaf suite fail the plan test, and the
four partition tags appear exactly once each.

Follow-up: measure the next ten Windows pushes. The change failed if the hosted
`Windows Agent Tests (Pester, hosted)` job stays above 4 min at p90 or if any
shard reports a different test total.

## Self-hosted Pester shard rebalance (2026-12-26)

The self-hosted lane still used the older split: shards 1-4 ran only their
AppControl partition and shards 5 and 6 shared the other 99 files. Time of
`Run Windows Unit Tests` in the last runs (budget: 1500 s per shard):

| Run           | SHA        | Shards 1-4 (AppControl) | Shard 5  | Shard 6                              |
| ------------- | ---------- | ----------------------- | -------- | ------------------------------------ |
| `51811606405` | `ed2a0b5a` | `45`-`141 s`            | `1135 s` | `914 s`                              |
| `51859471284` | `c682f3cb` | `98`-`119 s`            | `905 s`  | `1458 s`                             |
| `51967474740` | `5f9d918c` | `38`-`144 s`            | `1120 s` | `1486 s`, `Windows.Watchdog` skipped |

In the last run no test of shard 6 failed: the budget ran out before
`Windows.Watchdog.Tests.ps1` started (`skipped-budget`).

Change: six shards now use the same Longest Processing Time plan as the hosted
lane, and the weights were measured again (worst of hosted runs `51811606390`,
`51859471234` and `51967474788`; suites under 8 s keep the 5 s default).
Heaviest suites: `Windows.Update` 181 s, `Windows.Decommission` 177 s,
`Windows.Installer` 167 s, `Windows.Watchdog` 138 s, `Windows.DnsEngineSwitch`
97 s, `Windows.ModuleContracts` 92 s. A replay of the self-hosted times of run
`51967474740` puts the slowest of the six shards at about `660 s`, and the
hosted times put every one of the eight at about `300 s`.

Measure again after the next Windows push. The change failed if a self-hosted
shard needs more than 1000 s.

## Windows runtime dead-time removal (2026-12-14)

Plan 2 of the Windows CI/CD roadmap removed dead waits inside Windows runtime
lanes and added an opt-in `node_modules` reuse for the persistent
`win11-pro-full` runner. Same `Windows Student Policy` lane and runner before
and after:

| Run           | SHA        | Job total | `Setup Node.js` | `Run Windows student-policy flow` | `Run Windows browser boundary probes` |
| ------------- | ---------- | --------: | --------------: | --------------------------------: | ------------------------------------: |
| `49127175357` | `06a988d4` |  `2046 s` |         `271 s` |                          `1141 s` |                               `537 s` |
| `49259660864` | `27415c50` |  `1213 s` |         `158 s` |                           `743 s` |                               `236 s` |
| `49265404732` | `31a5f941` |  `1331 s` |         `120 s` |                           `863 s` |                               `266 s` |
| `49284087418` | `9154d114` |  `1084 s` |           `3 s` |                           `740 s` |                               `270 s` |

Changes behind the deltas:

- `tests/e2e/ci/run-windows-browser-boundary-ci.ps1`: the temporary student
  grant no longer runs `icacls /T` over the whole checkout (`node_modules` and
  `.git`); only the ancestors are traversable and recursion stays inside
  `tests/e2e/ci`. The step dropped from `537 s` to `236`-`270 s` and stopped
  printing thousands of icacls lines.
- `tests/e2e/ci/run-windows-student-flow.ps1`: the product sslip chain probe
  used to resolve `probe.127.0.0.1.sslip.io` through Acrylic for the full 60 s
  window although default deny answers that unwhitelisted name with NXDOMAIN.
  The bounded probe checks the `127.0.0.2` fixture directly, Acrylic's
  service/listener/upstream config, and only asks Acrylic for a static sslip
  host that the installed whitelist actually contains. Step
  `Pin product sslip resolver upstream` measured `17.3`-`18.1 s` (was the 60 s
  loop plus regeneration); the run trace records the fixture and upstream
  notes without any `WARNING:` entry.
- `.github/actions/setup-node/action.yml` plus `windows-student-policy`: the
  persistent runner opts into `reuse-installed-deps`. The marker
  `node_modules/.openpath-lock-hash` holds the `package-lock.json` SHA-256 and
  the Node.js version; when both match, `npm ci` is skipped. The job keeps both
  dependency trees across checkouts (`clean: false`, then
  `git reset --hard HEAD` and
  `git clean -fdx -e node_modules -e tests/selenium/node_modules`). In
  `31a5f941` the reuse notice fired and `Install dependencies` took `0.7 s`,
  but `actions/setup-node@v6` still restored a ~690 MB npm cache tarball
  (`120 s`). `e044c3d2` cleared `cache`; `9154d114` also set
  `package-manager-cache: false` because setup-node v6 auto-enables npm caching
  from the `packageManager` field. `Setup Node.js` then took `3 s`.
  `Ensure-SeleniumDependencies` uses the same marker; `Install Selenium
dependencies` measured `0.05`-`2.5 s`.
  Every other Windows job that can land on `win11-pro-full` preserves the
  same two trees.
- The Windows Pester entry points import Pester `5.x` only: `win11-pro-full`
  also has `6.2.0` installed for `SYSTEM`, where the parameter-filtered mocks
  of `Windows.AppControl.Tests.ps1` fail.
- `windows/Uninstall-OpenPath.ps1` removes the Acrylic service with
  `sc.exe delete` (1060/1072 tolerated) after a 5 s stop bound instead of
  waiting `WaitForExit(120000)` on the blocking `AcrylicService.exe
/UNINSTALL` helper. Covered by Pester contracts; the self-hosted Windows E2E
  lane runs the uninstaller with `-KeepAcrylic`, so the saved time shows on lanes
  that perform a full uninstall (Desktop Survival, classroom canaries, customer
  uninstalls).
- `tests/e2e/ci/controllers/ProxmoxFirstVisit.ps1`: first-visit cleanup skips
  the in-guest uninstall when the snapshot rollback discards the disk and
  records `{ skipped: true, reason: 'snapshot-rollback' }`. The first real lab
  run after merge has not executed scenes yet (the auto-run guard marked the
  triggered runs superseded), so the `-8.6 min` lab saving is covered by
  Pester for both `restoreBaseline` paths and will be confirmed in the next
  nightly or manual dispatch.

Hosted `Windows Agent Tests (Pester)` and `Windows Runner Pester` stayed green
on `31a5f941`/`e044c3d2`; the first CI run on `27415c50` failed one Pester
contract in `Windows.Installer.Cleanup.Tests.ps1` that still required the
removed `/UNINSTALL` call, fixed in `31a5f941`. One `Windows E2E` job on
`31a5f941` failed the adapter-DNS check and passed on rerun without code
changes.

## Direct runner Pester lane (2026-12-19)

`npm run diagnostics:windows:direct` runs the isolated Pester runner as one
shard on VM 105. Three defects kept it from giving a verdict for a commit:

- One shard ran `Windows.AppControl.Tests.ps1` as a single file with the
  automatic `max(240 s, 3 x fair share)` = 240 s budget. The file needs about
  506 s, so it always timed out and none of its 147 tests reported. A single
  shard now runs the four `AppControlShard*` partitions as their own child runs,
  each with a 600 s floor unless `-FileTimeoutSeconds` is pinned (measured on
  VM 105: 119-143 s each).
- The lane's 900 s default budget was shorter than the suite. The pester mode
  now defaults to 2400 s; the whole suite took 1556-1620 s.
- Artifact reads asked the guest agent for up to 500000 characters (the results
  XML) or a whole binary file in one call. One call returned 250000 characters
  in 1.8 s, but 400000 made `qga guest-exec-status` time out every time, and the
  cleanup that followed deleted the overlay with the only copy of the results.
  Reads now go in 96 KiB base64 chunks, retry a transient stall, and a failed
  collection keeps the overlay. The results XML (1.2 MB) is collected whole.

With the fixes the lane reported 3221 passed, 0 failed and 1 skipped on
`2495f0ba` (the first-visit history check, which needs the git history the
overlay lacks).

## Remaining Optimization Questions

- Measure sustained queue pressure with the hosted Windows gate before adding
  paid Windows capacity.
- Split `windows-student-policy` into parallel SSE and fallback jobs only if the
  reduced fallback profile still leaves this lane as the workflow bottleneck.
- Consider browser-stack simplification separately from runner provisioning;
  replacing Selenium with Playwright is a larger product-test change, not a
  runner setup task.

## Pester lane selected by its own label (2026-12-31)

Measured from the Actions API for 2026-12-23 to 2026-12-30:

- The self-hosted Windows runners did 29.9 h of work, 19.3 h of it Pester.
- Windows jobs of `E2E Tests` waited 564 min behind Pester shards and 324 min
  behind other E2E jobs.
- 14 fully green Pester runs took 23-62 min of wall clock for 41-57 min of
  shard work.

Change: `windows-runner-pester.yml` selects its runners with the
`openpath-pester` label instead of `proxmox`, so an optional part-time runner
can join. That runner has neither `proxmox` nor `full-windows`, so it cannot
take E2E jobs. `max-parallel` stays at 2; with the part-time runner off, the
other runners take the shards as before.

Known limit: GitHub gives no priority between idle runners. If the part-time
runner disappears mid-shard, that shard fails and must be rerun before
publishing a canary for that SHA.

Follow-up: compare after about ten Windows pushes.

## Lab runner queue (2026-12-31)

Measured from the Actions API for 2026-12-17 to 2026-12-31 on
`openpath-linux-102`, the only runner that controls the Proxmox labs:

- It did 67 h of work: 38.9 h Windows First Visit Lab, 19.0 h Windows Desktop
  Survival and 8.9 h WEDU captive portal lab.
- Its jobs waited 27.8 h in the queue. The WEDU labs that a release dispatches
  waited 8.6 h of them, up to 125 min.
- GitHub started the two 02:17 UTC cron runs between 07:49 and 09:53 UTC on all
  15 days. The first-visit nightly takes about two hours.
- Three automatic first-visit runs found no relevant change because they diffed
  against a commit whose own lane run was skipped (heads `43131e23`, `47a1a752`
  and `04d167c0`). The next nightly covered those changes.

Change: a timer outside GitHub dispatches both nightlies at 03:30 Europe/Madrid,
automatic and nightly first-visit runs give way to the WEDU lab for five minutes,
and the first-visit diff base must be a commit that the lane evaluated. Replaying
the same jobs with the first two changes gives 12.2 h of waiting, 1.1 h of it for
the WEDU labs of a release.

Do not add a second runner for these labs yet. The WEDU lab and Windows Desktop
Survival both roll back VM 110 but take different host locks, so only the single
runner keeps them apart.

Follow-up: compare after two weeks.
