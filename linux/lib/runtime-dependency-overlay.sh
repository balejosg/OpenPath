#!/bin/bash

get_runtime_dependency_overlay_file() {
    printf '%s\n' "${RUNTIME_DEPENDENCY_OVERLAY_FILE:-${VAR_STATE_DIR:-/var/lib/openpath}/runtime-dependency-overlay.json}"
}

get_runtime_dependency_overlay_ttl_days() {
    printf '%s\n' "${OPENPATH_RUNTIME_DEPENDENCY_OVERLAY_TTL_DAYS:-7}"
}

get_runtime_dependency_overlay_capacity() {
    printf '%s\n' "${OPENPATH_RUNTIME_DEPENDENCY_OVERLAY_CAPACITY:-300}"
}

get_runtime_dependency_protected_hosts_arg() {
    if declare -F get_openpath_protected_domains >/dev/null 2>&1; then
        get_openpath_protected_domains | tr '\n' ' '
    fi
}

# The overlay transitions are implemented by the unified Rust openpath-native-host
# binary (runtime-dependency-overlay subcommand); python3 is no longer required.
get_runtime_dependency_overlay_helper() {
    local helper
    local source_dir
    source_dir="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
    for helper in \
        "${OPENPATH_NATIVE_HOST_BIN:-}" \
        "${INSTALL_DIR:-/usr/local/lib/openpath}/openpath-native-host" \
        "$source_dir/../build-rust/openpath-native-host" \
        "$source_dir/../../rust/target/release/openpath-native-host" \
        "$source_dir/../../rust/target/debug/openpath-native-host"; do
        [ -n "$helper" ] || continue
        if [ -x "$helper" ]; then
            printf '%s\n' "$helper"
            return 0
        fi
    done
    return 1
}

update_runtime_dependency_overlay_from_requests() {
    local request_file="$1"
    local overlay_file
    local helper
    overlay_file="$(get_runtime_dependency_overlay_file)"
    helper="$(get_runtime_dependency_overlay_helper)" || {
        echo "runtime-dependency overlay helper not found" >&2
        return 1
    }
    mkdir -p "$(dirname "$overlay_file")"

    "$helper" runtime-dependency-overlay update \
        --overlay "$overlay_file" \
        --requests "$request_file" \
        --ttl-days "$(get_runtime_dependency_overlay_ttl_days)" \
        --capacity "$(get_runtime_dependency_overlay_capacity)" \
        --whitelist "${WHITELIST_DOMAINS[*]}" \
        --explicit-whitelist "${EXPLICIT_WHITELIST_DOMAINS[*]}" \
        --protected-hosts "$(get_runtime_dependency_protected_hosts_arg)" \
        --blocked-subdomains "${BLOCKED_SUBDOMAINS[*]}"
}

get_runtime_dependency_domains() {
    local prune=false
    [ "${1:-}" = "--prune" ] && prune=true
    local overlay_file
    local helper
    overlay_file="$(get_runtime_dependency_overlay_file)"
    helper="$(get_runtime_dependency_overlay_helper)" || {
        echo "runtime-dependency overlay helper not found" >&2
        return 1
    }

    "$helper" runtime-dependency-overlay domains \
        --overlay "$overlay_file" \
        --prune "$prune" \
        --whitelist "${WHITELIST_DOMAINS[*]}" \
        --explicit-whitelist "${EXPLICIT_WHITELIST_DOMAINS[*]}" \
        --protected-hosts "$(get_runtime_dependency_protected_hosts_arg)" \
        --blocked-subdomains "${BLOCKED_SUBDOMAINS[*]}"
}

mark_runtime_dependency_overlay_applied() {
    local overlay_file
    local helper
    overlay_file="$(get_runtime_dependency_overlay_file)"
    if [ ! -f "$overlay_file" ]; then
        return 0
    fi
    helper="$(get_runtime_dependency_overlay_helper)" || return 0
    "$helper" runtime-dependency-overlay mark-applied --overlay "$overlay_file" >/dev/null 2>&1 || true
}
