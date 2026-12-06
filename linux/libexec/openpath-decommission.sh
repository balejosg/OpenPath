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
# Network first: OpenPath is only removed once the PC's network works without
# it. Before the purge the agent's timers and services are stopped (never
# disabled), OpenPath's iptables/ip6tables rules and ipsets are flushed (never
# saved over the agent's ruleset), resolv.conf goes back to the network's
# resolver and dnsmasq stops. Then the network's own DNS must answer for the
# API host and a connectivity-check host within 60 s (any answer counts, a
# captive portal's included). If it does not, the protection comes back
# (openpath-firewall-restore.service, OpenPath's resolv.conf, dnsmasq, the
# agent's timers) and the attempt is reported failed with network-check-failed.
# If even that fails, the open state is forced again. Either way every ack is
# sent from a PC that is fully protected or on its own network DNS.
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
#                                          resolver paths of the open state
#   OPENPATH_DECOMMISSION_CHECK_ROUNDS / _CHECK_INTERVAL_SECONDS
#                                          network check polling (12 x 5 s)
#   OPENPATH_DECOMMISSION_DNS_QUERY        command `<cmd> <server> <name>`
#                                          used instead of the built-in query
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
FINISHED_FILE="$DECOMMISSION_DIR.finished"
LOCK_FILE="$DECOMMISSION_DIR/run.lock"

API_URL=""
MACHINE_TOKEN=""
COMMAND_ID=""
ACK_RESULT=""

RESOLV_CONF="${OPENPATH_DECOMMISSION_RESOLV_CONF:-/etc/resolv.conf}"
AGENT_STATE_DIR="${OPENPATH_DECOMMISSION_AGENT_STATE_DIR:-/var/lib/openpath}"
RESOLVED_STUB="${OPENPATH_DECOMMISSION_RESOLVED_STUB:-/run/systemd/resolve/stub-resolv.conf}"
# systemd-resolved's own view of its upstream servers (FallbackDNS included when
# nothing else is configured).
RESOLVED_UPSTREAM="${OPENPATH_DECOMMISSION_RESOLVED_UPSTREAM:-/run/systemd/resolve/resolv.conf}"
RESOLVED_STUB_ADDRESS="127.0.0.53"

# The agent's periodic and resident units, frozen while the network is changed
# (the watchdog or an update would re-arm the local DNS) and started again on a
# rollback. Their oneshot jobs are stopped too, in case one is running.
AGENT_UNITS=(
    openpath-dnsmasq.timer
    dnsmasq-watchdog.timer
    openpath-agent-update.timer
    captive-portal-detector.service
    openpath-sse-listener.service
    openpath-runtime-dependency-apply.path
)
AGENT_JOB_UNITS=(
    openpath-dnsmasq.service
    dnsmasq-watchdog.service
    openpath-agent-update.service
    openpath-runtime-dependency-apply.service
)
FIREWALL_RESTORE_UNIT="openpath-firewall-restore.service"
OPENPATH_IPSETS=(openpath-doh-block openpath-allow-dst openpath-allow-dst6)
NETWORK_CHECK_TIMEOUT_SECONDS=60
NETWORK_CHECK_ROUNDS="${OPENPATH_DECOMMISSION_CHECK_ROUNDS:-12}"
NETWORK_CHECK_INTERVAL_SECONDS="${OPENPATH_DECOMMISSION_CHECK_INTERVAL_SECONDS:-5}"
# The host Windows' connectivity check probes; any working network DNS answers it.
NETWORK_CHECK_CONNECTIVITY_HOST="www.msftconnecttest.com"
DNS_QUERY_COMMAND="${OPENPATH_DECOMMISSION_DNS_QUERY:-}"
NETWORK_CHECK_FAILED="network-check-failed"
NETWORK_CHECK_DETAIL=""
ROLLBACK_ERROR=""
ROLLBACK_PERMISSIVE=false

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
# resolver (127.0.0.1 / ::1) is skipped, and one that only names the
# systemd-resolved stub (127.0.0.53) is only used while resolved runs. Never
# fails (safe under set -e).
openpath_resolv_conf_usable() {
    local servers
    servers="$(awk '$1 == "nameserver" && $2 !~ /^(127\.0\.0\.1|::1|0\.0\.0\.0)$/ { print $2 }' "$1" 2>/dev/null)" || return 1
    [ -n "$servers" ] || return 1
    if grep -qv '^127\.0\.0\.53$' <<<"$servers"; then
        return 0
    fi
    systemctl is-active --quiet systemd-resolved 2>/dev/null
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

# --- Network first ----------------------------------------------------------

# Stops the agent's timers and services without disabling them.
freeze_agent() {
    local unit
    for unit in "${AGENT_UNITS[@]}" "${AGENT_JOB_UNITS[@]}"; do
        systemctl stop "$unit" >/dev/null 2>&1 || true
    done
}

# Starts again every agent unit that is enabled (the agent's own configuration).
resume_agent() {
    local unit
    for unit in "${AGENT_UNITS[@]}"; do
        if systemctl is-enabled --quiet "$unit" 2>/dev/null; then
            systemctl start "$unit" >/dev/null 2>&1 || log "could not start $unit"
        fi
    done
}

# Removes OpenPath's iptables/ip6tables rules (it owns the OUTPUT chain and the
# FORWARD default-deny) and its ipsets. Never saves the result: rules.v4 keeps
# the agent's ruleset for openpath-firewall-restore.service to put back.
flush_openpath_firewall() {
    local failed=0 set_name
    if command -v iptables >/dev/null 2>&1; then
        iptables -F OUTPUT >/dev/null 2>&1 || failed=1
        iptables -P OUTPUT ACCEPT >/dev/null 2>&1 || failed=1
        iptables -P FORWARD ACCEPT >/dev/null 2>&1 || failed=1
        iptables -D FORWARD -m state --state ESTABLISHED,RELATED -j ACCEPT >/dev/null 2>&1 || true
    fi
    if command -v ip6tables >/dev/null 2>&1; then
        ip6tables -F OUTPUT >/dev/null 2>&1 || true
        ip6tables -P OUTPUT ACCEPT >/dev/null 2>&1 || true
        ip6tables -P FORWARD ACCEPT >/dev/null 2>&1 || true
        ip6tables -D FORWARD -m state --state ESTABLISHED,RELATED -j ACCEPT >/dev/null 2>&1 || true
    fi
    if command -v ipset >/dev/null 2>&1; then
        for set_name in "${OPENPATH_IPSETS[@]}"; do
            ipset destroy "$set_name" >/dev/null 2>&1 || true
        done
    fi
    return "$failed"
}

# State B: no OpenPath rules, the network's resolver in resolv.conf, dnsmasq
# stopped (still installed). Firewall first so DNS keeps working meanwhile.
open_network() {
    local failed=0
    flush_openpath_firewall || failed=1
    openpath_restore_resolv_conf "$RESOLV_CONF" "$AGENT_STATE_DIR" "$RESOLVED_STUB"
    systemctl stop dnsmasq >/dev/null 2>&1 || true
    return "$failed"
}

# The names the network's DNS must answer: the API host (unless it is an IP
# literal) and the connectivity-check host.
network_check_hosts() {
    local host
    host="${API_URL#*://}"
    host="${host%%/*}"
    host="${host##*@}"
    if [[ "$host" == \[* ]]; then
        host=""
    else
        host="${host%%:*}"
    fi
    if [[ -n "$host" && ! "$host" =~ ^[0-9.]+$ && "$host" =~ ^[A-Za-z0-9.-]+$ ]]; then
        echo "$host"
    fi
    echo "$NETWORK_CHECK_CONNECTIVITY_HOST"
}

# The network's DNS as systemd-resolved got it: the per-link servers `resolvectl
# dns` reports (what NetworkManager pushes from the DHCP lease) that resolved
# also lists in its resolv.conf. Never its FallbackDNS (listed there only when
# nothing else is configured) and never a global DNS= (a distribution-wide public
# resolver would answer on any network, split-DNS ones included). A link-local
# server without a zone is given its link. Prints "<address>" per line.
resolved_upstream_servers() {
    local links line iface servers server bare
    command -v resolvectl >/dev/null 2>&1 || return 0
    links="$(resolvectl dns 2>/dev/null || true)"
    while IFS= read -r line; do
        [[ "$line" == Link\ * ]] || continue
        iface="${line#*(}"
        iface="${iface%%)*}"
        servers="${line#*): }"
        [[ "$servers" != "$line" ]] || continue
        for server in $servers; do
            server="${server%%#*}"
            bare="${server%%%*}"
            if ! awk -v want="$bare" '$1 == "nameserver" { sub(/%.*/, "", $2); if ($2 == want) found = 1 } END { exit !found }' \
                "$RESOLVED_UPSTREAM" 2>/dev/null; then
                continue
            fi
            if [[ "$server" == "$bare" && "${bare,,}" == fe80:* && -n "$iface" ]]; then
                server="$bare%$iface"
            fi
            echo "$server"
        done
    done <<<"$links"
}

# The resolvers resolv.conf now names, which is the network's own: never
# OpenPath's local one, never the public last resort the restore block adds
# itself when it found no network DNS, and never the systemd-resolved stub
# (its FallbackDNS would answer on any network): behind the stub, resolved's
# configured upstreams are asked directly.
network_dns_servers() {
    local skip_public=0 server
    if grep -qF '# Restored by OpenPath removal' "$RESOLV_CONF" 2>/dev/null; then
        skip_public=1
    fi
    awk -v skip_public="$skip_public" '
        $1 == "nameserver" && $2 !~ /^(127\.0\.0\.1|::1|0\.0\.0\.0)$/ {
            if (skip_public == 1 && $2 == "8.8.8.8") next
            print $2
        }' "$RESOLV_CONF" 2>/dev/null | while read -r server; do
        if [[ "$server" == "$RESOLVED_STUB_ADDRESS" ]]; then
            resolved_upstream_servers
        else
            echo "$server"
        fi
    done | awk '!seen[$0]++' || true
}

# True when resolv.conf points at the systemd-resolved stub.
uses_resolved_stub() {
    awk -v stub="$RESOLVED_STUB_ADDRESS" '$1 == "nameserver" && $2 == stub { found = 1 } END { exit !found }' "$RESOLV_CONF" 2>/dev/null
}

# systemd-resolved was just started by the open state and may not have the
# network's DNS yet: NetworkManager pushes it on a DNS reload. A NetworkManager
# that started while resolved was off is not in resolved mode, so the second
# nudge also reloads its configuration and DNS plugin. Where nmcli cannot,
# NetworkManager itself is reloaded (which does both).
nudge_network_dns() {
    local attempt="$1"
    local -a flags=(dns-rc)
    [[ "$attempt" -le 1 ]] || flags=(conf dns-full)
    log "systemd-resolved has no network DNS yet; asking NetworkManager to push it (${flags[*]})"
    if command -v nmcli >/dev/null 2>&1 && nmcli general reload "${flags[@]}" >/dev/null 2>&1; then
        return 0
    fi
    systemctl reload NetworkManager >/dev/null 2>&1 || true
}

# 0 when <server> answers <name> with at least one record (A, then AAAA).
dns_query() {
    local server="$1" name="$2"
    if [[ -n "$DNS_QUERY_COMMAND" ]]; then
        "$DNS_QUERY_COMMAND" "$server" "$name" >/dev/null 2>&1
        return
    fi
    python3 -I - "$server" "$name" >/dev/null 2>&1 <<'PY'
import random, socket, struct, sys, time

server, name = sys.argv[1], sys.argv[2].rstrip(".")
labels = b"".join(bytes([len(part)]) + part.encode("ascii") for part in name.split("."))
family = socket.AF_INET6 if ":" in server else socket.AF_INET
for qtype in (1, 28):
    query_id = random.randrange(65536)
    packet = struct.pack(">HHHHHH", query_id, 0x0100, 1, 0, 0, 0) + labels + b"\0" + struct.pack(">HH", qtype, 1)
    sock = None
    try:
        sock = socket.socket(family, socket.SOCK_DGRAM)
        sock.settimeout(3)
        sock.sendto(packet, (server, 53))
        deadline = time.monotonic() + 3
        while time.monotonic() < deadline:
            data = sock.recv(4096)
            if len(data) < 12:
                continue
            reply_id, flags, _, answers = struct.unpack(">HHHH", data[:8])
            if reply_id != query_id or not flags & 0x8000:
                continue
            if flags & 0x000F == 0 and answers > 0:
                sys.exit(0)
            break
    except OSError:
        pass
    finally:
        if sock is not None:
            sock.close()
sys.exit(1)
PY
}

# Polls until the network's DNS answered every host, for at most 60 s (the
# DHCP lease may still be renewing). No HTTPS is needed: with an expired
# captive-portal session it would not get through and B is still right.
check_network() {
    local round=1 started=$SECONDS host server answered nudged=0
    local -a pending servers
    mapfile -t pending < <(network_check_hosts)
    while true; do
        mapfile -t servers < <(network_dns_servers)
        if [[ ${#servers[@]} -eq 0 && $nudged -lt 2 ]] && uses_resolved_stub; then
            nudged=$((nudged + 1))
            nudge_network_dns "$nudged"
        fi
        local -a still=()
        for host in "${pending[@]}"; do
            answered=0
            for server in "${servers[@]}"; do
                # Each query may take seconds: never run past the window.
                [[ $((SECONDS - started)) -lt $NETWORK_CHECK_TIMEOUT_SECONDS ]] || break
                if dns_query "$server" "$host"; then
                    log "$host answered by the network DNS $server"
                    answered=1
                    break
                fi
            done
            [[ $answered -eq 1 ]] || still+=("$host")
        done
        pending=("${still[@]}")
        if [[ ${#pending[@]} -eq 0 ]]; then
            return 0
        fi
        if [[ $round -ge $NETWORK_CHECK_ROUNDS || $((SECONDS - started)) -ge $NETWORK_CHECK_TIMEOUT_SECONDS ]]; then
            break
        fi
        round=$((round + 1))
        sleep "$NETWORK_CHECK_INTERVAL_SECONDS"
    done
    NETWORK_CHECK_DETAIL="no answer for ${pending[*]} from the network DNS (${servers[*]:-none}) within ${NETWORK_CHECK_TIMEOUT_SECONDS}s"
    return 1
}

# OpenPath's resolv.conf (the local dnsmasq), as the agent writes it.
write_openpath_resolv_conf() {
    chattr -i "$RESOLV_CONF" 2>/dev/null || true
    rm -f "$RESOLV_CONF" 2>/dev/null || true
    printf '# Generado por openpath\n# DNS local (dnsmasq)\nnameserver 127.0.0.1\noptions edns0 trust-ad\n' >"$RESOLV_CONF" 2>/dev/null || return 1
    chattr +i "$RESOLV_CONF" 2>/dev/null || true
}

# The open state started systemd-resolved; dnsmasq needs port 53 back, as at
# install time (free_port_53). Never fails.
free_resolved_port() {
    local unit
    for unit in systemd-resolved.socket systemd-resolved; do
        systemctl stop "$unit" >/dev/null 2>&1 || true
        systemctl disable "$unit" >/dev/null 2>&1 || true
    done
    return 0
}

# Identify an already-open mode before touching the firewall. The disabled
# flag always means fail-open. Portal mode can instead be scoped: skip the
# restore only when both current chains are unambiguously permissive.
detect_permissive_rollback() {
    local tool output forward
    ROLLBACK_PERMISSIVE=false
    if [[ -f "$AGENT_STATE_DIR/system-disabled.flag" ]]; then
        ROLLBACK_PERMISSIVE=true
        return
    fi
    [[ -f "$AGENT_STATE_DIR/captive-portal-active.state" ]] || return
    for tool in iptables ip6tables; do
        command -v "$tool" >/dev/null 2>&1 || continue
        output="$("$tool" -S OUTPUT 2>/dev/null)" || return
        forward="$("$tool" -S FORWARD 2>/dev/null)" || return
        [[ "$output" == '-P OUTPUT ACCEPT' && "$forward" == '-P FORWARD ACCEPT' ]] || return
    done
    ROLLBACK_PERMISSIVE=true
}

# State A again: the agent's saved firewall (its boot-time restore unit also
# recreates the ipsets the rules name), OpenPath's resolv.conf, systemd-resolved
# stopped and disabled again, dnsmasq and the
# agent's units. Sets ROLLBACK_ERROR and returns non-zero when it fails.
restore_protected_state() {
    ROLLBACK_ERROR=""
    if [[ "$ROLLBACK_PERMISSIVE" != true ]] && ! systemctl restart "$FIREWALL_RESTORE_UNIT" >/dev/null 2>&1; then
        ROLLBACK_ERROR="$FIREWALL_RESTORE_UNIT failed"
    elif ! write_openpath_resolv_conf; then
        ROLLBACK_ERROR="resolv.conf could not be written"
    elif ! free_resolved_port || ! systemctl start dnsmasq >/dev/null 2>&1; then
        ROLLBACK_ERROR="dnsmasq did not start"
    fi
    if [[ -n "$ROLLBACK_ERROR" ]]; then
        return 1
    fi
    resume_agent
    return 0
}

# Moves to the open state and checks it before anything is removed. Returns 0
# when the purge may go ahead; otherwise sets NETWORK_FAILURE to the ack error
# after rolling back (or forcing the open state when the rollback failed).
NETWORK_FAILURE=""
prepare_network_for_removal() {
    NETWORK_FAILURE=""
    NETWORK_CHECK_DETAIL=""
    freeze_agent
    detect_permissive_rollback
    if open_network; then
        if check_network; then
            log "the network works without OpenPath"
            return 0
        fi
    else
        NETWORK_CHECK_DETAIL="OpenPath firewall rules could not be flushed"
    fi
    log "$NETWORK_CHECK_FAILED: $NETWORK_CHECK_DETAIL; restoring the protection"
    if restore_protected_state; then
        log "protection restored; the agent runs again"
        NETWORK_FAILURE="$NETWORK_CHECK_FAILED"
        return 1
    fi
    # A filtered PC without its agent must never remain: force the open state
    # again and keep the agent frozen.
    log "protection not restored ($ROLLBACK_ERROR); forcing the open network state"
    open_network || true
    NETWORK_FAILURE="$NETWORK_CHECK_FAILED; the protection could not be restored ($ROLLBACK_ERROR): left on the network DNS without OpenPath rules"
    return 1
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
    local attempt="$1" uninstalled="$2" ack_only="$3" final_error="${4:-}"
    local tmp="$STATE_FILE.tmp"
    (umask 077 && python3 -I - "$attempt" "$uninstalled" "$ack_only" "$final_error" >"$tmp" <<'PY') || return 1
import json, sys
print(json.dumps({
    "attempt": int(sys.argv[1]),
    "uninstalled": sys.argv[2] == "1",
    "ackOnlyFirings": int(sys.argv[3]),
    "finalError": sys.argv[4],
}))
PY
    mv -f "$tmp" "$STATE_FILE"
}

read_final_error() {
    python3 -I - "$STATE_FILE" 2>/dev/null <<'PY' || true
import json, sys
try:
    with open(sys.argv[1], encoding="utf-8") as handle:
        value = json.load(handle).get("finalError", "")
    if isinstance(value, str):
        print(value, end="")
except Exception:
    pass
PY
}

record_finished_command() {
    local tmp="$DECOMMISSION_DIR/finished.tmp"
    (umask 077 && printf '%s\n' "$COMMAND_ID" >"$tmp") && mv -f "$tmp" "$FINISHED_FILE"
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
                # Only the API's explicit stale response is decisive for a final
                # failure; proxies and portals can also return HTTP 400.
                if [[ "$phase" != "failed" || "$final" != "true" ]] || python3 -I - "$body" 2>/dev/null <<'PY'
import json, sys
with open(sys.argv[1], encoding="utf-8") as handle:
    body = json.load(handle)
sys.exit(0 if body.get("success") is False and body.get("error") == "Decommission command is no longer current" else 1)
PY
                then
                    ACK_RESULT="stale"
                else
                    ACK_RESULT="auth"
                fi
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

    local prev_attempt uninstalled ack_only attempt final failure uninstall_rc final_error
    prev_attempt="$(read_state_field attempt)"
    uninstalled="$(read_state_field uninstalled)"
    ack_only="$(read_state_field ackOnlyFirings)"
    final_error="$(read_final_error)"

    if [[ -n "$final_error" ]]; then
        ack_only=$((ack_only + 1))
        write_state "$prev_attempt" 0 "$ack_only" "$final_error" || return 1
        send_ack failed "$prev_attempt" true "$final_error" || true
        if [[ "$ACK_RESULT" == "ok" || "$ACK_RESULT" == "stale" ]]; then
            cleanup
            return 0
        fi
        if [[ $ack_only -ge $MAX_ACK_ONLY_FIRINGS ]]; then
            record_finished_command || return 1
            cleanup
            return 0
        fi
        return 1
    fi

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
    if [[ "$PKG_STATE" == "unknown" ]]; then
        failure="cannot determine package state: $PKG_STATE_ERROR"
        uninstall_rc=1
    elif [[ "$PKG_STATE" != "installed" && ! -x "$UNINSTALL_SCRIPT" ]]; then
        # Not installed and no uninstaller left: the machine is already clean.
        log "package not installed and no uninstall.sh; treating as already uninstalled"
        failure=""
        uninstall_rc=0
    elif ! prepare_network_for_removal; then
        # Nothing was removed: the PC is protected again (or, if that failed,
        # on its network DNS without OpenPath rules).
        failure="$NETWORK_FAILURE"
        uninstall_rc=1
    elif [[ "$PKG_STATE" == "installed" ]]; then
        failure="$(purge_package)"
        uninstall_rc=$?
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
    final=false
    if [[ $attempt -ge $MAX_ATTEMPTS ]]; then
        final=true
        # Persist before sending: even an interruption must not rerun removal.
        write_state "$attempt" 0 0 "$failure" || return 1
    fi
    send_ack failed "$attempt" "$final" "$failure" || true
    # A rejected failed-ack (400/401/403) must not end the retries: a proxy, WAF
    # or portal can answer those, and the machine may be half-uninstalled.
    # Only the final attempt gives up.
    if [[ "$final" == "true" && ( "$ACK_RESULT" == "ok" || "$ACK_RESULT" == "stale" ) ]]; then
        cleanup
    fi
    return 1
}

main "$@"
exit $?
