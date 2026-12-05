# Removing a Machine (Decommission vs Forget)

> Status: maintained
> Applies to: OpenPath API, React SPA, Linux and Windows agents
> Last verified: 2026-12-05
> Source of truth: `api/src/lib/classroom-storage-machines.ts`, `api/src/routes/machines/decommission.ts`, `windows/scripts/Invoke-OpenPathDecommission.ps1`, `linux/libexec/openpath-decommission.sh`

An administrator removes a PC from a classroom with **Remove PC** in the
classroom machine list. The dialog offers two actions. It preselects
**Uninstall and remove** when the PC was last seen less than 7 days ago and
**Remove without uninstalling** otherwise.

## The Two Actions

| Action                               | API (`classrooms.*`, admin only) | What happens                                                                                                                                                                                    |
| ------------------------------------ | -------------------------------- | ----------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------- |
| Uninstall and remove (decommission)  | `requestMachineDecommission`     | The server records a decommission request. The PC uninstalls OpenPath the next time it asks for its client config, then reports back; the row is deleted only when the PC confirms `completed`. |
| Remove without uninstalling (forget) | `forgetMachine`                  | The row is deleted immediately. Nothing is sent to the PC.                                                                                                                                      |

**Forget on a live PC sends it to fail-open.** A PC whose machine token no
longer matches a row receives `#DESACTIVADO` from the whitelist endpoint and
browses without a filter while OpenPath stays installed. Use forget only for PCs
that are broken, lost or already reinstalled.

## Decommission States

The machine list shows the state of a decommission request:

| State                   | Shown as                                        | Meaning                                                                                                    | Allowed actions                     |
| ----------------------- | ----------------------------------------------- | ---------------------------------------------------------------------------------------------------------- | ----------------------------------- |
| pending                 | "Uninstall pending since <date>"                | The server has the request; the PC has not accepted it yet. The PC keeps filtering with its normal policy. | Cancel, Remove without uninstalling |
| started                 | "Uninstalling... since <date>"                  | The PC accepted the request (`started` acknowledgement). It can no longer be cancelled.                    | Remove without uninstalling         |
| started, failed attempt | "Uninstalling... (attempt n/5 failed: <error>)" | An uninstall attempt failed; the PC retries by itself.                                                     | Remove without uninstalling         |
| failed                  | "Uninstall failed: <error>"                     | The fifth attempt failed; the PC gave up.                                                                  | Remove without uninstalling         |

Rules:

- Only a positive directive starts an uninstall: a `200` JSON client-config
  response with `decommission.commandId`. A `401`/`403`/`404`, a timeout,
  `#DESACTIVADO` or a captive-portal page never does.
- The PC only runs the uninstaller after the server accepted `started`.
- **Cancel only works while pending.** After `started` the agent is being
  removed and could not receive a cancel.
- **Reinstalling cancels.** Registering the machine again clears the request on
  the server, and both installers remove a lingering decommission runner from
  the PC before installing (see below).
- There is no retry button: retries are done by the runner on the PC.
- The row is never deleted without a `completed` acknowledgement. A PC that
  never reports back stays listed; forget it.

Acknowledgements go to `POST /api/machines/decommission/ack` with the machine
token as Bearer token: `started`, `completed`, or `failed` with `attempt`
(1-5), `final` and `error`. A `400` means the acknowledgement is stale or
rejected (for example the request was cancelled or replaced).

## The Runner on the PC

After `started` the agent stages a self-contained runner outside the install
tree (the uninstaller deletes the install tree and every `OpenPath-*` task or
`openpath-*` unit). The runner makes up to 5 attempts: the first about 60 s
after staging, then every hour and at every boot. Each failed attempt sends
`failed` (the fifth with `final: true`). A completed or final run cleans up
after itself.

If the uninstall succeeded but the `completed` acknowledgement could not be
delivered, the runner records `uninstalled: true` in `state.json` and later
firings only resend `completed` (they never run the uninstaller again). It
cleans up once the server accepts or rejects it, or after 5 such firings.

### Windows

| Item                   | Value                                                                                                                                                                                                |
| ---------------------- | ---------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------- |
| Scheduled task         | `\OpenPathDecommission` (SYSTEM, `S-1-5-18`)                                                                                                                                                         |
| Directory-removal task | `\OpenPathDecommissionCleanup` (one-shot, SYSTEM)                                                                                                                                                    |
| Root                   | `%ProgramFiles%\OpenPath-Decommission\` (native Program Files; SYSTEM and Administrators only)                                                                                                       |
| Files                  | `request.json` (API URL, machine token, command id), `state.json` (attempt, uninstalled, ackOnlyFirings), `decommission.log` (kept after cleanup), `runner\` (runner, uninstaller and `lib\` copies) |

An attempt counts as completed only when the uninstaller exited `0`, the
install root is gone and no `OpenPath-*` scheduled task remains.

### Linux

| Item      | Value                                                                                                 |
| --------- | ----------------------------------------------------------------------------------------------------- |
| Units     | `decommission-openpath.service` (oneshot) and `decommission-openpath.timer` in `/etc/systemd/system/` |
| Directory | `/var/lib/openpath-decommission/` (root only, `0700`)                                                 |
| Files     | `request.json` (`0600`), `state.json`, `run.sh` (the runner), `run.lock`                              |

The runner purges the `openpath-dnsmasq` package (or runs `uninstall.sh` on
script installs). The package removal restores the system resolver before
deleting `/var/lib/openpath`: the systemd-resolved stub, then the saved
resolv.conf, then the network's DHCP DNS, the default gateway, and `8.8.8.8`
last, so captive portals that only resolve through the network's own DNS keep
working. After a failed purge the runner restores DNS the same way when
`resolv.conf` still points at a stopped local resolver.

## Cleaning Up a Stuck PC by Hand

Reinstalling OpenPath does this automatically. To remove a runner without
reinstalling:

Windows (elevated PowerShell):

```powershell
foreach ($name in 'OpenPathDecommission', 'OpenPathDecommissionCleanup') {
    Stop-ScheduledTask -TaskName $name -TaskPath '\' -ErrorAction SilentlyContinue
    Unregister-ScheduledTask -TaskName $name -TaskPath '\' -Confirm:$false -ErrorAction SilentlyContinue
}
$root = Join-Path $env:ProgramW6432 'OpenPath-Decommission'
Remove-Item -LiteralPath (Join-Path $root 'request.json'), (Join-Path $root 'state.json') -Force -ErrorAction SilentlyContinue
Remove-Item -LiteralPath (Join-Path $root 'runner') -Recurse -Force -ErrorAction SilentlyContinue
```

Linux (as root):

```bash
systemctl disable --now decommission-openpath.timer
systemctl stop decommission-openpath.service
rm -f /etc/systemd/system/decommission-openpath.service /etc/systemd/system/decommission-openpath.timer
systemctl daemon-reload
rm -rf /var/lib/openpath-decommission
```

Then, in the panel, use **Remove without uninstalling** if the PC should leave
the classroom, or reinstall/re-register it to keep it.

If a failed decommission left the PC without DNS (Linux), run
`/usr/local/lib/openpath/uninstall.sh --unattended` if it still exists, or
point `/etc/resolv.conf` at the network's DNS server.
