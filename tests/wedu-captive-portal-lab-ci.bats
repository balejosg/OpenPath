#!/usr/bin/env bats
################################################################################
# wedu-captive-portal-lab-ci.bats - Contract pins for the WEDU captive-portal
# lab CI driver (scripts/run-wedu-captive-portal-lab-ci.sh).
#
# The Windows runner (Proxmox VM) can carry a leftover OpenPath DNS-enforcement
# component across runs: AcrylicDNSProxySvc Running plus the adapter DNS pinned
# to the Acrylic loopback 127.0.0.1. That pin survives the pre-lab snapshot and
# keeps the DHCP-offered lab resolver 10.77.0.53 off the adapter, so the network
# convergence loop never sees the expected DNS and the lab fails intermittently.
#
# configure_windows_lab_network() must therefore neutralize that leftover pin
# (stop Acrylic + reset adapter DNS) BEFORE its convergence loop, mirroring the
# firewall pre-clean already present in move_windows_vm_to_lab(). These tests pin
# that step so a future edit cannot silently drop it or move it after the loop.
################################################################################

load 'test_helper'

setup() {
    SCRIPT="$PROJECT_DIR/scripts/run-wedu-captive-portal-lab-ci.sh"
}

@test "WEDU lab CI driver exists" {
    [ -f "$SCRIPT" ]
}

@test "configure_windows_lab_network stops the leftover Acrylic DNS proxy service" {
    grep -q "Stop-Service -Name 'AcrylicDNSProxySvc'" "$SCRIPT"
}

@test "configure_windows_lab_network resets the leftover adapter DNS pin to DHCP" {
    # The static 127.0.0.1 pin is cleared by resetting adapter DNS so the
    # DHCP-offered lab resolver (10.77.0.53) can take on the adapter.
    grep -q 'ResetServerAddresses' "$SCRIPT"
}

@test "Acrylic neutralization is best-effort / non-fatal like the firewall pre-clean" {
    grep -q 'Acrylic DNS pin neutralization warning (non-fatal)' "$SCRIPT"
}

@test "Acrylic neutralization runs inside configure_windows_lab_network, before the convergence loop" {
    local func_line stop_line loop_line
    func_line="$(grep -n '^configure_windows_lab_network() {' "$SCRIPT" | head -1 | cut -d: -f1)"
    stop_line="$(grep -n "Stop-Service -Name 'AcrylicDNSProxySvc'" "$SCRIPT" | head -1 | cut -d: -f1)"
    # Fixed-string match: the heredoc stores the PowerShell loop verbatim as
    # 'for (\$attempt = 1', so BRE would mis-handle the literal backslash-dollar.
    loop_line="$(grep -Fn 'for (\$attempt = 1' "$SCRIPT" | head -1 | cut -d: -f1)"

    [ -n "$func_line" ]
    [ -n "$stop_line" ]
    [ -n "$loop_line" ]
    # Must be after the function opens and strictly before the DHCP convergence loop.
    [ "$func_line" -lt "$stop_line" ]
    [ "$stop_line" -lt "$loop_line" ]
}

@test "convergence loop explicitly asserts the lab resolver on the adapter (reset cannot clear the static 127.0.0.1 pin)" {
    # -ResetServerAddresses cannot clear a static NameServer=127.0.0.1 pin (verified live on
    # the runner); once a lab-subnet IP has landed the loop must explicitly
    # Set-DnsClientServerAddress -ServerAddresses the expected lab DNS, or convergence never
    # sees 10.77.0.53 on a runner carrying a leftover OpenPath DNS pin.
    grep -qF -- "-ServerAddresses '\$EXPECTED_DNS'" "$SCRIPT"
    # That explicit assertion must live inside the convergence loop (after 'for (\$attempt').
    local loop_line set_line
    loop_line="$(grep -Fn 'for (\$attempt = 1' "$SCRIPT" | head -1 | cut -d: -f1)"
    set_line="$(grep -Fn -- "-ServerAddresses '\$EXPECTED_DNS'" "$SCRIPT" | head -1 | cut -d: -f1)"
    [ -n "$loop_line" ]
    [ -n "$set_line" ]
    [ "$loop_line" -lt "$set_line" ]
}

@test "WEDU lab targets dedicated VM 110 by default and skips runner checks without a runner name" {
  grep -q 'OPENPATH_WEDU_CI_WINDOWS_VMID:-110' "$SCRIPT"
  grep -q 'OPENPATH_WEDU_CI_WINDOWS_RUNNER_NAME:-}' "$SCRIPT"
  run awk '/^assert_openpath_runner_idle\(\)/,/^}/' "$SCRIPT"
  [[ "$output" == *'[ -z "$WINDOWS_RUNNER_NAME" ]'* ]]
  run awk '/^wait_for_openpath_runner_online\(\)/,/^}/' "$SCRIPT"
  [[ "$output" == *'[ -z "$WINDOWS_RUNNER_NAME" ]'* ]]
}

@test "WEDU lab direct runner is pinned to the lab VMID, not its 105 default" {
  grep -q -- '--vmid "$WINDOWS_VMID"' "$SCRIPT"
}

# Desktop Survival shares VM 110 and leaves it stopped on its own survival-pro-*
# snapshot (no pwsh). A WEDU run that starts from that state fails the runner
# baseline check ("pwsh is required on the Windows runner"). The lab must reset
# the VM to its configured base snapshot itself, after taking the lab lock and
# before starting the VM.
@test "WEDU lab resets the Windows VM to its configured base snapshot before starting it" {
  grep -q 'OPENPATH_WEDU_CI_WINDOWS_BASE_SNAPSHOT:-}' "$SCRIPT"
  run awk '/^reset_windows_vm_to_base_snapshot\(\)/,/^}/' "$SCRIPT"
  [[ "$output" == *'[ -z "$WINDOWS_BASE_SNAPSHOT" ]'* ]]
  [[ "$output" == *'qm listsnapshot "$WINDOWS_VMID"'* ]]
  [[ "$output" == *'qm stop "$WINDOWS_VMID"'* ]]
  [[ "$output" == *'qm rollback "$WINDOWS_VMID" "$WINDOWS_BASE_SNAPSHOT"'* ]]
  run awk '/^main\(\)/,/^}/' "$SCRIPT"
  lock_line=$(printf '%s\n' "$output" | grep -n 'LOCK_ACQUIRED=1' | head -1 | cut -d: -f1)
  reset_line=$(printf '%s\n' "$output" | grep -n 'reset_windows_vm_to_base_snapshot' | head -1 | cut -d: -f1)
  start_line=$(printf '%s\n' "$output" | grep -n 'ensure_windows_vm_running' | head -1 | cut -d: -f1)
  [ -n "$reset_line" ]
  [ "$lock_line" -lt "$reset_line" ]
  [ "$reset_line" -lt "$start_line" ]
}

# The snapshots of VM 110 moved from SATA to VirtIO SCSI; a fixed "order=sata0" then
# failed every run right after the pre-lab snapshot.
@test "WEDU lab boots from the system disk of the VM, whatever its bus" {
  run awk '/^move_windows_vm_to_lab\(\)/,/^}/' "$SCRIPT"
  [[ "$output" == *'--boot "order=$SYSTEM_DISK"'* ]]
  eval "$(awk '/^extract_system_disk\(\)/,/^}/' "$SCRIPT")"

  run extract_system_disk <<'CONFIG'
boot: order=scsi0
ide2: local:iso/windows.iso,media=cdrom,size=1K
sata1: local:iso/virtio-win.iso,media=cdrom,size=1K
scsi0: pool:vm-110-disk-1,discard=on,iothread=1,size=64G,ssd=1
scsihw: virtio-scsi-single
CONFIG
  [ "$output" = "scsi0" ]

  run extract_system_disk <<'CONFIG'
boot: order=ide2;sata0;sata2
ide2: local:iso/windows.iso,media=cdrom,size=1K
sata0: pool:vm-110-disk-1,discard=on,size=64G,ssd=1
sata2: local:iso/autounattend.iso,media=cdrom,size=1K
CONFIG
  [ "$output" = "sata0" ]
}

@test "WEDU lab workflow pins the golden base snapshot for VM 110" {
  grep -q "OPENPATH_WEDU_CI_WINDOWS_BASE_SNAPSHOT: \${{ vars.OPENPATH_WEDU_CI_WINDOWS_BASE_SNAPSHOT || 'wedu-golden-20261116' }}" \
    "$PROJECT_DIR/.github/workflows/wedu-captive-portal-lab.yml"
}

################################################################################
# Remote lock and gateway reset behaviour. These run the real functions with the
# Proxmox calls replaced: a gateway reset that failed once (HTTP 500) ended
# cleanup before it released the lab lock, and every later run was refused.
################################################################################

write_lab_harness() {
    HARNESS="$BATS_TEST_TMPDIR/harness.sh"
    {
        echo 'set -euo pipefail'
        awk '/^(fail|warn|log|require_guest_exec_success|reset_gateway_captive|cleanup|run_gateway_preflight)\(\) \{/,/^}/' "$SCRIPT"
        cat <<'SH'
sleep() { :; }
stop_overlay_server() { :; }
restore_windows_vm() { :; }
openpath_wedu_release_remote_lock() { echo "LOCK RELEASED"; }
# Answers one scripted guest-exec reply per call; the last one repeats.
ssh_proxmox() {
  local count
  count="$(cat "$ARTIFACT_DIR/calls" 2>/dev/null || echo 0)"
  count=$((count + 1))
  echo "$count" > "$ARTIFACT_DIR/calls"
  if [ "$count" -le "${FAILED_RESETS:-0}" ]; then
    printf '{"exited":1,"exitcode":1,"err-data":"gateway mode request failed: reset failed: exit status 141\\n"}'
  else
    printf '{"exited":1,"exitcode":0,"out-data":"captive\\n"}'
  fi
}
GATEWAY_VMID=0 WINDOWS_VMID=0 PROXMOX_HOST=none REMOTE_LOCK_DIR=none LOCK_OWNER=test
SNAPSHOT_CREATED=0 RUNNER_SERVICES_STOPPED=0 VM_STARTED_BY_LAB=0 LOCK_ACQUIRED=1 CLEANUP_FAILED=0
SH
    } > "$HARNESS"
    export ARTIFACT_DIR="$BATS_TEST_TMPDIR/artifacts"
    mkdir -p "$ARTIFACT_DIR"
}

@test "WEDU lab cleanup releases the remote lock even when the gateway never returns to captive" {
    write_lab_harness
    printf 'trap cleanup EXIT\ntrue\n' >> "$HARNESS"

    FAILED_RESETS=99 run bash "$HARNESS"

    [ "$status" -eq 1 ]
    [[ "$output" == *"LOCK RELEASED"* ]]
    [[ "$output" == *"Gateway reset did not leave firewall in captive mode"* ]]
    # The gateway's own error must be visible, not just the stale mode.
    [[ "$output" == *"exit status 141"* ]]
}

@test "WEDU lab gateway reset retries a transient failure" {
    write_lab_harness
    printf 'trap cleanup EXIT\ntrue\n' >> "$HARNESS"

    FAILED_RESETS=1 run bash "$HARNESS"

    [ "$status" -eq 0 ]
    [[ "$output" == *"LOCK RELEASED"* ]]
    [ "$(cat "$ARTIFACT_DIR/calls")" -eq 2 ]
}

@test "WEDU lab stops before the diagnostic when the gateway reset keeps failing" {
    write_lab_harness
    printf 'reset_gateway_captive\necho DIAGNOSTIC RAN\n' >> "$HARNESS"

    FAILED_RESETS=99 run bash "$HARNESS"

    [ "$status" -ne 0 ]
    [[ "$output" != *"DIAGNOSTIC RAN"* ]]
}

@test "WEDU lab preflight tells a held lab lock apart from a broken gateway" {
    write_lab_harness
    export REPO_ROOT="$BATS_TEST_TMPDIR/repo"
    mkdir -p "$REPO_ROOT/scripts"
    echo run_gateway_preflight >> "$HARNESS"

    echo 'exit 75' > "$REPO_ROOT/scripts/wedu-captive-portal-gateway-healthcheck.sh"
    run bash "$HARNESS"
    [ "$status" -eq 1 ]
    [[ "$output" == *"could not take the WEDU lab lock"* ]]
    [[ "$output" != *"VM 121"* ]]

    echo 'exit 1' > "$REPO_ROOT/scripts/wedu-captive-portal-gateway-healthcheck.sh"
    run bash "$HARNESS"
    [ "$status" -eq 1 ]
    [[ "$output" == *"gateway preflight failed"* ]]
    [[ "$output" != *"could not take"* ]]

    echo 'exit 0' > "$REPO_ROOT/scripts/wedu-captive-portal-gateway-healthcheck.sh"
    run bash "$HARNESS"
    [ "$status" -eq 0 ]
}

@test "WEDU gateway healthcheck exits 75 when it cannot take the lab lock" {
    mkdir -p "$BATS_TEST_TMPDIR/bin"
    printf '#!/usr/bin/env bash\ncat >/dev/null\necho "WEDU lab lock is already held at /run/x" >&2\nexit 1\n' > "$BATS_TEST_TMPDIR/bin/ssh"
    chmod +x "$BATS_TEST_TMPDIR/bin/ssh"

    PATH="$BATS_TEST_TMPDIR/bin:$PATH" OPENPATH_WEDU_CI_PROXMOX_HOST=none \
        OPENPATH_WEDU_CI_ARTIFACT_DIR="$BATS_TEST_TMPDIR/artifacts" \
        run bash "$PROJECT_DIR/scripts/wedu-captive-portal-gateway-healthcheck.sh"

    [ "$status" -eq 75 ]
    [[ "$output" == *"already held"* ]]
}

@test "WEDU gateway healthcheck retries a transient mode change failure" {
    HARNESS="$BATS_TEST_TMPDIR/healthcheck.sh"
    {
        echo 'set -euo pipefail'
        awk '/^set_gateway_mode\(\) \{/,/^}/' "$PROJECT_DIR/scripts/wedu-captive-portal-gateway-healthcheck.sh"
        cat <<'SH'
GATEWAY_URL=http://gateway
sleep() { :; }
gateway_exec() {
  echo x >> "$CALLS"
  [ "$(wc -l < "$CALLS")" -ge "$SUCCEED_AT" ] || return 1
  echo captive
}
set_gateway_mode /lab/reset
SH
    } > "$HARNESS"

    export CALLS="$BATS_TEST_TMPDIR/calls"
    # Callers read the mode from stdout, so the retry warning must stay out of it.
    SUCCEED_AT=2 run bash -c 'bash "$1" 2>/dev/null' _ "$HARNESS"
    [ "$status" -eq 0 ]
    [ "$output" = "captive" ]

    rm -f "$CALLS"
    SUCCEED_AT=99 run bash "$HARNESS"
    [ "$status" -ne 0 ]
    [ "$(wc -l < "$CALLS")" -eq 3 ]
}

# The lab runs on either DNS engine, chosen by the operator; openpathd is the default.
write_diagnostic_harness() {
    HARNESS="$BATS_TEST_TMPDIR/diagnostic.sh"
    export CALLS="$BATS_TEST_TMPDIR/calls"
    {
        echo 'set -euo pipefail'
        grep '^DNS_ENGINE=' "$SCRIPT"
        awk '/^run_wedu_direct_diagnostic\(\) \{/,/^}/' "$SCRIPT"
        cat <<'SH'
REPO_ROOT="$BATS_TEST_TMPDIR"
ARTIFACT_DIR="$BATS_TEST_TMPDIR/artifacts"
PROXMOX_HOST=proxmox WINDOWS_VMID=110 WINDOWS_REPO_ROOT=C:\\ci DIRECT_TIMEOUT_SECONDS=900
GATEWAY_URL=http://gateway EXPECTED_DNS=10.77.0.53 EXPECTED_SUBNET=10.77.0.0/24
read_gateway_token() { echo token; }
fail() { echo "FAIL: $*"; exit 1; }
npm() { echo "diagnostic engine=${OPENPATH_WEDU_LAB_DNS_ENGINE:-unset}" >>"$CALLS"; }
node() { echo "assert ${*:2}" >>"$CALLS"; }
run_wedu_direct_diagnostic
SH
    } >"$HARNESS"
}

@test "WEDU lab runs on openpathd by default and requires it of the result" {
    write_diagnostic_harness

    run env -u OPENPATH_WEDU_LAB_DNS_ENGINE bash "$HARNESS"

    [ "$status" -eq 0 ]
    grep -qx 'diagnostic engine=openpathd' "$CALLS"
    grep -q -- '--evidence-mode target-platform --dns-engine openpathd$' "$CALLS"
}

@test "WEDU lab hands the engine the operator chose to the diagnostic and to the validator" {
    write_diagnostic_harness

    OPENPATH_WEDU_LAB_DNS_ENGINE=acrylic run bash "$HARNESS"

    [ "$status" -eq 0 ]
    grep -qx 'diagnostic engine=acrylic' "$CALLS"
    grep -q -- '--dns-engine acrylic$' "$CALLS"
}

@test "WEDU lab refuses an unknown DNS engine before it touches anything" {
    OPENPATH_WEDU_LAB_DNS_ENGINE=dnsmasq OPENPATH_WEDU_CI_DRY_RUN=1 \
        OPENPATH_WEDU_CI_ARTIFACT_DIR="$BATS_TEST_TMPDIR/artifacts" run bash "$SCRIPT"

    [ "$status" -eq 1 ]
    [[ "$output" == *"OPENPATH_WEDU_LAB_DNS_ENGINE must be openpathd or acrylic"* ]]
    [[ "$output" != *"would mutate"* ]]
}

@test "configure_windows_lab_network also stops a leftover openpathd before the convergence loop" {
    local stop_line loop_line
    stop_line="$(grep -n "Stop-Service -Name 'OpenPathAgentSvc'" "$SCRIPT" | head -1 | cut -d: -f1)"
    loop_line="$(grep -Fn 'for (\$attempt = 1' "$SCRIPT" | head -1 | cut -d: -f1)"

    [ -n "$stop_line" ]
    [ "$stop_line" -lt "$loop_line" ]
}
