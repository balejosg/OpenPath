# OpenPath Security Hardening

> Status: maintained
> Applies to: OpenPath operators
> Last verified: 2026-12-24
> Source of truth: `docs/SECURITY-HARDENING.md`

## API

- set a strong `JWT_SECRET`
- set explicit `CORS_ORIGINS` in production
- publish public agent/extension endpoints over HTTPS
- rotate registration or enrollment material when compromised

## Linux Agents

- restrict root access
- verify `dnsmasq`, watchdog, SSE, and update services after install
- protect `/etc/openpath` and monitor `/var/log/openpath.log`
- keep package/upgrade trust anchored to the persistent APT signing key
- serve enrollment and APT bootstrap URLs over HTTPS; without certificate
  pinning, plain HTTP bootstrap can be modified by a network attacker before
  the agent is installed
- publish package or bootstrap artifact hashes through a trusted channel and
  compare them during operational rollout when pinning is not available

## Windows Agents

- run installers as Administrator only from trusted sources
- verify scheduled tasks and firewall rules after bootstrap
- protect `C:\OpenPath\data\config.json` and staged browser-extension artifacts
- the AppLocker tool-blocks and Appx denies (IP-literal egress mitigation) are on
  by default; for stricter lockdown, the optional outbound egress floor is
  default-off -- enable it per the canary runbook in
  [`windows-egress-floor.md`](windows-egress-floor.md)

## Windows runtime dependency learning

The runtime dependency queue under `C:\OpenPath\data\runtime-dependency-queue`
is writable by local users. The native host accepts self-asserted
`{anchorHost, dependencyHost, requestType}` triples and the SYSTEM worker turns
accepted dependencies into local DNS exceptions. Before the limits below, the
only checks were that the anchor was locally whitelisted and the dependency was
not protected or blocked; there was no relationship check between anchor and
dependency.

Mitigations now in place:

- per-anchor budget: a new dependency is rejected when its `anchorHost`
  already has 32 live dependencies, configured with
  `OPENPATH_RUNTIME_DEPENDENCY_OVERLAY_MAX_PER_ANCHOR`. This is more than five
  times the maximum of six dependencies per anchor observed in the first-visit lane
  fixture logs under `tests/e2e/ci/first-visit/fixtures/`. Overlays written
  before this limit existed are not truncated; the cap applies to new entries.
- machine-wide rate limit: at most 60 new dependencies per rolling 5 minute
  window, configured with `OPENPATH_RUNTIME_DEPENDENCY_OVERLAY_RATE_LIMIT` and
  `OPENPATH_RUNTIME_DEPENDENCY_OVERLAY_RATE_WINDOW_MINUTES`. This is three times
  the 20-entry synthetic fan-out exercised in the Phase 2B lab burst documented
  in [`design/runtime-dependency-readiness-plan.md`](design/runtime-dependency-readiness-plan.md).
- audit trail: every accepted net-new dependency and every rejection caused by
  either limit is appended to
  `C:\OpenPath\data\runtime-dependency-audit.log` with a UTC timestamp in
  round-trip format, the anchor, the dependency, the request type, and the
  reason. The file lives under the restricted data root and is set to the
  `RestrictedRoot` ACL profile, which grants full control to the SYSTEM
  (`S-1-5-18`) and Administrators (`S-1-5-32-544`) SIDs and removes inherited
  access. The path can be overridden with
  `OPENPATH_RUNTIME_DEPENDENCY_AUDIT_PATH`.

Residual risk after this change: a local user can still use any whitelisted
anchor as a generic pivot for arbitrary (non-protected, non-blocked) dependency
hosts up to the per-anchor and rate limits. The per-anchor budget is keyed on
the asserted `anchorHost`; subdomains of a whitelisted domain are separate
anchors, so the machine-wide rate limit is the aggregate bound in that case.
Filling an anchor budget can also deny legitimate new dependencies for that
anchor until entries expire or are evicted. The limits bound and record abuse;
they do not prove that a dependency was actually requested by the anchor. This
is an accepted residual, not a complete authorization boundary.

## Learned dependencies opened as pages

A learned dependency is a domain the agent allows only because an allowed page
needed it (Windows and Linux). It still resolves, so allowed pages can load
resources from it. In Firefox it no longer opens as a top-level page: typed, from
a link, a redirect or a new window, in a tab already open when the class starts,
through back/forward, in Reader View, or served by a service worker, it shows the
blocked screen (`EMBEDDED_ONLY_NAVIGATION`).

Residual risk, still open:

- an iframe on an allowed page can still show it;
- its content can still be downloaded from the console of an allowed page;
- the rule lives in the Firefox extension: Edge or any other program can use the
  domain;
- documents that are not pages (PDF, images other than SVG, plain text, JSON,
  downloads) open by design;
- defeating the extension or the native host removes the rule;
- a page served by a service worker or the back/forward cache may be visible for
  an instant before it is replaced;
- if the page asks "leave this page?" (`beforeunload`) when it is about to be
  replaced and the student chooses to stay, it stays;
- "back" to an address last shown as a file, answered this time by a service
  worker with HTML, can stay on screen until it is reloaded;
- if the native host is down, the page passes. If it has not answered in 4 s, the
  page also passes, and is replaced if a late answer arrives. A failed query is
  repeated a limited number of times while the page is on screen; if the host
  stays down, the page stays;
- on Linux, a subdomain of a learned domain resolves in `dnsmasq` and this rule
  does not match it. The ordinary `check` blocks it when it is opened directly or
  by a redirect that crosses sites. A server redirect inside the same site leaves
  it open until the next policy change (measured with Firefox ESR);
- the native host trusts the environment of the Firefox process that starts it.
  This affects every native-host rule, not only this one;
- the rule is suspended during a captive portal, while DNS filtering has failed
  open, and by its kill switch. Declared captive-portal domains and IP addresses
  are never covered;
- on Windows, a program that holds the public state file of one of those two
  states open keeps the rule suspended until the expiry written in it: up to 10
  minutes for DNS fail-open, and the portal marker's expiry for a captive portal.

An allowed-path rule does not grant its domain: with only the path rule, a
learned domain stays blocked.

## Machine credentials

Each enrolled machine has two credentials, both issued by the server.

- The **machine token** is the credential of the agent. It selects the machine's
  whitelist URL and authenticates the agent routes: client configuration, events,
  health reports, agent downloads, decommission acknowledgement and requests. The
  server stores only its SHA-256 hash.
- The **request token** is for the request surfaces that run as the logged-in
  user. It only files unblock requests (`POST /api/requests/submit`) and files or
  reads application requests (`/api/machines/app-requests`) for its own machine.
  Those routes also accept the machine token. The server derives the request
  token with HMAC-SHA256 from a labelled key of `JWT_SECRET`, the machine id and
  the current machine token hash, and never stores it. Registration and
  `GET /api/machines/client-config` return it as `requestToken`.

The separation only protects an endpoint whose agent no longer exposes the
machine token to the logged-in user. Until then, treat that token as readable
locally.

A machine cannot rotate its own token. Registering the machine again issues a new
machine token and retires both previous credentials. Changing `JWT_SECRET`
retires every request token; agents receive the new one with their next client
configuration.

### Unknown machine tokens

`MACHINE_UNKNOWN_TOKEN_MODE` decides what a whitelist download gets when its URL
carries no token or one the server does not know.

- `observe` (default): the fail-open list. The token hash, never the token, is
  logged, with a limit per hour.
- `reject`: `403` with `X-OpenPath-Token-Status: rejected` and
  `code: "MACHINE_TOKEN_REJECTED"`. Agents act only when both the status and the
  header arrive, so a proxy or captive portal answering `403` is an ordinary
  download failure.

A machine removed by an administrator keeps receiving the fail-open list in both
modes, so that it is released rather than locked: the removal records the hash of
its token in `removed_machine_tokens`. Machines removed before that table existed
are not recorded. Before switching to `reject`, make sure every agent
understands the rejection and review the hashes logged while observing.

When the server cannot resolve the policy or read the removals, the download
answers `503`: it neither opens nor rejects the endpoint.

Tests in `api/tests/machine-auth-scope-*.test.ts` cover the scope of both
credentials and classroom boundaries.

## Repo Checks

```bash
npm run security:audit
npm run security:secrets
npm run verify:security
```

Use [`../SECURITY.md`](../SECURITY.md) for disclosure workflow; this file is the operator hardening checklist.

## Firefox Native Host User-Scope Override Defense

Firefox checks per-user native messaging host registrations before machine-level entries on both
Windows (`HKCU\Software\Mozilla\NativeMessagingHosts`) and Linux
(`~/.mozilla/native-messaging-hosts/`). OpenPath defends this surface in three layers:

- **Trusted policy anchor (`3rdparty.Extensions`):** Written by SYSTEM/root (immune to user-scope
  `ManagedStorage` overrides) carrying the machine ES256 public key and startup baseline snapshot.
- **Signed policy envelopes (`ES256`, 300 s TTL):** Signed only by SYSTEM/root with a private key in
  restricted storage and forwarded verbatim by the native host via `get-signed-policy`. Invalid
  signatures, key mismatches, or sequence rollbacks trigger strict `NATIVE_HOST_TAMPERED` blocking.
- **OS-level override guard and telemetry:**
  - Windows: `Browser.NativeHostUserGuard.ps1` audits loaded non-admin `HKEY_USERS` hives, deletes
    `WOW6432Node` overrides, pins `HKU\<SID>\Software\Mozilla\NativeMessagingHosts\whitelist_native_host`
    owned by `SYSTEM` with Deny `Delete, WriteKey, ChangePermissions`, and reports
    `native_host_user_override_detected` when tampering is found.
  - Linux: `clean_user_firefox_native_host_overrides` scans user homes for unauthorized
    `whitelist_native_host.json` and `managed-storage` files, logs
    `native_host_user_override_detected`, and removes them.

Operators can roll back the extension trust gate with `firefoxNativeHostTrustDisabled: true` in
Windows `data\config.json` or `OPENPATH_NATIVE_HOST_TRUST_DISABLED=1` in
`/etc/openpath/native-host-trust.conf` on Linux (applied on the next Firefox restart).
