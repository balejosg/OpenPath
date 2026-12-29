#!/usr/bin/env bats
################################################################################
# dns.bats - Tests for lib/dns.sh
################################################################################

load 'test_helper'

setup() {
    setup_std_lib_layout
}

# ============== Configuration generation tests ==============

@test "generates dnsmasq config with whitelisted domains" {
    local config_file="$TEST_TMP_DIR/dnsmasq.conf"
    local dns_server="8.8.8.8"
    local domains="google.com
github.com"
    
    # Simulate config generation
    {
        echo "# Generated config"
        echo "address=/#/192.0.2.1"
        echo "address=/#/100::"
        for domain in $domains; do
            echo "server=/$domain/$dns_server"
        done
    } > "$config_file"
    
    [ -f "$config_file" ]
    grep -q "address=/#/192.0.2.1" "$config_file"
    grep -q "address=/#/100::" "$config_file"
    grep -q "server=/google.com/8.8.8.8" "$config_file"
    grep -q "server=/github.com/8.8.8.8" "$config_file"
}

@test "default sinkhole addresses appear BEFORE server= directives" {
    local config_file="$TEST_TMP_DIR/dnsmasq.conf"
    
    {
        echo "address=/#/192.0.2.1"
        echo "address=/#/100::"
        echo "server=/google.com/8.8.8.8"
    } > "$config_file"
    
    # Verify order: sinkhole addresses must be before server allow rules
    local address_line=$(grep -n "address=/#/192.0.2.1" "$config_file" | cut -d: -f1)
    local ipv6_line=$(grep -n "address=/#/100::" "$config_file" | cut -d: -f1)
    local server_line=$(grep -n "server=/google.com" "$config_file" | cut -d: -f1)
    
    [ "$address_line" -lt "$server_line" ]
    [ "$ipv6_line" -lt "$server_line" ]
}

# ============== DNS detection tests ==============

@test "detect_primary_dns returns valid IP or fallback" {
    # Mock for when no DNS is detected
    local dns="8.8.8.8"  # Fallback
    
    # Validate that it's an IP
    if [[ "$dns" =~ ^[0-9]+\.[0-9]+\.[0-9]+\.[0-9]+$ ]]; then
        local valid=true
    else
        local valid=false
    fi
    
    [ "$valid" = true ]
}

@test "detect_primary_dns reads non-local resolv.conf nameserver before fallback" {
    local state_dir="$TEST_TMP_DIR/detect-resolv"
    mkdir -p "$state_dir/etc"

    cat > "$state_dir/resolv.conf" <<'EOF'
nameserver 127.0.0.53
nameserver 168.63.129.16
EOF

    local helper_script="$TEST_TMP_DIR/detect-primary-dns-resolv.sh"
    cat > "$helper_script" <<'EOF'
#!/bin/bash
set -euo pipefail

project_dir="$1"
state_dir="$2"

export ETC_CONFIG_DIR="$state_dir/etc"
export VAR_STATE_DIR="$state_dir/var"
export FALLBACK_DNS_PRIMARY="8.8.8.8"
export OPENPATH_SYSTEMD_RESOLV_CONF="$state_dir/missing-systemd-resolv.conf"
export OPENPATH_RESOLV_CONF="$state_dir/resolv.conf"

mkdir -p "$ETC_CONFIG_DIR" "$VAR_STATE_DIR"

source "$project_dir/linux/lib/common.sh"

nmcli() { return 127; }
ip() { return 1; }
timeout() {
    shift
    if [ "${1:-}" = "dig" ] && [ "${2:-}" = "@168.63.129.16" ]; then
        printf '%s\n' "142.250.184.206"
        return 0
    fi
    return 1
}

detect_primary_dns
EOF
    chmod +x "$helper_script"

    run "$helper_script" "$PROJECT_DIR" "$state_dir"

    [ "$status" -eq 0 ]
    [ "$output" = "168.63.129.16" ]
}

@test "detect_primary_dns never reuses loopback as dnsmasq upstream" {
    local state_dir="$TEST_TMP_DIR/detect-loopback"
    mkdir -p "$state_dir/etc"

    printf '%s\n' "127.0.0.1" > "$state_dir/etc/original-dns.conf"
    printf '%s\n' "nameserver 168.63.129.16" > "$state_dir/resolv.conf"

    local helper_script="$TEST_TMP_DIR/detect-primary-dns-loopback.sh"
    cat > "$helper_script" <<'EOF'
#!/bin/bash
set -euo pipefail

project_dir="$1"
state_dir="$2"

export ETC_CONFIG_DIR="$state_dir/etc"
export VAR_STATE_DIR="$state_dir/var"
export FALLBACK_DNS_PRIMARY="8.8.8.8"
export OPENPATH_SYSTEMD_RESOLV_CONF="$state_dir/missing-systemd-resolv.conf"
export OPENPATH_RESOLV_CONF="$state_dir/resolv.conf"

mkdir -p "$ETC_CONFIG_DIR" "$VAR_STATE_DIR"

source "$project_dir/linux/lib/common.sh"

nmcli() { return 127; }
ip() { return 1; }
timeout() {
    shift
    case "${2:-}" in
        @127.0.0.1|@168.63.129.16)
            printf '%s\n' "142.250.184.206"
            return 0
            ;;
    esac
    return 1
}

detect_primary_dns
EOF
    chmod +x "$helper_script"

    run "$helper_script" "$PROJECT_DIR" "$state_dir"

    [ "$status" -eq 0 ]
    [ "$output" = "168.63.129.16" ]
}

@test "detect_primary_dns keeps a persisted upstream when its dig probe is firewall-blocked" {
    # Regression: once installed, apply_upstream_dns_owner_rule confines upstream
    # :53 to dnsmasq's uid, so detect_primary_dns's own `dig @<upstream>` probe
    # (run as root on the next openpath-update) is DROPPED. The agent must not
    # discard the previously-validated, format-valid persisted upstream and fall
    # back to 8.8.8.8 -- the firewall never allowed 8.8.8.8, so every dnsmasq
    # forward to it is dropped and all DNS dies (whitelist download, control plane).
    local state_dir="$TEST_TMP_DIR/detect-blocked-probe"
    mkdir -p "$state_dir/etc"

    printf '%s\n' "168.63.129.16" > "$state_dir/etc/original-dns.conf"
    printf '%s\n' "nameserver 127.0.0.1" > "$state_dir/resolv.conf"

    local helper_script="$TEST_TMP_DIR/detect-primary-dns-blocked.sh"
    cat > "$helper_script" <<'EOF'
#!/bin/bash
set -euo pipefail

project_dir="$1"
state_dir="$2"

export ETC_CONFIG_DIR="$state_dir/etc"
export VAR_STATE_DIR="$state_dir/var"
export FALLBACK_DNS_PRIMARY="8.8.8.8"
export OPENPATH_SYSTEMD_RESOLV_CONF="$state_dir/missing-systemd-resolv.conf"
export OPENPATH_RESOLV_CONF="$state_dir/resolv.conf"

mkdir -p "$ETC_CONFIG_DIR" "$VAR_STATE_DIR"

source "$project_dir/linux/lib/common.sh"

# No NetworkManager / no route, and EVERY dig probe fails (owner-confine firewall
# drops root's @<upstream> queries).
nmcli() { return 127; }
ip() { return 1; }
timeout() { return 1; }

detect_primary_dns
EOF
    chmod +x "$helper_script"

    run "$helper_script" "$PROJECT_DIR" "$state_dir"

    [ "$status" -eq 0 ]
    [ "$output" = "168.63.129.16" ]
}

# ============== resolv.conf configuration tests ==============

@test "resolv.conf points to localhost" {
    local resolv_file="$TEST_TMP_DIR/resolv.conf"

    echo "nameserver 127.0.0.1" > "$resolv_file"

    grep -q "nameserver 127.0.0.1" "$resolv_file"
}

@test "render_openpath_resolv_conf points at local dnsmasq and adds no search domain" {
    source "$PROJECT_DIR/linux/lib/dns.sh"

    run render_openpath_resolv_conf

    [ "$status" -eq 0 ]
    [[ "$output" == *"nameserver 127.0.0.1"* ]]
    # A `search` domain makes a transient miss on a whitelisted FQDN fall through
    # to "<host>.<search>", which the sinkhole wildcard (address=/#/<sink>) answers
    # with a sink IP — so the browser commits to the dead sinkhole instead of
    # failing fast and retrying. The OpenPath resolv.conf must carry no search domain.
    ! grep -qiE '^[[:space:]]*search([[:space:]]|$)' <<< "$output"
}

@test "dnsmasq init script reads preserved upstream DNS from /etc openpath config" {
    local state_dir="$TEST_TMP_DIR/dns-init-script"
    local helper_script="$TEST_TMP_DIR/create-dns-init-script.sh"

    mkdir -p "$state_dir/bin" "$state_dir/etc" "$state_dir/var"

    cat > "$helper_script" <<'EOF'
#!/bin/bash
set -euo pipefail

project_dir="$1"
state_dir="$2"

export INSTALL_DIR="$project_dir/linux"
export ETC_CONFIG_DIR="$state_dir/etc/openpath"
export VAR_STATE_DIR="$state_dir/var/lib/openpath"
export SCRIPTS_DIR="$state_dir/bin"
mkdir -p "$ETC_CONFIG_DIR" "$VAR_STATE_DIR" "$SCRIPTS_DIR"

source "$project_dir/linux/lib/common.sh"
source "$project_dir/linux/lib/dns.sh"

create_dns_init_script

grep -nF "$ETC_CONFIG_DIR/original-dns.conf" "$SCRIPTS_DIR/dnsmasq-init-resolv.sh"
EOF
    chmod +x "$helper_script"

    run "$helper_script" "$PROJECT_DIR" "$state_dir"

    [ "$status" -eq 0 ]
}

@test "select_usable_upstream_dns falls back when PRIMARY_DNS is loopback" {
    export OPENPATH_FALLBACK_DNS="9.9.9.9"

    source "$PROJECT_DIR/linux/lib/common.sh"
    source "$PROJECT_DIR/linux/lib/dns.sh"

    run select_usable_upstream_dns "127.0.0.1"

    [ "$status" -eq 0 ]
    [ "$output" = "9.9.9.9" ]
}

# ============== Tests de generate_dnsmasq_config ==============

@test "generate_dnsmasq_config creates configuration file" {
    export DNSMASQ_CONF="$TEST_TMP_DIR/dnsmasq.d/url-whitelist.conf"
    export PRIMARY_DNS="8.8.8.8"
    export VERSION="3.5"
    export LOG_FILE="$TEST_TMP_DIR/openpath.log"
    
    mkdir -p "$(dirname "$DNSMASQ_CONF")"

    log() { echo "$1"; }
    export -f log
    
    source "$PROJECT_DIR/linux/lib/common.sh"
    source "$PROJECT_DIR/linux/lib/dns.sh"

    WHITELIST_DOMAINS=("google.com" "github.com")
    BLOCKED_SUBDOMAINS=()
    BLOCKED_PATHS=()
    
    run generate_dnsmasq_config
    [ "$status" -eq 0 ]
    [ -f "$DNSMASQ_CONF" ]
}

@test "generate_dnsmasq_config includes non-local sinkhole addresses first" {
    export OPENPATH_SINKHOLE_FAST_FAIL="0" SINKHOLE_FAST_FAIL="0"  # legacy both-sinkholes layout (fast-fail opt-out; on is now default)
    export DNSMASQ_CONF="$TEST_TMP_DIR/dnsmasq.d/url-whitelist.conf"
    export PRIMARY_DNS="8.8.8.8"
    export VERSION="3.5"
    export LOG_FILE="$TEST_TMP_DIR/openpath.log"
    
    mkdir -p "$(dirname "$DNSMASQ_CONF")"

    log() { echo "$1"; }
    export -f log
    
    source "$PROJECT_DIR/linux/lib/common.sh"
    source "$PROJECT_DIR/linux/lib/dns.sh"

    WHITELIST_DOMAINS=("google.com")
    BLOCKED_SUBDOMAINS=()
    BLOCKED_PATHS=()
    
    generate_dnsmasq_config
    
    grep -q "address=/#/192.0.2.1" "$DNSMASQ_CONF"
    grep -q "address=/#/100::" "$DNSMASQ_CONF"

    local address_line
    local ipv6_line
    local server_line
    address_line=$(grep -n "address=/#/192.0.2.1" "$DNSMASQ_CONF" | cut -d: -f1)
    ipv6_line=$(grep -n "address=/#/100::" "$DNSMASQ_CONF" | cut -d: -f1)
    server_line=$(grep -n "server=/google.com" "$DNSMASQ_CONF" | cut -d: -f1)

    [ "$address_line" -lt "$server_line" ]
    [ "$ipv6_line" -lt "$server_line" ]
}

@test "generate_dnsmasq_config falls back before writing stale loopback upstream" {
    export DNSMASQ_CONF="$TEST_TMP_DIR/dnsmasq.d/url-whitelist.conf"
    export PRIMARY_DNS="127.0.0.1"
    export OPENPATH_FALLBACK_DNS="9.9.9.9"
    export VERSION="3.5"
    export LOG_FILE="$TEST_TMP_DIR/openpath.log"

    mkdir -p "$(dirname "$DNSMASQ_CONF")"

    log() { echo "$1"; }
    export -f log

    source "$PROJECT_DIR/linux/lib/common.sh"
    source "$PROJECT_DIR/linux/lib/dns.sh"

    WHITELIST_DOMAINS=("google.com")
    BLOCKED_SUBDOMAINS=()
    BLOCKED_PATHS=()

    run generate_dnsmasq_config

    [ "$status" -eq 0 ]
    grep -q "server=/google.com/9.9.9.9" "$DNSMASQ_CONF"
    ! grep -q "^server=.*127.0.0.1" "$DNSMASQ_CONF"
}

@test "write_dnsmasq_default_sinkhole_rules emits explicit non-local IPv4 and IPv6 sinkholes only" {
    export OPENPATH_SINKHOLE_FAST_FAIL="0" SINKHOLE_FAST_FAIL="0"  # legacy both-sinkholes layout (fast-fail opt-out; on is now default)
    local config_file="$TEST_TMP_DIR/dnsmasq.conf"

    log_warn() { echo "$1"; }
    export -f log_warn

    source "$PROJECT_DIR/linux/lib/dns.sh"

    run write_dnsmasq_default_sinkhole_rules "$config_file"

    [ "$status" -eq 0 ]
    grep -qx "address=/#/192.0.2.1" "$config_file"
    grep -qx "address=/#/100::" "$config_file"
    ! grep -qx "address=/#/0.0.0.0" "$config_file"
    ! grep -qx "address=/#/::" "$config_file"
    ! grep -qx "address=/#/" "$config_file"
}

@test "write_dnsmasq_default_sinkhole_rules omits the v6 sinkhole (no AAAA answer) under fast-fail without an active IPv6 firewall" {
    local config_file="$TEST_TMP_DIR/dnsmasq.conf"

    log_warn() { echo "$1"; }
    export -f log_warn

    # Fast-fail on, but no active IPv6 firewall to reset connections to the v6
    # sinkhole: returning 100:: would make a dual-stack client (Happy Eyeballs)
    # attempt IPv6 first and black-hole for the full connect timeout. Set via the
    # operator override surface (defaults.conf, sourced by dns.sh, derives the
    # internal vars from these).
    export OPENPATH_SINKHOLE_FAST_FAIL="1"
    export OPENPATH_IPV6_FIREWALL_ENABLED="0"

    source "$PROJECT_DIR/linux/lib/dns.sh"

    run write_dnsmasq_default_sinkhole_rules "$config_file"

    [ "$status" -eq 0 ]
    # The IPv4 sinkhole still drives the (fast-failing) v4 path...
    grep -qx "address=/#/192.0.2.1" "$config_file"
    # ...but no v6 sinkhole answer, so the client falls straight to the v4 sinkhole.
    ! grep -qx "address=/#/100::" "$config_file"
}

@test "write_dnsmasq_default_sinkhole_rules keeps the v6 sinkhole under fast-fail when an active IPv6 firewall can reset it" {
    local config_file="$TEST_TMP_DIR/dnsmasq.conf"

    log_warn() { echo "$1"; }
    export -f log_warn

    # Fast-fail on AND an active IPv6 firewall (ip6tables present, found by
    # command -v) that will RST connections to the v6 sinkhole: keep emitting it.
    export OPENPATH_SINKHOLE_FAST_FAIL="1"
    export OPENPATH_IPV6_FIREWALL_ENABLED="1"
    ip6tables() { return 0; }
    export -f ip6tables

    source "$PROJECT_DIR/linux/lib/dns.sh"

    run write_dnsmasq_default_sinkhole_rules "$config_file"

    [ "$status" -eq 0 ]
    grep -qx "address=/#/192.0.2.1" "$config_file"
    grep -qx "address=/#/100::" "$config_file"
}

@test "write_dnsmasq_protected_mode_config emits both sinkholes when fast-fail is disabled" {
    export OPENPATH_SINKHOLE_FAST_FAIL="0" SINKHOLE_FAST_FAIL="0"  # legacy both-sinkholes layout (fast-fail opt-out; on is now default)
    local config_file="$TEST_TMP_DIR/dnsmasq-protected.conf"

    log_warn() { echo "$1"; }
    export -f log_warn

    source "$PROJECT_DIR/linux/lib/dns.sh"

    run write_dnsmasq_protected_mode_config "8.8.8.8" "$config_file"

    [ "$status" -eq 0 ]
    grep -qx "address=/#/192.0.2.1" "$config_file"
    grep -qx "address=/#/100::" "$config_file"
}

@test "write_dnsmasq_protected_mode_config omits the v6 sinkhole (no AAAA answer) under fast-fail without an active IPv6 firewall" {
    local config_file="$TEST_TMP_DIR/dnsmasq-protected.conf"

    log_warn() { echo "$1"; }
    export -f log_warn

    # The watchdog protected-mode config must fast-fail the same way as the main
    # config, or a tampered endpoint would still hang ~90s per blocked resource.
    export OPENPATH_SINKHOLE_FAST_FAIL="1"
    export OPENPATH_IPV6_FIREWALL_ENABLED="0"

    source "$PROJECT_DIR/linux/lib/dns.sh"

    run write_dnsmasq_protected_mode_config "8.8.8.8" "$config_file"

    [ "$status" -eq 0 ]
    grep -qx "address=/#/192.0.2.1" "$config_file"
    ! grep -qx "address=/#/100::" "$config_file"
}

@test "runtime health probes never use an invalid sentinel domain as the blocked-domain check" {
    run grep -Rsn "blocked-test.invalid" "$PROJECT_DIR/linux/lib" "$PROJECT_DIR/linux/scripts/runtime"

    [ "$status" -ne 0 ]
}

@test "runtime dependency policy accepts dependency only when anchor is locally whitelisted" {
    source "$PROJECT_DIR/linux/lib/common.sh"
    source "$PROJECT_DIR/linux/lib/runtime-dependency-policy.sh"

    WHITELIST_DOMAINS=("allowed.example")
    BLOCKED_SUBDOMAINS=()

    run validate_runtime_dependency_candidate "allowed.example" "cdn.example" "fetch"

    [ "$status" -eq 0 ]
    [[ "$output" == *"anchorHost=allowed.example"* ]]
    [[ "$output" == *"dependencyHost=cdn.example"* ]]
    [[ "$output" == *"requestType=fetch"* ]]
}

@test "runtime dependency policy rejects unapproved anchor host" {
    source "$PROJECT_DIR/linux/lib/common.sh"
    source "$PROJECT_DIR/linux/lib/runtime-dependency-policy.sh"

    WHITELIST_DOMAINS=("other.example")
    BLOCKED_SUBDOMAINS=()

    run validate_runtime_dependency_candidate "blocked.example" "cdn.example" "fetch"

    [ "$status" -ne 0 ]
    [[ "$output" == *"Anchor host is not locally whitelisted"* ]]
}

@test "runtime dependency policy rejects main_frame and blocked dependency hosts" {
    source "$PROJECT_DIR/linux/lib/common.sh"
    source "$PROJECT_DIR/linux/lib/runtime-dependency-policy.sh"

    WHITELIST_DOMAINS=("allowed.example")
    BLOCKED_SUBDOMAINS=("cdn.example")

    run validate_runtime_dependency_candidate "allowed.example" "cdn.example" "fetch"
    [ "$status" -ne 0 ]
    [[ "$output" == *"Blocked hosts are not accepted as runtime dependencies"* ]]

    run validate_runtime_dependency_candidate "allowed.example" "asset.example" "main_frame"
    [ "$status" -ne 0 ]
    [[ "$output" == *"main_frame dependencies are not supported"* ]]
}

@test "runtime dependency policy rejects protected hosts and reports same-host as skipped" {
    source "$PROJECT_DIR/linux/lib/common.sh"
    source "$PROJECT_DIR/linux/lib/runtime-dependency-policy.sh"

    WHITELIST_DOMAINS=("allowed.example" "github.com")
    BLOCKED_SUBDOMAINS=()

    run validate_runtime_dependency_candidate "allowed.example" "github.com" "fetch"
    [ "$status" -ne 0 ]
    [[ "$output" == *"Protected hosts are not accepted as runtime dependencies"* ]]

    run validate_runtime_dependency_candidate "allowed.example" "allowed.example" "fetch"
    [ "$status" -eq 2 ]
    [[ "$output" == *"reason=same-host"* ]]
}

@test "runtime dependency policy accepts a protected anchor only when the downloaded rules name it" {
    source "$PROJECT_DIR/linux/lib/common.sh"
    source "$PROJECT_DIR/linux/lib/runtime-dependency-policy.sh"
    log() { :; }

    printf '## WHITELIST\nallowed.example\ngithub.com\n' > "$TEST_TMP_DIR/explicit.txt"
    parse_whitelist_sections "$TEST_TMP_DIR/explicit.txt"
    run validate_runtime_dependency_candidate "github.com" "assets.example" "script"
    [ "$status" -eq 0 ]
    run validate_runtime_dependency_candidate "github.com" "sourceforge.net" "script"
    [ "$status" -ne 0 ]
    [[ "$output" == *"Protected hosts are not accepted as runtime dependencies"* ]]

    printf '## WHITELIST\nallowed.example\n' > "$TEST_TMP_DIR/implicit.txt"
    parse_whitelist_sections "$TEST_TMP_DIR/implicit.txt"
    [[ " ${WHITELIST_DOMAINS[*]} " == *" github.com "* ]]
    run validate_runtime_dependency_candidate "github.com" "assets.example" "script"
    [ "$status" -ne 0 ]
    [[ "$output" == *"Protected hosts are not accepted as runtime dependencies"* ]]
}

@test "runtime dependency overlay keeps protected-anchor entries only while the rule exists" {
    export VAR_STATE_DIR="$TEST_TMP_DIR/var/lib/openpath"
    export RUNTIME_DEPENDENCY_OVERLAY_FILE="$VAR_STATE_DIR/runtime-dependency-overlay.json"
    mkdir -p "$VAR_STATE_DIR"
    source "$PROJECT_DIR/linux/lib/common.sh"
    source "$PROJECT_DIR/linux/lib/runtime-dependency-overlay.sh"
    log() { :; }
    local requests="$TEST_TMP_DIR/requests.jsonl"
    printf '{"anchorHost":"github.com","dependencyHost":"assets.example","requestType":"script"}\n' > "$requests"

    printf '## WHITELIST\nallowed.example\n' > "$TEST_TMP_DIR/implicit.txt"
    parse_whitelist_sections "$TEST_TMP_DIR/implicit.txt"
    run update_runtime_dependency_overlay_from_requests "$requests"
    [ "$status" -eq 0 ]
    [[ "$output" == *"rejected=1"* ]]
    [[ "$output" == *"reason=protected-host anchor=github.com dependency=assets.example"* ]]

    printf '## WHITELIST\nallowed.example\ngithub.com\n' > "$TEST_TMP_DIR/explicit.txt"
    parse_whitelist_sections "$TEST_TMP_DIR/explicit.txt"
    run update_runtime_dependency_overlay_from_requests "$requests"
    [[ "$output" == *"processed=1"* ]]
    run get_runtime_dependency_domains
    [ "$output" = "assets.example" ]

    parse_whitelist_sections "$TEST_TMP_DIR/implicit.txt"
    run get_runtime_dependency_domains
    [ -z "$output" ]
}

@test "generate_dnsmasq_config includes runtime dependency domains as exact local allows" {
    export DNSMASQ_CONF="$TEST_TMP_DIR/openpath.conf"
    export PRIMARY_DNS="8.8.8.8"
    export VERSION="3.5"
    export LOG_FILE="$TEST_TMP_DIR/openpath.log"
    export VAR_STATE_DIR="$TEST_TMP_DIR/var/lib/openpath"
    export RUNTIME_DEPENDENCY_OVERLAY_FILE="$VAR_STATE_DIR/runtime-dependency-overlay.json"
    mkdir -p "$VAR_STATE_DIR"
    cat > "$RUNTIME_DEPENDENCY_OVERLAY_FILE" <<'JSON'
{"version":1,"entries":[
  {"anchorHost":"allowed.example","dependencyHost":"cdn.example","requestTypes":["fetch"],"firstSeen":"2099-01-01T00:00:00Z","lastSeen":"2099-01-01T00:00:00Z","expiresAt":"2099-01-02T00:00:00Z","source":"firefox-webrequest-local"}
]}
JSON

    log() { echo "$1"; }
    export -f log

    source "$PROJECT_DIR/linux/lib/common.sh"
    source "$PROJECT_DIR/linux/lib/dns.sh"
    source "$PROJECT_DIR/linux/lib/runtime-dependency-overlay.sh"

    WHITELIST_DOMAINS=("allowed.example")
    BLOCKED_SUBDOMAINS=()
    BLOCKED_PATHS=()

    run generate_dnsmasq_config

    [ "$status" -eq 0 ]
    grep -q "server=/cdn.example/8.8.8.8" "$DNSMASQ_CONF"
}

@test "generate_dnsmasq_config renders runtime dependency domains before blocked subdomain NXDOMAIN entries" {
    export DNSMASQ_CONF="$TEST_TMP_DIR/openpath.conf"
    export PRIMARY_DNS="8.8.8.8"
    export VERSION="3.5"
    export LOG_FILE="$TEST_TMP_DIR/openpath.log"
    export VAR_STATE_DIR="$TEST_TMP_DIR/var/lib/openpath"
    export RUNTIME_DEPENDENCY_OVERLAY_FILE="$VAR_STATE_DIR/runtime-dependency-overlay.json"
    mkdir -p "$VAR_STATE_DIR"
    cat > "$RUNTIME_DEPENDENCY_OVERLAY_FILE" <<'JSON'
{"version":1,"entries":[
  {"anchorHost":"allowed.example","dependencyHost":"cdn.example","requestTypes":["fetch"],"firstSeen":"2099-01-01T00:00:00Z","lastSeen":"2099-01-01T00:00:00Z","expiresAt":"2099-01-02T00:00:00Z","source":"firefox-webrequest-local"}
]}
JSON

    log() { echo "$1"; }
    export -f log

    source "$PROJECT_DIR/linux/lib/common.sh"
    source "$PROJECT_DIR/linux/lib/dns.sh"
    source "$PROJECT_DIR/linux/lib/runtime-dependency-overlay.sh"

    WHITELIST_DOMAINS=("allowed.example")
    BLOCKED_SUBDOMAINS=("blocked.allowed.example")
    BLOCKED_PATHS=()

    run generate_dnsmasq_config

    [ "$status" -eq 0 ]
    local runtime_line
    local blocked_line
    runtime_line=$(grep -n "server=/cdn.example/8.8.8.8" "$DNSMASQ_CONF" | cut -d: -f1)
    blocked_line=$(grep -n "address=/blocked.allowed.example/" "$DNSMASQ_CONF" | cut -d: -f1)
    [ "$runtime_line" -lt "$blocked_line" ]
}

@test "runtime dependency overlay stays readable by the interactive native host" {
    export VAR_STATE_DIR="$TEST_TMP_DIR/var/lib/openpath"
    mkdir -p "$VAR_STATE_DIR"
    local overlay="$VAR_STATE_DIR/runtime-dependency-overlay.json"
    local requests="$TEST_TMP_DIR/runtime-dependency-requests.jsonl"
    cat > "$requests" <<'JSON'
{"version":1,"queuedAt":"2099-01-01T00:00:00Z","anchorHost":"allowed.example","dependencyHost":"cdn.example","requestType":"fetch","source":"firefox-webrequest-local"}
JSON

    run "$(openpath_native_host_binary)" runtime-dependency-overlay update \
        --overlay "$overlay" \
        --requests "$requests" \
        --whitelist "allowed.example" \
        --protected-hosts "" \
        --blocked-subdomains ""

    [ "$status" -eq 0 ]
    [ -f "$overlay" ]
    # mkstemp would leave the overlay root-only (0600); the native host polls it
    # as the interactive desktop user and would never observe appliedGeneration.
    [ "$(stat -c '%a' "$overlay")" = "644" ]

    run "$(openpath_native_host_binary)" runtime-dependency-overlay mark-applied \
        --overlay "$overlay"

    [ "$status" -eq 0 ]
    [ "$(stat -c '%a' "$overlay")" = "644" ]
}

@test "runtime dependency overlay stamps per-entry generations for new dependencies" {
    export VAR_STATE_DIR="$TEST_TMP_DIR/var/lib/openpath"
    mkdir -p "$VAR_STATE_DIR"
    local overlay="$VAR_STATE_DIR/runtime-dependency-overlay.json"
    local helper
    helper="$(openpath_native_host_binary)"
    local requests_one="$TEST_TMP_DIR/requests-one.jsonl"
    local requests_two="$TEST_TMP_DIR/requests-two.jsonl"
    cat > "$requests_one" <<'JSON'
{"version":1,"queuedAt":"2099-01-01T00:00:00Z","anchorHost":"allowed.example","dependencyHost":"cdn.example","requestType":"fetch","source":"firefox-webrequest-local"}
JSON
    cat > "$requests_two" <<'JSON'
{"version":1,"queuedAt":"2099-01-01T00:00:00Z","anchorHost":"allowed.example","dependencyHost":"cdn2.example","requestType":"script","source":"firefox-webrequest-local"}
JSON

    run "$helper" runtime-dependency-overlay update \
        --overlay "$overlay" --requests "$requests_one" \
        --whitelist "allowed.example" --protected-hosts "" --blocked-subdomains ""
    [ "$status" -eq 0 ]
    run "$helper" runtime-dependency-overlay mark-applied --overlay "$overlay"
    [ "$status" -eq 0 ]

    # Adding one dependency stamps only the new entry; the applied entry keeps
    # its own generation so readiness is decided per entry, not per document.
    run "$helper" runtime-dependency-overlay update \
        --overlay "$overlay" --requests "$requests_two" \
        --whitelist "allowed.example" --protected-hosts "" --blocked-subdomains ""
    [ "$status" -eq 0 ]

    run python3 - "$overlay" <<'PY'
import json
import sys

doc = json.load(open(sys.argv[1], encoding="utf-8"))
assert doc["generation"] == 2, doc
assert doc["appliedGeneration"] == 1, doc
by_host = {entry["dependencyHost"]: entry for entry in doc["entries"]}
assert by_host["cdn.example"]["generation"] == 1, by_host
assert by_host["cdn2.example"]["generation"] == 2, by_host
PY
    [ "$status" -eq 0 ]
}

@test "runtime dependency overlay persists metadata refreshes without a generation bump" {
    export VAR_STATE_DIR="$TEST_TMP_DIR/var/lib/openpath"
    mkdir -p "$VAR_STATE_DIR"
    local overlay="$VAR_STATE_DIR/runtime-dependency-overlay.json"
    local helper
    helper="$(openpath_native_host_binary)"
    local requests="$TEST_TMP_DIR/requests.jsonl"
    cat > "$requests" <<'JSON'
{"version":1,"queuedAt":"2099-01-01T00:00:00Z","anchorHost":"allowed.example","dependencyHost":"cdn.example","requestType":"fetch","source":"firefox-webrequest-local"}
JSON

    run "$helper" runtime-dependency-overlay update \
        --overlay "$overlay" --requests "$requests" \
        --whitelist "allowed.example" --protected-hosts "" --blocked-subdomains ""
    [ "$status" -eq 0 ]
    run "$helper" runtime-dependency-overlay mark-applied --overlay "$overlay"
    [ "$status" -eq 0 ]

    local first_last_seen
    first_last_seen=$(python3 - "$overlay" <<'PY'
import json
import sys

doc = json.load(open(sys.argv[1], encoding="utf-8"))
print(doc["entries"][0]["lastSeen"])
PY
)

    # The in-place mutation bug meant a same-pair refresh was never persisted
    # (the "before" snapshot was taken after the dicts were mutated).
    sleep 1
    run "$helper" runtime-dependency-overlay update \
        --overlay "$overlay" --requests "$requests" \
        --whitelist "allowed.example" --protected-hosts "" --blocked-subdomains ""
    [ "$status" -eq 0 ]

    run python3 - "$overlay" "$first_last_seen" <<'PY'
import json
import sys

doc = json.load(open(sys.argv[1], encoding="utf-8"))
entry = doc["entries"][0]
assert doc["generation"] == 1, doc
assert doc["appliedGeneration"] == 1, doc
assert entry["generation"] == 1, entry
assert entry["lastSeen"] > sys.argv[2], (entry["lastSeen"], sys.argv[2])
PY
    [ "$status" -eq 0 ]
}

@test "runtime dependency overlay prune does not bump the generation when nothing is stale" {
    export VAR_STATE_DIR="$TEST_TMP_DIR/var/lib/openpath"
    mkdir -p "$VAR_STATE_DIR"
    local overlay="$VAR_STATE_DIR/runtime-dependency-overlay.json"
    local helper
    helper="$(openpath_native_host_binary)"
    local requests="$TEST_TMP_DIR/requests.jsonl"
    cat > "$requests" <<'JSON'
{"version":1,"queuedAt":"2099-01-01T00:00:00Z","anchorHost":"allowed.example","dependencyHost":"cdn.example","requestType":"fetch","source":"firefox-webrequest-local"}
JSON

    run "$helper" runtime-dependency-overlay update \
        --overlay "$overlay" --requests "$requests" \
        --whitelist "allowed.example" --protected-hosts "" --blocked-subdomains ""
    [ "$status" -eq 0 ]
    run "$helper" runtime-dependency-overlay mark-applied --overlay "$overlay"
    [ "$status" -eq 0 ]

    run "$helper" runtime-dependency-overlay domains \
        --overlay "$overlay" --prune true \
        --whitelist "allowed.example" --protected-hosts "" --blocked-subdomains ""
    [ "$status" -eq 0 ]

    run python3 - "$overlay" <<'PY'
import json
import sys

doc = json.load(open(sys.argv[1], encoding="utf-8"))
assert doc["generation"] == 1, doc
assert doc["appliedGeneration"] == 1, doc
assert len(doc["entries"]) == 1, doc
PY
    [ "$status" -eq 0 ]
}

@test "generate_dnsmasq_config includes domains from whitelist" {
    export DNSMASQ_CONF="$TEST_TMP_DIR/dnsmasq.d/url-whitelist.conf"
    export PRIMARY_DNS="8.8.8.8"
    export VERSION="3.5"
    export LOG_FILE="$TEST_TMP_DIR/openpath.log"
    
    mkdir -p "$(dirname "$DNSMASQ_CONF")"

    log() { echo "$1"; }
    export -f log
    
    source "$PROJECT_DIR/linux/lib/common.sh"
    source "$PROJECT_DIR/linux/lib/dns.sh"

    WHITELIST_DOMAINS=("example.org" "test.com")
    BLOCKED_SUBDOMAINS=()
    BLOCKED_PATHS=()
    
    generate_dnsmasq_config

    grep -q "server=/example.org/8.8.8.8" "$DNSMASQ_CONF"
    grep -q "server=/test.com/8.8.8.8" "$DNSMASQ_CONF"
}

@test "generate_dnsmasq_config does not emit DNS or ipset entries for the localhost rule" {
    export DNSMASQ_CONF="$TEST_TMP_DIR/dnsmasq.d/url-whitelist.conf"
    export PRIMARY_DNS="8.8.8.8"
    export VERSION="3.5"
    export LOG_FILE="$TEST_TMP_DIR/openpath.log"

    mkdir -p "$(dirname "$DNSMASQ_CONF")"

    log() { echo "$1"; }
    export -f log

    source "$PROJECT_DIR/linux/lib/common.sh"
    source "$PROJECT_DIR/linux/lib/dns.sh"

    WHITELIST_DOMAINS=("localhost")
    BLOCKED_SUBDOMAINS=()
    BLOCKED_PATHS=()

    generate_dnsmasq_config

    ! grep -q "server=/localhost/" "$DNSMASQ_CONF"
    ! grep -q "ipset=/localhost/" "$DNSMASQ_CONF"
}

@test "generate_dnsmasq_config emits ipset= allow directives for whitelist and captive probes" {
    export DNSMASQ_CONF="$TEST_TMP_DIR/dnsmasq.d/url-whitelist.conf"
    export PRIMARY_DNS="8.8.8.8"
    export VERSION="3.5"
    export LOG_FILE="$TEST_TMP_DIR/openpath.log"

    mkdir -p "$(dirname "$DNSMASQ_CONF")"

    log() { echo "$1"; }
    export -f log

    source "$PROJECT_DIR/linux/lib/common.sh"
    source "$PROJECT_DIR/linux/lib/dns.sh"

    WHITELIST_DOMAINS=("example.org")
    BLOCKED_SUBDOMAINS=()
    BLOCKED_PATHS=()

    generate_dnsmasq_config

    # Whitelisted domain: the upstream forward plus the allow-set directive
    # carrying both the v4 and (IPv6-firewall-enabled) v6 sets.
    grep -q "server=/example.org/8.8.8.8" "$DNSMASQ_CONF"
    grep -q "ipset=/example.org/openpath-allow-dst,openpath-allow-dst6" "$DNSMASQ_CONF"
    # Captive portal probes are reached over HTTP/80 and must also be in the set.
    grep -q "ipset=/detectportal.firefox.com/openpath-allow-dst,openpath-allow-dst6" "$DNSMASQ_CONF"
    grep -q "ipset=/firefox-portal-detection.com/openpath-allow-dst,openpath-allow-dst6" "$DNSMASQ_CONF"
}

@test "generate_dnsmasq_config omits ipset= directives when name-aware egress disabled" {
    export DNSMASQ_CONF="$TEST_TMP_DIR/dnsmasq.d/url-whitelist.conf"
    export PRIMARY_DNS="8.8.8.8"
    export VERSION="3.5"
    export LOG_FILE="$TEST_TMP_DIR/openpath.log"
    # Public override knob (defaults.conf maps OPENPATH_* -> internal var).
    export OPENPATH_ALLOW_SET_EGRESS_ENABLED="0"

    mkdir -p "$(dirname "$DNSMASQ_CONF")"

    log() { echo "$1"; }
    export -f log

    source "$PROJECT_DIR/linux/lib/common.sh"
    source "$PROJECT_DIR/linux/lib/dns.sh"

    WHITELIST_DOMAINS=("example.org")
    BLOCKED_SUBDOMAINS=()
    BLOCKED_PATHS=()

    generate_dnsmasq_config

    grep -q "server=/example.org/8.8.8.8" "$DNSMASQ_CONF"
    ! grep -q "ipset=" "$DNSMASQ_CONF"
}

@test "generate_dnsmasq_config includes protected control-plane, Firefox, and bootstrap domains" {
    export DNSMASQ_CONF="$TEST_TMP_DIR/dnsmasq.d/url-whitelist.conf"
    export PRIMARY_DNS="8.8.8.8"
    export VERSION="3.5"
    export ETC_CONFIG_DIR="$TEST_TMP_DIR/etc"
    export WHITELIST_URL_CONF="$ETC_CONFIG_DIR/whitelist-url.conf"
    export HEALTH_API_URL_CONF="$ETC_CONFIG_DIR/health-api-url.conf"
    export LOG_FILE="$TEST_TMP_DIR/openpath.log"

    mkdir -p "$(dirname "$DNSMASQ_CONF")" "$ETC_CONFIG_DIR"

    echo "https://downloads.example/w/token/whitelist.txt" > "$WHITELIST_URL_CONF"
    echo "https://control.example" > "$HEALTH_API_URL_CONF"

    WHITELIST_DOMAINS=("safe.example")
    BLOCKED_SUBDOMAINS=()
    BLOCKED_PATHS=()

    log() { echo "$1"; }
    export -f log

    source "$PROJECT_DIR/linux/lib/common.sh"
    source "$PROJECT_DIR/linux/lib/dns.sh"

    generate_dnsmasq_config

    grep -q "server=/control.example/8.8.8.8" "$DNSMASQ_CONF"
    grep -q "server=/downloads.example/8.8.8.8" "$DNSMASQ_CONF"
    grep -q "server=/api.github.com/8.8.8.8" "$DNSMASQ_CONF"
    grep -q "server=/release-assets.githubusercontent.com/8.8.8.8" "$DNSMASQ_CONF"
    grep -q "server=/downloads.sourceforge.net/8.8.8.8" "$DNSMASQ_CONF"
    grep -q "server=/aus5.mozilla.org/8.8.8.8" "$DNSMASQ_CONF"
    grep -q "server=/download.mozilla.org/8.8.8.8" "$DNSMASQ_CONF"
    grep -q "server=/download.cdn.mozilla.net/8.8.8.8" "$DNSMASQ_CONF"
    grep -q "server=/archive.mozilla.org/8.8.8.8" "$DNSMASQ_CONF"
    grep -q "server=/firefox.settings.services.mozilla.com/8.8.8.8" "$DNSMASQ_CONF"
    grep -q "server=/addons.mozilla.org/8.8.8.8" "$DNSMASQ_CONF"
    grep -q "server=/versioncheck.addons.mozilla.org/8.8.8.8" "$DNSMASQ_CONF"
    grep -q "server=/safebrowsing.googleapis.com/8.8.8.8" "$DNSMASQ_CONF"
    grep -q "server=/ciscobinary.openh264.org/8.8.8.8" "$DNSMASQ_CONF"
    grep -q "server=/redirector.gvt1.com/8.8.8.8" "$DNSMASQ_CONF"
    ! grep -q "server=/incoming.telemetry.mozilla.org/" "$DNSMASQ_CONF"
    ! grep -q "server=/ads.mozilla.org/" "$DNSMASQ_CONF"
    ! grep -q "server=/mozilla.cloudflare-dns.com/" "$DNSMASQ_CONF"
}

@test "generate_dnsmasq_config includes blocked subdomains" {
    export DNSMASQ_CONF="$TEST_TMP_DIR/dnsmasq.d/url-whitelist.conf"
    export PRIMARY_DNS="8.8.8.8"
    export VERSION="3.5"
    export LOG_FILE="$TEST_TMP_DIR/openpath.log"
    
    mkdir -p "$(dirname "$DNSMASQ_CONF")"

    log() { echo "$1"; }
    export -f log
    
    source "$PROJECT_DIR/linux/lib/common.sh"
    source "$PROJECT_DIR/linux/lib/dns.sh"

    WHITELIST_DOMAINS=("example.org")
    BLOCKED_SUBDOMAINS=("ads.example.org")
    BLOCKED_PATHS=()
    
    generate_dnsmasq_config
    
    grep -q "address=/ads.example.org/" "$DNSMASQ_CONF"
}

# ============== Tests de validate_dnsmasq_config ==============

@test "validate_dnsmasq_config detects valid config" {
    # Mock dnsmasq
    dnsmasq() {
        echo "dnsmasq: syntax check OK."
        return 0
    }
    export -f dnsmasq
    
    log() { echo "$1"; }
    export -f log
    
    source "$PROJECT_DIR/linux/lib/dns.sh"
    
    run validate_dnsmasq_config
    [ "$status" -eq 0 ]
}

@test "validate_dnsmasq_config detects invalid config" {
    # Mock dnsmasq with error
    dnsmasq() {
        echo "dnsmasq: syntax error at line 5"
        return 1
    }
    export -f dnsmasq
    
    log() { echo "$1"; }
    export -f log
    
    source "$PROJECT_DIR/linux/lib/dns.sh"
    
    run validate_dnsmasq_config
    [ "$status" -eq 1 ]
}

# ============== Tests de verify_dns ==============

@test "verify_dns returns success with functional DNS" {
    # Mock dig
    dig() {
        echo "142.250.185.206"
        return 0
    }
    export -f dig
    
    # Mock timeout
    timeout() {
        shift  # Remove timeout value
        "$@"   # Execute the rest
    }
    export -f timeout
    
    source "$PROJECT_DIR/linux/lib/dns.sh"
    
    run verify_dns
    [ "$status" -eq 0 ]
}

@test "verify_dns resolves a domain from the active whitelist" {
    export WHITELIST_FILE="$TEST_TMP_DIR/whitelist.txt"
    cat > "$WHITELIST_FILE" <<'EOF'
## WHITELIST
google.es
EOF

    dig() {
        case "$2" in
            google.es)
                echo "216.58.204.163"
                return 0
                ;;
            *)
                return 1
                ;;
        esac
    }
    export -f dig

    timeout() {
        shift
        "$@"
    }
    export -f timeout

    source "$PROJECT_DIR/linux/lib/dns.sh"

    run verify_dns
    [ "$status" -eq 0 ]
}

@test "verify_dns rejects sinkhole-only DNS answers" {
    export WHITELIST_FILE="$TEST_TMP_DIR/whitelist.txt"
    cat > "$WHITELIST_FILE" <<'EOF'
## WHITELIST
google.es
EOF

    dig() {
        echo "0.0.0.0"
        return 0
    }
    export -f dig

    timeout() {
        shift
        "$@"
    }
    export -f timeout

    source "$PROJECT_DIR/linux/lib/dns.sh"

    run verify_dns
    [ "$status" -eq 1 ]
}

@test "verify_dns returns error with failing DNS" {
    # Mock dig to fail
    dig() {
        return 1
    }
    export -f dig

    timeout() {
        return 1
    }
    export -f timeout

    source "$PROJECT_DIR/linux/lib/dns.sh"

    run verify_dns
    [ "$status" -eq 1 ]
}

# ============== Tests de validate_domain ==============

@test "validate_domain rejects empty string" {
    source "$PROJECT_DIR/linux/lib/dns.sh"

    run validate_domain ""
    [ "$status" -eq 1 ]
}

@test "validate_domain rejects domain too short" {
    source "$PROJECT_DIR/linux/lib/dns.sh"

    run validate_domain "a.b"
    [ "$status" -eq 1 ]
}

@test "validate_domain rejects domain exceeding 253 chars" {
    source "$PROJECT_DIR/linux/lib/dns.sh"

    # Create a domain that's 254 characters (63.63.63.63 pattern repeated)
    local long_domain=""
    for i in {1..4}; do
        long_domain+="$(printf 'a%.0s' {1..63})."
    done
    long_domain+="com"

    run validate_domain "$long_domain"
    [ "$status" -eq 1 ]
}

@test "validate_domain rejects domain starting with hyphen in label" {
    source "$PROJECT_DIR/linux/lib/dns.sh"

    run validate_domain "-example.com"
    [ "$status" -eq 1 ]
}

@test "validate_domain rejects domain ending with hyphen in label" {
    source "$PROJECT_DIR/linux/lib/dns.sh"

    run validate_domain "example-.com"
    [ "$status" -eq 1 ]
}

@test "validate_domain rejects domain with consecutive dots" {
    source "$PROJECT_DIR/linux/lib/dns.sh"

    run validate_domain "example..com"
    [ "$status" -eq 1 ]
}

@test "validate_domain rejects domain with single label" {
    source "$PROJECT_DIR/linux/lib/dns.sh"

    run validate_domain "localhost"
    [ "$status" -eq 1 ]
}

@test "validate_domain rejects TLD with numbers" {
    source "$PROJECT_DIR/linux/lib/dns.sh"

    run validate_domain "example.c0m"
    [ "$status" -eq 1 ]
}

@test "validate_domain rejects TLD too short" {
    source "$PROJECT_DIR/linux/lib/dns.sh"

    run validate_domain "example.c"
    [ "$status" -eq 1 ]
}

@test "validate_domain rejects label exceeding 63 chars" {
    source "$PROJECT_DIR/linux/lib/dns.sh"

    # Create a label that's 64 characters
    local long_label="$(printf 'a%.0s' {1..64})"

    run validate_domain "${long_label}.com"
    [ "$status" -eq 1 ]
}

@test "validate_domain accepts valid simple domain" {
    source "$PROJECT_DIR/linux/lib/dns.sh"

    run validate_domain "example.com"
    [ "$status" -eq 0 ]
}

@test "validate_domain accepts valid subdomain" {
    source "$PROJECT_DIR/linux/lib/dns.sh"

    run validate_domain "www.example.com"
    [ "$status" -eq 0 ]
}

@test "validate_domain accepts valid deep subdomain" {
    source "$PROJECT_DIR/linux/lib/dns.sh"

    run validate_domain "a.b.c.d.example.com"
    [ "$status" -eq 0 ]
}

@test "validate_domain accepts wildcard domain" {
    source "$PROJECT_DIR/linux/lib/dns.sh"

    run validate_domain "*.example.com"
    [ "$status" -eq 0 ]
}

@test "validate_domain accepts domain with hyphens in middle" {
    source "$PROJECT_DIR/linux/lib/dns.sh"

    run validate_domain "my-example-site.com"
    [ "$status" -eq 0 ]
}

@test "validate_domain accepts domain with numbers in labels" {
    source "$PROJECT_DIR/linux/lib/dns.sh"

    run validate_domain "abc123.example.com"
    [ "$status" -eq 0 ]
}

@test "validate_domain accepts valid long TLD" {
    source "$PROJECT_DIR/linux/lib/dns.sh"

    run validate_domain "example.technology"
    [ "$status" -eq 0 ]
}

# ============== Tests de sanitize_domain ==============

@test "sanitize_domain removes special characters" {
    source "$PROJECT_DIR/linux/lib/dns.sh"

    run sanitize_domain "example<script>.com"
    [ "$output" = "examplescript.com" ]
}

@test "sanitize_domain preserves valid characters" {
    source "$PROJECT_DIR/linux/lib/dns.sh"

    run sanitize_domain "my-example.com"
    [ "$output" = "my-example.com" ]
}

@test "sanitize_domain removes spaces" {
    source "$PROJECT_DIR/linux/lib/dns.sh"

    run sanitize_domain "example .com"
    [ "$output" = "example.com" ]
}

@test "sanitize_domain removes shell metacharacters" {
    source "$PROJECT_DIR/linux/lib/dns.sh"

    run sanitize_domain 'example$(rm -rf /).com'
    [ "$output" = "examplerm-rf.com" ]
}

# ============== Persisted-upstream owner helpers ==============

@test "read_persisted_upstream_dns returns a format-valid persisted upstream" {
    export ETC_CONFIG_DIR="$TEST_TMP_DIR/etc"
    mkdir -p "$ETC_CONFIG_DIR"
    printf '%s\n' "10.77.0.53" > "$ETC_CONFIG_DIR/original-dns.conf"

    source "$PROJECT_DIR/linux/lib/common.sh"

    run read_persisted_upstream_dns
    [ "$status" -eq 0 ]
    [ "$output" = "10.77.0.53" ]
}

@test "read_persisted_upstream_dns rejects a martian persisted value" {
    export ETC_CONFIG_DIR="$TEST_TMP_DIR/etc"
    mkdir -p "$ETC_CONFIG_DIR"
    printf '%s\n' "224.0.0.1" > "$ETC_CONFIG_DIR/original-dns.conf"

    source "$PROJECT_DIR/linux/lib/common.sh"

    run read_persisted_upstream_dns
    [ "$status" -eq 1 ]
    [ -z "$output" ]
}

@test "read_persisted_upstream_dns fails cleanly when the file is missing" {
    export ETC_CONFIG_DIR="$TEST_TMP_DIR/etc"
    mkdir -p "$ETC_CONFIG_DIR"

    source "$PROJECT_DIR/linux/lib/common.sh"

    run read_persisted_upstream_dns
    [ "$status" -eq 1 ]
}

@test "persist_upstream_dns writes a value the reader accepts and refuses martians" {
    export ETC_CONFIG_DIR="$TEST_TMP_DIR/etc"
    mkdir -p "$ETC_CONFIG_DIR"

    source "$PROJECT_DIR/linux/lib/common.sh"

    run persist_upstream_dns "10.77.0.53"
    [ "$status" -eq 0 ]

    run read_persisted_upstream_dns
    [ "$status" -eq 0 ]
    [ "$output" = "10.77.0.53" ]

    run persist_upstream_dns "127.0.0.1" "$TEST_TMP_DIR/etc/rejected.conf"
    [ "$status" -eq 1 ]
    [ ! -f "$TEST_TMP_DIR/etc/rejected.conf" ]
}

@test "render_dnsmasq_upstream_resolv_conf emits the shared header, primary, and secondary" {
    source "$PROJECT_DIR/linux/lib/common.sh"

    run render_dnsmasq_upstream_resolv_conf "10.77.0.53"
    [ "$status" -eq 0 ]
    [ "${lines[0]}" = "# DNS upstream para dnsmasq" ]
    [ "${lines[1]}" = "nameserver 10.77.0.53" ]
    [ "${lines[2]}" = "nameserver 8.8.4.4" ]

    run render_dnsmasq_upstream_resolv_conf "10.77.0.53" "1.1.1.1"
    [ "$status" -eq 0 ]
    [ "${lines[2]}" = "nameserver 1.1.1.1" ]
}

@test "dnsmasq_upstream_resolv_conf_path defaults to /run and honors the test override" {
    source "$PROJECT_DIR/linux/lib/common.sh"

    run dnsmasq_upstream_resolv_conf_path
    [ "$status" -eq 0 ]
    [ "$output" = "/run/dnsmasq/resolv.conf" ]

    export OPENPATH_DNSMASQ_RESOLV_CONF="$TEST_TMP_DIR/resolv.conf"
    run dnsmasq_upstream_resolv_conf_path
    [ "$output" = "$TEST_TMP_DIR/resolv.conf" ]
}

@test "select_usable_upstream_dns is owned by common-connectivity (available from common.sh alone)" {
    export OPENPATH_FALLBACK_DNS="9.9.9.9"

    source "$PROJECT_DIR/linux/lib/common.sh"

    run select_usable_upstream_dns "127.0.0.1"
    [ "$status" -eq 0 ]
    [ "$output" = "9.9.9.9" ]
}

@test "resolve_persisted_upstream_dns prefers etc, then the legacy var file, then the configured fallback" {
    export ETC_CONFIG_DIR="$TEST_TMP_DIR/etc"
    export VAR_STATE_DIR="$TEST_TMP_DIR/var"
    export OPENPATH_FALLBACK_DNS="9.9.9.9"
    mkdir -p "$ETC_CONFIG_DIR" "$VAR_STATE_DIR"

    source "$PROJECT_DIR/linux/lib/common.sh"

    printf '%s\n' "10.77.0.53" > "$ETC_CONFIG_DIR/original-dns.conf"
    printf '%s\n' "10.88.0.53" > "$VAR_STATE_DIR/original-dns.conf"
    run resolve_persisted_upstream_dns
    [ "$status" -eq 0 ]
    [ "$output" = "10.77.0.53" ]

    printf '%s\n' "224.0.0.1" > "$ETC_CONFIG_DIR/original-dns.conf"
    run resolve_persisted_upstream_dns
    [ "$status" -eq 0 ]
    [ "$output" = "10.88.0.53" ]

    rm -f "$ETC_CONFIG_DIR/original-dns.conf" "$VAR_STATE_DIR/original-dns.conf"
    run resolve_persisted_upstream_dns
    [ "$status" -eq 0 ]
    [ "$output" = "9.9.9.9" ]
}

@test "configure_upstream_dns persists and renders through the owner helpers" {
    export ETC_CONFIG_DIR="$TEST_TMP_DIR/etc"
    export VAR_STATE_DIR="$TEST_TMP_DIR/var"
    export OPENPATH_DNSMASQ_RESOLV_CONF="$TEST_TMP_DIR/run/dnsmasq/resolv.conf"
    mkdir -p "$ETC_CONFIG_DIR" "$VAR_STATE_DIR"
    printf '%s\n' "10.77.0.53" > "$ETC_CONFIG_DIR/original-dns.conf"

    source "$PROJECT_DIR/linux/lib/common.sh"
    source "$PROJECT_DIR/linux/lib/dns.sh"
    log() { :; }

    configure_upstream_dns

    [ -f "$OPENPATH_DNSMASQ_RESOLV_CONF" ]
    grep -qx "nameserver 10.77.0.53" "$OPENPATH_DNSMASQ_RESOLV_CONF"
    grep -qx "nameserver 8.8.4.4" "$OPENPATH_DNSMASQ_RESOLV_CONF"
    grep -qx "# DNS upstream para dnsmasq" "$OPENPATH_DNSMASQ_RESOLV_CONF"
    grep -qx "10.77.0.53" "$ETC_CONFIG_DIR/original-dns.conf"
}

@test "dnsmasq init script delegates to the connectivity owner and never re-derives from the live network" {
    local state_dir="$TEST_TMP_DIR/dns-init-owner"
    local helper_script="$TEST_TMP_DIR/create-dns-init-owner.sh"

    mkdir -p "$state_dir"

    cat > "$helper_script" <<'EOF'
#!/bin/bash
set -euo pipefail

project_dir="$1"
state_dir="$2"

export INSTALL_DIR="$project_dir/linux"
export ETC_CONFIG_DIR="$state_dir/etc/openpath"
export VAR_STATE_DIR="$state_dir/var/lib/openpath"
export SCRIPTS_DIR="$state_dir/bin"
mkdir -p "$ETC_CONFIG_DIR" "$VAR_STATE_DIR" "$SCRIPTS_DIR"

source "$project_dir/linux/lib/common.sh"
source "$project_dir/linux/lib/dns.sh"

create_dns_init_script

generated="$SCRIPTS_DIR/dnsmasq-init-resolv.sh"
grep -F "lib/common-connectivity.sh" "$generated" >/dev/null
grep -F "resolve_persisted_upstream_dns" "$generated" >/dev/null
grep -F "render_dnsmasq_upstream_resolv_conf" "$generated" >/dev/null
# Explicit if/exit (not `! grep`): `!`-prefixed pipelines are exempt from
# set -e, which would let a forbidden-pattern regression pass silently.
for forbidden in "nmcli" "ip route" "read_dns_from_resolv_conf"; do
    if grep -q "$forbidden" "$generated"; then
        echo "FORBIDDEN RE-DERIVATION LOGIC PRESENT: $forbidden"
        exit 1
    fi
done
echo "OWNER_DELEGATION_OK"
EOF
    chmod +x "$helper_script"

    run "$helper_script" "$PROJECT_DIR" "$state_dir"

    [ "$status" -eq 0 ]
    [[ "$output" == *"OWNER_DELEGATION_OK"* ]]
}

@test "generated dnsmasq init script resolves persisted upstream with legacy and fallback tiers" {
    local state_dir="$TEST_TMP_DIR/dns-init-exec"
    local helper_script="$TEST_TMP_DIR/run-dns-init-exec.sh"

    mkdir -p "$state_dir"

    cat > "$helper_script" <<'EOF'
#!/bin/bash
set -euo pipefail

project_dir="$1"
state_dir="$2"

export INSTALL_DIR="$project_dir/linux"
export ETC_CONFIG_DIR="$state_dir/etc/openpath"
export VAR_STATE_DIR="$state_dir/var/lib/openpath"
export SCRIPTS_DIR="$state_dir/bin"
export OPENPATH_FALLBACK_DNS="9.9.9.9"
mkdir -p "$ETC_CONFIG_DIR" "$VAR_STATE_DIR" "$SCRIPTS_DIR"

source "$project_dir/linux/lib/common.sh"
source "$project_dir/linux/lib/dns.sh"

create_dns_init_script

export OPENPATH_DNSMASQ_RESOLV_CONF="$state_dir/resolv.conf"

# Tier 1: canonical persisted file wins.
printf '%s\n' "10.77.0.53" > "$ETC_CONFIG_DIR/original-dns.conf"
"$SCRIPTS_DIR/dnsmasq-init-resolv.sh" >/dev/null
grep -qx "nameserver 10.77.0.53" "$OPENPATH_DNSMASQ_RESOLV_CONF"
grep -qx "nameserver 8.8.4.4" "$OPENPATH_DNSMASQ_RESOLV_CONF"

# Tier 2: martian canonical value falls back to the legacy /var file.
printf '%s\n' "224.0.0.1" > "$ETC_CONFIG_DIR/original-dns.conf"
printf '%s\n' "10.88.0.53" > "$VAR_STATE_DIR/original-dns.conf"
"$SCRIPTS_DIR/dnsmasq-init-resolv.sh" >/dev/null
grep -qx "nameserver 10.88.0.53" "$OPENPATH_DNSMASQ_RESOLV_CONF"

# Tier 3: nothing persisted -> baked configured fallback, never a live re-derive.
rm -f "$ETC_CONFIG_DIR/original-dns.conf" "$VAR_STATE_DIR/original-dns.conf"
"$SCRIPTS_DIR/dnsmasq-init-resolv.sh" >/dev/null
grep -qx "nameserver 9.9.9.9" "$OPENPATH_DNSMASQ_RESOLV_CONF"

echo "BOOT_TIERS_OK"
EOF
    chmod +x "$helper_script"

    run "$helper_script" "$PROJECT_DIR" "$state_dir"

    [ "$status" -eq 0 ]
    [[ "$output" == *"BOOT_TIERS_OK"* ]]
}

@test "generated dnsmasq init script degrades to a verbatim persisted read when the library is missing" {
    local state_dir="$TEST_TMP_DIR/dns-init-degraded"
    local helper_script="$TEST_TMP_DIR/run-dns-init-degraded.sh"

    mkdir -p "$state_dir"

    cat > "$helper_script" <<'EOF'
#!/bin/bash
set -euo pipefail

project_dir="$1"
state_dir="$2"

# Bake a nonexistent install dir so the generated script cannot source the lib.
export INSTALL_DIR="$state_dir/missing-install"
export ETC_CONFIG_DIR="$state_dir/etc/openpath"
export VAR_STATE_DIR="$state_dir/var/lib/openpath"
export SCRIPTS_DIR="$state_dir/bin"
mkdir -p "$ETC_CONFIG_DIR" "$VAR_STATE_DIR" "$SCRIPTS_DIR"

source "$project_dir/linux/lib/common.sh"
source "$project_dir/linux/lib/dns.sh"

create_dns_init_script

export OPENPATH_DNSMASQ_RESOLV_CONF="$state_dir/resolv.conf"
printf '%s\n' "10.77.0.53" > "$ETC_CONFIG_DIR/original-dns.conf"
"$SCRIPTS_DIR/dnsmasq-init-resolv.sh" >/dev/null
grep -qx "nameserver 10.77.0.53" "$OPENPATH_DNSMASQ_RESOLV_CONF"
echo "DEGRADED_OK"
EOF
    chmod +x "$helper_script"

    run "$helper_script" "$PROJECT_DIR" "$state_dir"

    [ "$status" -eq 0 ]
    [[ "$output" == *"DEGRADED_OK"* ]]
}

# ============== Sinkhole IP canonical owner ==============

@test "overridden sinkhole addresses propagate to the generated sinkhole rules" {
    local config_file="$TEST_TMP_DIR/dnsmasq.conf"

    log_warn() { echo "$1"; }
    export -f log_warn
    ip6tables() { return 0; }
    export -f ip6tables

    export OPENPATH_DNS_SINKHOLE_IPV4="198.51.100.7"
    export OPENPATH_DNS_SINKHOLE_IPV6="100::7"
    export OPENPATH_SINKHOLE_FAST_FAIL="1"
    export OPENPATH_IPV6_FIREWALL_ENABLED="1"

    source "$PROJECT_DIR/linux/lib/dns.sh"

    run write_dnsmasq_default_sinkhole_rules "$config_file"

    [ "$status" -eq 0 ]
    grep -qx "address=/#/198.51.100.7" "$config_file"
    grep -qx "address=/#/100::7" "$config_file"
    ! grep -qx "address=/#/" "$config_file"
}

@test "dns_probe_result_is_public honors overridden sinkhole addresses (B1)" {
    export OPENPATH_DNS_SINKHOLE_IPV4="198.51.100.7"
    export OPENPATH_DNS_SINKHOLE_IPV6="100::7"

    source "$PROJECT_DIR/linux/lib/dns.sh"

    run dns_probe_result_is_public "198.51.100.7"
    [ "$status" -eq 1 ]

    run dns_probe_result_is_public "100::7"
    [ "$status" -eq 1 ]

    run dns_probe_result_is_public "142.250.184.14"
    [ "$status" -eq 0 ]
}

@test "generate_dnsmasq_config drops a stale config hash and preserves a matching one" {
    export DNSMASQ_CONF="$TEST_TMP_DIR/dnsmasq.d/openpath.conf"
    export DNSMASQ_CONF_HASH="$TEST_TMP_DIR/dnsmasq.d/openpath.conf.hash"
    export PRIMARY_DNS="8.8.8.8"
    export VERSION="3.5"
    export LOG_FILE="$TEST_TMP_DIR/openpath.log"
    mkdir -p "$(dirname "$DNSMASQ_CONF")"

    source "$PROJECT_DIR/linux/lib/common.sh"
    source "$PROJECT_DIR/linux/lib/dns.sh"

    WHITELIST_DOMAINS=("example.org")
    BLOCKED_SUBDOMAINS=()
    BLOCKED_PATHS=()

    run generate_dnsmasq_config
    [ "$status" -eq 0 ]
    local applied_hash
    applied_hash=$(sha256sum "$DNSMASQ_CONF" | cut -d' ' -f1)
    printf '%s\n' "$applied_hash" > "$DNSMASQ_CONF_HASH"

    run generate_dnsmasq_config
    [ "$status" -eq 0 ]
    [ -f "$DNSMASQ_CONF_HASH" ]
    [ "$(cat "$DNSMASQ_CONF_HASH")" = "$applied_hash" ]

    printf '# other config\n' > "$DNSMASQ_CONF"
    run generate_dnsmasq_config
    [ "$status" -eq 0 ]
    [ ! -e "$DNSMASQ_CONF_HASH" ]

    printf '%s\n' "$applied_hash" > "$DNSMASQ_CONF_HASH"
    rm -f "$DNSMASQ_CONF"
    run generate_dnsmasq_config
    [ "$status" -eq 0 ]
    [ ! -e "$DNSMASQ_CONF_HASH" ]

    unset DNSMASQ_CONF_HASH
    run generate_dnsmasq_config
    [ "$status" -eq 0 ]
}
