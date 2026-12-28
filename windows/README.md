# OpenPath Windows Agent

> Status: maintained
> Applies to: `windows/`
> Last verified: 2026-12-22
> Source of truth: `windows/README.md`

The Windows agent enforces OpenPath policy with a local DNS engine (the `openpathd` service, or Acrylic DNS Proxy where the machine has not switched), Windows Firewall, scheduled tasks, browser policy rollout, and an operator CLI entrypoint at `OpenPath.ps1`.

## Installation

Run as Administrator:

```powershell
.\Install-OpenPath.ps1 -WhitelistUrl "http://your-server:3000/export/group.txt"
```

Supported classroom-oriented install patterns include:

```powershell
.\Install-OpenPath.ps1 -ApiUrl "https://api.example.com" -ClassroomId "<classroom-id>" -EnrollmentToken "<token>" -Unattended
.\Install-OpenPath.ps1 -WhitelistUrl "http://your-server:3000/export/group.txt" -SkipPreflight
.\Install-OpenPath.ps1 -WhitelistUrl "http://your-server:3000/export/group.txt" -Verbose
```

## AppLocker / Managed Browser Boundary Warning

Classroom-oriented unattended installs enable the managed browser boundary by
default unless the switch is explicitly passed as false
(`-EnforceManagedBrowserBoundary:$false`). On Windows this boundary uses
AppLocker for standard non-admin student accounts; it is not limited to browser
windows.

The policy is intended to keep approved managed browsers usable while blocking
common bypass paths. It allows Windows, OpenPath, Program Files, Program Files
(x86), and signed Microsoft packaged apps, and it preserves administrator and
SYSTEM allow-all rules. It can deny unapproved browsers, portable browsers,
executables or scripts launched from student-writable locations such as
Downloads, Desktop, or Temp, and selected bypass tools such as `curl`, `ssh`,
`winget`, `certutil`, `bitsadmin`, `mshta`, `wscript`, and `cscript`.

User-scoped rules are applied to the local `OpenPath-Restricted` group instead
of `BUILTIN\Users`, so local administrators are never limited by the boundary.
The installer creates this group and keeps it in sync with all enabled
non-administrator local users (membership is additive only; the watchdog
repeats the sync, recreates a missing group, and never removes members).
The historical `BUILTIN\Users` fallback is not proof of a healthy current
installation. Migration requires the restricted group and a verified effective
boundary before `appControlCommitState` can become `committed`.

AppControl health verifies Application Identity, the restricted student target,
the active policy channel and representative policy decisions. OpenPath supports
two channels and selects one per PC: Group Policy AppLocker when the AppLocker
management cmdlets are present and the Windows edition/build enforces them, or
the local MDM WMI bridge (`root\cimv2\mdm\dmmap`) on Windows Home and older Pro
builds that ignore Group Policy AppLocker. The MDM channel is enabled by default
on Windows Home without the AppLocker management commands and off by default on
every other PC; the `appControlMdmChannelEnabled` setting in `data\config.json`
always overrides that default when present. When the channel is off and Group
Policy cannot enforce, the boundary reports `appcontrol_edition_not_enforced` or
`appcontrol_capability_unavailable`. Only one channel carries OpenPath rules on
a PC. Policy evaluation is complemented by real standard-user execution tests;
a healthy XML structure alone is insufficient evidence.

The default is a compatibility policy, not a complete application allowlist.
`%PROGRAMFILES%` remains trusted for centrally installed classroom software;
deployments must verify that restricted users cannot create or replace executable
content below that root. Browser denies combine deterministic static fallbacks
with executable identities returned by `Browser.Inventory.psm1`, including
registered custom locations. Executable and script launch is denied from user
Downloads, Desktop, Local Temp, removable (`%REMOVABLE%`), and hot-plug
(`%HOT%`) roots; ordinary file access on those media is unaffected.

Before enabling enforcement on real student PCs, inventory the software teachers
need, install required classroom applications through IT-managed locations such
as Program Files, and validate the exact student account flow on a limited pilot
machine. Do not treat a successful administrator-account test as proof that
student software will run.

The installer stages browser-extension artifacts when present and registers scheduled tasks for update, watchdog, startup, SSE, and agent self-update flows.

## Operational Commands

`OpenPath.ps1` currently supports:

- `status`
- `update`
- `health`
- `doctor`
- `self-update`
- `enroll`
- `rotate-token`
- `restart`
- `help`

Examples:

```powershell
.\OpenPath.ps1 status
.\OpenPath.ps1 doctor browser
.\OpenPath.ps1 self-update --check
```

## Runtime Shape

Installed structure centers on `C:\OpenPath\` and includes:

- `OpenPath.ps1`
- `Install-OpenPath.ps1`
- `Uninstall-OpenPath.ps1`
- `Rotate-Token.ps1`
- `lib\*.psm1`
- `scripts\Update-OpenPath.ps1`, `scripts\Start-SSEListener.ps1`, `scripts\Test-DNSHealth.ps1`, `scripts\Enroll-Machine.ps1`
- `data\config.json`, `data\logs\`, local whitelist state
- `browser-extension\firefox`, `browser-extension\firefox-release`

## Browser Distribution Notes

- Firefox Release auto-install requires a signed distribution via `firefoxExtensionId` + `firefoxExtensionInstallUrl` or staged `browser-extension\firefox-release\metadata.json` plus `openpath-firefox-extension.xpi`.
- OpenPath ships no Chrome/Edge extension; the agent only writes Chrome/Edge URL blocklist, search and DNS-over-HTTPS policies.

## Verification

```powershell
.\scripts\Pre-Install-Validation.ps1
Get-ScheduledTask -TaskName "OpenPath-*"
Get-NetFirewallRule -DisplayName "OpenPath-*"
nslookup example.com 127.0.0.1
Get-Content C:\OpenPath\data\logs\openpath.log -Tail 100
```

## Browser Enforcement Validation

Target-platform browser-boundary validation is a destructive-lab activity, not
a normal local development check. Run it only after the Windows browser
enforcement prerequisites are already committed:

- Phase 1: non-admin AppLocker browser boundary.
- Phase 3: managed browser readiness fails closed.
- Phase 4: DNS, DoH, and resolver egress controls.

Prepare a reversible runner lab before executing probes:

```text
reset runner
snapshot VM
enroll disposable staging student
run probes
delete disposable staging IDs
rollback VM
restore runner services
run smoke
```

Use report mode first. It writes the probe plan and prerequisites without
starting browsers, copying runtimes, creating probe scripts, or running network
commands:

```powershell
pwsh -NoProfile -ExecutionPolicy Bypass -File ..\tests\e2e\ci\windows-browser-enforcement.ps1 -Scope Report
```

From a standard non-admin student account, run the executable and network
boundary probes only with the explicit execution flags:

```powershell
pwsh -NoProfile -ExecutionPolicy Bypass -File ..\tests\e2e\ci\windows-browser-enforcement.ps1 `
  -Scope Student `
  -ExecuteProbes `
  -PrepareProbeFiles `
  -BlockedPathUrl "https://blocked.127.0.0.1.sslip.io/game" `
  -BlockedHost "blocked.127.0.0.1.sslip.io"
```

The student probe covers managed Firefox blocked-path launch, Edge and Chrome
only when managed, Brave/Opera/Vivaldi/Tor launch denial, portable browser
denial from Downloads and Desktop, PowerShell and batch denial from Downloads,
Python or Node copied into Downloads when available, Google search-game
blocking, `1.1.1.1` DoH-by-IP failure, and the Cloudflare `curl --resolve`
bypass command.

From an elevated administrator shell, run the admin validation section:

```powershell
pwsh -NoProfile -ExecutionPolicy Bypass -File ..\tests\e2e\ci\windows-browser-enforcement.ps1 `
  -Scope Admin `
  -ExecuteProbes
```

The admin probe proves the operator can run management tools, inspect
AppLocker policy, find OpenPath recovery entrypoints, and that the AppLocker
administrator allow-all rule remains intact.

`run-windows-student-flow.ps1` can invoke the student probe after the SSE
student-policy pass, but it is opt-in so ordinary student-policy runs stay
light:

```powershell
pwsh -NoProfile -ExecutionPolicy Bypass -File ..\tests\e2e\ci\run-windows-student-flow.ps1 -RunBrowserEnforcementProbes
```

Equivalently set `OPENPATH_WINDOWS_BROWSER_ENFORCEMENT_PROBES=1` for the
runner process. Do not claim the Windows browser-boundary target-platform
symptom cleared from report mode, admin-only evidence, or any run against
partial Phase 1, Phase 3, or Phase 4 enforcement.
