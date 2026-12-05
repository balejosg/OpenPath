#!/usr/bin/env bats
################################################################################
# decommission.bats - Linux remote decommission runner and uninstaller contract
#
# The runner is exercised against PATH-prepended fakes (apt-get, dpkg, systemctl,
# curl, sleep) and an overridable state/unit directory, so nothing touches the
# real system.
################################################################################

load 'test_helper'

RUNNER_SOURCE="$BATS_TEST_DIRNAME/../linux/libexec/openpath-decommission.sh"
COMMAND_ID="123e4567-e89b-42d3-a456-426614174000"
TOKEN="tok_SECRET.value-123"

setup() {
    TEST_TMP_DIR="$(mktemp -d)"
    export TEST_TMP_DIR
    export FAKE_BIN="$TEST_TMP_DIR/bin"
    export CALLS_LOG="$TEST_TMP_DIR/calls.log"
    export OPENPATH_DECOMMISSION_DIR="$TEST_TMP_DIR/decommission"
    export OPENPATH_DECOMMISSION_UNIT_DIR="$TEST_TMP_DIR/units"
    export OPENPATH_DECOMMISSION_UNINSTALL="$TEST_TMP_DIR/uninstall.sh"
    export OPENPATH_DECOMMISSION_LOCK_RETRY_SECONDS=30
    export OPENPATH_DECOMMISSION_LOCK_MAX_RETRIES=3
    export OPENPATH_DECOMMISSION_ACK_RETRY_SECONDS=10
    mkdir -p "$FAKE_BIN" "$OPENPATH_DECOMMISSION_DIR" "$OPENPATH_DECOMMISSION_UNIT_DIR"
    : >"$CALLS_LOG"

    cp "$RUNNER_SOURCE" "$OPENPATH_DECOMMISSION_DIR/run.sh"
    chmod +x "$OPENPATH_DECOMMISSION_DIR/run.sh"
    : >"$OPENPATH_DECOMMISSION_UNIT_DIR/decommission-openpath.service"
    : >"$OPENPATH_DECOMMISSION_UNIT_DIR/decommission-openpath.timer"
    write_request

    # dpkg-query: package state comes from DPKG_STATE (default: installed);
    # "absent" mimics a package dpkg has never heard of (exit 1); DPKG_QUERY_CODE
    # forces an arbitrary failure exit code.
    cat >"$FAKE_BIN/dpkg-query" <<'STUB'
#!/bin/bash
echo "dpkg-query $*" >>"$CALLS_LOG"
state="${DPKG_STATE:-installed}"
if [ -n "${DPKG_QUERY_CODE:-}" ]; then
    echo "dpkg-query: error: unexpected failure" >&2
    exit "$DPKG_QUERY_CODE"
fi
if [ "$state" = "absent" ]; then
    echo "dpkg-query: no packages found matching openpath-dnsmasq" >&2
    exit 1
fi
printf '%s' "$state"
STUB
    # dpkg --purge fallback: DPKG_PURGE_CODE (default 1 = fails).
    cat >"$FAKE_BIN/dpkg" <<'STUB'
#!/bin/bash
echo "dpkg $*" >>"$CALLS_LOG"
exit "${DPKG_PURGE_CODE:-1}"
STUB
    # apt-get: each call consumes the next code from the apt-codes file; "lock"
    # prints the real dpkg lock wording.
    cat >"$FAKE_BIN/apt-get" <<'STUB'
#!/bin/bash
echo "apt-get $* DEBIAN_FRONTEND=${DEBIAN_FRONTEND:-}" >>"$CALLS_LOG"
codes_file="$TEST_TMP_DIR/apt-codes"
code=0
if [ -s "$codes_file" ]; then
    code="$(head -n 1 "$codes_file")"
    tail -n +2 "$codes_file" >"$codes_file.next" && mv "$codes_file.next" "$codes_file"
fi
case "$code" in
    lock)
        echo "E: Could not get lock /var/lib/dpkg/lock-frontend. It is held by process 99 (apt)" >&2
        exit 100
        ;;
    0) exit 0 ;;
    *)
        echo "E: fake apt failure for ${TOKEN_LEAK:-nobody}" >&2
        exit "$code"
        ;;
esac
STUB
    cat >"$FAKE_BIN/systemctl" <<'STUB'
#!/bin/bash
echo "systemctl $*" >>"$CALLS_LOG"
STUB
    cat >"$FAKE_BIN/sleep" <<'STUB'
#!/bin/bash
echo "sleep $*" >>"$CALLS_LOG"
STUB
    # curl: parses -o / -K -, records the request, answers CURL_STATUS/CURL_BODY.
    cat >"$FAKE_BIN/curl" <<'STUB'
#!/bin/bash
out=""
url=""
data=""
config=""
redirects="follow"
while [ $# -gt 0 ]; do
    case "$1" in
        -o) out="$2"; shift 2 ;;
        --data-binary) data="$2"; shift 2 ;;
        --max-redirs) redirects="$2"; shift 2 ;;
        -K) config="$(cat)"; shift 2 ;;
        -L | --location) redirects="follow"; shift ;;
        -w | -X | -H | --connect-timeout | --max-time) shift 2 ;;
        -*) shift ;;
        *) url="$1"; shift ;;
    esac
done
{
    echo "curl url=$url redirects=$redirects"
    echo "curl auth=$config"
    echo "curl data=$data"
} >>"$CALLS_LOG"
default_body='{"success":true}'
printf '%s' "${CURL_BODY:-$default_body}" >"$out"
printf '%s' "${CURL_STATUS:-200}"
STUB
    chmod +x "$FAKE_BIN"/*
    export PATH="$FAKE_BIN:$PATH"
}

teardown() {
    rm -rf "$TEST_TMP_DIR"
}

write_request() {
    cat >"$OPENPATH_DECOMMISSION_DIR/request.json" <<JSON
{"apiUrl":"https://api.example.test","machineToken":"$TOKEN","commandId":"$COMMAND_ID","ack":"started"}
JSON
    chmod 600 "$OPENPATH_DECOMMISSION_DIR/request.json"
}

set_apt_codes() {
    printf '%s\n' "$@" >"$TEST_TMP_DIR/apt-codes"
}

run_runner() {
    run "$OPENPATH_DECOMMISSION_DIR/run.sh"
}

@test "uses apt purge when the package is installed" {
    run_runner
    [ "$status" -eq 0 ]
    grep -qF 'apt-get purge -y openpath-dnsmasq DEBIAN_FRONTEND=noninteractive' "$CALLS_LOG"
    grep -qF 'curl url=https://api.example.test/api/machines/decommission/ack redirects=0' "$CALLS_LOG"
    grep -qF '"phase": "completed"' "$CALLS_LOG"
    grep -qF "\"commandId\": \"$COMMAND_ID\"" "$CALLS_LOG"
    grep -qF "Authorization: Bearer $TOKEN" "$CALLS_LOG"
    # Completed: units and directory are gone.
    [ ! -e "$OPENPATH_DECOMMISSION_DIR" ]
    [ ! -e "$OPENPATH_DECOMMISSION_UNIT_DIR/decommission-openpath.timer" ]
    [ ! -e "$OPENPATH_DECOMMISSION_UNIT_DIR/decommission-openpath.service" ]
    grep -qF 'systemctl daemon-reload' "$CALLS_LOG"
}

@test "falls back to uninstall.sh --unattended otherwise" {
    export DPKG_STATE=absent
    printf '#!/bin/bash\necho "uninstall.sh $*" >>"$CALLS_LOG"\n' >"$OPENPATH_DECOMMISSION_UNINSTALL"
    chmod +x "$OPENPATH_DECOMMISSION_UNINSTALL"
    run_runner
    [ "$status" -eq 0 ]
    grep -qF 'uninstall.sh --unattended' "$CALLS_LOG"
    ! grep -q '^apt-get' "$CALLS_LOG"
    grep -qF '"phase": "completed"' "$CALLS_LOG"
    [ ! -e "$OPENPATH_DECOMMISSION_DIR" ]
}

@test "retries on dpkg lock then succeeds when the lock frees up" {
    set_apt_codes lock lock 0
    run_runner
    [ "$status" -eq 0 ]
    [ "$(grep -c '^apt-get purge' "$CALLS_LOG")" -eq 3 ]
    [ "$(grep -c '^sleep 30$' "$CALLS_LOG")" -eq 2 ]
    grep -qF '"phase": "completed"' "$CALLS_LOG"
}

@test "retries on dpkg lock then reports failed after the limit" {
    set_apt_codes lock lock lock lock lock lock
    run_runner
    [ "$status" -ne 0 ]
    # 1 try + LOCK_MAX_RETRIES retries, 30 s apart.
    [ "$(grep -c '^apt-get purge' "$CALLS_LOG")" -eq 4 ]
    [ "$(grep -c '^sleep 30$' "$CALLS_LOG")" -eq 3 ]
    grep -qF '"phase": "failed"' "$CALLS_LOG"
    grep -qF '"attempt": 1' "$CALLS_LOG"
    grep -qF '"final": false' "$CALLS_LOG"
    grep -qi 'dpkg lock' "$CALLS_LOG"
    # Non-final: everything stays for the next timer firing.
    [ -f "$OPENPATH_DECOMMISSION_DIR/request.json" ]
    [ -f "$OPENPATH_DECOMMISSION_UNIT_DIR/decommission-openpath.timer" ]
    run python3 -c "import json,sys; print(json.load(open(sys.argv[1]))['attempt'])" "$OPENPATH_DECOMMISSION_DIR/state.json"
    [ "$output" = "1" ]
}

@test "failed ack never contains the token" {
    export TOKEN_LEAK="$TOKEN"
    set_apt_codes 7
    run_runner
    [ "$status" -ne 0 ]
    grep -qF '"phase": "failed"' "$CALLS_LOG"
    grep -qF 'fake apt failure' "$CALLS_LOG"
    grep -qF "[redacted]" "$CALLS_LOG"
    # Only the Authorization header line may carry the token.
    ! grep '^curl data=' "$CALLS_LOG" | grep -qF "$TOKEN"
    [[ "$output" != *"$TOKEN"* ]]
}

@test "failed ack error is capped at 500 characters" {
    cat >"$FAKE_BIN/apt-get" <<'STUB'
#!/bin/bash
head -c 3000 /dev/zero | tr '\0' 'x' >&2
exit 5
STUB
    run_runner
    [ "$status" -ne 0 ]
    error_length="$(grep '^curl data=' "$CALLS_LOG" | head -n 1 | python3 -c "
import json, sys
line = sys.stdin.read().split('curl data=', 1)[1]
print(len(json.loads(line)['error']))")"
    [ "$error_length" -gt 0 ]
    [ "$error_length" -le 500 ]
}

@test "final attempt removes both units and the directory" {
    printf '{"attempt": 4, "uninstalled": false, "ackOnlyFirings": 0}\n' >"$OPENPATH_DECOMMISSION_DIR/state.json"
    set_apt_codes 9
    run_runner
    [ "$status" -ne 0 ]
    grep -qF '"attempt": 5' "$CALLS_LOG"
    grep -qF '"final": true' "$CALLS_LOG"
    [ ! -e "$OPENPATH_DECOMMISSION_DIR" ]
    [ ! -e "$OPENPATH_DECOMMISSION_UNIT_DIR/decommission-openpath.timer" ]
    [ ! -e "$OPENPATH_DECOMMISSION_UNIT_DIR/decommission-openpath.service" ]
    grep -qF 'systemctl daemon-reload' "$CALLS_LOG"
}

@test "a captive-portal 200 HTML ack is not a success" {
    export CURL_BODY='<html>login</html>'
    run_runner
    # Uninstall happened but the completed ack was never confirmed: keep state to retry the ack only.
    [ "$status" -ne 0 ]
    [ "$(grep -c '^curl url=' "$CALLS_LOG")" -eq 3 ]
    [ -f "$OPENPATH_DECOMMISSION_DIR/state.json" ]
    run python3 -c "import json,sys; print(json.load(open(sys.argv[1]))['uninstalled'])" "$OPENPATH_DECOMMISSION_DIR/state.json"
    [ "$output" = "True" ]
}

@test "ack-only firing after an unconfirmed completed ack does not purge again" {
    printf '{"attempt": 1, "uninstalled": true, "ackOnlyFirings": 0}\n' >"$OPENPATH_DECOMMISSION_DIR/state.json"
    run_runner
    [ "$status" -eq 0 ]
    ! grep -q '^apt-get' "$CALLS_LOG"
    grep -qF '"phase": "completed"' "$CALLS_LOG"
    [ ! -e "$OPENPATH_DECOMMISSION_DIR" ]
}

@test "a stale or rejected completed ack stops the retries and cleans up" {
    export CURL_STATUS=403
    run_runner
    [ "$status" -eq 0 ]
    [ "$(grep -c '^curl url=' "$CALLS_LOG")" -eq 1 ]
    [ ! -e "$OPENPATH_DECOMMISSION_DIR" ]
}

@test "a non-final failure keeps units and state when the failed ack is rejected" {
    for code in 400 403 401; do
        export CURL_STATUS="$code"
        set_apt_codes 4
        : >"$CALLS_LOG"
        run_runner
        [ "$status" -ne 0 ]
        [ "$(grep -c '^curl url=' "$CALLS_LOG")" -eq 1 ]
        [ -f "$OPENPATH_DECOMMISSION_DIR/request.json" ]
        [ -f "$OPENPATH_DECOMMISSION_UNIT_DIR/decommission-openpath.timer" ]
        [ -f "$OPENPATH_DECOMMISSION_UNIT_DIR/decommission-openpath.service" ]
        [ -f "$OPENPATH_DECOMMISSION_DIR/state.json" ]
    done
}

@test "a rejected failed ack still ends at the final attempt" {
    printf '{"attempt": 4, "uninstalled": false, "ackOnlyFirings": 0}\n' >"$OPENPATH_DECOMMISSION_DIR/state.json"
    export CURL_STATUS=403
    set_apt_codes 4
    run_runner
    [ "$status" -ne 0 ]
    [ ! -e "$OPENPATH_DECOMMISSION_DIR" ]
}

@test "half-installed and half-configured packages go through the purge path" {
    for state in half-installed half-configured unpacked config-files triggers-pending; do
        export DPKG_STATE="$state"
        : >"$CALLS_LOG"
        write_request
        mkdir -p "$OPENPATH_DECOMMISSION_DIR" "$OPENPATH_DECOMMISSION_UNIT_DIR"
        run_runner
        [ "$status" -eq 0 ]
        grep -qF 'apt-get purge -y openpath-dnsmasq' "$CALLS_LOG"
        grep -qF '"phase": "completed"' "$CALLS_LOG"
        [ ! -e "$OPENPATH_DECOMMISSION_DIR" ]
        # Re-create the runner for the next loop iteration (cleanup removes it).
        mkdir -p "$OPENPATH_DECOMMISSION_DIR"
        cp "$RUNNER_SOURCE" "$OPENPATH_DECOMMISSION_DIR/run.sh"
        chmod +x "$OPENPATH_DECOMMISSION_DIR/run.sh"
    done
}

@test "falls back to dpkg --purge --force-remove-reinstreq when apt-get purge fails" {
    export DPKG_STATE=half-installed DPKG_PURGE_CODE=0
    set_apt_codes 100
    run_runner
    [ "$status" -eq 0 ]
    grep -qF 'dpkg --purge --force-remove-reinstreq openpath-dnsmasq' "$CALLS_LOG"
    grep -qF '"phase": "completed"' "$CALLS_LOG"
}

@test "reports failed when both apt-get purge and the dpkg fallback fail" {
    export DPKG_STATE=half-installed DPKG_PURGE_CODE=2
    set_apt_codes 100
    run_runner
    [ "$status" -ne 0 ]
    grep -qF '"phase": "failed"' "$CALLS_LOG"
    grep -qF 'dpkg --purge' "$CALLS_LOG"
    [ -f "$OPENPATH_DECOMMISSION_UNIT_DIR/decommission-openpath.timer" ]
}

@test "a dpkg lock failure does not trigger the dpkg fallback" {
    set_apt_codes lock lock lock lock
    run_runner
    [ "$status" -ne 0 ]
    ! grep -q '^dpkg --purge' "$CALLS_LOG"
}

@test "not installed and no uninstall.sh counts as already uninstalled" {
    export DPKG_STATE=absent
    run_runner
    [ "$status" -eq 0 ]
    ! grep -q '^apt-get' "$CALLS_LOG"
    grep -qF '"phase": "completed"' "$CALLS_LOG"
    [ ! -e "$OPENPATH_DECOMMISSION_DIR" ]
}

@test "not-installed dpkg state with uninstall.sh present still runs uninstall.sh" {
    export DPKG_STATE=not-installed
    printf '#!/bin/bash\necho "uninstall.sh $*" >>"$CALLS_LOG"\n' >"$OPENPATH_DECOMMISSION_UNINSTALL"
    chmod +x "$OPENPATH_DECOMMISSION_UNINSTALL"
    run_runner
    [ "$status" -eq 0 ]
    grep -qF 'uninstall.sh --unattended' "$CALLS_LOG"
}

@test "ack is tried three times 10 seconds apart" {
    export CURL_STATUS=500
    set_apt_codes 4
    run_runner
    [ "$(grep -c '^curl url=' "$CALLS_LOG")" -eq 3 ]
    [ "$(grep -c '^sleep 10$' "$CALLS_LOG")" -eq 2 ]
}

@test "missing request.json exits non-zero without uninstalling" {
    rm -f "$OPENPATH_DECOMMISSION_DIR/request.json"
    run_runner
    [ "$status" -ne 0 ]
    ! grep -q '^apt-get' "$CALLS_LOG"
    [ -d "$OPENPATH_DECOMMISSION_DIR" ]
}

@test "malformed request.json exits non-zero without uninstalling" {
    echo '{"apiUrl": "https://api.example.test", "machineToken": "x"' >"$OPENPATH_DECOMMISSION_DIR/request.json"
    run_runner
    [ "$status" -ne 0 ]
    ! grep -q '^apt-get' "$CALLS_LOG"
    [ -f "$OPENPATH_DECOMMISSION_UNIT_DIR/decommission-openpath.timer" ]

    echo '{"apiUrl":"https://api.example.test","machineToken":"x","commandId":"not-a-uuid"}' >"$OPENPATH_DECOMMISSION_DIR/request.json"
    run_runner
    [ "$status" -ne 0 ]
    ! grep -q '^apt-get' "$CALLS_LOG"
}

@test "an overlapping firing exits without running a second purge" {
    exec 8>"$OPENPATH_DECOMMISSION_DIR/run.lock"
    flock -n 8
    run_runner
    exec 8>&-
    [ "$status" -eq 0 ]
    ! grep -q '^apt-get' "$CALLS_LOG"
}

@test "uninstall.sh stops and removes openpath-sse-listener.service" {
    uninstall="$PROJECT_DIR/linux/uninstall.sh"
    grep -qF 'systemctl stop openpath-sse-listener.service' "$uninstall"
    grep -qF 'systemctl disable openpath-sse-listener.service' "$uninstall"
    grep -qF 'rm -f /etc/systemd/system/openpath-sse-listener.service' "$uninstall"
}

@test "build-deb installs the decommission runner" {
    run grep -nF 'libexec/openpath-decommission.sh' "$PROJECT_DIR/linux/scripts/build/build-deb.sh"
    [ "$status" -eq 0 ]
    [ -x "$PROJECT_DIR/linux/libexec/openpath-decommission.sh" ]
}

@test "an unexpected dpkg-query failure reports failed, never completed" {
    for code in 2 3 127; do
        export DPKG_QUERY_CODE="$code"
        : >"$CALLS_LOG"
        run_runner
        [ "$status" -ne 0 ]
        ! grep -q '^apt-get' "$CALLS_LOG"
        ! grep -qF '"phase": "completed"' "$CALLS_LOG"
        grep -qF '"phase": "failed"' "$CALLS_LOG"
        grep -qF 'cannot determine package state' "$CALLS_LOG"
        [ -f "$OPENPATH_DECOMMISSION_UNIT_DIR/decommission-openpath.timer" ]
    done
}

@test "a missing dpkg-query reports failed, never completed" {
    rm -f "$FAKE_BIN/dpkg-query"
    # Hide any real dpkg-query: a PATH with only the fakes and core utilities.
    mkdir -p "$TEST_TMP_DIR/core-bin"
    for tool in bash python3 grep sed tr tail head cat mktemp rm mv flock mkdir date; do
        ln -sf "$(command -v "$tool")" "$TEST_TMP_DIR/core-bin/$tool"
    done
    PATH="$FAKE_BIN:$TEST_TMP_DIR/core-bin" run "$OPENPATH_DECOMMISSION_DIR/run.sh"
    [ "$status" -ne 0 ]
    ! grep -q '^apt-get' "$CALLS_LOG"
    ! grep -qF '"phase": "completed"' "$CALLS_LOG"
    grep -qF '"phase": "failed"' "$CALLS_LOG"
}
