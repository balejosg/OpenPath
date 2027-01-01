# Windows AGENTS.md

PowerShell endpoint agent: local DNS engine (`openpathd` service or Acrylic DNS Proxy), Windows Firewall, Task Scheduler automation, browser-extension rollout, and a unified CLI in `OpenPath.ps1`.

## Structure

- `lib/DNS.psm1`: DNS engine operations (engine record, switch, Acrylic install/config/runtime)
- `lib/Firewall.psm1`: outbound DNS firewall policy
- `lib/Browser*.psm1`: Firefox/Chromium policy and staged artifact handling
- `lib/Services.psm1`: scheduled task registration and status
- `lib/Common.psm1`: shared config, logging, enrollment, and self-update helpers
- `OpenPath.ps1`: operator CLI (`status`, `update`, `health`, `doctor`, `self-update`, `enroll`, `rotate-token`, `restart`)
- `Install-OpenPath.ps1`: bootstrap/install flow
- `Uninstall-OpenPath.ps1`: cleanup/removal flow
- `scripts/Pre-Install-Validation.ps1`: machine readiness checks
- `scripts/Enroll-Machine.ps1`: classroom enrollment helper

## DNS Engine

`data\dns-engine.json` says which engine serves DNS; missing or unreadable means
Acrylic. Read it on every call, because resident processes outlive a switch, and
use the engine-neutral operations in `lib/internal/DNS.AgentService.ps1`. While
`phase` is `switching` only the switch step (`internal/AgentService.Build.ps1`)
may start, stop or restart an engine. A switched machine keeps Acrylic's files,
so no check may treat them as evidence of the policy. End-to-end harnesses use
`tests/e2e/ci/windows-dns-engine.ps1` for the same rules. Operator view:
`TROUBLESHOOTING.md`.

## Module Map

Modules in `lib/`:

- `lib/AppControl.psm1`: Applies AppLocker policy for non-admin users on managed endpoints across the selected Group Policy or MDM channel.
- `lib/AppControl.Transaction.psm1`: serialized AppLocker mutation journal (machine-wide lock, durable journal with channel metadata, recovery inspection).
- `lib/AppControl.WindowsRuntime.psm1`: Windows AppX/AppLocker runtime discovery; observation-only.
- `lib/Browser.psm1`: manages Firefox and Chrome/Edge policies.
- `lib/Browser.Common.psm1`: OpenPath browser common helpers for Windows.
- `lib/Browser.Diagnostics.psm1`: OpenPath browser diagnostics for Windows.
- `lib/Browser.EnforcementDecision.psm1`: OpenPath pure browser enforcement decisions for Windows.
- `lib/Browser.EnforcementStatus.psm1`: OpenPath browser enforcement status for Windows.
- `lib/Browser.FirefoxConfig.psm1`: OpenPath Firefox network autoconfig for Windows.
- `lib/Browser.FirefoxNativeHost.psm1`: OpenPath Firefox native host helpers for Windows.
- `lib/Browser.FirefoxPolicy.psm1`: OpenPath Firefox managed extension policy helpers for Windows.
- `lib/Browser.Inventory.psm1`: OpenPath browser inventory for Windows.
- `lib/Browser.ReadinessFacts.psm1`: OpenPath browser request readiness fact collectors for Windows.
- `lib/Browser.RequestReadiness.psm1`: OpenPath browser request readiness facts for Windows.
- `lib/CaptivePortal.psm1`: detects captive portals and manages temporary fail-open mode.
- `lib/Common.psm1`: shared functions for all OpenPath components and configuration paths.
- `lib/DNS.psm1`: manages the local DNS engine and the Acrylic DNS Proxy configuration and service.
- `lib/Firewall.psm1`: manages Windows Firewall rules to prevent DNS bypass.
- `lib/Network.psm1`: host network-adapter controls complementary to DNS sinkhole and firewall policy.
- `lib/PolicyStore.psm1`: single write path for OpenPath values under HKLM\SOFTWARE\Policies (local GPO merge, registry mirror, owner refusal).
- `lib/RequestSetup.State.psm1`: OpenPath Windows request setup state helpers.
- `lib/ScriptBootstrap.psm1`: centralizes standalone script initialization for PowerShell entrypoints.
- `lib/Services.psm1`: manages Task Scheduler tasks for periodic updates.
- `lib/Update.Runtime.psm1`: OpenPath Windows update runtime helpers.

Leaf helpers in `lib/internal/` (only modules with a top-of-file header have a description here):

- `internal/AcrylicConfigWriter.ps1`
- `internal/AcrylicHostsModel.ps1`
- `internal/AcrylicHostsRenderer.ps1`
- `internal/AgentPublicState.ps1`: student-readable projections of the captive-portal and DNS failure-mode states for the unelevated native host.
- `internal/AgentReleaseSignature.ps1`: signed canary agent release verification (leaf helper, no module state).
- `internal/AgentService.Build.ps1`: the switch between the Acrylic and `openpathd` DNS engines (ensure, recovery, fallback) and the trust checks for the staged binary and its scripts.
- `internal/AgentUpdate.Transaction.ps1`: agent update transaction core (paths, durable file primitives, journal reader, recovery state, rollback/quarantine rules).
- `internal/AppControl.Catalog.Generated.ps1`: generated catalog data; do not edit by hand, run `npm run contract:constants`.
- `internal/AppControl.Catalog.ps1`: AppControl catalog normalization, never-approvable filtering, and classroom list hash.
- `internal/AppControl.Channel.ps1`: AppControl delivery channel selection (GroupPolicy, Mdm or None) and MDM switch parsing; the MDM channel defaults on only on Windows Home without AppLocker commands, and `appControlMdmChannelEnabled` always overrides it.
- `internal/AppControl.ClassroomState.ps1`: classroom free/class state file and desired-state resolution.
- `internal/AppControl.Grace.ps1`: per-process grace ledger, per-student status files, PID-verified forced close, and a reserve notice in sessions without the tray icon.
- `internal/AppControl.MdmChannel.ps1`: local MDM WMI bridge (AppLocker Exe/Script/Appx instances) and the one-use SYSTEM executor helper.
- `internal/AppControl.Posture.ps1`: AppControl posture: intent, observation, verdict, and profile match; leaf helper, never writes.
- `internal/Browser.FirefoxDiscovery.ps1`: which installed `firefox.exe` counts as Firefox Release; shared by the Firefox policy module and the installer.
- `internal/CapabilityStorage.ps1`
- `internal/CaptivePortal.AcrylicPolicyTransaction.ps1`
- `internal/CaptivePortal.DiagnosticsDiscovery.ps1`
- `internal/CaptivePortal.RecoveryRunner.ps1`: SYSTEM-side captive-portal recovery queue runner.
- `internal/CaptivePortal.RecoveryTransition.ps1`
- `internal/CaptivePortal.StateFiles.ps1`: single owner of the captive-portal state-file read and of state timestamp parsing.
- `internal/Cleanup.AppControl.ps1`: shared, dependency-free leaf that removes OpenPath-managed AppLocker rules, MDM bridge instances and restricted group.
- `internal/Cleanup.Artifacts.ps1`: shared, dependency-free leaf that removes hosts valve blocks, failure-mode artifacts, browser policies, registry keys, and policy-store entries.
- `internal/Cleanup.ProcessesAndTasks.ps1`: shared, dependency-free leaf that stops OpenPath processes and removes agent scheduled tasks.
- `internal/Common.Config.ps1`
- `internal/Common.Domains.Catalog.ps1`: single owner of the static Windows domain catalogs.
- `internal/Common.Domains.ps1`
- `internal/Common.Http.Assembly.ps1`
- `internal/Common.Http.Health.ps1`
- `internal/Common.Http.Version.ps1`
- `internal/Common.Http.Whitelist.ps1`
- `internal/Common.Http.ps1`
- `internal/Common.Integrity.ps1`
- `internal/Common.MachineToken.ps1`: single owner of machine-token extraction from a tokenized whitelist URL.
- `internal/Common.Network.ps1`
- `internal/Common.Redaction.ps1`
- `internal/Common.System.ps1`
- `internal/Common.Update.ps1`: stops long-lived agent processes so tasks start them on the updated tree.
- `internal/Common.Whitelist.Sections.ps1`: single owner of the `whitelist.txt` `## section` wire-format parser.
- `internal/Common.Whitelist.ps1`
- `internal/DNS.Acrylic.Config.ps1`
- `internal/DNS.Acrylic.Install.ps1`
- `internal/DNS.Acrylic.Restart.ps1`: Acrylic restart entry point (logging, change detection, restart lock).
- `internal/DNS.Acrylic.Service.ps1`
- `internal/DNS.AdapterSnapshot.ps1`: single owner of adapter DNS snapshot and restore logic.
- `internal/DNS.AgentService.ps1`: active DNS engine record, `openpathd` client and engine-neutral DNS operations.
- `internal/DNS.ControlPlaneValve.ps1`
- `internal/DNS.Diagnostics.ps1`
- `internal/DNS.ProxyHealth.ps1`
- `internal/Decommission.ps1`: remote machine decommission agent side (server directive, hardened directory, detached runner).
- `internal/EndpointHealth.ps1`
- `internal/EndpointLocks.ps1`: single owner of the machine-wide endpoint mutexes and lock ordering.
- `internal/EndpointPolicyState.ps1`
- `internal/EndpointPosture.ps1`: reads live protection and reports contradictions with classroom state.
- `internal/EndpointStateReconciler.ps1`
- `internal/Firewall.Catalog.ps1`
- `internal/Firewall.Policy.ps1`
- `internal/Firewall.State.ps1`
- `internal/Firewall.Teardown.ps1`: single owner of reverting OpenPath firewall state.
- `internal/LocalGroupMembers.ps1`: single owner of local group member reads, with an ADSI fallback for unresolvable SIDs.
- `internal/NativeHost.Actions.Bootstrap.ps1`
- `internal/NativeHost.Actions.CaptivePortal.ps1`
- `internal/NativeHost.Actions.MessageDispatch.ps1`
- `internal/NativeHost.Actions.RuntimeDependency.ps1`
- `internal/NativeHost.Actions.Shared.ps1`
- `internal/NativeHost.Actions.ps1`: thin loader; load order Bootstrap -> Shared -> RuntimeDependency -> CaptivePortal -> MessageDispatch.
- `internal/NativeHost.ArtifactCatalog.ps1`
- `internal/NativeHost.Build.ps1`: compiled Firefox native host build, health check, and manifest.
- `internal/NativeHost.CaptivePortalRecoveryQueue.ps1`
- `internal/NativeHost.Protocol.ps1`
- `internal/NativeHost.State.ps1`: guards loading the whitelist parser in contexts that imported Common.
- `internal/Network.BridgeFilters.ps1`: bridged-adapter mode of virtual machines.
- `internal/Network.VmInternet.ps1`: cuts or allows Internet and USB of VirtualBox guests (`config.vmInternet`): firewall rules per VirtualBox program, VirtualBox USB drivers, take-back of captured adapters; a machine that keeps one for two minutes is closed after an on-screen notice. Reconciled by the update cycle and, every minute, the watchdog; also loaded by `Firewall.psm1` and the installer cleanup, so it only defines functions.
- `internal/OpenPathConfig.Model.ps1`: config model helpers, including brand name and brand icon path cleaning and fallbacks.
- `internal/PolicyStore.Owner.ps1`: Windows policy owner detection (RSoP, local Registry.pol, MDM, registry).
- `internal/PolicyStore.RegistryPol.ps1`: Registry.pol (PReg) and gpt.ini codec for the local GPO store.
- `internal/RotateToken.Compat.ps1`
- `internal/RuntimeDependency.Overlay.ps1`
- `internal/RuntimeDependency.Policy.ps1`
- `internal/RuntimeDependency.Protocol.ps1`
- `internal/RuntimeDependency.Queue.ps1`
- `internal/RuntimeDependency.Worker.ps1`: resident SYSTEM worker that applies runtime dependency queue batches in-process.
- `internal/ScheduledTaskCatalog.ps1`
- `internal/Services.TaskBuilders.ps1`
- `internal/SessionProcess.ps1`: runs one executable from SYSTEM as the user of an interactive session, or shows that user a message (C# compiled on first use).
- `internal/Sse.Coalescer.ps1`: SSE update coalescer mirroring `linux/lib/sse-update-coalescer.sh`.
- `internal/TaskRunner.ps1`
- `internal/Tray.Build.ps1`: tray executable build and lifecycle; compiles the configured brand name and icon into the executable; optional for enforcement.
- `internal/Update.Script.Apply.ps1`
- `internal/Update.Script.Config.ps1`
- `internal/Update.Script.Rollback.ps1`
- `internal/Watchdog.CaptivePortalPolicy.ps1`
- `internal/Watchdog.FailCount.ps1`
- `internal/Watchdog.Runtime.ps1`
- `internal/WindowsRoot.ps1`

## Checks That Will Fail If You Skip Them

Run from the OpenPath repo root; each command exists in `OpenPath/package.json` or the referenced script.

- `npm run check:ps-culture` -- after editing any `.ps1`/`.psm1`; flags unsafe `[DateTime]::Parse` calls, which swap day and month on `d/M` locales.
- `npm run windows:recovery-core:check` -- after editing `windows/lib/internal/EndpointLocks.ps1`, `windows/lib/internal/AgentUpdate.Transaction.ps1`, or the embedded copy in `windows/scripts/Recover-OpenPathAgentUpdate.ps1`; run `npm run windows:recovery-core` to resync.
- `npm run contract:constants:check` -- after editing `shared/contracts/whitelist-format.contract.json` or the generated constants (`shared/src/contract-constants.ts`, `linux/lib/common-contract-constants.sh`); run `npm run contract:constants` to resync.
- `pwsh -NoProfile -File tests/e2e/ci/test-windows-powershell-syntax.ps1 -Root .` -- after editing Windows PowerShell sources; parses under PowerShell 7 without executing them. On Windows also run `powershell.exe -NoProfile -ExecutionPolicy Bypass -File tests/e2e/ci/test-windows-powershell-syntax.ps1 -Root .` for PowerShell 5.1 compatibility (Windows CI runs both).
- `pwsh -NoProfile -Command "Invoke-Pester -Path windows/tests/Windows.<Suite>.Tests.ps1"` -- validate each changed Pester test file in its own isolated process, one file at a time and never in parallel. Do not treat a single-process full-suite run on Linux as authoritative: earlier files leak Windows-only globals and named mutexes collide across parallel files. CI runs the six isolated shards on Windows via `run-windows-pester-isolated.ps1`.
- `npm run diagnostics:windows:direct -- --source-mode local-overlay --dirty` -- Windows-targeted endpoint, browser-policy, or runtime hypotheses; requires the self-hosted Windows runner and is remote/slow (10+ min). `--dirty` ships the uncommitted tree and is not evidence for a commit.

## Conventions

- use approved PowerShell verbs
- keep parameters PascalCase and validated
- prefer shared helpers in `lib/` over duplicating logic in installers/scripts
- use structured warnings/errors rather than ad hoc output for control flow

`Write-Host` is acceptable for operator-facing CLI/install output in this repo; do not use it as a substitute for reusable logging or testable control flow.

## Verification

```powershell
.\scripts\Pre-Install-Validation.ps1
Invoke-Pester -Path tests\Windows.<Suite>.Tests.ps1   # one file per process
```

Use targeted browser and rollout tests under `windows/tests/` when touching Firefox/Chromium policy paths, scheduled tasks, or enrollment/self-update behavior.

## Anti-Patterns

- hardcoded filesystem locations when `$OpenPathRoot` or helper functions already exist
- duplicate enrollment or self-update logic outside shared modules
- changing scheduled task or firewall naming without updating tests
