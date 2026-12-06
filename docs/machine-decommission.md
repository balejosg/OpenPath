# Removing a Machine (Decommission vs Forget)

> Status: maintained
> Applies to: OpenPath API, React SPA, Linux and Windows agents
> Last verified: 2026-12-05
> Source of truth: `api/src/lib/classroom-storage-machines.ts`, `api/src/routes/machines/decommission.ts`, `windows/Uninstall-OpenPath.ps1`, `windows/scripts/Invoke-OpenPathDecommission.ps1`, `linux/libexec/openpath-decommission.sh`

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

## Network First: The Two Safe States

During a decommission a PC is only ever in one of two states:

- **A, OpenPath complete:** agent, scheduled tasks/timers, firewall, local DNS
  and captive-portal recovery all working, as before the request.
- **B, network without OpenPath:** no OpenPath firewall rules and the DNS the
  network hands out (DHCP). On split-DNS networks, such as captive-portal
  networks whose portal host only resolves through the network's own DNS, this
  is the only resolver that reaches the portal.

The agent is only retired once the PC is in B and the network has been checked.
Each attempt:

1. **Freezes the agent without deleting it.** Windows disables (does not
   unregister) every `OpenPath-*` task, stops the running ones and their
   processes, and takes the update lock. Linux stops (does not disable) the
   update, watchdog, agent-update and runtime-dependency units, the captive
   portal detector and the SSE listener. On its first freeze Windows records
   which tasks were enabled in `frozen-tasks.json` in the runner root, so a
   later rollback never re-enables a task that was disabled on purpose, even
   after an earlier attempt left every task disabled.
2. **Moves to B.** Windows removes the OpenPath firewall rules, returns every
   active adapter to the DNS of its DHCP lease (IPv4 and IPv6) and stops
   Acrylic without uninstalling it. Linux flushes OpenPath's iptables and
   ip6tables rules (OUTPUT, the FORWARD default-deny) and ipsets without saving
   over the agent's ruleset, restores `resolv.conf` (see below) and stops
   `dnsmasq`.
3. **Checks B.** The network's DNS, read from the adapter (Windows) or from the
   restored `resolv.conf` (Linux) and never a fixed public resolver, must
   answer for the API host (skipped when it is an IP address) and for
   `www.msftconnecttest.com` within 60 s. Windows skips the `fec0:0:0:ffff::`
   placeholders and queries a link-local server through its adapter
   (`fe80::1%<interface index>`). Behind the systemd-resolved stub (`127.0.0.53`)
   Linux asks the network's DNS that resolved holds directly: only the per-link
   servers `resolvectl dns` reports (what NetworkManager pushes from the DHCP
   lease) that `/run/systemd/resolve/resolv.conf` also lists, so neither a
   `FallbackDNS` server nor a global `DNS=` (for example a distribution's public
   resolver) can pass the check on a split-DNS network. While resolved has no
   link DNS yet it asks NetworkManager to push it (`nmcli general reload
dns-rc`, then once more with `conf dns-full` for a NetworkManager that
   started while resolved was off; a reload of NetworkManager where nmcli
   cannot). Any answer counts, a captive portal's
   address included. HTTPS is not required: with an expired portal session it
   would not get through, and B is still the right state.
4. **Rolls back to A when the check fails.** Windows puts the protection back
   with the agent's own `Restore-OpenPathProtectedMode` from the runner's
   `lib` copy (Acrylic started, adapters on `127.0.0.1`, DNS firewall) and
   requires the firewall to verify as active (`Test-FirewallActive`), then
   re-enables the recorded tasks and restarts the ones that were running; the
   uninstaller exits `3`. The rollback respects the agent's mode as its startup
   reconcile does: a disabled classroom (cached whitelist `#DESACTIVADO`) only
   gets its tasks and Acrylic back, and with an active captive-portal marker
   the watchdog task is started to reconcile the portal state. Linux restarts
   `openpath-firewall-restore.service` (the agent's saved ruleset and its
   ipsets) in protected mode, writes OpenPath's `resolv.conf`, stops and disables
   systemd-resolved again (as the install does), starts `dnsmasq` and starts
   the agent's enabled units again. The attempt is reported as failed with the
   error `network-check-failed`. The Windows egress floor (when enabled) is not
   part of the rollback; the agent's next update cycle reapplies it. If the
   rollback itself fails, the agent is frozen again (so no re-enabled task
   re-arms DNS or the firewall), B is forced again and the attempt is reported
   as failed with the reason.

   Linux disabled and default portal modes already use passthrough dnsmasq and
   save permissive IPv4 rules. The boot-time restore service can nevertheless
   install a fail-closed seed if those saved rules are missing or invalid, or
   restore an older IPv6 ruleset. During rollback the runner therefore leaves
   the firewall open for a disabled classroom and for a portal whose live IPv4
   and IPv6 chains were both unambiguously permissive. A scoped or ambiguous
   portal continues to restore the saved firewall; the detector reconciles the
   portal state after the agent resumes.

5. **Only then retires the agent:** Windows unregisters the tasks, removes
   AppLocker rules and browser policies, uninstalls Acrylic and deletes the
   files; Linux purges the package (or runs `uninstall.sh`). A failure here
   leaves the PC in B; the Windows install root is kept for the retry.

Every acknowledgement is sent after this, from a PC in A or B, so it can always
reach the API. What the administrator sees:

| PC state after an attempt             | Panel                                                        |
| ------------------------------------- | ------------------------------------------------------------ |
| Removed                               | The row disappears (`completed`).                            |
| Rolled back to A                      | "Uninstalling... (attempt n/5 failed: network-check-failed)" |
| B, removal failed or rollback failed  | "Uninstalling... (attempt n/5 failed: <error>)"              |
| A after the fifth rolled-back attempt | "Uninstall failed: network-check-failed"                     |

After a final `network-check-failed` the agent is alive and filtering, so
**Remove without uninstalling** sends it to fail-open (the documented
behavior of forget). A PC whose network only works with static DNS servers
(no DHCP DNS) always ends this way: the check never falls back to the static
servers of the agent's DNS snapshot. Windows remote decommission assumes the
active adapters obtain DNS through DHCP; static DNS can make the network check
fail with `network-check-failed`.

The Linux check is only proven in the apt lane, where a stand-in `nmcli`
pushes the link DNS; acceptance needs a real NetworkManager desktop (ideally on
a captive-portal network), including one whose NetworkManager started while
systemd-resolved was disabled by the install.

On Linux, B is not reboot-stable: the agent's units stay enabled while frozen,
so a reboot after a failed purge brings the PC back to A (filtering with its
agent), and the next firing of the runner starts over. The same order applies to a manual uninstall
(`Uninstall-OpenPath.ps1` without `-Decommission`, `uninstall.sh`), but only a
decommission checks the network and rolls back.

## The Runner on the PC

After `started` the agent stages a self-contained runner outside the install
tree (the uninstaller deletes the install tree and every `OpenPath-*` task or
`openpath-*` unit). The runner makes up to 5 attempts: the first about 60 s
after staging, then every hour and at every boot. Each failed attempt sends
`failed` (the fifth with `final: true`). A completed run cleans up after itself.
A final failure cleans up when its acknowledgement is accepted or explicitly
stale. An undelivered final failure is stored without the machine token and
retried on up to five subsequent firings without reopening the network or
rerunning the uninstaller. If those retries are exhausted, cleanup leaves a
marker containing only the command ID so the agent cannot schedule that same
command again.

The server keeps sending the directive while the decommission is `started`.
The agent's update cycle yields to the runner only on the cycle that staged it
and while an attempt is running (the `OpenPathDecommission` task is running, or
`decommission-openpath.service` is activating). Between attempts, for example
after a rollback to A, the cycles download and apply the whitelist as usual. A
cycle that is running when an attempt starts is stopped by the attempt's freeze
before the network is touched.

If the uninstall succeeded but the `completed` acknowledgement could not be
delivered, the runner records `uninstalled: true` in `state.json` and later
firings only resend `completed` (they never run the uninstaller again). It
cleans up once the server accepts or rejects it, or after 5 such firings.

### Windows

| Item                   | Value                                                                                                                                                                                                                                                             |
| ---------------------- | ----------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------- |
| Scheduled task         | `\OpenPathDecommission` (SYSTEM, `S-1-5-18`)                                                                                                                                                                                                                      |
| Directory-removal task | `\OpenPathDecommissionCleanup` (one-shot, SYSTEM)                                                                                                                                                                                                                 |
| Root                   | `%ProgramFiles%\OpenPath-Decommission\` (native Program Files; SYSTEM and Administrators only)                                                                                                                                                                    |
| Files                  | `request.json` (API URL, machine token, command id), `state.json` (attempt, uninstalled, ackOnlyFirings), `frozen-tasks.json` (tasks enabled before the first freeze), `decommission.log` (kept after cleanup), `runner\` (runner, uninstaller and `lib\` copies) |

An attempt counts as completed only when the uninstaller exited `0`, the
install root is gone and no `OpenPath-*` scheduled task remains. Uninstaller
exit codes with `-Decommission`: `0` removed, `1` critical failure (install
root kept), `2` non-critical leftovers, `3` rolled back after a failed network
check (reported as `network-check-failed`).

### Linux

| Item      | Value                                                                                                 |
| --------- | ----------------------------------------------------------------------------------------------------- |
| Units     | `decommission-openpath.service` (oneshot) and `decommission-openpath.timer` in `/etc/systemd/system/` |
| Directory | `/var/lib/openpath-decommission/` (root only, `0700`)                                                 |
| Files     | `request.json` (`0600`), `state.json`, `run.sh` (the runner), `run.lock`                              |

The runner purges the `openpath-dnsmasq` package (or runs `uninstall.sh` on
script installs) once the network check passed. The resolver of state B comes
from the same restore block the package removal uses (kept identical in
`postrm`, `uninstall.sh` and the runner): the systemd-resolved stub, then the
saved resolv.conf, then the network's DHCP DNS, the default gateway, and
`8.8.8.8` last. A saved resolv.conf that only names OpenPath's resolver
(`127.0.0.1`) is skipped, and one that only names the systemd-resolved stub
(`127.0.0.53`) is only used while systemd-resolved runs. The network check
never asks the `8.8.8.8` last resort the block adds itself. The package
removal finds the PC already in B; its own restore is idempotent.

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

A failed attempt leaves the PC in A (protected, agent running) or B (network
DNS, no OpenPath rules). A Linux PC left in B by a failed purge has its agent
timers stopped until the next boot or the next runner firing; to finish by
hand run `/usr/local/lib/openpath/uninstall.sh --unattended` if it still
exists.
