# Windows strict application allowlist

OpenPath keeps `ManagedBrowserCompatibility` as the default AppControl profile.
That profile permits applications installed in administrator-controlled Program
Files locations and blocks supported, discovered unapproved browsers plus
student-writable execution surfaces. Microsoft-signed packaged apps (Notepad,
Calculator, and the rest of the inbox/Store Microsoft surface) are allowed by
their exact signer distinguished names; sideloaded or third-party packaged apps
stay denied unless explicitly approved.

`StrictApplicationAllowlist` is an explicit opt-in. It removes the generic
Program Files and Microsoft packaged-app allows for restricted students. Its
restricted-user executable baseline is limited to `%WINDIR%`, the OpenPath
installation root, approved browser executable identities returned by the
canonical browser inventory, and entries in `approvedApplicationCatalog`.
The strict policy enables and validates the Exe, Script, Msi, Dll, and Appx
collections independently: MSI/script/Appx surfaces have no implicit broad
allow, while OpenPath native DLLs and approved browser DLL directories are
scoped to administrator-owned roots. Administrators and SYSTEM retain
allow-all recovery rules. The `%WINDIR%` and OpenPath roots are broad only
because both are administrator-controlled runtime roots; restricted users must
not receive write access to either root.

`StrictApplicationAllowlist` also denies `cmd.exe` and `setx.exe` (both the
`System32` and `SysWOW64` copies) to restricted students through explicit `Deny`
rules. This mitigates `MOZ_SAFE_MODE_RESTART=1`, which a student could set from
a console or with `setx` to restart Firefox in safe mode, without the managed
extension. An installed strict policy that lacks these rules fails validation,
so the watchdog applies the policy again. Limits:

- `ManagedBrowserCompatibility` keeps `cmd.exe` and `setx.exe` allowed.
- The deny is per path: another copy of `cmd.exe` elsewhere under `%WINDIR%` is
  not covered.
- `reg.exe` and the environment-variables dialog can still set
  `HKCU\Environment`.
- Student logon scripts or `.bat` files that need `cmd.exe` fail under the strict
  profile.
- The effect has been checked in code and tests only; it is not yet verified on
  real Windows or under Windows PowerShell 5.1.

Both profiles emit the same Everybody (`S-1-1-0`) protected `%WINDIR%\*`
runtime base, with `%WINDIR%\Temp\*` excluded. The Window Manager (`DWM.EXE`,
running as `DWM-1`) and the user-mode font driver (`FONTDRVHOST.EXE`, running as
`UMFD-*`) are service SIDs that are neither administrators nor SYSTEM; without
that base they are denied at boot and the machine never reaches a desktop or an
interactive logon.

Configure `data/config.json` with an explicit profile and versioned catalog:

```json
{
  "appControlProfile": "StrictApplicationAllowlist",
  "approvedStudentBrowsers": ["Firefox"],
  "approvedApplicationCatalog": {
    "schemaVersion": 1,
    "applications": [
      {
        "id": "signed-classroom-app",
        "identity": {
          "type": "Publisher",
          "publisherName": "O=VENDOR LTD, L=MADRID, C=ES",
          "productName": "Classroom App",
          "binaryName": "classroom.exe"
        }
      }
    ]
  }
}
```

Identity types are:

- `Publisher`: exact non-wildcard publisher, product, and binary constraints;
- `Path`: an exact path below Program Files, with no wildcard or traversal;
- `Hash`: a 64-hex-character SHA-256 plus the source filename.

Use publisher identities for normally updated signed software, paths only for
administrator-controlled installation locations, and hashes for pinned unsigned
binaries. A hash approval stops matching when the binary changes.
An MSI/MSP/MST catalog entry approves that installer surface only; it does not
implicitly approve executables installed by the package, which need their own
catalog identity (or an administrator-managed deployment outside the student
boundary).

An application entry may also carry an optional `"network": true` (it must
be a JSON boolean; any other type fails catalog validation). It only matters
when the Windows egress floor is on
([`windows-egress-floor.md`](windows-egress-floor.md)): the floor then allows
restricted students' network access from that program. It is honored for
`Path` identities under Program Files only; on a `Publisher` or `Hash`
identity, or a path outside Program Files, it is ignored with a WARN and never
grants network access.

```json
{
  "id": "classroom-sync-client",
  "network": true,
  "identity": { "type": "Path", "path": "%PROGRAMFILES%\\Vendor\\sync.exe" }
}
```

`approvedStudentBrowsers` is authoritative. Firefox Release identities are
approved only when the inventory marks the installed administrator-owned
Release binary; Tor, portable, and user-writable Firefox/Edge/Chrome copies do
not inherit that approval. `AppxPublisher` identities are first-class and are
matched by publisher/product/binary in the Appx collection. A publisher entry
must be bounded (no wildcard or path/control characters); a catalog path must
be an exact administrator-owned Program Files path and a catalog hash must be
SHA-256 plus a safe filename.

The configured `appControlProfile` is intent. `activeAppControlProfile` is
updated only after effective-policy and runtime validation succeeds. A strict
application requires a readable installed `config.json` whose profile and mode
match the request; a missing or mismatched config fails closed before
`Set-AppLockerPolicy`. Each mutation is serialized by
`Global\OpenPath-AppControl-v1`, snapshots the local/effective policy in a
durable journal, and commits configuration under the same lock. The legacy
`data\applocker-backup.xml` is diagnostic only and is not overwritten as a
transaction snapshot. Switching profiles replaces only rules whose names carry
the OpenPath-managed prefix, leaving administrator-managed rules intact.

The runtime baseline is observed natively for every selected AppX package. The
policy evaluator uses the native package objects with
`Test-AppLockerPolicy -XmlPolicy ... -Packages ... -User ...`; structural XML
or `Get-AppLockerPolicy -Effective` output alone is not desktop/reboot proof.
Pending or malformed journals block another automatic mutation and must be
reconciled before retrying.

The installed acceptance harness is intentionally opt-in and records exact
policy decisions without mutating the machine unless `-ExecuteProbes` is used:

```powershell
powershell.exe -NoProfile -ExecutionPolicy Bypass `
  -File tests/e2e/ci/run-windows-strict-application-allowlist.ps1 `
  -OpenPathRoot C:\OpenPath `
  -EvidencePath C:\OpenPath\data\strict-application-allowlist-e2e `
  -RequireFixtures `
  -ExecuteProbes `
  -StudentUserName <restricted-user> `
  -StudentPassword <password>
```

The harness checks exact configured/active profile identity, local and
effective policy, synthetic `C:\Program Files\FutureBrowser\future.exe`,
approved browser and classroom-app fixtures, unapproved sibling/MSI/script/
Appx fixtures, and administrator/SYSTEM recovery rules. Missing optional
fixtures are recorded as `skip`; `-RequireFixtures` turns them into failures.
The password is used only for the temporary student process probes and is not
written to evidence.

### Desktop-survival release evidence

Release qualification requires a schema-v2 bundle with `manifest.json`, the
exact source/run/attempt identity, real file hashes, and all four scenarios:
Windows 11 `Professional` and `Education`, each with profileless and existing
student profiles. Every scenario must show pre/post-reboot observations,
interactive student GUI evidence, policy probes, rollback/uninstall, and
cleanup. A missing authorized disposable-VM controller returns
`BLOCKED_PLATFORM_VALIDATION`; local policy tests remain useful diagnostics but
do not make distribution eligible.
