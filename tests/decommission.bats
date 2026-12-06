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
    # Resolver paths the runner may rescue after a failed purge: never the real ones.
    export OPENPATH_DECOMMISSION_RESOLV_CONF="$TEST_TMP_DIR/etc/resolv.conf"
    export OPENPATH_DECOMMISSION_AGENT_STATE_DIR="$TEST_TMP_DIR/var-lib-openpath"
    export OPENPATH_DECOMMISSION_RESOLVED_STUB="$TEST_TMP_DIR/run/stub-resolv.conf"
    export OPENPATH_DECOMMISSION_RESOLVED_UPSTREAM="$TEST_TMP_DIR/run/resolve-upstream.conf"
    export RESOLVED_LINK_DNS_FILE="$TEST_TMP_DIR/run/resolved-link-dns"
    mkdir -p "$FAKE_BIN" "$OPENPATH_DECOMMISSION_DIR" "$OPENPATH_DECOMMISSION_UNIT_DIR" \
        "$TEST_TMP_DIR/etc" "$OPENPATH_DECOMMISSION_AGENT_STATE_DIR"
    printf 'nameserver 127.0.0.1\n' >"$OPENPATH_DECOMMISSION_RESOLV_CONF"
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
    # systemctl: start / is-active only succeed for units listed in SYSTEMCTL_ACTIVE;
    # restart fails for units listed in SYSTEMCTL_RESTART_FAIL.
    cat >"$FAKE_BIN/systemctl" <<'STUB'
#!/bin/bash
echo "systemctl $*" >>"$CALLS_LOG"
if [ -n "${SYSTEMCTL_FAIL:-}" ] && [ "$1" = "enable" ]; then
    exit 1
fi
case "$1" in
    show)
        # ActiveState of any unit asked for (SYSTEMCTL_ACTIVE_STATE, default inactive).
        echo "${SYSTEMCTL_ACTIVE_STATE:-inactive}"
        ;;
    restart)
        case " ${SYSTEMCTL_RESTART_FAIL:-} " in
            *" ${!#} "*) exit 1 ;;
        esac
        ;;
    start | is-active)
        unit="${!#}"
        case " ${SYSTEMCTL_ACTIVE:-} " in
            *" $unit "*) exit 0 ;;
        esac
        exit 3
        ;;
esac
STUB
    # nmcli prints NMCLI_DNS as the first IP4.DNS; ip route prints IP_GATEWAY.
    # `nmcli general reload ...` exits NMCLI_RELOAD_CODE and, when it succeeds (and
    # its flags are NMCLI_PUSH_ON, when set), pushes NMCLI_PUSHES_DNS to
    # systemd-resolved as a link DNS (what NetworkManager does).
    cat >"$FAKE_BIN/nmcli" <<'STUB'
#!/bin/bash
if [ "$1 $2" = "general reload" ]; then
    echo "nmcli $*" >>"$CALLS_LOG"
    [ "${NMCLI_RELOAD_CODE:-0}" -eq 0 ] || exit "$NMCLI_RELOAD_CODE"
    shift 2
    if [ -n "${NMCLI_PUSHES_DNS:-}" ] && { [ -z "${NMCLI_PUSH_ON:-}" ] || [ "$*" = "$NMCLI_PUSH_ON" ]; }; then
        printf '%s\n' "$NMCLI_PUSHES_DNS" >"$RESOLVED_LINK_DNS_FILE"
        printf 'nameserver %s\n' "$NMCLI_PUSHES_DNS" >"$OPENPATH_DECOMMISSION_RESOLVED_UPSTREAM"
    fi
    exit 0
fi
echo "GENERAL.DEVICE:                         eth0"
if [ -n "${NMCLI_DNS:-}" ]; then
    echo "IP4.DNS[1]:                             $NMCLI_DNS"
fi
STUB
    # resolvectl dns: the DNS servers resolved was configured with (never FallbackDNS).
    cat >"$FAKE_BIN/resolvectl" <<'STUB'
#!/bin/bash
echo "resolvectl $*" >>"$CALLS_LOG"
if [ "$1" = "dns" ]; then
    echo "Global: ${RESOLVED_GLOBAL_DNS:-}"
    echo "Link 2 (eth0): $(cat "$RESOLVED_LINK_DNS_FILE" 2>/dev/null)"
fi
STUB
    cat >"$FAKE_BIN/ip" <<'STUB'
#!/bin/bash
if [ -n "${IP_GATEWAY:-}" ]; then
    echo "default via $IP_GATEWAY dev eth0 proto dhcp metric 100"
fi
echo "10.0.0.0/24 dev eth0 proto kernel scope link src 10.0.0.20"
STUB
    # Firewall tools only record what the runner asks for.
    for tool in iptables ip6tables ipset; do
        printf '#!/bin/bash\necho "%s $*" >>"$CALLS_LOG"\nexit "${FAKE_%s_CODE:-0}"\n' "$tool" "$(echo "$tool" | tr 'a-z6' 'A-Z6')" >"$FAKE_BIN/$tool"
    done
    # `-S OUTPUT` exposes the machine-readable current policy for portal-mode rollback.
    for tool in iptables ip6tables; do
        cat >"$FAKE_BIN/$tool" <<'STUB'
#!/bin/bash
echo "$(basename "$0") $*" >>"$CALLS_LOG"
if [ "$1 $2" = '-S OUTPUT' ]; then
    printf '%s\n' "${FAKE_OUTPUT_RULES:--P OUTPUT DROP}"
    exit 0
fi
if [ "$1 $2" = '-S FORWARD' ]; then
    printf '%s\n' "${FAKE_FORWARD_RULES:--P FORWARD ACCEPT}"
    exit 0
fi
tool="$(basename "$0" | tr 'a-z' 'A-Z')"
name="FAKE_${tool}_CODE"
exit "${!name:-0}"
STUB
    done
    # One DNS question to one server: answers (exit 0) when "<server>|<name>" or
    # "<server>|*" is listed in DNS_ANSWERS. The network's DHCP DNS answers everything
    # by default.
    export DNS_ANSWERS="10.77.0.53|*"
    export OPENPATH_DECOMMISSION_DNS_QUERY="$FAKE_BIN/dns-query"
    cat >"$FAKE_BIN/dns-query" <<'STUB'
#!/bin/bash
echo "dns-query $1 $2" >>"$CALLS_LOG"
for answer in $DNS_ANSWERS; do
    case "$answer" in
        "$1|$2" | "$1|*") exit 0 ;;
    esac
done
exit 1
STUB
    cat >"$FAKE_BIN/chattr" <<'STUB'
#!/bin/bash
echo "chattr $*" >>"$CALLS_LOG"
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
argv="$*"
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
    echo "curl argv=$argv"
} >>"$CALLS_LOG"
# client-config answers CLIENT_CONFIG_STATUS/CLIENT_CONFIG_BODY, everything
# else (the ack) answers CURL_STATUS/CURL_BODY.
case "$url" in
    */api/machines/client-config)
        default_config='{"success":true,"captivePortalDomains":[]}'
        printf '%s' "${CLIENT_CONFIG_BODY:-$default_config}" >"$out"
        printf '%s' "${CLIENT_CONFIG_STATUS:-200}"
        ;;
    *)
        default_body='{"success":true}'
        printf '%s' "${CURL_BODY-$default_body}" >"$out"
        printf '%s' "${CURL_STATUS:-200}"
        ;;
esac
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

@test "refute_grep fails on a missing file and on a match, passes only on a real no-match" {
    printf 'alpha\n' >"$TEST_TMP_DIR/sample"
    run refute_grep -q beta "$TEST_TMP_DIR/missing"
    [ "$status" -ne 0 ]
    run refute_grep -q alpha "$TEST_TMP_DIR/sample"
    [ "$status" -ne 0 ]
    run refute_grep -q beta "$TEST_TMP_DIR/sample"
    [ "$status" -eq 0 ]
}

# Asserts that grep finds NO match in an existing file. A bare
# `if grep ...; then false; fi` also passes when the file is missing (grep exits
# 2), so the assertion would prove nothing. The file is the last argument.
refute_grep() {
    local file="${!#}" rc=0
    if [ ! -f "$file" ]; then
        echo "refute_grep: missing file $file" >&2
        return 1
    fi
    grep "$@" >/dev/null || rc=$?
    if [ "$rc" -ne 1 ]; then
        echo "refute_grep: unexpected match (or grep error $rc) for: $*" >&2
        return 1
    fi
}

set_apt_codes() {
    printf '%s\n' "$@" >"$TEST_TMP_DIR/apt-codes"
}

run_runner() {
    # The network hands out 10.77.0.53 (DHCP, through NetworkManager) unless a test says otherwise.
    NMCLI_DNS="${NMCLI_DNS-10.77.0.53}" run "$OPENPATH_DECOMMISSION_DIR/run.sh"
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
    refute_grep -q '^apt-get' "$CALLS_LOG"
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
    grep '^curl data=' "$CALLS_LOG" >"$TEST_TMP_DIR/selected-lines"
    refute_grep -qF "$TOKEN" "$TEST_TMP_DIR/selected-lines"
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
    refute_grep -q '^apt-get' "$CALLS_LOG"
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

@test "an unconfirmed final failure retries only the same sanitized ack on the next firing" {
    for code in 000 400 403; do
        printf '{"attempt": 4, "uninstalled": false, "ackOnlyFirings": 0}\n' >"$OPENPATH_DECOMMISSION_DIR/state.json"
        export CURL_STATUS="$code" TOKEN_LEAK="$TOKEN"
        set_apt_codes 4
        run_runner
        [ "$status" -ne 0 ]
        [ -f "$OPENPATH_DECOMMISSION_DIR/request.json" ]
        [ -f "$OPENPATH_DECOMMISSION_DIR/state.json" ]
        refute_grep -qF "$TOKEN" "$OPENPATH_DECOMMISSION_DIR/state.json"
        : >"$CALLS_LOG"
        export CURL_STATUS=200
        run_runner
        [ "$status" -eq 0 ]
        grep -qF '"phase": "failed"' "$CALLS_LOG"
        grep -qF '"final": true' "$CALLS_LOG"
        grep -qF '[redacted]' "$CALLS_LOG"
        refute_grep -q '^apt-get' "$CALLS_LOG"
        refute_grep -q '^iptables' "$CALLS_LOG"
        [ ! -e "$OPENPATH_DECOMMISSION_DIR/request.json" ]
        mkdir -p "$OPENPATH_DECOMMISSION_DIR"
        cp "$RUNNER_SOURCE" "$OPENPATH_DECOMMISSION_DIR/run.sh"
        chmod +x "$OPENPATH_DECOMMISSION_DIR/run.sh"
        write_request
    done
}

@test "exhausting final failure ack retries prevents the same directive from being staged again" {
    prepare_enrolled_machine
    lib_run request_decommission "$COMMAND_ID"
    [ "$status" -eq 0 ]
    printf '{"attempt": 4}\n' >"$OPENPATH_DECOMMISSION_DIR/state.json"
    export CURL_STATUS=403
    set_apt_codes 4
    run_runner
    [ -f "$OPENPATH_DECOMMISSION_DIR/request.json" ]
    for _ in 1 2 3 4 5; do run_runner; done
    [ ! -e "$OPENPATH_DECOMMISSION_DIR/request.json" ]
    : >"$CALLS_LOG"
    export CURL_STATUS=200
    lib_run request_decommission "$COMMAND_ID"
    [ ! -e "$OPENPATH_DECOMMISSION_DIR/request.json" ]
    refute_grep -q '^curl' "$CALLS_LOG"
    refute_grep -q '^systemctl enable' "$CALLS_LOG"
}

@test "an explicit stale response cleans up an outstanding final failure" {
    printf '{"attempt": 5, "finalError": "network-check-failed", "ackOnlyFirings": 0}\n' >"$OPENPATH_DECOMMISSION_DIR/state.json"
    export CURL_STATUS=400 CURL_BODY='{"success":false,"error":"Decommission command is no longer current"}'
    run_runner
    [ "$status" -eq 0 ]
    [ ! -e "$OPENPATH_DECOMMISSION_DIR/request.json" ]
    refute_grep -q '^apt-get' "$CALLS_LOG"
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
    refute_grep -q '^dpkg --purge' "$CALLS_LOG"
}

@test "not installed and no uninstall.sh counts as already uninstalled" {
    export DPKG_STATE=absent
    run_runner
    [ "$status" -eq 0 ]
    refute_grep -q '^apt-get' "$CALLS_LOG"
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
    refute_grep -q '^apt-get' "$CALLS_LOG"
    [ -d "$OPENPATH_DECOMMISSION_DIR" ]
}

@test "malformed request.json exits non-zero without uninstalling" {
    echo '{"apiUrl": "https://api.example.test", "machineToken": "x"' >"$OPENPATH_DECOMMISSION_DIR/request.json"
    run_runner
    [ "$status" -ne 0 ]
    refute_grep -q '^apt-get' "$CALLS_LOG"
    [ -f "$OPENPATH_DECOMMISSION_UNIT_DIR/decommission-openpath.timer" ]

    echo '{"apiUrl":"https://api.example.test","machineToken":"x","commandId":"not-a-uuid"}' >"$OPENPATH_DECOMMISSION_DIR/request.json"
    run_runner
    [ "$status" -ne 0 ]
    refute_grep -q '^apt-get' "$CALLS_LOG"
}

@test "an overlapping firing exits without running a second purge" {
    exec 8>"$OPENPATH_DECOMMISSION_DIR/run.lock"
    flock -n 8
    run_runner
    exec 8>&-
    [ "$status" -eq 0 ]
    refute_grep -q '^apt-get' "$CALLS_LOG"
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
        refute_grep -q '^apt-get' "$CALLS_LOG"
        refute_grep -qF '"phase": "completed"' "$CALLS_LOG"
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
    refute_grep -q '^apt-get' "$CALLS_LOG"
    refute_grep -qF '"phase": "completed"' "$CALLS_LOG"
    grep -qF '"phase": "failed"' "$CALLS_LOG"
}

################################################################################
# Resolver restore shared by uninstall.sh, postrm and the runner
################################################################################

POSTRM="$BATS_TEST_DIRNAME/../linux/debian-package/DEBIAN/postrm"
UNINSTALL_SH="$BATS_TEST_DIRNAME/../linux/uninstall.sh"

extract_restore_block() {
    sed -n '/^# BEGIN openpath_restore_resolv_conf$/,/^# END openpath_restore_resolv_conf$/p' "$1"
}

# Runs openpath_restore_resolv_conf (the postrm copy) against the sandbox paths.
run_restore() {
    extract_restore_block "$POSTRM" >"$TEST_TMP_DIR/restore.sh"
    [ -s "$TEST_TMP_DIR/restore.sh" ]
    cat >"$TEST_TMP_DIR/restore-driver.sh" <<'DRIVER'
#!/bin/bash
set -e
source "$TEST_TMP_DIR/restore.sh"
openpath_restore_resolv_conf "$OPENPATH_DECOMMISSION_RESOLV_CONF" "$OPENPATH_DECOMMISSION_AGENT_STATE_DIR" "$OPENPATH_DECOMMISSION_RESOLVED_STUB"
echo "restore-done"
DRIVER
    chmod +x "$TEST_TMP_DIR/restore-driver.sh"
    run "$TEST_TMP_DIR/restore-driver.sh"
    [ "$status" -eq 0 ]
    [[ "$output" == *"restore-done"* ]]
}

resolv_nameservers() {
    awk '$1 == "nameserver" { print $2 }' "$OPENPATH_DECOMMISSION_RESOLV_CONF" | paste -sd ' ' -
}

@test "the resolver restore block is identical in uninstall.sh, postrm and the runner" {
    local reference
    reference="$(extract_restore_block "$POSTRM")"
    [ -n "$reference" ]
    [[ "$reference" == *"openpath_restore_resolv_conf() {"* ]]
    [ "$(extract_restore_block "$UNINSTALL_SH")" = "$reference" ]
    [ "$(extract_restore_block "$RUNNER_SOURCE")" = "$reference" ]
}

@test "postrm and uninstall.sh restore the resolver before deleting /var/lib/openpath and its backups" {
    local file call wipe
    for file in "$POSTRM" "$UNINSTALL_SH"; do
        call="$(grep -n '^ *openpath_restore_resolv_conf /etc/resolv.conf /var/lib/openpath$' "$file" | head -n 1 | cut -d: -f1)"
        wipe="$(grep -n '^ *rm -rf /var/lib/openpath$' "$file" | head -n 1 | cut -d: -f1)"
        [ -n "$call" ]
        [ -n "$wipe" ]
        [ "$call" -lt "$wipe" ]
    done
    # The old public-DNS-only fallback is gone from postrm.
    refute_grep -qF 'nameserver 8.8.4.4' "$POSTRM"
}

@test "restore links the systemd-resolved stub when resolved runs" {
    export SYSTEMCTL_ACTIVE="systemd-resolved"
    mkdir -p "$(dirname "$OPENPATH_DECOMMISSION_RESOLVED_STUB")"
    printf 'nameserver 127.0.0.53\n' >"$OPENPATH_DECOMMISSION_RESOLVED_STUB"
    printf '/somewhere/else\n' >"$OPENPATH_DECOMMISSION_AGENT_STATE_DIR/resolv.conf.symlink.backup"
    run_restore
    [ -L "$OPENPATH_DECOMMISSION_RESOLV_CONF" ]
    [ "$(readlink "$OPENPATH_DECOMMISSION_RESOLV_CONF")" = "$OPENPATH_DECOMMISSION_RESOLVED_STUB" ]
    grep -qF 'chattr -i' "$CALLS_LOG"
}

@test "restore relinks the symlink backup when resolved does not run" {
    local target="$TEST_TMP_DIR/run/NetworkManager/resolv.conf"
    mkdir -p "$(dirname "$target")"
    printf 'nameserver 10.77.0.53\n' >"$target"
    printf '%s\n' "$target" >"$OPENPATH_DECOMMISSION_AGENT_STATE_DIR/resolv.conf.symlink.backup"
    printf 'nameserver 192.0.2.99\n' >"$OPENPATH_DECOMMISSION_AGENT_STATE_DIR/resolv.conf.backup"
    run_restore
    [ "$(readlink "$OPENPATH_DECOMMISSION_RESOLV_CONF")" = "$target" ]
}

@test "restore copies a usable file backup" {
    printf 'search school.lan\nnameserver 10.77.0.53\n' >"$OPENPATH_DECOMMISSION_AGENT_STATE_DIR/resolv.conf.backup"
    run_restore
    [ ! -L "$OPENPATH_DECOMMISSION_RESOLV_CONF" ]
    [ "$(resolv_nameservers)" = "10.77.0.53" ]
    grep -qx 'search school.lan' "$OPENPATH_DECOMMISSION_RESOLV_CONF"
}

@test "restore skips a backup that only names OpenPath's local resolver and uses the DHCP DNS first" {
    # configure_resolv_conf re-runs on every package configure and can back up its own file.
    printf '# Generado por openpath\nnameserver 127.0.0.1\n' >"$OPENPATH_DECOMMISSION_AGENT_STATE_DIR/resolv.conf.backup"
    export NMCLI_DNS="10.77.0.53"
    export IP_GATEWAY="10.77.0.1"
    run_restore
    [ "$(resolv_nameservers)" = "10.77.0.53 8.8.8.8" ]
}

@test "restore falls back to the default gateway, then to 8.8.8.8 last" {
    export IP_GATEWAY="10.77.0.1"
    run_restore
    [ "$(resolv_nameservers)" = "10.77.0.1 8.8.8.8" ]

    unset IP_GATEWAY
    printf 'nameserver 127.0.0.1\n' >"$OPENPATH_DECOMMISSION_RESOLV_CONF"
    run_restore
    [ "$(resolv_nameservers)" = "8.8.8.8" ]
}

@test "restore writes in place when resolv.conf cannot be replaced (bind mount)" {
    if [ "$(id -u)" -eq 0 ]; then
        skip "root ignores directory permissions"
    fi
    printf 'nameserver 10.77.0.53\n' >"$OPENPATH_DECOMMISSION_AGENT_STATE_DIR/resolv.conf.backup"
    chmod 0555 "$TEST_TMP_DIR/etc"
    run_restore
    chmod 0755 "$TEST_TMP_DIR/etc"
    [ ! -L "$OPENPATH_DECOMMISSION_RESOLV_CONF" ]
    [ "$(resolv_nameservers)" = "10.77.0.53" ]
}

@test "a 127.0.0.53 backup is used only when systemd-resolved is active" {
    # Without resolved, the stub address answers nothing: fall through to the DHCP DNS.
    printf 'nameserver 127.0.0.53\n' >"$OPENPATH_DECOMMISSION_AGENT_STATE_DIR/resolv.conf.backup"
    export NMCLI_DNS="10.77.0.53"
    run_restore
    [ "$(resolv_nameservers)" = "10.77.0.53 8.8.8.8" ]

    # With resolved running (its stub file not written yet), the backup is usable.
    export SYSTEMCTL_ACTIVE="systemd-resolved"
    printf 'nameserver 127.0.0.1\n' >"$OPENPATH_DECOMMISSION_RESOLV_CONF"
    run_restore
    [ "$(resolv_nameservers)" = "127.0.0.53" ]
}

@test "timers are stopped before the firewall flush and restarted on rollback" {
    export SYSTEMCTL_ACTIVE="dnsmasq"
    export DNS_ANSWERS=""
    run_runner
    [ "$status" -ne 0 ]
    local unit
    for unit in openpath-dnsmasq.timer dnsmasq-watchdog.timer openpath-agent-update.timer \
        captive-portal-detector.service openpath-sse-listener.service; do
        [ -n "$(line_of "systemctl stop $unit")" ]
        [ "$(line_of "systemctl stop $unit")" -lt "$(line_of 'iptables -F OUTPUT')" ]
        # Frozen, never disabled: the agent must be able to come back.
        refute_grep -qF "systemctl disable $unit" "$CALLS_LOG"
        [ "$(line_of "systemctl start $unit")" -gt "$(line_of 'dns-query')" ]
    done
    refute_grep -qF 'apt-get purge' "$CALLS_LOG"
}

@test "a failed network check restarts dnsmasq and reapplies the firewall" {
    export SYSTEMCTL_ACTIVE="dnsmasq"
    export DNS_ANSWERS="8.8.8.8|*"
    run_runner
    [ "$status" -ne 0 ]
    # Open state first: OpenPath rules flushed (never saved over rules.v4), network resolver, dnsmasq stopped.
    [ "$(line_of 'iptables -F OUTPUT')" -lt "$(line_of 'dns-query')" ]
    [ "$(line_of 'systemctl stop dnsmasq')" -lt "$(line_of 'dns-query')" ]
    grep -qF 'ip6tables -F OUTPUT' "$CALLS_LOG"
    grep -qF 'ipset destroy openpath-allow-dst' "$CALLS_LOG"
    refute_grep -qF 'iptables-save' "$CALLS_LOG"
    # The check only asked the network's DNS, never the public fallback the restore added.
    grep -qF 'dns-query 10.77.0.53 api.example.test' "$CALLS_LOG"
    grep -qF 'dns-query 10.77.0.53 www.msftconnecttest.com' "$CALLS_LOG"
    refute_grep -qF 'dns-query 8.8.8.8' "$CALLS_LOG"
    # Back to the protected state: firewall from the agent's saved ruleset, local resolver, dnsmasq.
    [ "$(line_of 'systemctl restart openpath-firewall-restore.service')" -gt "$(line_of 'dns-query')" ]
    [ "$(line_of 'systemctl start dnsmasq')" -gt "$(line_of 'dns-query')" ]
    # Port 53 freed as at install time: the resolved stub the open state started goes first.
    local cmd at
    for cmd in 'systemctl stop systemd-resolved.socket' 'systemctl disable systemd-resolved.socket' \
        'systemctl stop systemd-resolved' 'systemctl disable systemd-resolved'; do
        at="$(grep -nxF -- "$cmd" "$CALLS_LOG" | tail -n 1 | cut -d: -f1)"
        [ -n "$at" ]
        [ "$at" -gt "$(line_of 'dns-query')" ]
        [ "$at" -lt "$(line_of 'systemctl start dnsmasq')" ]
    done
    [ "$(resolv_nameservers)" = "127.0.0.1" ]
    grep -qF "chattr +i $OPENPATH_DECOMMISSION_RESOLV_CONF" "$CALLS_LOG"
    # Reported as a failed, non-final attempt; the runner stays for the next firing.
    grep -qF '"error": "network-check-failed"' "$CALLS_LOG"
    grep -qF '"final": false' "$CALLS_LOG"
    [ -f "$OPENPATH_DECOMMISSION_DIR/request.json" ]
    [ -f "$OPENPATH_DECOMMISSION_UNIT_DIR/decommission-openpath.timer" ]
    refute_grep -qF 'apt-get purge' "$CALLS_LOG"
}

@test "disabled mode rollback keeps the firewall open and restores passthrough dnsmasq" {
    touch "$OPENPATH_DECOMMISSION_AGENT_STATE_DIR/system-disabled.flag"
    export SYSTEMCTL_ACTIVE="dnsmasq" DNS_ANSWERS=""
    run_runner
    [ "$status" -ne 0 ]
    refute_grep -qF 'systemctl restart openpath-firewall-restore.service' "$CALLS_LOG"
    grep -qF 'systemctl start dnsmasq' "$CALLS_LOG"
    [ "$(resolv_nameservers)" = '127.0.0.1' ]
    grep -qF '"error": "network-check-failed"' "$CALLS_LOG"
}

@test "portal rollback preserves the live permissive firewall instead of applying the fail-closed seed" {
    touch "$OPENPATH_DECOMMISSION_AGENT_STATE_DIR/captive-portal-active.state"
    export SYSTEMCTL_ACTIVE="dnsmasq" DNS_ANSWERS="" FAKE_OUTPUT_RULES='-P OUTPUT ACCEPT'
    run_runner
    [ "$status" -ne 0 ]
    refute_grep -qF 'systemctl restart openpath-firewall-restore.service' "$CALLS_LOG"
    grep -qF 'systemctl start dnsmasq' "$CALLS_LOG"
    [ "$(resolv_nameservers)" = '127.0.0.1' ]
}

@test "scoped portal rollback restores its restrictive firewall" {
    touch "$OPENPATH_DECOMMISSION_AGENT_STATE_DIR/captive-portal-active.state"
    export SYSTEMCTL_ACTIVE="dnsmasq" DNS_ANSWERS="" FAKE_OUTPUT_RULES='-P OUTPUT DROP'
    run_runner
    [ "$status" -ne 0 ]
    grep -qF 'systemctl restart openpath-firewall-restore.service' "$CALLS_LOG"
    grep -qF 'systemctl start dnsmasq' "$CALLS_LOG"
}

use_resolved_stub() {
    export SYSTEMCTL_ACTIVE="systemd-resolved ${1:-}"
    mkdir -p "$(dirname "$OPENPATH_DECOMMISSION_RESOLVED_STUB")"
    printf 'nameserver 127.0.0.53\n' >"$OPENPATH_DECOMMISSION_RESOLVED_STUB"
}

@test "behind the resolved stub the check asks resolved's network upstreams, nudging NetworkManager while it has none" {
    use_resolved_stub
    # resolved just started: no upstream yet, until NetworkManager pushes the DHCP DNS.
    : >"$OPENPATH_DECOMMISSION_RESOLVED_UPSTREAM"
    export NMCLI_PUSHES_DNS="10.77.0.53"
    # The stub itself would answer (FallbackDNS): it must never be the one asked.
    export DNS_ANSWERS="127.0.0.53|* 10.77.0.53|*"
    run_runner
    [ "$status" -eq 0 ]
    [ "$(grep -c '^nmcli general reload dns-rc$' "$CALLS_LOG")" -eq 1 ]
    [ "$(line_of 'nmcli general reload dns-rc')" -lt "$(line_of 'dns-query 10.77.0.53')" ]
    refute_grep -qF 'dns-query 127.0.0.53' "$CALLS_LOG"
    grep -qF 'apt-get purge' "$CALLS_LOG"
}

@test "a NetworkManager that is not in resolved mode gets its configuration and DNS plugin reloaded once more" {
    use_resolved_stub
    : >"$OPENPATH_DECOMMISSION_RESOLVED_UPSTREAM"
    export NMCLI_PUSHES_DNS="10.77.0.53"
    # A plain DNS reload pushes nothing: NetworkManager started while resolved was off.
    export NMCLI_PUSH_ON="conf dns-full"
    run_runner
    [ "$status" -eq 0 ]
    [ "$(line_of 'nmcli general reload dns-rc')" -lt "$(line_of 'nmcli general reload conf dns-full')" ]
    [ "$(line_of 'nmcli general reload conf dns-full')" -lt "$(line_of 'dns-query 10.77.0.53')" ]
    [ "$(grep -c '^nmcli general reload' "$CALLS_LOG")" -eq 2 ]
    grep -qF 'apt-get purge' "$CALLS_LOG"
}

@test "a global resolved DNS= server never satisfies the check, only the network's per-link DNS" {
    use_resolved_stub dnsmasq
    # A distribution-wide public resolver: it answers, but it is not the network's.
    export RESOLVED_GLOBAL_DNS="9.9.9.9"
    printf 'nameserver 9.9.9.9\n' >"$OPENPATH_DECOMMISSION_RESOLVED_UPSTREAM"
    : >"$RESOLVED_LINK_DNS_FILE"
    export DNS_ANSWERS="127.0.0.53|* 9.9.9.9|*"
    run_runner
    [ "$status" -ne 0 ]
    refute_grep -qF 'dns-query 9.9.9.9' "$CALLS_LOG"
    grep -qF '"error": "network-check-failed"' "$CALLS_LOG"
    refute_grep -qF 'apt-get purge' "$CALLS_LOG"
}

@test "a zone-less link-local resolved upstream is queried through its link" {
    use_resolved_stub
    printf 'nameserver fe80::1\n' >"$OPENPATH_DECOMMISSION_RESOLVED_UPSTREAM"
    printf 'fe80::1\n' >"$RESOLVED_LINK_DNS_FILE"
    export DNS_ANSWERS="fe80::1%eth0|*"
    run_runner
    [ "$status" -eq 0 ]
    grep -qF 'dns-query fe80::1%eth0 www.msftconnecttest.com' "$CALLS_LOG"
}

@test "resolved's FallbackDNS never satisfies the check" {
    use_resolved_stub dnsmasq
    # Only the fallback servers are listed: no link or global DNS is configured.
    printf 'nameserver 1.1.1.1\nnameserver 8.8.8.8\n' >"$OPENPATH_DECOMMISSION_RESOLVED_UPSTREAM"
    : >"$RESOLVED_LINK_DNS_FILE"
    export DNS_ANSWERS="127.0.0.53|* 1.1.1.1|* 8.8.8.8|*"
    # nmcli cannot reload its DNS: NetworkManager itself is reloaded.
    export NMCLI_RELOAD_CODE=1
    run_runner
    [ "$status" -ne 0 ]
    refute_grep -qE 'dns-query (127\.0\.0\.53|1\.1\.1\.1|8\.8\.8\.8) ' "$CALLS_LOG"
    grep -qxF 'systemctl reload NetworkManager' "$CALLS_LOG"
    grep -qF '"error": "network-check-failed"' "$CALLS_LOG"
    refute_grep -qF 'apt-get purge' "$CALLS_LOG"
}

@test "a failed rollback forces the open state again and reports it" {
    export DNS_ANSWERS=""
    # dnsmasq does not come back.
    export SYSTEMCTL_ACTIVE=""
    run_runner
    [ "$status" -ne 0 ]
    local start_dnsmasq
    start_dnsmasq="$(line_of 'systemctl start dnsmasq')"
    [ -n "$start_dnsmasq" ]
    # Open state forced after the failed restore, timers left stopped.
    [ "$(grep -nF 'iptables -F OUTPUT' "$CALLS_LOG" | tail -n 1 | cut -d: -f1)" -gt "$start_dnsmasq" ]
    [ "$(grep -nF 'systemctl stop dnsmasq' "$CALLS_LOG" | tail -n 1 | cut -d: -f1)" -gt "$start_dnsmasq" ]
    [ "$(resolv_nameservers)" = "10.77.0.53 8.8.8.8" ]
    refute_grep -qF 'systemctl start openpath-dnsmasq.timer' "$CALLS_LOG"
    grep -qF '"error": "network-check-failed; the protection could not be restored' "$CALLS_LOG"
    refute_grep -qF 'apt-get purge' "$CALLS_LOG"
}

@test "a failed purge after the network check leaves the network resolver and no OpenPath rules" {
    set_apt_codes 1
    run_runner
    [ "$status" -ne 0 ]
    [ "$(line_of 'dns-query')" -lt "$(line_of 'apt-get purge')" ]
    [ "$(resolv_nameservers)" = "10.77.0.53 8.8.8.8" ]
    grep -qF 'iptables -F OUTPUT' "$CALLS_LOG"
    grep -qF 'iptables -P OUTPUT ACCEPT' "$CALLS_LOG"
    refute_grep -qF 'systemctl restart openpath-firewall-restore.service' "$CALLS_LOG"
    refute_grep -qF 'systemctl start dnsmasq' "$CALLS_LOG"
    grep -qF '"phase": "failed"' "$CALLS_LOG"
    grep -qF 'apt-get purge openpath-dnsmasq exited 1' "$CALLS_LOG"
    [ "$(line_of 'apt-get purge')" -lt "$(line_of 'curl url=')" ]
}

@test "the network is opened and checked before uninstall.sh too, and not at all when nothing is installed" {
    export DPKG_STATE=absent
    printf '#!/bin/bash\necho "uninstall.sh $*" >>"$CALLS_LOG"\n' >"$OPENPATH_DECOMMISSION_UNINSTALL"
    chmod +x "$OPENPATH_DECOMMISSION_UNINSTALL"
    run_runner
    [ "$status" -eq 0 ]
    [ "$(line_of 'dns-query')" -lt "$(line_of 'uninstall.sh --unattended')" ]

    : >"$CALLS_LOG"
    rm -f "$OPENPATH_DECOMMISSION_UNINSTALL"
    mkdir -p "$OPENPATH_DECOMMISSION_DIR"
    cp "$RUNNER_SOURCE" "$OPENPATH_DECOMMISSION_DIR/run.sh"
    chmod +x "$OPENPATH_DECOMMISSION_DIR/run.sh"
    write_request
    run_runner
    [ "$status" -eq 0 ]
    refute_grep -qF 'dns-query' "$CALLS_LOG"
    refute_grep -qF 'iptables' "$CALLS_LOG"
}

@test "an IP-literal API host needs no DNS answer" {
    cat >"$OPENPATH_DECOMMISSION_DIR/request.json" <<JSON
{"apiUrl":"http://10.77.0.9:3000","machineToken":"$TOKEN","commandId":"$COMMAND_ID","ack":"started"}
JSON
    run_runner
    [ "$status" -eq 0 ]
    refute_grep -qF 'dns-query 10.77.0.53 10.77.0.9' "$CALLS_LOG"
    grep -qF 'dns-query 10.77.0.53 www.msftconnecttest.com' "$CALLS_LOG"
}

################################################################################
# Receiving the directive: linux/lib/decommission.sh
################################################################################

DECOMMISSION_LIB="$BATS_TEST_DIRNAME/../linux/lib/decommission.sh"
CONFIG_PERSISTENCE_LIB="$BATS_TEST_DIRNAME/../linux/lib/common-config-persistence.sh"
UPDATE_SCRIPT="$BATS_TEST_DIRNAME/../linux/scripts/runtime/openpath-update.sh"

# Starts from a machine that has never seen a decommission: no state directory,
# no units, but enrolled (api-url.conf + tokenized whitelist-url.conf).
prepare_enrolled_machine() {
    rm -rf "${OPENPATH_DECOMMISSION_DIR:?}"
    rm -f "${OPENPATH_DECOMMISSION_UNIT_DIR:?}/decommission-openpath.service" \
        "${OPENPATH_DECOMMISSION_UNIT_DIR:?}/decommission-openpath.timer"
    export ETC_CONFIG_DIR="$TEST_TMP_DIR/etc-openpath"
    export WHITELIST_URL_CONF="$ETC_CONFIG_DIR/whitelist-url.conf"
    export HEALTH_API_URL_CONF="$ETC_CONFIG_DIR/health-api-url.conf"
    export OPENPATH_DECOMMISSION_RUNNER_SOURCE="$RUNNER_SOURCE"
    mkdir -p "$ETC_CONFIG_DIR"
    printf '%s\n' "https://api.example.test/w/$TOKEN/whitelist.txt" >"$WHITELIST_URL_CONF"
    printf '%s\n' "https://api.example.test/" >"$ETC_CONFIG_DIR/api-url.conf"
    : >"$CALLS_LOG"

    cat >"$TEST_TMP_DIR/driver.sh" <<DRIVER
#!/bin/bash
source "$CONFIG_PERSISTENCE_LIB"
source "$DECOMMISSION_LIB"
"\$@"
DRIVER
    chmod +x "$TEST_TMP_DIR/driver.sh"
}

lib_run() {
    run "$TEST_TMP_DIR/driver.sh" "$@"
}

line_of() {
    grep -nF -- "$1" "$CALLS_LOG" | head -n 1 | cut -d: -f1
}

assert_staging_absent() {
    [ ! -e "$OPENPATH_DECOMMISSION_DIR/request.json" ]
    [ ! -e "$OPENPATH_DECOMMISSION_DIR/run.sh" ]
    [ ! -e "$OPENPATH_DECOMMISSION_UNIT_DIR/decommission-openpath.service" ]
    [ ! -e "$OPENPATH_DECOMMISSION_UNIT_DIR/decommission-openpath.timer" ]
    refute_grep -q '^systemctl enable' "$CALLS_LOG"
}

@test "no directive for HTML body" {
    prepare_enrolled_machine
    printf '<html><body>Captive portal login</body></html>' >"$TEST_TMP_DIR/body.json"
    lib_run get_decommission_directive "$TEST_TMP_DIR/body.json"
    [ "$status" -eq 0 ]
    [ -z "$output" ]
}

@test "no directive for success false" {
    prepare_enrolled_machine
    printf '{"success":false,"decommission":{"commandId":"%s"}}' "$COMMAND_ID" >"$TEST_TMP_DIR/body.json"
    lib_run get_decommission_directive "$TEST_TMP_DIR/body.json"
    [ "$status" -eq 0 ]
    [ -z "$output" ]
}

@test "no directive for non-uuid" {
    prepare_enrolled_machine
    for bad in '"not-a-uuid"' '"123e4567-e89b-42d3-a456-42661417400"' '"../../etc/passwd"' '42' 'null'; do
        printf '{"success":true,"decommission":{"commandId":%s}}' "$bad" >"$TEST_TMP_DIR/body.json"
        lib_run get_decommission_directive "$TEST_TMP_DIR/body.json"
        [ "$status" -eq 0 ]
        [ -z "$output" ]
    done
}

@test "no directive without a decommission field or a file" {
    prepare_enrolled_machine
    printf '{"success":true,"captivePortalDomains":["portal.example"]}' >"$TEST_TMP_DIR/body.json"
    lib_run get_decommission_directive "$TEST_TMP_DIR/body.json"
    [ -z "$output" ]
    lib_run get_decommission_directive "$TEST_TMP_DIR/missing.json"
    [ -z "$output" ]
}

@test "directive for valid json" {
    prepare_enrolled_machine
    printf '{"success":true,"captivePortalDomains":[],"decommission":{"commandId":"%s"}}' "$COMMAND_ID" >"$TEST_TMP_DIR/body.json"
    lib_run get_decommission_directive "$TEST_TMP_DIR/body.json"
    [ "$status" -eq 0 ]
    [ "$output" = "$COMMAND_ID" ]
}

@test "directive is also accepted without an explicit success field" {
    prepare_enrolled_machine
    printf '{"decommission":{"commandId":"%s"}}' "$COMMAND_ID" >"$TEST_TMP_DIR/body.json"
    lib_run get_decommission_directive "$TEST_TMP_DIR/body.json"
    [ "$output" = "$COMMAND_ID" ]
}

@test "fetch only returns a directive from a 200 JSON answer, with the token off argv" {
    prepare_enrolled_machine
    export CLIENT_CONFIG_BODY="{\"success\":true,\"decommission\":{\"commandId\":\"$COMMAND_ID\"}}"
    lib_run fetch_decommission_directive
    [ "$status" -eq 0 ]
    [ "$output" = "$COMMAND_ID" ]
    grep -qF 'curl url=https://api.example.test/api/machines/client-config redirects=0' "$CALLS_LOG"
    grep -qF "Authorization: Bearer $TOKEN" "$CALLS_LOG"
    grep '^curl argv=' "$CALLS_LOG" >"$TEST_TMP_DIR/selected-lines"
    refute_grep -qF "$TOKEN" "$TEST_TMP_DIR/selected-lines"

    for code in 401 403 404 500 000; do
        export CLIENT_CONFIG_STATUS="$code"
        lib_run fetch_decommission_directive
        [ "$status" -eq 0 ]
        [ -z "$output" ]
    done

    export CLIENT_CONFIG_STATUS=200
    export CLIENT_CONFIG_BODY='<html>portal</html>'
    lib_run fetch_decommission_directive
    [ -z "$output" ]
}

@test "fetch does nothing without a machine token" {
    prepare_enrolled_machine
    rm -f "${WHITELIST_URL_CONF:?}"
    export CLIENT_CONFIG_BODY="{\"success\":true,\"decommission\":{\"commandId\":\"$COMMAND_ID\"}}"
    lib_run fetch_decommission_directive
    [ -z "$output" ]
    refute_grep -q '^curl' "$CALLS_LOG"
}

@test "request_decommission stages the runner and enables a persistent timer after the started ack" {
    prepare_enrolled_machine
    lib_run request_decommission "$COMMAND_ID"
    [ "$status" -eq 0 ]

    # Directory 0700, request.json 0600 with exactly what the runner reads.
    [ "$(stat -c %a "$OPENPATH_DECOMMISSION_DIR")" = "700" ]
    [ "$(stat -c %a "$OPENPATH_DECOMMISSION_DIR/request.json")" = "600" ]
    run python3 -c '
import json, sys
data = json.load(open(sys.argv[1]))
assert data["apiUrl"] == "https://api.example.test", data
assert data["machineToken"] == sys.argv[2], data
assert data["commandId"] == sys.argv[3], data
' "$OPENPATH_DECOMMISSION_DIR/request.json" "$TOKEN" "$COMMAND_ID"
    [ "$status" -eq 0 ]

    # The ack: started, no redirects, token on stdin only.
    grep -qF 'curl url=https://api.example.test/api/machines/decommission/ack redirects=0' "$CALLS_LOG"
    grep -qF "curl data={\"commandId\":\"$COMMAND_ID\",\"phase\":\"started\"}" "$CALLS_LOG"
    grep -qF "Authorization: Bearer $TOKEN" "$CALLS_LOG"
    grep '^curl argv=' "$CALLS_LOG" >"$TEST_TMP_DIR/selected-lines"
    refute_grep -qF "$TOKEN" "$TEST_TMP_DIR/selected-lines"

    # Runner copy.
    [ -x "$OPENPATH_DECOMMISSION_DIR/run.sh" ]
    cmp "$RUNNER_SOURCE" "$OPENPATH_DECOMMISSION_DIR/run.sh"

    # Units: persistent files, not systemd-run.
    local service="$OPENPATH_DECOMMISSION_UNIT_DIR/decommission-openpath.service"
    local timer="$OPENPATH_DECOMMISSION_UNIT_DIR/decommission-openpath.timer"
    grep -qxF 'Type=oneshot' "$service"
    grep -qxF "ExecStart=$OPENPATH_DECOMMISSION_DIR/run.sh" "$service"
    grep -qxF 'OnActiveSec=60s' "$timer"
    grep -qxF 'OnBootSec=2min' "$timer"
    grep -qxF 'OnUnitInactiveSec=1h' "$timer"
    grep -qxF 'WantedBy=timers.target' "$timer"
    refute_grep -q 'systemd-run' "$CALLS_LOG"

    # Order: ack, then daemon-reload, then enable --now.
    local ack reload enable
    ack="$(line_of 'decommission/ack')"
    reload="$(line_of 'systemctl daemon-reload')"
    enable="$(line_of 'systemctl enable --now decommission-openpath.timer')"
    [ -n "$ack" ] && [ -n "$reload" ] && [ -n "$enable" ]
    [ "$ack" -lt "$reload" ]
    [ "$reload" -lt "$enable" ]
}

@test "no timer enabled when the started ack is not 200" {
    for code in 400 401 403 404 500 000; do
        prepare_enrolled_machine
        export CURL_STATUS="$code"
        lib_run request_decommission "$COMMAND_ID"
        [ "$status" -eq 1 ]
        grep -q 'decommission/ack' "$CALLS_LOG"
        assert_staging_absent
    done
}

@test "no timer enabled when the started ack is 200 without success true" {
    local body
    for body in '{"success":false}' '<html>portal</html>' '{}' '"ok"' ''; do
        prepare_enrolled_machine
        export CURL_STATUS=200
        export CURL_BODY="$body"
        lib_run request_decommission "$COMMAND_ID"
        [ "$status" -eq 1 ]
        assert_staging_absent
    done
}

@test "second run with same commandId does not rewrite units" {
    prepare_enrolled_machine
    lib_run request_decommission "$COMMAND_ID"
    [ "$status" -eq 0 ]
    local service="$OPENPATH_DECOMMISSION_UNIT_DIR/decommission-openpath.service"
    local timer="$OPENPATH_DECOMMISSION_UNIT_DIR/decommission-openpath.timer"
    echo '# marker' >>"$service"
    echo '# marker' >>"$timer"
    echo '# marker' >>"$OPENPATH_DECOMMISSION_DIR/run.sh"
    : >"$CALLS_LOG"

    lib_run request_decommission "$COMMAND_ID"
    [ "$status" -eq 0 ]
    grep -qxF '# marker' "$service"
    grep -qxF '# marker' "$timer"
    grep -qxF '# marker' "$OPENPATH_DECOMMISSION_DIR/run.sh"
    # No new ack and no unit change: only the read-only query whether an attempt runs.
    [ -z "$(grep -vxF 'systemctl show --property=ActiveState --value decommission-openpath.service' "$CALLS_LOG")" ]
}

@test "a different commandId restages and acknowledges it" {
    prepare_enrolled_machine
    lib_run request_decommission "$COMMAND_ID"
    [ "$status" -eq 0 ]
    : >"$CALLS_LOG"
    local other="223e4567-e89b-42d3-a456-426614174999"
    lib_run request_decommission "$other"
    [ "$status" -eq 0 ]
    grep -qF "\"commandId\":\"$other\"" "$CALLS_LOG"
    grep -qF "$other" "$OPENPATH_DECOMMISSION_DIR/request.json"
}

@test "refuses a symlinked /var/lib/openpath-decommission" {
    prepare_enrolled_machine
    local attacker="$TEST_TMP_DIR/attacker-dir"
    mkdir -p "$attacker"
    ln -s "$attacker" "$OPENPATH_DECOMMISSION_DIR"
    lib_run request_decommission "$COMMAND_ID"
    [ "$status" -eq 1 ]
    # Nothing was written through the link and nothing was sent.
    [ -z "$(ls -A "$attacker")" ]
    refute_grep -q '^curl' "$CALLS_LOG"
    [ ! -e "$OPENPATH_DECOMMISSION_UNIT_DIR/decommission-openpath.timer" ]
    [ -L "$OPENPATH_DECOMMISSION_DIR" ]
}

@test "request.json is created fresh, never written into a pre-existing file" {
    prepare_enrolled_machine
    mkdir -p "$OPENPATH_DECOMMISSION_DIR"
    echo old >"$TEST_TMP_DIR/hardlink-target"
    ln "$TEST_TMP_DIR/hardlink-target" "$OPENPATH_DECOMMISSION_DIR/request.json"
    chmod 644 "$OPENPATH_DECOMMISSION_DIR/request.json"
    lib_run request_decommission "$COMMAND_ID"
    [ "$status" -eq 0 ]
    [ "$(stat -c %a "$OPENPATH_DECOMMISSION_DIR/request.json")" = "600" ]
    # The pre-existing inode (still reachable through the other link) is untouched.
    [ "$(cat "$TEST_TMP_DIR/hardlink-target")" = "old" ]
}

@test "a failing systemctl enable rolls the staging back" {
    prepare_enrolled_machine
    export SYSTEMCTL_FAIL=1
    lib_run request_decommission "$COMMAND_ID"
    [ "$status" -eq 1 ]
    assert_staging_absent_after_enable_failure
}

assert_staging_absent_after_enable_failure() {
    [ ! -e "$OPENPATH_DECOMMISSION_DIR/request.json" ]
    [ ! -e "$OPENPATH_DECOMMISSION_DIR/run.sh" ]
    [ ! -e "$OPENPATH_DECOMMISSION_UNIT_DIR/decommission-openpath.timer" ]
    [ ! -e "$OPENPATH_DECOMMISSION_UNIT_DIR/decommission-openpath.service" ]
}

@test "request_decommission does nothing without credentials, runner or a valid id" {
    prepare_enrolled_machine
    lib_run request_decommission "not-a-uuid"
    [ "$status" -eq 1 ]

    rm -f "${WHITELIST_URL_CONF:?}"
    lib_run request_decommission "$COMMAND_ID"
    [ "$status" -eq 1 ]

    prepare_enrolled_machine
    export OPENPATH_DECOMMISSION_RUNNER_SOURCE="$TEST_TMP_DIR/no-such-runner.sh"
    lib_run request_decommission "$COMMAND_ID"
    [ "$status" -eq 1 ]

    refute_grep -q '^curl' "$CALLS_LOG"
    [ ! -e "$OPENPATH_DECOMMISSION_DIR" ]
}

@test "a token outside the runner's accepted alphabet is never written" {
    prepare_enrolled_machine
    printf '%s\n' 'https://api.example.test/w/bad"token;x/whitelist.txt' >"$WHITELIST_URL_CONF"
    lib_run request_decommission "$COMMAND_ID"
    [ "$status" -eq 1 ]
    [ ! -e "$OPENPATH_DECOMMISSION_DIR" ]
}

@test "the api url falls back to the tokenized whitelist url" {
    prepare_enrolled_machine
    rm -f "${ETC_CONFIG_DIR:?}/api-url.conf"
    lib_run request_decommission "$COMMAND_ID"
    [ "$status" -eq 0 ]
    grep -qF 'curl url=https://api.example.test/api/machines/decommission/ack' "$CALLS_LOG"
}

@test "process_decommission_directive stops the cycle only for a fresh or a running attempt" {
    prepare_enrolled_machine
    export CLIENT_CONFIG_BODY="{\"success\":true,\"decommission\":{\"commandId\":\"$COMMAND_ID\"}}"
    lib_run process_decommission_directive
    [ "$status" -eq 0 ]
    [ -f "$OPENPATH_DECOMMISSION_UNIT_DIR/decommission-openpath.timer" ]

    # Next cycle, runner idle between attempts (e.g. rolled back to the protected
    # state): the directive is still there, but the agent keeps filtering normally.
    lib_run process_decommission_directive
    [ "$status" -eq 1 ]
    grep -qF 'systemctl show --property=ActiveState --value decommission-openpath.service' "$CALLS_LOG"

    # An attempt is running: it freezes the agent, so the cycle yields.
    export SYSTEMCTL_ACTIVE_STATE=activating
    lib_run process_decommission_directive
    [ "$status" -eq 0 ]
    unset SYSTEMCTL_ACTIVE_STATE

    # Server rejects 'started': the cycle must continue with normal filtering.
    prepare_enrolled_machine
    export CURL_STATUS=403
    lib_run process_decommission_directive
    [ "$status" -eq 1 ]
    assert_staging_absent

    # No directive at all.
    prepare_enrolled_machine
    unset CURL_STATUS
    export CLIENT_CONFIG_BODY='{"success":true,"captivePortalDomains":[]}'
    lib_run process_decommission_directive
    [ "$status" -eq 1 ]
    [ ! -e "$OPENPATH_DECOMMISSION_DIR" ]
}

@test "the update cycle asks for the directive before downloading the whitelist" {
    local hook download
    hook="$(grep -nF 'process_decommission_directive' "$UPDATE_SCRIPT" | grep -F '&&' | head -n 1 | cut -d: -f1)"
    download="$(grep -nF 'if download_whitelist; then' "$UPDATE_SCRIPT" | head -n 1 | cut -d: -f1)"
    [ -n "$hook" ] && [ -n "$download" ]
    [ "$hook" -lt "$download" ]
    grep -qF 'lib/decommission.sh' "$UPDATE_SCRIPT"
}

@test "a reinstall cancels a lingering runner: units disabled and removed, state directory deleted" {
    prepare_enrolled_machine
    mkdir -p "$OPENPATH_DECOMMISSION_DIR"
    write_request
    printf '{"attempt": 2, "uninstalled": false, "ackOnlyFirings": 0}\n' >"$OPENPATH_DECOMMISSION_DIR/state.json"
    cp "$RUNNER_SOURCE" "$OPENPATH_DECOMMISSION_DIR/run.sh"
    : >"$OPENPATH_DECOMMISSION_UNIT_DIR/decommission-openpath.service"
    : >"$OPENPATH_DECOMMISSION_UNIT_DIR/decommission-openpath.timer"
    : >"$OPENPATH_DECOMMISSION_UNIT_DIR/openpath-dnsmasq.timer"

    lib_run cancel_pending_decommission
    [ "$status" -eq 0 ]
    [ ! -e "$OPENPATH_DECOMMISSION_DIR" ]
    [ ! -e "$OPENPATH_DECOMMISSION_UNIT_DIR/decommission-openpath.service" ]
    [ ! -e "$OPENPATH_DECOMMISSION_UNIT_DIR/decommission-openpath.timer" ]
    # Nothing else in the unit directory is touched.
    [ -e "$OPENPATH_DECOMMISSION_UNIT_DIR/openpath-dnsmasq.timer" ]
    grep -qF 'systemctl disable --now decommission-openpath.timer' "$CALLS_LOG"
    grep -qF 'systemctl stop decommission-openpath.service' "$CALLS_LOG"
    [ "$(line_of 'systemctl stop decommission-openpath.service')" -lt "$(line_of 'systemctl daemon-reload')" ]
}

@test "a reinstall removes a symlinked state directory as a link and never follows it" {
    prepare_enrolled_machine
    mkdir -p "$TEST_TMP_DIR/elsewhere"
    printf 'keep\n' >"$TEST_TMP_DIR/elsewhere/request.json"
    ln -s "$TEST_TMP_DIR/elsewhere" "$OPENPATH_DECOMMISSION_DIR"

    lib_run cancel_pending_decommission
    [ "$status" -eq 0 ]
    [ ! -L "$OPENPATH_DECOMMISSION_DIR" ]
    [ ! -e "$OPENPATH_DECOMMISSION_DIR" ]
    [ -f "$TEST_TMP_DIR/elsewhere/request.json" ]
}

@test "cancelling with nothing staged is a quiet no-op" {
    prepare_enrolled_machine
    lib_run cancel_pending_decommission
    [ "$status" -eq 0 ]
    [ ! -e "$OPENPATH_DECOMMISSION_DIR" ]
}

@test "package configure and script installs cancel a pending decommission before configuring anything" {
    local postinst="$PROJECT_DIR/linux/debian-package/DEBIAN/postinst"
    local steps="$PROJECT_DIR/linux/lib/install-core-steps.sh"
    local cancel source_line first_config
    [ -f "$postinst" ]
    [ -f "$steps" ]

    source_line="$(grep -n '^ *source /usr/local/lib/openpath/lib/decommission.sh$' "$postinst" | head -n 1 | cut -d: -f1)"
    cancel="$(grep -n '^ *cancel_pending_decommission$' "$postinst" | head -n 1 | cut -d: -f1)"
    first_config="$(grep -n '^ *configure_resolv_conf$' "$postinst" | head -n 1 | cut -d: -f1)"
    [ -n "$source_line" ] && [ -n "$cancel" ] && [ -n "$first_config" ]
    [ "$source_line" -lt "$cancel" ]
    [ "$cancel" -lt "$first_config" ]
    # Inside the configure branch.
    [ "$(grep -n '^    configure)$' "$postinst" | cut -d: -f1)" -lt "$cancel" ]

    grep -qF 'source "$INSTALL_DIR/lib/decommission.sh"' "$steps"
    grep -qE '^ *cancel_pending_decommission$' "$steps"
}

@test "build-deb ships lib/decommission.sh with the other libraries" {
    [ -f "$PROJECT_DIR/linux/lib/decommission.sh" ]
    run grep -nF 'cp "$LINUX_DIR/lib/"*.sh "$BUILD_DIR/usr/local/lib/openpath/lib/"' "$PROJECT_DIR/linux/scripts/build/build-deb.sh"
    [ "$status" -eq 0 ]
}

@test "script installs (install.sh) also install the decommission runner" {
    local steps="$PROJECT_DIR/linux/lib/install-core-steps.sh"
    run grep -nF 'cp "$INSTALLER_SOURCE_DIR/libexec/openpath-decommission.sh" "$INSTALL_DIR/libexec/"' "$steps"
    [ "$status" -eq 0 ]
    run grep -nF 'chmod +x "$INSTALL_DIR/libexec/openpath-decommission.sh"' "$steps"
    [ "$status" -eq 0 ]
    # Same destination the library reads by default.
    grep -qF 'libexec/openpath-decommission.sh' "$DECOMMISSION_LIB"
    # The self-update path installs the .deb, which build-deb fills with both files.
    grep -qF 'cp "$LINUX_DIR/libexec/openpath-decommission.sh"' "$PROJECT_DIR/linux/scripts/build/build-deb.sh"
    grep -qF '"$LINUX_DIR/lib/"*.sh' "$PROJECT_DIR/linux/scripts/build/build-deb.sh"
    grep -qE 'dpkg|apt' "$PROJECT_DIR/linux/lib/openpath-self-update-package.sh"
}

@test "unit names do not match the openpath-* names removed by postrm or uninstall.sh" {
    local postrm="$PROJECT_DIR/linux/debian-package/DEBIAN/postrm"
    local uninstall="$PROJECT_DIR/linux/uninstall.sh"
    local name
    for name in decommission-openpath.service decommission-openpath.timer; do
        [[ "$name" != openpath-* ]]
        refute_grep -qF "$name" "$postrm"
        refute_grep -qF "$name" "$uninstall"
    done
    # Cleanup removes units by exact name: no glob over systemd units, and no
    # glob that could swallow /var/lib/openpath-decommission.
    refute_grep -E 'rm .*/etc/systemd/system/[^ ]*\*' "$postrm"
    refute_grep -E 'rm .*/etc/systemd/system/[^ ]*\*' "$uninstall"
    refute_grep -E 'rm .*/var/lib/openpath[^ /]*\*' "$postrm"
    refute_grep -E 'rm .*/var/lib/openpath[^ /]*\*' "$uninstall"
    refute_grep -E 'rm .*/var/lib/openpath-' "$postrm"
    refute_grep -E 'rm .*/var/lib/openpath-' "$uninstall"
}
