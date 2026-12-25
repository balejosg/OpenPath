#!/bin/bash

################################################################################
# openpath-update-runtime.sh - Runtime reconciliation and fail-open helpers
################################################################################

# A machine left open by a remote-disable marker is only closed after this many
# token rejections, each at least the minimum interval after the previous one.
TOKEN_REJECTION_THRESHOLD=6
TOKEN_REJECTION_MIN_INTERVAL_SECONDS=240

cleanup_system() {
    log "=== Activating fail-open mode ==="

    log "Disabling firewall..."
    log "Cleaning browser policies..."
    log "Configuring dnsmasq in passthrough mode..."
    log "Restarting dnsmasq..."
    log "Clearing connections..."

    enter_fail_open_mode "$PRIMARY_DNS"

    log "=== System in fail-open mode ==="
}

force_apply_changes() {
    log "Forcing change application..."
    flush_connections
    flush_dns_cache
    force_browser_close
    log "✓ Changes applied"
}

has_config_changed() {
    if [ ! -f "$DNSMASQ_CONF_HASH" ]; then
        return 0
    fi

    local new_hash
    new_hash=$(sha256sum "$DNSMASQ_CONF" 2>/dev/null | cut -d' ' -f1)
    local old_hash
    old_hash=$(cat "$DNSMASQ_CONF_HASH" 2>/dev/null)
    [ "$new_hash" != "$old_hash" ]
}

sync_runtime_browser_integrations() {
    require_openpath_request_setup_complete "runtime browser integration" || return 1
    if declare -F clean_user_firefox_native_host_overrides >/dev/null 2>&1; then
        clean_user_firefox_native_host_overrides || true
    fi
    local third_party_tmp=""
    if declare -F sync_firefox_signed_policy >/dev/null 2>&1; then
        third_party_tmp="$(mktemp /tmp/openpath-3rdparty.XXXXXX 2>/dev/null || true)"
        if [ -n "$third_party_tmp" ] && sync_firefox_signed_policy "$third_party_tmp"; then
            export OPENPATH_FIREFOX_3RDPARTY_JSON="$third_party_tmp"
        elif [ -n "$third_party_tmp" ]; then
            rm -f "$third_party_tmp" 2>/dev/null || true
            third_party_tmp=""
        fi
    fi
    generate_chromium_policies
    sync_firefox_managed_extension_policy "/usr/share/openpath/firefox-release" || true
    unset OPENPATH_FIREFOX_3RDPARTY_JSON
    [ -n "$third_party_tmp" ] && rm -f "$third_party_tmp" 2>/dev/null || true
}

resolve_captive_portal_preflight() {
    local captive_portal_state
    captive_portal_state=$(get_captive_portal_state)

    printf 'CAPTIVE_PORTAL_STATE=%s\n' "$captive_portal_state"
    case "$captive_portal_state" in
        PORTAL)
            printf 'CAPTIVE_PORTAL_ACTION=defer_for_authentication\n'
            ;;
        NO_NETWORK)
            printf 'CAPTIVE_PORTAL_ACTION=continue_without_network_confirmation\n'
            ;;
        *)
            printf 'CAPTIVE_PORTAL_ACTION=continue\n'
            ;;
    esac
}

apply_captive_portal_preflight() {
    local captive_portal_action="${1:-continue}"

    case "$captive_portal_action" in
        defer_for_authentication)
            log "⚠ Captive portal detected - disabling firewall for authentication"
            deactivate_firewall
            return 1
            ;;
        continue_without_network_confirmation)
            log "⚠ No connectivity to validate captive portal - keeping current enforcement"
            ;;
    esac

    return 0
}

# Counts one token rejection and prints the total.
register_token_rejection() {
    local state_file="${WHITELIST_FILE}.rejections"
    local count="" last="" now
    now=$(date +%s)

    if [ -f "$state_file" ]; then
        read -r count last < "$state_file" || true
    fi
    [[ "$count" =~ ^[1-9][0-9]*$ ]] || count=0
    [[ "$last" =~ ^[1-9][0-9]*$ ]] || last=0

    if [ "$count" -eq 0 ] || [ "$last" -gt "$now" ] ||
        [ $((now - last)) -ge "$TOKEN_REJECTION_MIN_INTERVAL_SECONDS" ]; then
        count=$((count + 1))
        printf '%s %s\n' "$count" "$now" > "${state_file}.tmp" && mv "${state_file}.tmp" "$state_file"
    fi

    echo "$count"
}

# Replaces the cached list with one that allows only the control-plane hosts.
write_token_rejected_whitelist() {
    local api_url_conf="${OPENPATH_API_URL_CONF:-$ETC_CONFIG_DIR/api-url.conf}"
    local api_url="" conf url host
    local hosts=""

    for conf in "$api_url_conf" "${HEALTH_API_URL_CONF:-}"; do
        if [ -n "$conf" ] && [ -f "$conf" ]; then
            api_url=$(tr -d '\r\n' < "$conf" 2>/dev/null || true)
        fi
        [ -n "$api_url" ] && break
    done

    for url in "$WHITELIST_URL" "$api_url"; do
        host=$(get_url_host "$url")
        if validate_domain "$host"; then
            hosts+="$host"$'\n'
        fi
    done

    local temp_file="${WHITELIST_FILE}.tmp"
    {
        printf '## WHITELIST\n'
        printf '%s' "$hosts" | sort -u
    } > "$temp_file" && mv "$temp_file" "$WHITELIST_FILE"
}

# Returns 0 when a rejected token is being handled here, so the cycle goes on
# with the cached list instead of the download-failure plan. That only happens
# while the cached list is the remote-disable marker: a filtering list is
# treated like any other failed download.
handle_rejected_machine_token() {
    local download_succeeded="${1:-false}"

    if [ "$download_succeeded" = true ]; then
        [ -z "${WHITELIST_FILE:-}" ] || rm -f "${WHITELIST_FILE}.rejections"
        return 1
    fi

    [ "${WHITELIST_TOKEN_REJECTED:-false}" = true ] || return 1

    local rejections
    rejections=$(register_token_rejection)
    check_emergency_disable || return 1

    if [ "$rejections" -lt "$TOKEN_REJECTION_THRESHOLD" ]; then
        log "Machine token rejected ($rejections/$TOKEN_REJECTION_THRESHOLD) - keeping the remote-disabled state"
        return 0
    fi

    if write_token_rejected_whitelist; then
        rm -f "${WHITELIST_FILE}.etag"
        log_warn "Machine token still rejected - leaving the remote-disabled state and filtering with control-plane domains only"
    else
        log_warn "Machine token still rejected but the cached whitelist could not be replaced"
    fi

    return 0
}

resolve_whitelist_download_plan() {
    local download_succeeded="${1:-false}"
    local max_age_hours="${WHITELIST_MAX_AGE_HOURS:-24}"

    if [ "$download_succeeded" = true ]; then
        printf 'WHITELIST_DOWNLOAD_PLAN=continue\n'
        return 0
    fi

    if [ ! -f "$WHITELIST_FILE" ]; then
        printf 'WHITELIST_DOWNLOAD_PLAN=fail_open\n'
        return 0
    fi

    # An ordinary failure never restricts a remote-disabled PC, however old the
    # cache is; only a confirmed token rejection closes it (ADR 0011).
    if check_emergency_disable; then
        printf 'WHITELIST_DOWNLOAD_PLAN=keep_disabled\n'
        return 0
    fi

    if [ "$max_age_hours" -le 0 ] 2>/dev/null; then
        printf 'WHITELIST_DOWNLOAD_PLAN=reuse_cached\n'
        return 0
    fi

    local file_age_seconds
    file_age_seconds=$(( $(date +%s) - $(stat -c %Y "$WHITELIST_FILE" 2>/dev/null || echo 0) ))
    local max_age_seconds=$(( max_age_hours * 3600 ))

    if [ "$file_age_seconds" -ge "$max_age_seconds" ]; then
        printf 'WHITELIST_DOWNLOAD_PLAN=fail_safe\n'
        printf 'WHITELIST_AGE_HOURS=%s\n' "$(( file_age_seconds / 3600 ))"
        printf 'WHITELIST_CONTROL_HOST=%s\n' "$(get_url_host "$WHITELIST_URL")"
        return 0
    fi

    printf 'WHITELIST_DOWNLOAD_PLAN=reuse_cached\n'
    printf 'WHITELIST_REMAINING_HOURS=%s\n' "$(( (max_age_seconds - file_age_seconds) / 3600 ))"
}

apply_whitelist_download_plan() {
    local whitelist_download_plan="${1:-continue}"
    local whitelist_age_hours="${2:-0}"
    local whitelist_remaining_hours="${3:-0}"
    local whitelist_control_host="${4:-}"

    case "$whitelist_download_plan" in
        continue)
            return 0
            ;;
        fail_open)
            log "⚠ Download failed - using existing whitelist"
            log "⚠ No whitelist available - fail-open mode"
            cleanup_system
            return 1
            ;;
        keep_disabled)
            log "⚠ Download failed - keeping the remote-disabled state"
            return 0
            ;;
        reuse_cached)
            log "⚠ Download failed - using existing whitelist"
            log "Whitelist age OK (expires in ~${whitelist_remaining_hours}h)"
            return 0
            ;;
        fail_safe)
            log "⚠ Download failed - using existing whitelist"
            log_warn "⚠ Whitelist expired: ${whitelist_age_hours}h old (max: ${WHITELIST_MAX_AGE_HOURS:-24}h)"
            log_warn "Entering fail-safe mode — blocking all DNS until fresh whitelist"

            local fail_safe_upstream_dns
            fail_safe_upstream_dns=$(select_usable_upstream_dns "${PRIMARY_DNS:-}")

            cat > "$DNSMASQ_CONF" << EOF
# FAIL-SAFE MODE — whitelist expired (${whitelist_age_hours}h old, max ${WHITELIST_MAX_AGE_HOURS:-24}h)
# Blocks all domains by default with local sinkhole addresses.
no-resolv
resolv-file=/run/dnsmasq/resolv.conf
listen-address=127.0.0.1
bind-interfaces
server=$fail_safe_upstream_dns
EOF

            write_dnsmasq_default_sinkhole_rules "$DNSMASQ_CONF" || return 1

            append_fail_safe_allow_domain "$whitelist_control_host"

            rm -f "$DNSMASQ_CONF_HASH" 2>/dev/null || true
            systemctl restart dnsmasq 2>/dev/null || true
            log "=== System in fail-safe mode (whitelist expired) ==="
            return 1
            ;;
    esac

    log_warn "Unknown whitelist download plan: $whitelist_download_plan"
    return 1
}
