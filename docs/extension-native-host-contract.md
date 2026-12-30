# Extension <-> Native Host Message Contract

> Status: maintained
> Applies to: OpenPath repository
> Last verified: 2026-12-20
> Source of truth: `docs/extension-native-host-contract.md` -- update this file whenever a message type is added, removed, or its payload changes.

## Purpose

The OpenPath Firefox extension communicates with the unified Rust native host
(`openpath-native-host`) on Windows and Linux; the Windows PowerShell host remains the parity
reference and the fallback when no prebuilt executable is available. The native host performs
operations the extension cannot: reading the local whitelist, checking domain policy, triggering
whitelist updates, and probing captive portals.

This document covers the full set of message types exchanged between the extension and the native
host. It does **not** cover internal extension messages (background <-> blocked-page / popup) that
are handled entirely inside the extension; those are defined in
`firefox-extension/src/lib/blocked-screen-contract.ts` and dispatched by
`firefox-extension/src/lib/background-message-handler.ts`.

## Transport

- Protocol: [browser native messaging](https://developer.mozilla.org/en-US/docs/Mozilla/Add-ons/WebExtensions/Native_messaging)
- API: `browser.runtime.sendNativeMessage()` / `browser.runtime.connectNative()`
- Framing: 4-byte little-endian length prefix followed by UTF-8 JSON (standard native-messaging wire format)
- Windows host entry point: `windows/scripts/OpenPath-NativeHost.ps1` (PowerShell reference and fallback); on installed machines the registered host is the prebuilt `OpenPath-NativeHost.exe` from the unified Rust workspace (`rust/crates/openpath-native-host` and `rust/crates/openpath-core`); framing in `windows/lib/internal/NativeHost.Protocol.ps1::Read-NativeMessage` / `Write-NativeMessage` and the identical Rust reader/writer in `rust/crates/openpath-native-host/src/host.rs`
- Linux host entry point: the static musl `openpath-native-host` binary installed at `/usr/local/bin/openpath-native-host` (same Rust workspace); the legacy Python host and overlay were retired in Phase 1
- Dispatch: `windows/lib/internal/NativeHost.Actions.ps1::Handle-Message` -> `Invoke-NativeHostMessageAction`; the Rust host implements the same dispatch table and shared policy in `openpath-core`

Every response includes at minimum `{ success: boolean }`. Errors add `{ error: string }`.

### Prebuilt Windows host (Phase 5/8)

The classroom AppLocker boundary denies `powershell.exe`/`pwsh.exe` to the
restricted student, which blocked the PowerShell host. The unified Rust host
ships as a prebuilt executable under `windows/native-host/prebuilt/` with its
prebuilt metadata (`sourceSha256`, `executableSha256`, `version`), and the API
Docker image builds the same prebuilt binary for self-update. The installer
verifies the hash against the payload manifest, registers the executable only
after a framed `ping` health check, and prefers a valid Authenticode-signed
prebuilt when the signing channel is active; the PowerShell/cmd host stays as
the registered fallback whenever no prebuilt is available or the health check
fails. C# is never compiled for the native host on the endpoint (the tray
source still uses the in-box compiler helpers). The wire format, action names,
response shapes, `protocolVersion`, capability list, id echo and the per-user
`native-host.log` lines are identical, and
`windows/tests/Windows.NativeHostParity.Tests.ps1` compares both hosts action by
action on Windows. See
[`design/windows-native-host-under-appcontrol.md`](design/windows-native-host-under-appcontrol.md).

### Persistent transport (Phase 2C)

The background keeps **one long-lived `connectNative` port** per browser
session. Opening it removes the per-message native host cold start measured in
Phase 2B (1.2-2.5 s per `sendNativeMessage`, up to 7 s for the first one after
login) and lets the host answer many messages from one process.

- On connect, the extension probes the host with a `ping` carrying a monotonic
  `id` (probe timeout 10 s to cover a cold start). A host that answers with
  `protocolVersion` >= 2 and `capabilities` is served over the port; a host
  without capabilities keeps the historical one-shot behavior exactly (same
  budgets, same messages).
- Capabilities announced by `ping`:
  - `runtime-dependency-enqueue`
  - `runtime-dependency-check-batch`
  - `message-id-echo`
  - `navigation-policy` (announced whatever the retirement switches say; see
    _Navigation policy_)
  - `runtime-dependency-auto-reload`
- Actions served over the port: `ping`,
  `allow-local-runtime-dependency(-batch)` with `mode: "enqueue"`,
  `check-local-runtime-dependency` (batch) and the cheap periodic reads
  (`get-policy-version`, `get-blocked-paths`, `get-blocked-subdomains`,
  `get-allowed-paths`, `get-navigation-policy`). Everything else (`check`, `update-whitelist`,
  captive-portal recovery, `get-config`, `get-machine-token`, ...) stays
  one-shot so a slow action never blocks the port.
- Requests over the port are correlated by the echoed `id`; a request timeout
  (3 s) tears the port down and the extension reconnects with exponential
  backoff (1 s .. 30 s) while in-flight dependency work is redone through the
  one-shot path.
- **Retirement switch (no new XPI required):** setting
  `runtimeDependencyPersistentTransportDisabled: true` in the Windows agent
  config (`data\config.json`) or writing `disabled` in
  `/etc/openpath/runtime-dependency-persistent-transport.conf` makes the host
  stop announcing `runtime-dependency-enqueue` and
  `runtime-dependency-auto-reload`; the extension then behaves like the legacy
  one-shot client. Default: announced. The native host reads these files from
  its derived installation paths; environment variables do not change them.
- Poll-style actions (`check` batch, policy/subdomain/path reads) are logged as
  aggregates (once per minute or per 500 messages) plus state transitions, not
  one line per message.

### Host paths, environment and test descriptor

The Rust host decides its files from its own executable directory, not from the
environment:

- **Windows layout** (`cfg!(windows)`, or `native-state.json` / `whitelist.txt`
  beside the executable): the executable lives in
  `<root>\browser-extension\firefox\native`; the host root is `<root>` and
  durable files live under `<root>\data`.
- **Linux layout**: the fixed system paths are `/etc/openpath`,
  `/var/lib/openpath`, `/run/openpath/agent.sock`,
  `/usr/local/bin/openpath-update.sh` and
  `/tmp/openpath-native-host-update.lock`. The whitelist uses
  `/var/lib/openpath/whitelist.txt`, falling back to
  `/etc/openpath/whitelist.txt` when only that file exists.
- If the executable directory cannot be determined, the host writes an error
  to stderr and exits non-zero.
- The host does not read `OPENPATH_*`, `CAPTIVE_PORTAL_*`, `COMPUTERNAME`,
  `HOSTNAME` or `SystemRoot` to make decisions. `LOCALAPPDATA`, `TEMP`,
  `XDG_DATA_HOME`, `XDG_STATE_HOME` and `HOME` are read only to choose where
  the per-user log and browser-activity heartbeat are written.
- The Windows computer name comes from `GetComputerNameExW` (NetBIOS); on
  Linux it comes from `/proc/sys/kernel/hostname`. The `schtasks.exe` folder
  comes from `GetSystemWindowsDirectoryW`, never `SystemRoot`.

Tests use a fixture descriptor, `openpath-native-host.fixture.json`, placed
next to the executable in the test fixture. It is never installed or published.
All fields are optional:

| Field                                              | Effect                                                 |
| -------------------------------------------------- | ------------------------------------------------------ |
| `root`                                             | Absolute path prefixed to every fixed Linux path above |
| `dnsLookup`, `portalProbe`                         | `false` disables DNS lookups or portal probing         |
| `updateTimeoutMs`, `readyTimeoutMs`, `readyPollMs` | Fixed wait budgets/timings                             |
| `logPath`, `activityPath`                          | Log and browser-activity file paths                    |

If the descriptor exists but is not valid JSON, contains an unknown field, or
`root` is not absolute, the host writes an error to stderr and exits non-zero.
A valid descriptor adds one line to the log. The subcommands
`runtime-dependency-overlay`, `--version` and `--health-check` neither read nor
depend on the descriptor. This mechanism is safe because writing beside the
installed executable already lets an attacker replace the executable itself.

The Windows PowerShell fallback (`windows/scripts/OpenPath-NativeHost.ps1`)
applies the same rule to its own process before loading any file: it deletes
every `OPENPATH_*` and `CAPTIVE_PORTAL_*` variable, sets `PSModulePath` to
`$PSHOME\Modules` (plus the Windows PowerShell modules folder on Windows),
rebuilds `SystemRoot`/`WINDIR` from the parent of
`[System.Environment]::SystemDirectory`, rebuilds `Path` from that
`SystemDirectory` and its parent, fixes `PATHEXT` to
`.COM;.EXE;.BAT;.CMD`, rebuilds `COMPUTERNAME` from .NET on Windows, and then
sets `OPENPATH_WINDOWS_ROOT` to the root it derived from `$PSCommandPath` for
the helpers it loads.

---

## Message Types

| Message type                           | Direction         | Payload fields (request -> response)                                                                                                                                                                                                                                                                                                                                                                                                  | TS definition (file:symbol)                                                                                                                                                                                                               | PS handler (file:function)                                                                                                                                                                                                                                                                                                                                 |
| -------------------------------------- | ----------------- | ------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------- | ----------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------- | ---------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------- | --------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------- |
| `ping`                                 | Extension -> Host | Request: `{ id?: number }` / Response: `{ success, action: 'ping', message: 'pong', version, protocolVersion: number, capabilities: string[] }` (the `id` is echoed back when supplied; capabilities as listed under _Persistent transport_)                                                                                                                                                                                          | `firefox-extension/src/lib/native-messaging-client.ts::isAvailable` (sends `{ action: 'ping' }`)                                                                                                                                          | `windows/lib/internal/NativeHost.Actions.MessageDispatch.ps1::Invoke-NativeHostMessageAction` (`'ping'` branch)                                                                                                                                                                                                                                            |
| `get-hostname`                         | Extension -> Host | Request: _(none)_ / Response: `{ success, action: 'get-hostname', hostname: string }`                                                                                                                                                                                                                                                                                                                                                 | `firefox-extension/src/lib/native-messaging-client.ts` (called via `sendMessage({ action: 'get-hostname' })` in `background-runtime.ts`)                                                                                                  | `windows/lib/internal/NativeHost.Actions.MessageDispatch.ps1::Invoke-NativeHostMessageAction` (`'get-hostname'` branch)                                                                                                                                                                                                                                    |
| `get-machine-token`                    | Extension -> Host | Request: _(none)_ / Response: `{ success, action: 'get-machine-token', token: string }` or `{ success: false, error }`                                                                                                                                                                                                                                                                                                                | `firefox-extension/src/lib/native-messaging-client.ts` (called via `sendMessage({ action: 'get-machine-token' })` in `background-runtime.ts`)                                                                                             | `windows/lib/internal/NativeHost.Actions.MessageDispatch.ps1::Invoke-NativeHostMessageAction` (`'get-machine-token'` branch)                                                                                                                                                                                                                               |
| `get-config`                           | Extension -> Host | Request: _(none)_ / Response: `{ success, action: 'get-config', apiUrl, requestApiUrl, fallbackApiUrls, hostname, machineToken, whitelistUrl }` or `{ success: false, error }`                                                                                                                                                                                                                                                        | `firefox-extension/src/lib/config-storage-native.ts::NativeConfigMessageSender` (type alias for `(msg: { action: 'get-config' }) => Promise<unknown>`)                                                                                    | `windows/lib/internal/NativeHost.Actions.MessageDispatch.ps1::Invoke-NativeHostMessageAction` (`'get-config'` branch)                                                                                                                                                                                                                                      |
| `get-blocked-paths`                    | Extension -> Host | Request: _(none)_ / Response: `{ success, action: 'get-blocked-paths', ... }`                                                                                                                                                                                                                                                                                                                                                         | `firefox-extension/src/lib/background-runtime.ts` (sends `{ action: 'get-blocked-paths' }` via `nativeMessagingClient.sendMessage`)                                                                                                       | `windows/lib/internal/NativeHost.Actions.Shared.ps1::Get-NativeHostBlockedPathResponse` (invoked from `Invoke-NativeHostMessageAction` `'get-blocked-paths'` branch)                                                                                                                                                                                       |
| `get-blocked-subdomains`               | Extension -> Host | Request: _(none)_ / Response: `{ success, action?: 'get-blocked-subdomains', subdomains?, count?, hash?, mtime?, source?, error? }`                                                                                                                                                                                                                                                                                                   | `firefox-extension/src/lib/native-messaging-client.ts::NativeBlockedSubdomainsResponse` (response interface)                                                                                                                              | `windows/lib/internal/NativeHost.Actions.Shared.ps1::Get-NativeHostBlockedSubdomainResponse` (invoked from `Invoke-NativeHostMessageAction` `'get-blocked-subdomains'` branch)                                                                                                                                                                             |
| `check`                                | Extension -> Host | Request: `{ action: 'check', domains: string[], error?: string, source?: string }` / Response: `{ success, results: NativeCheckResult[] }` where each result adds `{ policy_decision: 'allowed' \| 'blocked' \| 'unknown', policy_reason, policy_version }` and preserves `{ domain, in_whitelist, policy_active, portal_recovery_eligible?, portal_recovery_signal?, resolves?, resolved_ip?, error? }`                              | `firefox-extension/src/lib/native-messaging-client.ts::NativeCheckResponse`, `NativeCheckResult`, `checkDomains()`                                                                                                                        | `windows/lib/internal/NativeHost.Actions.MessageDispatch.ps1::Invoke-NativeHostCheckAction`                                                                                                                                                                                                                                                                |
| `get-policy-version`                   | Extension -> Host | Request: `{ action: 'get-policy-version' }` / Response: `{ success: true, action, version }` or `{ success: false, error }`. The opaque revision identifies the same local inputs used by `check`.                                                                                                                                                                                                                                    | `firefox-extension/src/lib/background-tab-reconciliation.ts::NativePolicyVersionResponse`                                                                                                                                                 | `windows/lib/internal/NativeHost.Actions.MessageDispatch.ps1::Invoke-NativeHostMessageAction` (`'get-policy-version'` branch)                                                                                                                                                                                                                              |
| `get-navigation-policy`                | Extension -> Host | Request: `{ action: 'get-navigation-policy', domains: string[] }` / Response: `{ success: true, action, results: [{ domain, embedded_only: boolean, policy_version }] }`. See _Navigation policy_.                                                                                                                                                                                                                                    | `firefox-extension/src/lib/native-messaging-client.ts::getNavigationPolicy`, `NavigationPolicyVerdict`                                                                                                                                    | Windows: `windows/lib/internal/NativeHost.Actions.MessageDispatch.ps1::Invoke-NativeHostNavigationPolicyAction`; unified Rust: `rust/crates/openpath-native-host/src/host.rs::navigation_policy_action`                                                                                                                                                    |
| `update-whitelist`                     | Extension -> Host | Request: `{ action: 'update-whitelist', domains?: string[] }` / Response: `{ success }`                                                                                                                                                                                                                                                                                                                                               | `firefox-extension/src/lib/native-messaging-client.ts::requestLocalWhitelistUpdate`                                                                                                                                                       | `windows/lib/internal/NativeHost.Actions.RuntimeDependency.ps1::Invoke-UpdateTask` (invoked from `Invoke-NativeHostMessageAction` `'update-whitelist'` branch)                                                                                                                                                                                             |
| `allow-local-runtime-dependency`       | Extension -> Host | Request: `{ action: 'allow-local-runtime-dependency', anchorHost: string, dependencyHost: string, requestType: string, mode?: 'blocking'                                                                                                                                                                                                                                                                                              | 'enqueue', id?: string }`/ Response:`{ success, action: 'allow-local-runtime-dependency', anchorHost?, dependencyHost?, requestType?, skipped?, reason?, runtimeDependencyState?: 'ready' \| 'pending' \| 'denied' \| 'error', queued? }` | `firefox-extension/src/lib/runtime-dependency-protocol.ts::RUNTIME_DEPENDENCY_ACTIONS.allowLocal`; `firefox-extension/src/lib/native-messaging-client.ts::sendSingleLocalRuntimeDependency`                                                                                                                                                                | `windows/lib/internal/NativeHost.Actions.RuntimeDependency.ps1::Invoke-NativeHostLocalRuntimeDependencyAction` (invoked via `$script:OpenPathRuntimeDependencyActionAllowLocal`); constant defined in `windows/lib/internal/RuntimeDependency.Protocol.ps1`           |
| `allow-local-runtime-dependency-batch` | Extension -> Host | Request: `{ action: 'allow-local-runtime-dependency-batch', entries: LocalRuntimeDependencyInput[], mode?: 'blocking'                                                                                                                                                                                                                                                                                                                 | 'enqueue', id?: string }`/ Response:`{ success, action: 'allow-local-runtime-dependency-batch', results?: NativeResponse[] }`                                                                                                             | `firefox-extension/src/lib/runtime-dependency-protocol.ts::RUNTIME_DEPENDENCY_ACTIONS.allowLocalBatch`; `firefox-extension/src/lib/native-messaging-client.ts::flushRuntimeDependencyBatch`                                                                                                                                                                | `windows/lib/internal/NativeHost.Actions.RuntimeDependency.ps1::Invoke-NativeHostLocalRuntimeDependencyBatchAction` (invoked via `$script:OpenPathRuntimeDependencyActionAllowLocalBatch`); constant defined in `windows/lib/internal/RuntimeDependency.Protocol.ps1` |
| `check-local-runtime-dependency`       | Extension -> Host | Request: `{ action: 'check-local-runtime-dependency', anchorHost: string, dependencyHost: string, entries?: { anchorHost: string, dependencyHost: string }[], id?: string }` / Response: `{ success, action: 'check-local-runtime-dependency', ready: boolean, runtimeDependencyState?, expiresAt? }` (batch form answers `{ success, count, results: [{ anchorHost, dependencyHost, ready, runtimeDependencyState, expiresAt? }] }`) | `firefox-extension/src/lib/runtime-dependency-protocol.ts::RUNTIME_DEPENDENCY_ACTIONS.checkLocal`; `firefox-extension/src/lib/native-messaging-client.ts::confirmCachedRuntimeDependency`                                                 | Windows: `windows/lib/internal/NativeHost.Actions.RuntimeDependency.ps1::Invoke-NativeHostLocalRuntimeDependencyCheckAction`; unified Rust: `rust/crates/openpath-native-host/src/host.rs::check_local_dependency_action` with `openpath-core::runtime_dependency`. The extension treats a non-ready answer as "not confirmed" and re-runs the allow flow. |
| `recover-captive-portal-navigation`    | Extension -> Host | Request: `{ action: 'recover-captive-portal-navigation', operation: 'open' \| 'reconcile', triggerHost?, portalRecoveryHosts?, portalState?, source?, tabId? }` / Response: `{ success, action?: 'recover-captive-portal-navigation', portalModeActive?, requestId?, state?, triggerHost? }`                                                                                                                                          | `firefox-extension/src/lib/native-messaging-client.ts::CaptivePortalRecoveryInput`, `CaptivePortalRecoveryResponse`, `recoverCaptivePortalNavigation()`                                                                                   | `windows/lib/internal/NativeHost.Actions.CaptivePortal.ps1::Invoke-NativeHostCaptivePortalRecoveryAction` (invoked from `Invoke-NativeHostMessageAction` `'recover-captive-portal-navigation'` branch)                                                                                                                                                     |

---

## Runtime dependency readiness

`allow-local-runtime-dependency`, its batch variant, and
`check-local-runtime-dependency` report readiness through
`runtimeDependencyState` (plus `queued` for older hosts):

- `ready`: the host proved the dependency is operative in the local DNS path
  (queue applied and DNS configuration reloaded). The extension releases the
  blocked request as soon as it observes this state.
- `pending` / `queued`: accepted but not yet proven applied. The extension keeps
  the request waiting until its per-type soft timeout.
- `denied` / `error`, or `success: false`: terminal. The extension releases the
  request immediately so it fails fast instead of burning the wait budget.
- A legacy `success: true` without any readiness state is treated as `pending`:
  old-host behaviour is preserved without letting an unproven result release a
  request early.

Both hosts stamp the local overlay with a content `generation`, a per-entry
`generation`, and an `appliedGeneration` after a successful local DNS reload
(Acrylic restart on Windows, `dnsmasq` restart or an unchanged effective
configuration on Linux). **Readiness is per entry**:

- an entry added or materially changed in generation `k` is ready when
  `appliedGeneration >= k` (its own `generation` field);
- metadata-only refreshes (`lastSeen`, `expiresAt`, `requestTypes` of an
  existing pair) and prune rewrites do not move the document generation, so
  already-applied entries never fall back to `pending` while a later batch is
  still waiting to be applied;
- entries written before per-entry generations existed (no `generation` field)
  fall back to the document-level rule `appliedGeneration >= generation`, so
  overlays written by older agents keep working.

The extension caches a `ready` result for 60 seconds and keeps the entry for up
to 30 minutes. Older entries are confirmed with `check-local-runtime-dependency`
before being treated as ready again; when confirmation fails or is unsupported,
the entry is dropped and the normal allow flow runs.

The extension also shares one native operation per
`anchorHost|dependencyHost|requestType` triple, so concurrent requests for the
same dependency reuse the in-flight result instead of sending a duplicate.

### Non-blocking enqueue mode (`mode: "enqueue"`)

`allow-local-runtime-dependency` and `allow-local-runtime-dependency-batch`
accept an optional `mode` field:

- absent (or `"blocking"`): the historical behavior is unchanged -- the host
  validates, queues, triggers the apply path and waits for readiness up to its
  budget, then answers.
- `"enqueue"`: the host validates and queues, ensures the apply path will run
  (Windows: nudge the scheduled apply task only when the resident worker is not
  alive; Linux: the systemd path unit observes the new queue file), and answers
  **immediately** with the per-entry state:
  - `ready: true`, `queued: false` -- the dependency is already operative, no
    queue write happened;
  - `ready: false`, `queued: true` -- the request is queued; the answer does not
    wait for the DNS reload;
  - `denied` / `error` -- terminal, nothing was queued beyond the failed entry.
- any other value: `success: false` with
  `Unsupported runtime dependency mode`.

The Windows host answers enqueue batches with `mode: "enqueue"`,
`queuedCount`, `workerTriggered` and a `results` array whose entries carry
`queued`, `ready` and `runtimeDependencyState`.

### Batch checks

`check-local-runtime-dependency` also accepts a batch:

```json
{
  "action": "check-local-runtime-dependency",
  "id": "port-7",
  "entries": [
    { "anchorHost": "www.reddit.com", "dependencyHost": "cdn.example" },
    { "anchorHost": "www.reddit.com", "dependencyHost": "img.example" }
  ]
}
```

The overlay is read once and the response is
`{ success, action, count, results: [{ success, anchorHost, dependencyHost, ready, runtimeDependencyState, expiresAt? }] }`.
The historical single-pair request still works and keeps its response shape
(with `expiresAt` now also reported when present).

### Cancellation and automatic reload

When the persistent transport is active (enqueue + id-echo + auto-reload
capabilities), a dependency request whose budget expires while the entry is
still `pending` is **cancelled** instead of released: the request never reaches
DNS, so no negative answer is cached and the page does not gain a permanent
failure for that host. The soft budgets in this mode are 10 000 ms for
`script`/`stylesheet`/`font` and 8 000 ms for `fetch`/`xmlhttprequest`/
`image`/`imageset`.

While cancelled dependencies are pending, the extension polls them over the
port (`check-local-runtime-dependency` batch every ~150 ms). When one becomes
`ready`:

- the request is released normally if it was still held;
- for a cancelled render-critical request (`script`/`stylesheet`/`font` in the
  main frame of the tab's current navigation), the extension may reload the tab
  **once**: after a 400 ms coalescing window, and only if the host announced
  `runtime-dependency-auto-reload`, the navigation is still the same (no newer
  main-frame navigation), the current URL matches ignoring the fragment, the
  navigation was a GET, it is at most 30 s old, the tab was not reloaded by
  this mechanism in the last 30 s, and the tab is not one of the extension's
  own pages, the blocked screen or a captive-portal flow. The reload is
  recorded as a `runtimeDependencyAutoReload` dependency-observation
  diagnostic event with its reason.

### Correlation ids

Every message may carry an optional `id` field. Both hosts echo the received
`id` back in the response (`"id": <value>`). It is opaque to the host and exists
so a persistent transport (Phase 2C) can correlate answers per
port/connection. Messages without `id` produce responses without the field.

---

## Policy decision semantics and compatibility

`policy_decision` is the only native field that can authorize a domain-policy redirect. The
extension additionally requires `success: true`, `policy_active: true`, no per-result error, and a
non-empty `policy_reason` and `policy_version` matching the current policy epoch. DNS resolution,
HTTP status, `resolved_ip: null`, and legacy `in_whitelist: false` are diagnostic data and never
prove a block by themselves.

`in_whitelist` remains the effective legacy permission bit. It is true for allowed descendants,
protected infrastructure, configured captive-portal domains, exact runtime dependencies, and an
explicitly disabled policy. A missing or incoherent snapshot returns `success: false` and
`policy_decision: 'unknown'`; it is not represented as an empty active policy.

- New extension + new host: uses the explicit decision and revision.
- New extension + old host: treats the native blocking capability as unavailable; explicit
  path/subdomain interception and endpoint DNS/firewall enforcement remain unchanged.
- Old extension + new host: receives coherent legacy fields. It does not gain the navigation-race
  fixes implemented in the new extension.

The extension keeps one `sendNativeMessage` request per shared host/epoch check. The 4,000 ms soft
budget does not discard a response; a still-current navigation may use it until the 12,000 ms
logical hard limit. Neither timeout creates a blocked verdict.

---

## Navigation policy (`get-navigation-policy`)

A light, read-only question per domain: is it available **only** because it was
learned as a runtime dependency (`embedded_only: true`)? Such a domain may load
inside another page but is not meant to be opened as a top-level page. `check`
is unaffected: its fields, decisions and reasons do not change.

```json
{ "action": "get-navigation-policy", "domains": ["dep-k4t9.example"] }
```

```json
{
  "success": true,
  "action": "get-navigation-policy",
  "results": [
    { "domain": "dep-k4t9.example", "embedded_only": true, "policy_version": "<version>" }
  ]
}
```

- `domains` is validated like `check`: invalid entries are dropped, at most 50.
- An unreadable policy still answers `success: true`, with `embedded_only: false`
  and `policy_version: ""`.
- `embedded_only` is `true` only for an exact, applied, unexpired learned domain
  that the `check` decision order would allow as `runtime-dependency-exact`.

| Situation                                                              | `embedded_only` |
| ---------------------------------------------------------------------- | --------------- |
| Learned domain, policy active                                          | `true`          |
| Learned in the overlay but not yet in the Windows state copy           | `true`          |
| Learned domain that is, or is under, a declared portal domain          | `false`         |
| Captive portal in progress according to the agent                      | `false`         |
| Kill switch set, policy inactive, or policy unreadable                 | `false`         |
| DNS failure mode `open` active                                         | `false`         |
| Protected infrastructure, loopback or any literal IP                   | `false`         |
| Host matching a blocked-subdomain rule                                 | `false`         |
| Subdomain of a learned domain, expired entry, or entry not applied yet | `false`         |
| Domain allowed by the whitelist, or not allowed at all                 | `false`         |

Local inputs, all read on every call. The host resolves no DNS, probes nothing,
triggers no portal recovery and writes nothing:

| Input            | Windows layout                                                    | Linux layout                                                      |
| ---------------- | ----------------------------------------------------------------- | ----------------------------------------------------------------- |
| Learned domains  | overlay; `runtimeDependencyDomains` in the state only without it  | overlay                                                           |
| Declared portals | `captivePortalDomains` (state and config)                         | config plus `/etc/openpath/captive-portal-domains.conf`           |
| Portal running   | `data\captive-portal-public.json` (`active`, `expiresAt`)         | `/var/lib/openpath/captive-portal-active.state` (`expires=`)      |
| Failure mode     | `data\dns-failure-mode-public.json` (`mode: "open"`, `expiresAt`) | `/var/lib/openpath/health-status` (`status: "FAIL_OPEN"`)         |
| Kill switch      | `embeddedOnlyNavigationGuardDisabled` in `native-state.json`      | `disabled` in `/etc/openpath/embedded-only-navigation-guard.conf` |

The overlay counts when it parses as a JSON object. On Linux,
`captive-portal-domains.conf` holds one host per line (`#` starts a comment) and
feeds only this action. A portal marker without a valid `expires=` line counts as
in progress. On Windows the failure mode counts only while `expiresAt` is a
timestamp with an offset and lies in the future.

`policy_version` is the `get-policy-version` revision. On both Linux and Windows
it additionally changes while a captive portal is in progress or DNS failure
mode is open (and on Linux while the kill switch is on; on Windows the kill
switch lives in `native-state.json`). It therefore changes for `check` too.

Mixed versions: an old agent does not announce `navigation-policy`, so the
extension does not ask; an old extension never calls the action. The capability
is announced whatever the kill switches say.

---

## Whitelist rule semantics: `localhost` (loopback class)

The exact whitelist rule `localhost` governs access to the local machine. It is
the only accepted name for the loopback class: other single-label names
(`intranet`, `router`, `printer`) are rejected, and `app.localhost`, `*.localhost`
and any nested wildcard localhost form are rejected with
`DOMAIN_LOCALHOST_SUBDOMAIN` in the panel/API.

The loopback class is defined identically in the native hosts and the extension:

- host names: `localhost` and `*.localhost`;
- IPv4: `127.0.0.0/8` and `0.0.0.0`;
- IPv6 (classified by the extension, which receives bracketed `URL.hostname`
  values): `::1`, `::`, `::ffff:127.0.0.0/104` and `::ffff:0.0.0.0`.

In addition, the native hosts announce the `local-hosts` capability and serve
`get-local-hosts` (read-only, chatty, always announced regardless of kill
switches). It returns the machine's own non-loopback unicast IP addresses and
hostnames from OS interfaces only (no environment override):

```json
{ "action": "get-local-hosts" }
```

```json
{
  "success": true,
  "action": "get-local-hosts",
  "ips": ["172.23.1.50", "192.168.56.1", "fe80::1"],
  "hostnames": ["aula-pc09", "aula-pc09.lan", "aula-pc09.local"]
}
```

IPv4-mapped IPv6 addresses (`::ffff:a.b.c.d`) are normalized to dotted IPv4,
loopback and unspecified addresses are omitted, and IPv6 scope IDs are stripped.
Hostnames are lowercased without trailing dots; `localhost`, `*.localhost`, IP
literals, and malformed values are skipped; and each accepted name also contributes
its short first label and `<short>.local`. Both lists are sorted and deduplicated.

The extension refreshes `get-local-hosts` over the persistent port when the port
becomes ready, on policy version changes, on browser `online` events, and every
60 s, keeping the last valid snapshot on transient failures. While the
`localhost` verdict is `blocked`, `evaluateLoopbackPolicy`, `onBeforeNavigate`
preflight skipping, and tab reconciliation treat those self-assigned IPs and
hostnames identically to loopback (`LOOPBACK_NOT_ALLOWED:<host>`), so a student
cannot reach a local proxy through the PC's own LAN IP, virtual host-only IP, or
hostname, while other LAN hosts (captive portals, gateways, printers, intranets)
stay reachable. Older native hosts without `local-hosts` degrade cleanly to the
classic loopback class. While the extension's managed-trust controller is in
`tampered` state, `get-local-hosts` is suppressed.

Policy decision order is: unknown snapshot -> disabled policy (`policy-inactive`)
-> `protected-infrastructure` -> loopback rule -> blocked-subdomain ->
whitelist-domain -> runtime dependency -> captive portal -> default deny. A
loopback-class host therefore never overrides protected infrastructure. With the
`localhost` rule it resolves to `allowed` / `loopback`; without it, it resolves to
`blocked` / `loopback-not-allowed`. Neither verdict performs DNS resolution or
runs the whitelist CLI.

The rule itself has no DNS, Acrylic or firewall effect: it is preserved in the
downloaded/local `whitelist.txt` and the native-host mirror so the native hosts
can consult it, but Acrylic and dnsmasq omit it from forward rules, affinity
masks and ipsets.

The extension asks the native host `check(['localhost'])` and caches that verdict
per `policy_version` (refreshing at startup, every 60 s as a fallback, on policy
version changes and after successful `update-whitelist` flows). A missing native
verdict fails open. With a `blocked` verdict, `webRequest.onBeforeRequest`
redirects `main_frame` loopback requests to the blocked screen with
`LOOPBACK_NOT_ALLOWED:<host>` and cancels every other request type for the whole
loopback class; requests whose document/origin is the extension itself are never
blocked. Requests from the blocked screen for any loopback host are canonicalized
to `localhost` before submission while the original host URL is kept for restoring
the page after approval.

When the cached loopback verdict is `blocked`, the same `onBeforeRequest` chain
also cancels non-`main_frame` subresources requested from local documents
(`file:`, `jar:`, `data:`, `blob:` or `about:` top-level URL, resolved from the
last `frameAncestors` entry or `documentUrl`/`originUrl`) whose destination is a
non-public non-loopback IP literal (`10/8`, `172.16/12`, `192.168/16`,
`100.64/10`, `169.254/16`, `fc00::/7`, `fe80::/10` and `::ffff:` forms), a
dotless hostname or a `*.local` name. The cancellation reuses
`LOOPBACK_NOT_ALLOWED:<host>` and does not apply to web pages (`http(s)`),
`main_frame` navigations or extension requests. With the `localhost` rule
allowed, or without a verdict, local-network subresources are not blocked. Local
document paths and UNC hostnames are never attached to blocked-domain origins,
dependency observations or diagnostics.

---

## Whitelist rule semantics: `file://` (local content)

The exact whitelist rule `file://` governs local documents that can execute
code. The panel/API canonicalize `file:`, `file:/`, `file://` and `file:///`
to `file://`; any `file://` path is rejected with `LOCAL_CONTENT_PATH`. Access
requests accept `localhost`, normal domains and the exact `file://` rule, never a
path: `DomainSchema`, `parseWhitelistDomain` and `normalizeRequestHost` keep it
canonical.

The extension classifies local documents as `none`, `safe` or `governed`:

- `file:` folders and the safe extensions `txt`, `pdf`, `png`, `jpg`, `jpeg`,
  `gif`, `webp`, `bmp`, `mp3`, `mp4`, `webm`, `ogg`, `wav`, `csv`, `json` are
  `safe`; every other `file:` URL (including extensionless files) is
  `governed`. The raw path is checked in lowercase without query or fragment.
- `data:` URLs with MIME `text/html`, `application/xhtml+xml`, `image/svg+xml`,
  `text/xml` or `application/xml` (MIME compared lowercase, ignoring
  parameters/`;base64`) are `governed`; all other `data:` URLs are `none`.
- `jar:` is always `governed`; all other schemes are `none`.

The native host serves `{ action: "get-local-content-policy" }` (no parameters;
chatty action) from the same policy snapshot as `check` and
`get-policy-version`. It returns `{ success, action, policy_decision,
policy_reason, policy_version }` without `policy_active`: unknown policy fails
with the same `error` as `get-policy-version`; `#DESACTIVADO` is
`allowed`/`policy-inactive`; a `## WHITELIST` entry exactly `file://` (trimmed,
lowercase) is `allowed`/`local-content`; otherwise
`blocked`/`local-content-not-allowed`. `file:` in other sections or `file:/`
does not count.

The extension controller refreshes this verdict at startup, on policy version
changes, after `update-whitelist` success and every 60 s; errors or an old host
returning `Unknown action` leave no verdict (or preserve the last known one) and
never block. When the verdict is `blocked`, `webNavigation.onBeforeNavigate`
and `webNavigation.onCommitted` redirect the tab to the blocked screen with
`LOCAL_CONTENT_NOT_ALLOWED` for every `governed` `file:`/`jar:` document in any
frame and `data:` documents in the main frame only, acting on every event
without deduplication. A cold handler waits up to 2 s for a verdict. The
blocked screen shows only the file name, localizes the message
(`blockedLocalContentMessage`), and keeps the request form. The request names the
`file://` rule, so the file name is never sent. After approval the page polls the
`verifyLocalContentAccess` background message, which re-reads
`get-local-content-policy`, because `check` and `update-whitelist` only accept
hosts; it then asks the student to reopen the file, since an extension page cannot
navigate to a `file:` URL. Requests sent from the popup resolve the same way. Tab
reconciliation applies the same verdict to already-open governed tabs at
startup and whenever the verdict becomes `blocked`. Local paths and UNC server
names are never included in blocked-domain origins, dependency observations,
activity, diagnostics or requests.

---

## Internal extension messages (not native host)

The following message types travel between extension pages (blocked-page / popup) and the
background script over `browser.runtime.sendMessage`. They are **not** sent to the native host.
They are defined in `firefox-extension/src/lib/blocked-screen-contract.ts` and handled in
`firefox-extension/src/lib/background-message-handler.ts::createBackgroundMessageHandler`.

| Message type                          | Direction          | TS definition (file:symbol)                                                                                                 |
| ------------------------------------- | ------------------ | --------------------------------------------------------------------------------------------------------------------------- |
| `submitBlockedDomainRequest`          | Page -> Background | `blocked-screen-contract.ts::SUBMIT_BLOCKED_DOMAIN_REQUEST_ACTION`, `SubmitBlockedDomainRequestMessage`                     |
| `getRecentBlockedDomainRequestStatus` | Page -> Background | `blocked-screen-contract.ts::GET_RECENT_BLOCKED_DOMAIN_REQUEST_STATUS_ACTION`, `GetRecentBlockedDomainRequestStatusMessage` |
| `getBlockedPageContext`               | Page -> Background | `blocked-screen-contract.ts::GET_BLOCKED_PAGE_CONTEXT_ACTION`, `GetBlockedPageContextMessage`                               |

---

## When you add a message type

1. **TypeScript contract**: Add a typed interface or constant in the appropriate file under
   `firefox-extension/src/lib/` (use `native-messaging-client.ts` for native-host messages,
   `blocked-screen-contract.ts` for internal extension messages).
2. **PowerShell handler**: Add a `case` branch to `Invoke-NativeHostMessageAction` in
   `windows/lib/internal/NativeHost.Actions.ps1`, or add a new helper function and call it from
   there. If the action value is reused across files, define the constant in
   `windows/lib/internal/RuntimeDependency.Protocol.ps1` (or a new protocol file) and reference
   it via `$script:`.
3. **This doc**: Add a row to the message-types table above with the TS definition file:symbol and
   PS handler file:function. Mark any payload fields as "not yet implemented" if the PS side lags.
4. **Tests**: Add a test in `firefox-extension/tests/` for the TypeScript side and in
   `windows/tests/Windows.Browser.NativeHost.Tests.ps1` for the PowerShell side.

---

## Known gaps

- The `get-blocked-paths` response schema is not typed in a dedicated TS interface; the response
  is consumed as `unknown` and cast at call sites in `background-runtime.ts`.

---

## Native Host Trust Anchor and Signed Policy Envelopes (`get-signed-policy`)

Firefox resolves `NativeMessagingHosts` in user scope (`HKCU` on Windows,
`~/.mozilla/native-messaging-hosts/` on Linux) before machine scope, with no enterprise policy to
disable user scope. To protect against missing/broken overrides and spoofed user-scope hosts:

1. **Managed storage trust anchor (`3rdparty.Extensions`):**
   - Windows: `HKLM\SOFTWARE\Policies\Mozilla\Firefox\3rdparty\Extensions`, value
     `openpath-block-monitor@openpath`, type `REG_MULTI_SZ` (written via `PolicyStore.psm1`), plus
     a copy in `distribution\policies.json`.
   - Linux: `policies.3rdparty.Extensions["openpath-block-monitor@openpath"]` in `policies.json`.
   - Fields: `schemaVersion: 1`, `managed: true`, `killSwitch`, `keyId` (first 16 hex chars of
     `SHA-256(raw65PubKey)`), `publicKey` (raw 65-byte uncompressed P-256 point, base64url),
     `nativeHostExpected`, and `startupPolicy` baseline snapshot.
   - `startupPolicy` intentionally carries an empty `embeddedOnlyDomains` list so learned
     navigation domains never rewrite Firefox policy; only rule changes do. The signed policy
     envelope keeps `embeddedOnlyDomains` in ordinal order.
   - Kill switch: `firefoxNativeHostTrustDisabled` in Windows `config.json` or
     `/etc/openpath/native-host-trust.conf` on Linux.
2. **Signed policy envelopes (`signed-policy` capability, `get-signed-policy` action):**
   - The privileged agent generates an ES256 (ECDSA P-256 SHA-256) key pair once inside
     restricted storage (`data\policy-signing-key.json` under `RestrictedRoot` on Windows,
     `/etc/openpath/policy-signing-key.pem` mode `0600` on Linux).
   - Every policy sync and watchdog cycle signs a monotonic `seq` + 600 s TTL snapshot into
     `signed-policy.json` (raw 64-byte IEEE P1363 signature over UTF-8 `payloadB64Url`).
   - Both native hosts (Rust and PowerShell fallback) announce capability `signed-policy` and
     serve `{ action: "get-signed-policy" }` (chatty action) returning
     `{ success: true, action: "get-signed-policy", envelope }` or
     `{ success: false, action: "get-signed-policy", error: "signed-policy-unavailable" }`.
3. **Extension verification and failure policy:**
   - Seeds rule controllers immediately from `startupPolicy` when `managed && !killSwitch`.
   - Verifies envelopes via WebCrypto ECDSA P-256 SHA-256 (`keyId`, `seq >= lastVerifiedSeq`,
     `now <= expiresAt`).
   - Invalid signature, key mismatch, sequence rollback, or malformed envelope triggers strict
     `NATIVE_HOST_TAMPERED` blocking for governed top-level navigations (exempting extension pages
     and declared `captivePortalDomains`).
   - Missing/disconnected host or expired envelope keeps the last verified or `startupPolicy`
     baseline (never drops to empty rules) and raises a warning badge only when
     `nativeHostExpected` is `true`.
