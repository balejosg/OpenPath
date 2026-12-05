#!/bin/bash

# OpenPath - Strict Internet Access Control
# Copyright (C) 2025 OpenPath Authors
#
# This program is free software: you can redistribute it and/or modify
# it under the terms of the GNU Affero General Public License as
# published by the Free Software Foundation, either version 3 of the
# License, or (at your option) any later version.
#
# This program is distributed in the hope that it will be useful,
# but WITHOUT ANY WARRANTY; without even the implied warranty of
# MERCHANTABILITY or FITNESS FOR A PARTICULAR PURPOSE.  See the
# GNU Affero General Public License for more details.
#
# You should have received a copy of the GNU Affero General Public License
# along with this program.  If not, see <https://www.gnu.org/licenses/>.

################################################################################
# openpath-decommission.sh - remote decommission runner
#
# The agent copies this script to /var/lib/openpath-decommission/run.sh and
# runs it from decommission-openpath.service (fired by the matching timer) once
# the server accepted a decommission request. It lives OUTSIDE the OpenPath
# install tree on purpose: purging the package deletes /usr/local/lib/openpath
# and /var/lib/openpath, and this runner must survive that to report the result.
# It therefore sources nothing from the install and is fully self-contained.
#
# Per firing: take the lock, read request.json, bump the attempt counter in
# state.json (max 5), purge the package (or run uninstall.sh), and ack the
# server. completed / final failure removes the units and the directory; a
# non-final failure leaves everything for the next timer firing.
#
# If the uninstall succeeded but the completed ack could not be delivered
# (network down right after DNS was restored), state.json remembers it and the
# next firings only retry the ack (bounded, then cleanup anyway).
#
# Test/override environment (defaults are the production values):
#   OPENPATH_DECOMMISSION_DIR              state directory
#   OPENPATH_DECOMMISSION_UNIT_DIR         systemd unit directory
#   OPENPATH_DECOMMISSION_UNINSTALL        uninstall.sh path (non-package installs)
#   OPENPATH_DECOMMISSION_LOCK_RETRY_SECONDS / _LOCK_MAX_RETRIES  dpkg lock wait
#   OPENPATH_DECOMMISSION_ACK_RETRY_SECONDS                      ack retry gap
#   OPENPATH_DECOMMISSION_RESOLV_CONF / _AGENT_STATE_DIR / _RESOLVED_STUB
#                                          resolver rescue paths after a failure
################################################################################

set -uo pipefail

DECOMMISSION_DIR="${OPENPATH_DECOMMISSION_DIR:-/var/lib/openpath-decommission}"
UNIT_DIR="${OPENPATH_DECOMMISSION_UNIT_DIR:-/etc/systemd/system}"
UNINSTALL_SCRIPT="${OPENPATH_DECOMMISSION_UNINSTALL:-/usr/local/lib/openpath/uninstall.sh}"
PACKAGE_NAME="openpath-dnsmasq"
UNIT_BASENAME="decommission-openpath"
LOCK_RETRY_SECONDS="${OPENPATH_DECOMMISSION_LOCK_RETRY_SECONDS:-30}"
LOCK_MAX_RETRIES="${OPENPATH_DECOMMISSION_LOCK_MAX_RETRIES:-20}" # 20 x 30 s = 10 min
ACK_RETRY_SECONDS="${OPENPATH_DECOMMISSION_ACK_RETRY_SECONDS:-10}"
ACK_TRIES=3
MAX_ATTEMPTS=5
MAX_ACK_ONLY_FIRINGS=5
MAX_ERROR_CHARS=500

REQUEST_FILE="$DECOMMISSION_DIR/request.json"
STATE_FILE="$DECOMMISSION_DIR/state.json"
LOCK_FILE="$DECOMMISSION_DIR/run.lock"

API_URL=""
MACHINE_TOKEN=""
COMMAND_ID=""
ACK_RESULT=""

RESOLV_CONF="${OPENPATH_DECOMMISSION_RESOLV_CONF:-/etc/resolv.conf}"
AGENT_STATE_DIR="${OPENPATH_DECOMMISSION_AGENT_STATE_DIR:-/var/lib/openpath}"
RESOLVED_STUB="${OPENPATH_DECOMMISSION_RESOLVED_STUB:-/run/systemd/resolve/stub-resolv.conf}"

# BEGIN openpath_restore_resolv_conf
# Restores the system resolver once OpenPath's local dnsmasq is gone. Kept
# byte-identical in linux/uninstall.sh, linux/debian-package/DEBIAN/postrm and
# linux/libexec/openpath-decommission.sh: postrm and the decommission runner run
# after the install tree is deleted, so they cannot source a shared copy
# (tests/decommission.bats pins the three copies). Order: the systemd-resolved
# stub when resolved runs, the symlink backup, the file backup, the network's
# DHCP DNS (NetworkManager), the default gateway, and 8.8.8.8 last. On split-DNS
# networks the captive portal only resolves through the network's own DNS, so a
# public resolver comes last. A backup that only names OpenPath's own local
# resolver (127.0.0.1 / ::1) is skipped. Never fails (safe under set -e).
openpath_resolv_conf_usable() {
    awk '$1 == "nameserver" && $2 !~ /^(127\.0\.0\.1|::1|0\.0\.0\.0)$/ { found = 1 } END { exit !found }' "$1" 2>/dev/null
}

openpath_restore_resolv_conf() {
    local resolv="${1:-/etc/resolv.conf}"
    local state_dir="${2:-/var/lib/openpath}"
    local stub="${3:-/run/systemd/resolve/stub-resolv.conf}"
    local src="" link=0 target="" dns="" _

    chattr -i "$resolv" 2>/dev/null || true

    systemctl unmask systemd-resolved.socket >/dev/null 2>&1 || true
    systemctl unmask systemd-resolved >/dev/null 2>&1 || true
    systemctl enable systemd-resolved.socket >/dev/null 2>&1 || true
    systemctl enable systemd-resolved >/dev/null 2>&1 || true
    systemctl start systemd-resolved.socket >/dev/null 2>&1 || true
    if systemctl start systemd-resolved >/dev/null 2>&1; then
        for _ in 1 2 3 4 5 6 7 8 9 10; do
            [ -f "$stub" ] && break
            sleep 1
        done
    fi

    if [ -f "$stub" ] && systemctl is-active --quiet systemd-resolved 2>/dev/null; then
        src="$stub"
        link=1
    fi
    if [ -z "$src" ] && [ -f "$state_dir/resolv.conf.symlink.backup" ]; then
        target="$(head -n 1 "$state_dir/resolv.conf.symlink.backup" 2>/dev/null || true)"
        if [ -n "$target" ] && [ -f "$target" ] && openpath_resolv_conf_usable "$target"; then
            src="$target"
            link=1
        fi
    fi
    if [ -z "$src" ] && [ -f "$state_dir/resolv.conf.backup" ] && openpath_resolv_conf_usable "$state_dir/resolv.conf.backup"; then
        src="$state_dir/resolv.conf.backup"
        link=0
    fi

    rm -f "$resolv" 2>/dev/null || true
    if [ -n "$src" ]; then
        if [ "$link" = "1" ] && ln -s "$src" "$resolv" 2>/dev/null; then
            return 0
        fi
        # A bind-mounted resolv.conf (containers) cannot be replaced: write it in place.
        if cat "$src" >"$resolv" 2>/dev/null; then
            return 0
        fi
    fi

    if command -v nmcli >/dev/null 2>&1; then
        dns="$(nmcli dev show 2>/dev/null | awk '$1 ~ /^IP4\.DNS\[[0-9]+\]:$/ && $2 !~ /^(127\.0\.0\.1|0\.0\.0\.0)$/ { print $2; exit }' || true)"
    fi
    if [ -z "$dns" ]; then
        dns="$(ip route 2>/dev/null | awk '$1 == "default" { print $3; exit }' || true)"
    fi
    if [ -z "$dns" ]; then
        dns="8.8.8.8"
    fi
    {
        echo "# Restored by OpenPath removal: network DNS first, public DNS last"
        echo "nameserver $dns"
        if [ "$dns" != "8.8.8.8" ]; then
            echo "nameserver 8.8.8.8"
        fi
    } >"$resolv" 2>/dev/null || true
    return 0
}
# END openpath_restore_resolv_conf

# A purge that failed partway can leave resolv.conf on OpenPath's local
# resolver with dnsmasq already stopped: the PC then has no DNS at all, so
# neither the failed ack nor a captive-portal login gets through. Restore the
# resolver the way the package removal does. A usable resolv.conf or a running
# dnsmasq is left alone (the PC still filters and resolves).
rescue_dns_after_failure() {
    if openpath_resolv_conf_usable "$RESOLV_CONF"; then
        return 0
    fi
    if systemctl is-active --quiet dnsmasq 2>/dev/null; then
        return 0
    fi
    log "resolv.conf points at a stopped local resolver; restoring the system resolver"
    openpath_restore_resolv_conf "$RESOLV_CONF" "$AGENT_STATE_DIR" "$RESOLVED_STUB"
}

log() {
    echo "openpath-decommission: $*" >&2
}

# Replace every occurrence of the machine token and keep the text short and
# printable, so it is safe to log and to send in an ack.
sanitize_error() {
    local text="$1"
    if [[ -n "$MACHINE_TOKEN" ]]; then
        text="${text//"$MACHINE_TOKEN"/[redacted]}"
    fi
    text="$(printf '%s' "$text" | tr -c '[:print:]' ' ' | tr -s ' ')"
    # Keep the tail: the actual error is at the end of apt/dpkg output.
    if [[ ${#text} -gt $MAX_ERROR_CHARS ]]; then
        text="${text: -$MAX_ERROR_CHARS}"
    fi
    printf '%s' "$text"
}

# Sets API_URL, MACHINE_TOKEN and COMMAND_ID. Returns non-zero if the request
# is missing or malformed.
load_request() {
    [[ -f "$REQUEST_FILE" ]] || return 1
    local parsed
    parsed="$(
        python3 -I - "$REQUEST_FILE" 2>/dev/null <<'PY'
import json, re, sys
try:
    with open(sys.argv[1], encoding="utf-8") as handle:
        data = json.load(handle)
    api_url = data["apiUrl"].rstrip("/")
    token = data["machineToken"]
    command_id = data["commandId"]
    assert isinstance(api_url, str) and re.fullmatch(r"https?://[^\s\"\\']+", api_url)
    assert isinstance(token, str) and re.fullmatch(r"[A-Za-z0-9._~+/=-]+", token)
    assert isinstance(command_id, str) and re.fullmatch(
        r"[0-9a-fA-F]{8}-[0-9a-fA-F]{4}-[0-9a-fA-F]{4}-[0-9a-fA-F]{4}-[0-9a-fA-F]{12}", command_id
    )
except Exception:
    sys.exit(1)
print(api_url)
print(token)
print(command_id)
PY
    )" || return 1
    API_URL="$(sed -n 1p <<<"$parsed")"
    MACHINE_TOKEN="$(sed -n 2p <<<"$parsed")"
    COMMAND_ID="$(sed -n 3p <<<"$parsed")"
    [[ -n "$API_URL" && -n "$MACHINE_TOKEN" && -n "$COMMAND_ID" ]]
}

# state.json: {"attempt": N, "uninstalled": bool, "ackOnlyFirings": N}
# Prints the field as a non-negative integer (booleans as 1/0); 0 when the
# file or field is missing or malformed.
read_state_field() {
    local field="$1"
    python3 -I - "$STATE_FILE" "$field" 2>/dev/null <<'PY' || echo 0
import json, sys
try:
    with open(sys.argv[1], encoding="utf-8") as handle:
        value = json.load(handle).get(sys.argv[2], 0)
    value = int(value)
    print(value if value > 0 else 0)
except Exception:
    print(0)
PY
}

write_state() {
    local attempt="$1" uninstalled="$2" ack_only="$3"
    local tmp="$STATE_FILE.tmp"
    (umask 077 && python3 -I - "$attempt" "$uninstalled" "$ack_only" >"$tmp" <<'PY') || return 1
import json, sys
print(json.dumps({
    "attempt": int(sys.argv[1]),
    "uninstalled": sys.argv[2] == "1",
    "ackOnlyFirings": int(sys.argv[3]),
}))
PY
    mv -f "$tmp" "$STATE_FILE"
}

# 0 if the apt/dpkg output says another process holds the dpkg lock (C locale).
output_mentions_dpkg_lock() {
    grep -Eiq 'Could not get lock|Unable to acquire the dpkg|dpkg frontend lock|is another process using it' <<<"$1"
}

# Sets PKG_STATE to installed | absent | unknown (and PKG_STATE_ERROR for
# unknown). Any dpkg state other than not-installed counts as installed: a
# purge that failed partway leaves half-installed / half-configured / unpacked /
# config-files, and those must be purged again, not routed to uninstall.sh
# (usually already gone by then). "absent" is ONLY dpkg-query's explicit
# not-installed answer or its exit-1 "no packages found"; a missing command, a
# corrupt status database or any other error is "unknown" and must fail the
# attempt rather than be mistaken for an already-clean machine.
PKG_STATE=""
PKG_STATE_ERROR=""
package_state() {
    local out rc
    PKG_STATE_ERROR=""
    out="$(LC_ALL=C dpkg-query -W -f='${db:Status-Status}' "$PACKAGE_NAME" 2>&1)"
    rc=$?
    if [[ $rc -eq 0 && "$out" == "not-installed" ]]; then
        PKG_STATE="absent"
    elif [[ $rc -eq 0 && -n "$out" && "$out" != *[[:space:]]* ]]; then
        PKG_STATE="installed"
    elif [[ $rc -eq 1 ]] && grep -qi 'no packages found' <<<"$out"; then
        PKG_STATE="absent"
    else
        PKG_STATE="unknown"
        PKG_STATE_ERROR="dpkg-query exited $rc: $(tail -n 3 <<<"$out")"
    fi
}

# Prints a failure description and returns non-zero on failure.
purge_package() {
    local tries=0 output rc dpkg_output
    while true; do
        output="$(LC_ALL=C DEBIAN_FRONTEND=noninteractive apt-get purge -y "$PACKAGE_NAME" 2>&1)"
        rc=$?
        if [[ $rc -eq 0 ]]; then
            return 0
        fi
        if output_mentions_dpkg_lock "$output"; then
            if [[ $tries -ge $LOCK_MAX_RETRIES ]]; then
                echo "dpkg lock still busy after $tries retries: $(tail -n 2 <<<"$output")"
                return 1
            fi
            tries=$((tries + 1))
            log "dpkg lock busy, retry $tries/$LOCK_MAX_RETRIES in ${LOCK_RETRY_SECONDS}s"
            sleep "$LOCK_RETRY_SECONDS"
            continue
        fi
        # apt refuses packages in a reinstreq state (half-installed after a failed
        # purge); dpkg can still force them out.
        if dpkg_output="$(LC_ALL=C DEBIAN_FRONTEND=noninteractive dpkg --purge --force-remove-reinstreq "$PACKAGE_NAME" 2>&1)"; then
            return 0
        fi
        echo "apt-get purge $PACKAGE_NAME exited $rc: $(tail -n 5 <<<"$output") | dpkg --purge: $(tail -n 3 <<<"$dpkg_output")"
        return 1
    done
}

run_uninstall_script() {
    local output rc
    if [[ ! -x "$UNINSTALL_SCRIPT" ]]; then
        echo "package $PACKAGE_NAME not installed and $UNINSTALL_SCRIPT not found"
        return 1
    fi
    output="$("$UNINSTALL_SCRIPT" --unattended 2>&1)"
    rc=$?
    if [[ $rc -ne 0 ]]; then
        echo "uninstall.sh exited $rc: $(tail -n 3 <<<"$output")"
        return 1
    fi
    return 0
}

# Sets ACK_RESULT to ok | stale | auth | transient. Three tries, ACK_RETRY_SECONDS
# apart; redirects are never followed and a 200 only counts with success:true in
# a JSON body (a captive portal answering 200 HTML is not a success).
send_ack() {
    local phase="$1" attempt="$2" final="$3" error="$4"
    local payload body status try=1
    ACK_RESULT="transient"
    payload="$(
        python3 -I - "$COMMAND_ID" "$phase" "$attempt" "$final" "$error" <<'PY'
import json, sys
command_id, phase, attempt, final, error = sys.argv[1:6]
body = {"commandId": command_id, "phase": phase}
if phase == "failed":
    body["attempt"] = int(attempt)
    body["final"] = final == "true"
    body["error"] = error
print(json.dumps(body))
PY
    )" || return 1

    body="$(mktemp "$DECOMMISSION_DIR/ack-body.XXXXXX")" || return 1
    while [[ $try -le $ACK_TRIES ]]; do
        # The token goes through a curl config on stdin so it never shows in `ps`.
        status="$(printf 'header = "Authorization: Bearer %s"\n' "$MACHINE_TOKEN" |
            curl -sS -K - --connect-timeout 10 --max-time 20 --max-redirs 0 \
                -X POST -H 'Content-Type: application/json' --data-binary "$payload" \
                -o "$body" -w '%{http_code}' "$API_URL/api/machines/decommission/ack" 2>/dev/null)" || status="000"
        case "$status" in
            200)
                if python3 -I - "$body" 2>/dev/null <<'PY'; then
import json, sys
with open(sys.argv[1], encoding="utf-8") as handle:
    sys.exit(0 if json.load(handle).get("success") is True else 1)
PY
                    ACK_RESULT="ok"
                    break
                fi
                ;;
            400)
                ACK_RESULT="stale"
                break
                ;;
            401 | 403)
                ACK_RESULT="auth"
                break
                ;;
        esac
        if [[ $try -lt $ACK_TRIES ]]; then
            sleep "$ACK_RETRY_SECONDS"
        fi
        try=$((try + 1))
    done
    rm -f "$body"
    [[ "$ACK_RESULT" == "ok" ]]
}

cleanup() {
    log "removing decommission units and state"
    systemctl stop "$UNIT_BASENAME.timer" >/dev/null 2>&1 || true
    systemctl disable "$UNIT_BASENAME.timer" >/dev/null 2>&1 || true
    systemctl disable "$UNIT_BASENAME.service" >/dev/null 2>&1 || true
    rm -f "${UNIT_DIR:?}/${UNIT_BASENAME:?}.timer"
    rm -f "${UNIT_DIR:?}/${UNIT_BASENAME:?}.service"
    systemctl daemon-reload >/dev/null 2>&1 || true
    rm -rf "${DECOMMISSION_DIR:?}"
}

main() {
    if [[ ! -d "$DECOMMISSION_DIR" ]] || ! load_request; then
        log "missing or malformed request.json; nothing to do"
        return 1
    fi

    exec 9>"$LOCK_FILE" || return 1
    if ! flock -n 9; then
        log "another decommission run is active"
        return 0
    fi
    # A concurrent run may have finished (and removed the request) meanwhile.
    if ! load_request; then
        log "request.json vanished; nothing to do"
        return 0
    fi

    local prev_attempt uninstalled ack_only attempt final failure uninstall_rc
    prev_attempt="$(read_state_field attempt)"
    uninstalled="$(read_state_field uninstalled)"
    ack_only="$(read_state_field ackOnlyFirings)"

    # The package is already gone: only the completed ack is outstanding.
    if [[ "$uninstalled" == "1" ]]; then
        ack_only=$((ack_only + 1))
        write_state "$prev_attempt" 1 "$ack_only" || true
        send_ack completed 0 false "" || true
        if [[ "$ACK_RESULT" != "transient" || $ack_only -ge $MAX_ACK_ONLY_FIRINGS ]]; then
            cleanup
            return 0
        fi
        log "completed ack not delivered; will retry on next firing"
        return 1
    fi

    attempt=$((prev_attempt + 1))
    if [[ $attempt -gt $MAX_ATTEMPTS ]]; then
        attempt=$MAX_ATTEMPTS
    fi
    # Persist before doing anything so a crash mid-uninstall still counts.
    write_state "$attempt" 0 0 || {
        log "cannot write state.json"
        return 1
    }
    log "decommission attempt $attempt/$MAX_ATTEMPTS"

    package_state
    if [[ "$PKG_STATE" == "installed" ]]; then
        failure="$(purge_package)"
        uninstall_rc=$?
    elif [[ "$PKG_STATE" == "unknown" ]]; then
        failure="cannot determine package state: $PKG_STATE_ERROR"
        uninstall_rc=1
    elif [[ ! -x "$UNINSTALL_SCRIPT" ]]; then
        # Not installed and no uninstaller left: the machine is already clean.
        log "package not installed and no uninstall.sh; treating as already uninstalled"
        failure=""
        uninstall_rc=0
    else
        failure="$(run_uninstall_script)"
        uninstall_rc=$?
    fi
    if [[ $uninstall_rc -eq 0 ]]; then
        write_state "$attempt" 1 0 || true
        send_ack completed 0 false "" || true
        if [[ "$ACK_RESULT" != "transient" ]]; then
            cleanup
            return 0
        fi
        log "completed ack not delivered; will retry on next firing"
        return 1
    fi

    failure="$(sanitize_error "$failure")"
    log "attempt $attempt failed: $failure"
    rescue_dns_after_failure || true
    final=false
    if [[ $attempt -ge $MAX_ATTEMPTS ]]; then
        final=true
    fi
    send_ack failed "$attempt" "$final" "$failure" || true
    # A rejected failed-ack (400/401/403) must not end the retries: a proxy, WAF
    # or portal can answer those, and the machine may be half-uninstalled.
    # Only the final attempt gives up.
    if [[ "$final" == "true" ]]; then
        cleanup
    fi
    return 1
}

main "$@"
exit $?
