#!/bin/bash

################################################################################
# port-53.sh - Port 53 conflict detection and selective release
#
# Standalone library (no logging or runtime variables from other modules) so
# update paths, the Debian prerm and the uninstaller can share it safely.
################################################################################

# Print only the ss listeners that conflict with OpenPath binding 127.0.0.1:53.
# OpenPath uses bind-interfaces on 127.0.0.1, so a DNS server on another local
# address (for example a VM gateway or a host resolver on 127.0.0.100) does not
# take its place. Wildcard binds, loopback, and systemd-resolved stubs do.
port_53_conflicting_lines() {
    ss -tulpn 2>/dev/null | awk '
        NR == 1 || NF < 5 { next }
        {
            local_endpoint = $5
            if (local_endpoint !~ /:[0-9]+$/) next
            port = local_endpoint
            sub(/^.*:/, "", port)
            if (port != "53") next
            address = local_endpoint
            sub(/:[^:]*$/, "", address)
            gsub(/^\[/, "", address)
            gsub(/\]$/, "", address)
            sub(/%.*$/, "", address)
            if (address == "0.0.0.0" || address == "*" || address == "::" ||
                address == "127.0.0.1" || address == "::ffff:127.0.0.1" ||
                address == "127.0.0.53" || address == "127.0.0.54") {
                print
            }
        }
    '
}

# Conflicting listeners OpenPath is allowed to release. The systemd-resolved
# stubs (127.0.0.53 and 127.0.0.54) are stopped through systemctl where needed
# and are never killed here.
_port_53_release_lines() {
    port_53_conflicting_lines 2>/dev/null | awk '
        {
            endpoint = $5
            address = endpoint
            sub(/:[^:]*$/, "", address)
            gsub(/^\[/, "", address)
            gsub(/\]$/, "", address)
            sub(/%.*$/, "", address)
            if (address == "127.0.0.53" || address == "127.0.0.54") next
            print
        }
    ' || true
}

_port_53_line_pids() {
    printf '%s\n' "$1" | awk '
        {
            line = $0
            while (match(line, /pid=[0-9]+/)) {
                print substr(line, RSTART + 4, RLENGTH - 4)
                line = substr(line, RSTART + RLENGTH)
            }
        }
    ' || true
}

_port_53_remaining_pids() {
    local original_pids="$1"
    local lines="$2"

    printf '%s\n' "$lines" | awk -v original="$original_pids" '
        {
            line = $0
            while (match(line, /pid=[0-9]+/)) {
                present[substr(line, RSTART + 4, RLENGTH - 4)] = 1
                line = substr(line, RSTART + RLENGTH)
            }
        }
        END {
            count = split(original, pids, " ")
            for (i = 1; i <= count; i++) {
                if (pids[i] in present) print pids[i]
            }
        }
    ' || true
}

# Release only the port 53 listeners that conflict with OpenPath after
# `systemctl stop dnsmasq`. Neighbors on other addresses and systemd-resolved
# stubs are left untouched. Always returns 0.
release_openpath_port_53() {
    local conflicting=""
    local attempts=0

    conflicting=$(_port_53_release_lines || true)
    while [ -n "$conflicting" ] && [ "$attempts" -lt 5 ]; do
        sleep 1
        attempts=$((attempts + 1))
        conflicting=$(_port_53_release_lines || true)
    done
    [ -n "$conflicting" ] || return 0

    local line=""
    local pid=""
    local address=""
    local pid_list=""
    local seen_pid=0
    local existing_pid=""

    while IFS= read -r line; do
        [ -n "$line" ] || continue
        address=$(printf '%s\n' "$line" | awk '{print $5}' || true)
        while IFS= read -r pid; do
            [ -n "$pid" ] || continue
            printf 'Releasing port 53: stopping pid %s on %s\n' "$pid" "$address"
            seen_pid=0
            for existing_pid in $pid_list; do
                if [ "$existing_pid" = "$pid" ]; then
                    seen_pid=1
                    break
                fi
            done
            if [ "$seen_pid" -eq 0 ]; then
                pid_list="${pid_list:+$pid_list }$pid"
            fi
        done < <(_port_53_line_pids "$line")
    done <<< "$conflicting"

    [ -n "$pid_list" ] || return 0

    local -a pids=()
    read -r -a pids <<< "$pid_list"
    kill -TERM "${pids[@]}" 2>/dev/null || true

    local current_lines=""
    local remaining=""
    local wait_rounds=0
    current_lines=$(_port_53_release_lines || true)
    remaining=$(_port_53_remaining_pids "$pid_list" "$current_lines" || true)
    while [ -n "$remaining" ] && [ "$wait_rounds" -lt 2 ]; do
        sleep 1
        wait_rounds=$((wait_rounds + 1))
        current_lines=$(_port_53_release_lines || true)
        remaining=$(_port_53_remaining_pids "$pid_list" "$current_lines" || true)
    done

    if [ -n "$remaining" ]; then
        local -a remaining_pids=()
        while IFS= read -r pid; do
            [ -n "$pid" ] || continue
            remaining_pids+=("$pid")
        done <<< "$remaining"
        kill -KILL "${remaining_pids[@]}" 2>/dev/null || true
    fi

    return 0
}
