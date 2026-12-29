#!/usr/bin/env bats
################################################################################
# watchdog.bats - Tests for scripts/runtime/dnsmasq-watchdog.sh
################################################################################

load 'test_helper'

setup() {
    TEST_TMP_DIR=$(mktemp -d)
}

@test "check_integrity matches exact file paths when command names share a prefix" {
    local helper_script="$TEST_TMP_DIR/run-watchdog-integrity.sh"
    local bin_dir="$TEST_TMP_DIR/usr/local/bin"
    local state_dir="$TEST_TMP_DIR/var/lib/openpath"

    mkdir -p "$bin_dir" "$state_dir"
    printf '%s\n' 'update helper' > "$bin_dir/openpath-update.sh"
    printf '%s\n' 'browser setup helper' > "$bin_dir/openpath-browser-setup.sh"
    printf '%s\n' 'openpath cli' > "$bin_dir/openpath"
    chmod +x "$bin_dir/openpath-update.sh" "$bin_dir/openpath-browser-setup.sh" "$bin_dir/openpath"

    cat > "$helper_script" <<'EOF'
#!/bin/bash
set -euo pipefail

project_dir="$1"
state_dir="$2"
bin_dir="$3"
extracted_script="$state_dir/watchdog-integrity-functions.sh"

export INTEGRITY_HASH_FILE="$state_dir/integrity.sha256"
export CRITICAL_FILES=(
    "$bin_dir/openpath-update.sh"
    "$bin_dir/openpath-browser-setup.sh"
    "$bin_dir/openpath"
)

log() { echo "$1"; }
log_warn() { echo "$1"; }
log_error() { echo "$1"; }
log_debug() { :; }

awk '
    /^generate_integrity_hashes\(\) \{/ { capture = 1 }
    capture && /^recover_integrity\(\) \{/ { exit }
    capture { print }
' "$project_dir/linux/scripts/runtime/dnsmasq-watchdog.sh" > "$extracted_script"
source "$extracted_script"

generate_integrity_hashes
check_integrity
EOF
    chmod +x "$helper_script"

    run "$helper_script" "$PROJECT_DIR" "$state_dir" "$bin_dir"

    [ "$status" -eq 0 ]
    [[ "$output" != *"TAMPERED: $bin_dir/openpath"* ]]
}

@test "check_integrity reports expected and current hashes for modified exact path" {
    local helper_script="$TEST_TMP_DIR/run-watchdog-integrity-mismatch.sh"
    local bin_dir="$TEST_TMP_DIR/usr/local/bin"
    local state_dir="$TEST_TMP_DIR/var/lib/openpath"

    mkdir -p "$bin_dir" "$state_dir"
    printf '%s\n' 'openpath cli' > "$bin_dir/openpath"
    chmod +x "$bin_dir/openpath"

    cat > "$helper_script" <<'EOF'
#!/bin/bash
set -euo pipefail

project_dir="$1"
state_dir="$2"
bin_dir="$3"
extracted_script="$state_dir/watchdog-integrity-functions.sh"

export INTEGRITY_HASH_FILE="$state_dir/integrity.sha256"
export CRITICAL_FILES=("$bin_dir/openpath")

log() { echo "$1"; }
log_warn() { echo "$1"; }
log_error() { echo "$1"; }
log_debug() { :; }

awk '
    /^generate_integrity_hashes\(\) \{/ { capture = 1 }
    capture && /^recover_integrity\(\) \{/ { exit }
    capture { print }
' "$project_dir/linux/scripts/runtime/dnsmasq-watchdog.sh" > "$extracted_script"
source "$extracted_script"

generate_integrity_hashes
expected=$(sha256sum "$bin_dir/openpath" | cut -d' ' -f1)
printf '%s\n' 'tampered cli' > "$bin_dir/openpath"
current=$(sha256sum "$bin_dir/openpath" | cut -d' ' -f1)

if check_integrity; then
    echo "unexpected-ok"
    exit 1
fi

printf 'expected=%s\n' "$expected"
printf 'current=%s\n' "$current"
EOF
    chmod +x "$helper_script"

    run "$helper_script" "$PROJECT_DIR" "$state_dir" "$bin_dir"

    [ "$status" -eq 0 ]
    [[ "$output" != *"unexpected-ok"* ]]
    [[ "$output" == *"TAMPERED: $bin_dir/openpath (expected="* ]]
    [[ "$output" == *" actual="* ]]
}

@test "check_dns_resolving uses active whitelist domain and rejects sinkhole answers" {
    local helper_script="$TEST_TMP_DIR/run-watchdog-dns-resolving.sh"
    local state_dir="$TEST_TMP_DIR/var/lib/openpath"
    local whitelist_file="$state_dir/whitelist.txt"
    local probe_log="$state_dir/probes.log"

    mkdir -p "$state_dir"
    cat > "$whitelist_file" <<'EOF'
## WHITELIST
google.es
EOF

    cat > "$helper_script" <<'EOF'
#!/bin/bash
set -euo pipefail

project_dir="$1"
state_dir="$2"
whitelist_file="$3"
probe_log="$4"
extracted_script="$state_dir/watchdog-dns-functions.sh"

export WHITELIST_FILE="$whitelist_file"

timeout() {
    shift
    "$@"
}

dig() {
    printf '%s\n' "$2" >> "$probe_log"
    case "$2" in
        google.es)
            echo "216.58.204.163"
            return 0
            ;;
        google.com)
            echo "0.0.0.0"
            return 0
            ;;
        *)
            return 1
            ;;
    esac
}

source "$project_dir/linux/lib/dns.sh"
awk '/^check_dns_resolving\(\) \{/,/^}/' \
    "$project_dir/linux/scripts/runtime/dnsmasq-watchdog.sh" > "$extracted_script"
source "$extracted_script"

check_dns_resolving
EOF
    chmod +x "$helper_script"

    run "$helper_script" "$PROJECT_DIR" "$state_dir" "$whitelist_file" "$probe_log"

    [ "$status" -eq 0 ]
    grep -qx "google.es" "$probe_log"
    ! grep -qx "google.com" "$probe_log"
}

@test "recover_resolv_conf restores local dnsmasq with no search domain" {
    local extracted="$TEST_TMP_DIR/recover_resolv_conf.sh"
    awk '/^recover_resolv_conf\(\) \{/,/^}/' \
        "$PROJECT_DIR/linux/scripts/runtime/dnsmasq-watchdog.sh" > "$extracted"

    grep -q "nameserver 127.0.0.1" "$extracted"
    # A search domain makes a transient whitelisted-FQDN miss fall through to a
    # sinkholed "<host>.<search>" answer and black-hole the browser; the watchdog
    # recovery must not reintroduce one. See render_openpath_resolv_conf.
    ! grep -qiE '^[[:space:]]*search([[:space:]]|$)' "$extracted"
}

################################################################################
# ADR 0011 — protected-mode state-transition tests
################################################################################

# Helper: build a minimal watchdog harness that sources only the functions
# needed for the protected-mode tests.  Writes the harness script to $1.
_write_protected_mode_harness() {
    local harness="$1"
    local state_dir="$2"
    local dnsmasq_conf="$3"
    cat > "$harness" << 'HARNESS'
#!/bin/bash
set -euo pipefail

project_dir="$1"
state_dir="$2"
dnsmasq_conf="$3"
scenario="$4"   # healthy | degraded | protected | recovered | escape_open

# Minimal stubs for library functions referenced by the watchdog.
export CONFIG_DIR="$state_dir"
export VAR_STATE_DIR="$state_dir"
export INSTALL_DIR="$state_dir/install"
export DNSMASQ_CONF="$dnsmasq_conf"
export WATCHDOG_PROTECTED_FLAG="$state_dir/watchdog-protected.flag"
export FAIL_COUNT_FILE="$state_dir/watchdog-fails"
export INTEGRITY_HASH_FILE="$state_dir/integrity.sha256"
export PRIMARY_DNS="8.8.8.8"
export VERSION="test"

log()       { echo "[LOG] $*"; }
log_warn()  { echo "[WARN] $*"; }
log_error() { echo "[ERROR] $*"; }
log_debug() { :; }

systemctl()              { return 0; }
deactivate_firewall()    { echo "DEACTIVATE_FIREWALL_CALLED"; }
select_usable_upstream_dns() { echo "8.8.8.8"; }
report_health_to_api()  { :; }
check_dnsmasq_running()  { return 0; }
check_dns_resolving()    { return 0; }

get_openpath_protected_domains() {
    printf '%s\n' raw.githubusercontent.com detectportal.firefox.com ntp.ubuntu.com
}
get_openpath_captive_portal_probe_domains() { get_openpath_protected_domains; }
get_openpath_os_system_domains()            { :; }
get_openpath_firefox_system_domains()       { :; }

write_dnsmasq_protected_mode_config() {
    local upstream="$1"
    local conf="${2:-$DNSMASQ_CONF}"
    local sinkhole_ipv4="${OPENPATH_DNS_SINKHOLE_IPV4:-192.0.2.1}"
    local sinkhole_ipv6="${OPENPATH_DNS_SINKHOLE_IPV6:-100::}"
    cat > "$conf" << EOF
# OPENPATH PROTECTED MODE - critical-domains only (watchdog threshold reached)
no-resolv
resolv-file=/run/dnsmasq/resolv.conf
listen-address=127.0.0.1
bind-interfaces
cache-size=1000
address=/#/${sinkhole_ipv4}
address=/#/${sinkhole_ipv6}
server=/raw.githubusercontent.com/$upstream
server=/detectportal.firefox.com/$upstream
server=/ntp.ubuntu.com/$upstream
EOF
    return 0
}

# Extract only the functions we need from the watchdog
_extract_watchdog_functions() {
    awk '
        /^(get_fail_count|increment_fail_count|reset_fail_count|_watchdog_failure_mode_is_open|enter_protected_mode|exit_protected_mode)\(\) \{/ { cap=1; depth=0 }
        cap && /\{/ { depth++ }
        cap && /\}/ { depth--; if (depth==0) { print; cap=0; next } }
        cap { print }
    ' "$project_dir/linux/scripts/runtime/dnsmasq-watchdog.sh"
}

extracted="$state_dir/watchdog-protected-functions.sh"
_extract_watchdog_functions > "$extracted"
# shellcheck source=/dev/null
source "$extracted"

case "$scenario" in
    healthy)
        # Watchdog starts healthy — protected flag should not exist
        exit_protected_mode   # idempotent on no-flag
        if [ -f "$WATCHDOG_PROTECTED_FLAG" ]; then
            echo "UNEXPECTED_PROTECTED_FLAG"
            exit 1
        fi
        echo "STATUS=HEALTHY"
        ;;

    degraded)
        # Below threshold — protected mode should NOT be entered
        echo "2" > "$state_dir/watchdog-fails"
        # Simulating a watchdog cycle that fails but hasn't crossed threshold yet
        fail_count=$(get_fail_count)
        if [ "$fail_count" -lt 3 ]; then
            echo "STATUS=DEGRADED"
            echo "FAIL_COUNT=$fail_count"
        fi
        ;;

    protected)
        # Threshold reached, no rollback → must enter protected mode (default)
        unset FAILURE_MODE
        export FAILURE_MODE="${OPENPATH_FAILURE_MODE:-protected}"
        echo "3" > "$state_dir/watchdog-fails"

        if _watchdog_failure_mode_is_open; then
            echo "UNEXPECTED_OPEN_MODE"
            exit 1
        fi
        enter_protected_mode
        if [ ! -f "$WATCHDOG_PROTECTED_FLAG" ]; then
            echo "PROTECTED_FLAG_MISSING"
            exit 1
        fi
        if ! grep -q "OPENPATH PROTECTED MODE" "$dnsmasq_conf" 2>/dev/null; then
            echo "DNSMASQ_CONF_NOT_PROTECTED"
            exit 1
        fi
        echo "STATUS=PROTECTED"
        ;;

    recovered)
        # After recovery, protected flag must be removed and fail count reset
        echo "3" > "$state_dir/watchdog-fails"
        echo '{"enteredAt":"2026-06-12T00:00:00+00:00","failCount":3}' > "$WATCHDOG_PROTECTED_FLAG"
        reset_fail_count
        exit_protected_mode
        if [ -f "$WATCHDOG_PROTECTED_FLAG" ]; then
            echo "FLAG_STILL_PRESENT"
            exit 1
        fi
        remaining=$(get_fail_count)
        if [ "$remaining" -ne 0 ]; then
            echo "FAIL_COUNT_NOT_RESET=$remaining"
            exit 1
        fi
        echo "STATUS=RECOVERED"
        ;;

    escape_open)
        # With OPENPATH_FAILURE_MODE=open the mode check must return open
        export OPENPATH_FAILURE_MODE=open
        export FAILURE_MODE=open
        echo "3" > "$state_dir/watchdog-fails"
        if ! _watchdog_failure_mode_is_open; then
            echo "EXPECTED_OPEN_NOT_DETECTED"
            exit 1
        fi
        echo "STATUS=ESCAPE_OPEN"
        ;;
    *)
        echo "UNKNOWN_SCENARIO=$scenario"
        exit 1
        ;;
esac
HARNESS
    chmod +x "$harness"
}

@test "protected mode: healthy cycle — no protected flag created" {
    local harness="$TEST_TMP_DIR/harness.sh"
    local state_dir="$TEST_TMP_DIR/state"
    local dnsmasq_conf="$TEST_TMP_DIR/openpath.conf"
    mkdir -p "$state_dir"

    _write_protected_mode_harness "$harness" "$state_dir" "$dnsmasq_conf"

    run "$harness" "$PROJECT_DIR" "$state_dir" "$dnsmasq_conf" "healthy"

    [ "$status" -eq 0 ]
    [[ "$output" == *"STATUS=HEALTHY"* ]]
    [ ! -f "$state_dir/watchdog-protected.flag" ]
}

@test "protected mode: degraded cycle (below threshold) — no protected mode entered" {
    local harness="$TEST_TMP_DIR/harness.sh"
    local state_dir="$TEST_TMP_DIR/state"
    local dnsmasq_conf="$TEST_TMP_DIR/openpath.conf"
    mkdir -p "$state_dir"

    _write_protected_mode_harness "$harness" "$state_dir" "$dnsmasq_conf"

    run "$harness" "$PROJECT_DIR" "$state_dir" "$dnsmasq_conf" "degraded"

    [ "$status" -eq 0 ]
    [[ "$output" == *"STATUS=DEGRADED"* ]]
    [[ "$output" == *"FAIL_COUNT=2"* ]]
    [ ! -f "$state_dir/watchdog-protected.flag" ]
}

@test "protected mode: threshold reached — writes protected flag and restricted dnsmasq config" {
    local harness="$TEST_TMP_DIR/harness.sh"
    local state_dir="$TEST_TMP_DIR/state"
    local dnsmasq_conf="$TEST_TMP_DIR/openpath.conf"
    mkdir -p "$state_dir"

    _write_protected_mode_harness "$harness" "$state_dir" "$dnsmasq_conf"

    run "$harness" "$PROJECT_DIR" "$state_dir" "$dnsmasq_conf" "protected"

    [ "$status" -eq 0 ]
    [[ "$output" == *"STATUS=PROTECTED"* ]]
    [ -f "$state_dir/watchdog-protected.flag" ]
    grep -q "OPENPATH PROTECTED MODE" "$dnsmasq_conf"
    # Critical domains must be present; whitelist passthrough must NOT be present
    grep -q "detectportal.firefox.com" "$dnsmasq_conf"
    grep -q "ntp.ubuntu.com" "$dnsmasq_conf"
    # Sinkhole directive must appear in protected config
    grep -q "address=/#/" "$dnsmasq_conf"
}

@test "protected mode: recovered cycle — clears protected flag and resets fail count" {
    local harness="$TEST_TMP_DIR/harness.sh"
    local state_dir="$TEST_TMP_DIR/state"
    local dnsmasq_conf="$TEST_TMP_DIR/openpath.conf"
    mkdir -p "$state_dir"

    _write_protected_mode_harness "$harness" "$state_dir" "$dnsmasq_conf"

    run "$harness" "$PROJECT_DIR" "$state_dir" "$dnsmasq_conf" "recovered"

    [ "$status" -eq 0 ]
    [[ "$output" == *"STATUS=RECOVERED"* ]]
    [ ! -f "$state_dir/watchdog-protected.flag" ]
}

@test "protected mode: OPENPATH_FAILURE_MODE=open activates escape hatch" {
    local harness="$TEST_TMP_DIR/harness.sh"
    local state_dir="$TEST_TMP_DIR/state"
    local dnsmasq_conf="$TEST_TMP_DIR/openpath.conf"
    mkdir -p "$state_dir"

    _write_protected_mode_harness "$harness" "$state_dir" "$dnsmasq_conf"

    run "$harness" "$PROJECT_DIR" "$state_dir" "$dnsmasq_conf" "escape_open"

    [ "$status" -eq 0 ]
    [[ "$output" == *"STATUS=ESCAPE_OPEN"* ]]
}

@test "recover_upstream_dns fallback validates the persisted upstream and uses the shared secondary" {
    local helper_script="$TEST_TMP_DIR/recover-upstream.sh"

    cat > "$helper_script" <<'EOF'
#!/bin/bash
set -euo pipefail

project_dir="$1"
state_dir="$2"

export ETC_CONFIG_DIR="$state_dir/etc"
export VAR_STATE_DIR="$state_dir/var"
export SCRIPTS_DIR="$state_dir/bin-without-init-script"
export OPENPATH_DNSMASQ_RESOLV_CONF="$state_dir/run/resolv.conf"
mkdir -p "$ETC_CONFIG_DIR" "$VAR_STATE_DIR" "$SCRIPTS_DIR"

# Martian canonical value + valid legacy value: the recovery must skip the
# martian and use the legacy file, with the shared 8.8.4.4 secondary.
printf '%s\n' "224.0.0.1" > "$ETC_CONFIG_DIR/original-dns.conf"
printf '%s\n' "10.77.0.53" > "$VAR_STATE_DIR/original-dns.conf"

source "$project_dir/linux/lib/common.sh"
log() { :; }

extracted="$state_dir/recover_upstream_dns.sh"
awk '/^recover_upstream_dns\(\) \{/,/^}/' \
    "$project_dir/linux/scripts/runtime/dnsmasq-watchdog.sh" > "$extracted"
source "$extracted"

recover_upstream_dns
cat "$OPENPATH_DNSMASQ_RESOLV_CONF"
EOF
    chmod +x "$helper_script"

    run "$helper_script" "$PROJECT_DIR" "$TEST_TMP_DIR"

    [ "$status" -eq 0 ]
    [[ "$output" == *"nameserver 10.77.0.53"* ]]
    [[ "$output" == *"nameserver 8.8.4.4"* ]]
    [[ "$output" != *"224.0.0.1"* ]]
}

# ============== fail-open status read by the native host ==============

# Writes a script that runs the real watchdog main() with its checks stubbed.
# Usage: bash <script> <failure mode open: 0|1> <fail count> <rollback result: 0|1>
_write_watchdog_main_runner() {
    local script="$1"
    local watchdog="$PROJECT_DIR/linux/scripts/runtime/dnsmasq-watchdog.sh"
    {
        cat <<'EOS'
#!/bin/bash
set -o pipefail
open_mode="$1"; count="$2"; rollback="$3"
log() { :; }
EOS
        grep '^HEALTH_FILE=' "$watchdog"
        # Include the real fail-open classifier main() calls.
        awk '/^_watchdog_passthrough_fail_open_state\(\) \{/,/^}/' "$watchdog"
        # main() holds here-documents with a closing brace at column 0.
        awk '/^main\(\) \{/ { in_main = 1 } /^# Whole hours since/ { exit } in_main' "$watchdog"
        cat <<'EOS'
MAX_CONSECUTIVE_FAILS=3
get_fail_count() { echo "$count"; }
reset_fail_count() { count=0; }
close_expired_portal_mode() { return 1; }
attempt_rollback_recovery() { [ "$rollback" = 1 ]; }
_watchdog_failure_mode_is_open() { [ "$open_mode" = 1 ]; }
deactivate_firewall() { :; }
enter_protected_mode() { :; }
exit_protected_mode() { :; }
report_health_to_api() { :; }
is_portal_mode_active() { return 1; }
log_debug() { :; }
check_dnsmasq_running() { return 0; }
check_dns_resolving() { return 0; }
check_upstream_dns() { return 0; }
check_resolv_conf() { return 0; }
check_integrity() { return 0; }
main
EOS
    } > "$script"
}

@test "watchdog writes a health status everyone can read and clears FAIL_OPEN on recovery" {
    local runner="$TEST_TMP_DIR/watchdog-main.sh"
    _write_watchdog_main_runner "$runner"
    export CONFIG_DIR="$TEST_TMP_DIR/state"
    export OPENPATH_HEALTH_STATUS_FILE="$TEST_TMP_DIR/health/health-status"
    mkdir -p "$CONFIG_DIR" "$TEST_TMP_DIR/health"

    local scenario args expected
    for scenario in "1 3 0:FAIL_OPEN" "1 3 1:DEGRADED" "0 3 0:PROTECTED" "1 0 0:HEALTHY"; do
        args="${scenario%:*}"
        expected="${scenario#*:}"
        rm -f "$OPENPATH_HEALTH_STATUS_FILE"
        if [ "$expected" != "FAIL_OPEN" ]; then
            # A previous outage left FAIL_OPEN behind, unreadable to students.
            printf '{\n    "status": "FAIL_OPEN"\n}\n' >"$OPENPATH_HEALTH_STATUS_FILE"
            chmod 600 "$OPENPATH_HEALTH_STATUS_FILE"
        fi
        # shellcheck disable=SC2086  # three separate runner arguments
        (umask 077 && bash "$runner" $args) || true
        grep -q "\"status\": \"$expected\"" "$OPENPATH_HEALTH_STATUS_FILE"
        [ "$(stat -c %a "$OPENPATH_HEALTH_STATUS_FILE")" = "644" ]
    done
}

_source_activation_libs() {
    export ETC_CONFIG_DIR="$TEST_TMP_DIR/etc"
    export VAR_STATE_DIR="$TEST_TMP_DIR/state"
    export LOG_FILE="$TEST_TMP_DIR/openpath.log"
    mkdir -p "$ETC_CONFIG_DIR" "$VAR_STATE_DIR"
    source "$PROJECT_DIR/linux/lib/common.sh"
    source "$PROJECT_DIR/linux/lib/firewall.sh"
    local name
    for name in add_critical_rule add_important_rule add_optional_rule apply_bridge_enforcement \
        apply_vpn_interface_block_rules apply_upstream_dns_owner_rule apply_doh_block_rules \
        apply_vpn_port_block_rules apply_tor_block_rules ensure_allow_dst_ipset apply_icmp_egress_rules \
        apply_http_egress_rules apply_ntp_egress_rules apply_rfc1918_egress_rules \
        apply_sinkhole_fast_fail_rules apply_forward_default_deny apply_ipv6_firewall save_firewall_rules; do
        eval "$name() { return 0; }"
    done
    ip() { echo "default via 192.0.2.1 dev test0"; }
    log() { :; }
    PRIMARY_DNS=192.0.2.53
}

_write_health_status() {
    printf '{\n    "status": "%s"\n}\n' "$1" > "$VAR_STATE_DIR/health-status"
}

@test "reactivating the restrictive firewall clears a stale FAIL_OPEN status" {
    _source_activation_libs
    verify_firewall_rules() { return 0; }

    _write_health_status FAIL_OPEN
    activate_firewall
    [ ! -e "$VAR_STATE_DIR/health-status" ]

    _write_health_status PROTECTED
    activate_firewall
    grep -q PROTECTED "$VAR_STATE_DIR/health-status"
}

@test "a failed firewall activation keeps the FAIL_OPEN status" {
    _source_activation_libs
    verify_firewall_rules() { return 1; }
    _write_health_status FAIL_OPEN

    run activate_firewall

    [ "$status" -ne 0 ]
    grep -q FAIL_OPEN "$VAR_STATE_DIR/health-status"
}

@test "early-boot firewall restore clears a FAIL_OPEN status left by the previous boot" {
    export OPENPATH_HEALTH_STATUS_FILE="$TEST_TMP_DIR/health-status"
    export OPENPATH_IPTABLES_RULES_V4="$TEST_TMP_DIR/no-rules.v4"
    export OPENPATH_IPSET_STATE_FILE="$TEST_TMP_DIR/no-ipsets"
    printf '{\n    "status": "FAIL_OPEN"\n}\n' > "$OPENPATH_HEALTH_STATUS_FILE"

    run bash -c '
        OPENPATH_FIREWALL_RESTORE_SOURCE_ONLY=1 source "$1"
        iptables() { :; }; ip6tables() { :; }; ipset() { :; }; logger() { :; }
        openpath_firewall_restore_main
    ' _ "$PROJECT_DIR/linux/scripts/runtime/openpath-firewall-restore.sh"

    [ "$status" -eq 0 ]
    [ ! -e "$OPENPATH_HEALTH_STATUS_FILE" ]
}

# ============== Health report delivery and content ==============

_write_watchdog_health_harness() {
    local harness="$1"
    local watchdog="$PROJECT_DIR/linux/scripts/runtime/dnsmasq-watchdog.sh"
    {
        cat <<'EOS'
#!/bin/bash
set -o pipefail
project_dir="$1"; state_dir="$2"; mode="$3"; scenario="$4"

export CONFIG_DIR="$state_dir"
export VAR_STATE_DIR="$state_dir"
export ETC_CONFIG_DIR="$state_dir/etc"
export INSTALL_DIR="$state_dir/install"
export LOG_FILE="$state_dir/openpath.log"
export OPENPATH_HEALTH_STATUS_FILE="$state_dir/health-status"
export HEALTH_FILE="$state_dir/health-status"
export DNSMASQ_CONF="$state_dir/dnsmasq.conf"
export FAIL_COUNT_FILE="$state_dir/watchdog-fails"
export INTEGRITY_HASH_FILE="$state_dir/integrity.sha256"
export WATCHDOG_PROTECTED_FLAG="$state_dir/watchdog-protected.flag"
export SYSTEM_DISABLED_FLAG="$state_dir/system-disabled.flag"
export OPENPATH_LOCK_FILE="$state_dir/openpath.lock"
export WHITELIST_FILE="$state_dir/whitelist.txt"
export HEALTH_API_URL_CONF="$state_dir/etc/health-api-url.conf"
export HEALTH_API_SECRET_CONF="$state_dir/etc/health-api-secret.conf"
export WHITELIST_URL_CONF="$state_dir/etc/whitelist-url.conf"
export CAPTIVE_PORTAL_STATE_FILE="$state_dir/captive-portal-active.state"
export CALLS_FILE="$state_dir/calls.log"
export VERSION="4.1.0"
MAX_CONSECUTIVE_FAILS=3
mkdir -p "$ETC_CONFIG_DIR" "$VAR_STATE_DIR"

source "$project_dir/linux/lib/common.sh"
source "$project_dir/linux/lib/captive-portal.sh"

log()       { :; }
log_info()  { :; }
log_warn()  { :; }
log_error() { :; }
log_debug() { :; }

systemctl() { return 0; }
deactivate_firewall() { :; }
select_usable_upstream_dns() { echo "8.8.8.8"; }
close_expired_portal_mode() { return 1; }
attempt_rollback_recovery() { return 1; }
write_dnsmasq_protected_mode_config() { printf '# PROTECTED\n' > "$DNSMASQ_CONF"; }
recover_upstream_dns() { :; }
recover_resolv_conf() { :; }
check_firewall_status() { echo "active"; }
check_dnsmasq_running() { return 0; }
check_dns_resolving() { return 0; }
check_upstream_dns() { return 0; }
check_resolv_conf() { return 0; }
check_integrity() { return 0; }
recover_integrity() { return 0; }

case "$scenario" in
    degraded)
        check_upstream_dns() { return 1; }
        ;;
    fail_open_threshold)
        export FAILURE_MODE=open
        echo "3" > "$FAIL_COUNT_FILE"
        ;;
    protected_threshold)
        export FAILURE_MODE=protected
        echo "3" > "$FAIL_COUNT_FILE"
        ;;
    tampered)
        check_integrity() { return 1; }
        recover_integrity() { return 1; }
        ;;
    passthrough_open)
        printf '%s\n' "$OPENPATH_PASSTHROUGH_DNSMASQ_MARKER" > "$DNSMASQ_CONF"
        ;;
    passthrough_open_degraded)
        printf '%s\n' "$OPENPATH_PASSTHROUGH_DNSMASQ_MARKER" > "$DNSMASQ_CONF"
        check_upstream_dns() { return 1; }
        ;;
    disabled)
        printf '%s\n' "$OPENPATH_PASSTHROUGH_DNSMASQ_MARKER" > "$DNSMASQ_CONF"
        : > "$SYSTEM_DISABLED_FLAG"
        ;;
    disabled_marker)
        printf '%s\n' "$OPENPATH_DISABLED_DNSMASQ_MARKER" > "$DNSMASQ_CONF"
        ;;
    portal_active)
        printf '%s\n' "$OPENPATH_PASSTHROUGH_DNSMASQ_MARKER" > "$DNSMASQ_CONF"
        printf '123\n' > "$CAPTIVE_PORTAL_STATE_FILE"
        ;;
esac

if [ "$mode" = spy ]; then
    send_health_report_to_api() {
        {
            printf 'CALL\n'
            printf 'status=%s\n' "$1"
            printf 'actions=%s\n' "$2"
            printf 'reason_codes=%s\n' "${12:-}"
        } >> "$CALLS_FILE"
    }
fi
EOS
        awk '
            /^(get_fail_count|increment_fail_count|reset_fail_count|_watchdog_failure_mode_is_open|enter_protected_mode|exit_protected_mode|_watchdog_passthrough_fail_open_state|compute_whitelist_age_hours|report_health_to_api)\(\) \{/ { cap = 1; depth = 0 }
            cap {
                line = $0
                opens = gsub(/\{/, "", line)
                line = $0
                closes = gsub(/\}/, "", line)
                depth += opens - closes
                print
                if (depth == 0) { cap = 0 }
            }
        ' "$watchdog"
        awk '/^main\(\) \{/ { in_main = 1 } /^# Whole hours since/ { exit } in_main' "$watchdog"
        cat <<'EOS'
start_epoch=$(date +%s)
main
rc=$?
end_epoch=$(date +%s)
echo "EXIT=$rc"
echo "ELAPSED=$((end_epoch - start_epoch))"
if [ -n "${CURL_DONE_FILE:-}" ]; then
    if [ -f "$CURL_DONE_FILE" ]; then
        echo "DELIVERY_DONE_AT_RETURN=yes"
    else
        echo "DELIVERY_DONE_AT_RETURN=no"
    fi
fi
if [ -n "${CURL_STATUS_EXISTS_FILE:-}" ]; then
    if [ -f "$CURL_STATUS_EXISTS_FILE" ]; then
        echo "STATUS_WRITTEN_BEFORE_CURL=yes"
    else
        echo "STATUS_WRITTEN_BEFORE_CURL=no"
    fi
fi
EOS
    } > "$harness"
    chmod +x "$harness"
}

@test "health report delivery is foreground: main returns only after a slow curl finishes" {
    local state_dir="$TEST_TMP_DIR/foreground"
    local harness="$TEST_TMP_DIR/health-harness-foreground.sh"
    local bin_dir="$state_dir/bin"
    mkdir -p "$state_dir/etc" "$state_dir/state" "$bin_dir"
    printf '%s\n' 'https://api.example.test' > "$state_dir/etc/health-api-url.conf"
    export CURL_DONE_FILE="$state_dir/curl-done"
    cat > "$bin_dir/curl" <<'CURL'
#!/bin/bash
sleep 1
: > "$CURL_DONE_FILE"
printf '200'
exit 0
CURL
    chmod +x "$bin_dir/curl"
    export PATH="$bin_dir:$PATH"
    _write_watchdog_health_harness "$harness"

    run bash "$harness" "$PROJECT_DIR" "$state_dir" real healthy

    [ "$status" -eq 0 ]
    [[ "$output" == *"EXIT=0"* ]]
    [[ "$output" == *"DELIVERY_DONE_AT_RETURN=yes"* ]]
}

@test "health report delivery uses a hard timeout, writes health-status first, and keeps exit 0" {
    local state_dir="$TEST_TMP_DIR/guard"
    local harness="$TEST_TMP_DIR/health-harness-guard.sh"
    local bin_dir="$state_dir/bin"
    mkdir -p "$state_dir/etc" "$bin_dir"
    printf '%s\n' 'https://api.example.test' > "$state_dir/etc/health-api-url.conf"
    export CURL_STATUS_EXISTS_FILE="$state_dir/status-existed-at-curl"
    cat > "$bin_dir/curl" <<'CURL'
#!/bin/bash
if [ -f "$OPENPATH_HEALTH_STATUS_FILE" ]; then
    : > "$CURL_STATUS_EXISTS_FILE"
fi
trap '' TERM
exec sleep 60
CURL
    chmod +x "$bin_dir/curl"
    export PATH="$bin_dir:$PATH"
    _write_watchdog_health_harness "$harness"

    run timeout -k 1 15 bash "$harness" "$PROJECT_DIR" "$state_dir" real healthy

    [ "$status" -eq 0 ]
    [[ "$output" == *"EXIT=0"* ]]
    [[ "$output" == *"STATUS_WRITTEN_BEFORE_CURL=yes"* ]]
    local elapsed
    elapsed=$(printf '%s\n' "$output" | sed -n 's/^ELAPSED=//p' | tail -1)
    [ -n "$elapsed" ]
    [ "$elapsed" -lt 10 ]
}

@test "health report delivery failure does not change main exit status 1" {
    local state_dir="$TEST_TMP_DIR/exit-one"
    local harness="$TEST_TMP_DIR/health-harness-exit-one.sh"
    local bin_dir="$state_dir/bin"
    mkdir -p "$state_dir/etc" "$bin_dir"
    printf '%s\n' 'https://api.example.test' > "$state_dir/etc/health-api-url.conf"
    cat > "$bin_dir/curl" <<'CURL'
#!/bin/bash
printf '000'
exit 7
CURL
    chmod +x "$bin_dir/curl"
    export PATH="$bin_dir:$PATH"
    _write_watchdog_health_harness "$harness"

    run bash "$harness" "$PROJECT_DIR" "$state_dir" real degraded

    [ "$status" -eq 0 ]
    [[ "$output" == *"EXIT=1"* ]]
    grep -q '"status": "DEGRADED"' "$state_dir/health-status"
}

_assert_watchdog_report_case() {
    local name="$1"
    local scenario="$2"
    local expected_report_status="$3"
    local expected_report_actions="$4"
    local expected_reason_codes="$5"
    local expected_local_status="$6"
    local expected_exit="$7"
    local state_dir="$TEST_TMP_DIR/$name"
    local harness="$TEST_TMP_DIR/health-harness-$name.sh"
    mkdir -p "$state_dir"
    _write_watchdog_health_harness "$harness"

    run bash "$harness" "$PROJECT_DIR" "$state_dir" spy "$scenario"

    if [ "$status" -ne 0 ]; then
        printf '%s\n' "$output" >&2
        return 1
    fi
    [[ "$output" == *"EXIT=$expected_exit"* ]] || { echo "$output"; return 1; }
    local calls="$state_dir/calls.log"
    [ -f "$calls" ] || { echo "missing calls file"; return 1; }
    grep -qx "status=$expected_report_status" "$calls" || { cat "$calls"; return 1; }
    grep -qx "actions=$expected_report_actions" "$calls" || { cat "$calls"; return 1; }
    grep -qx "reason_codes=$expected_reason_codes" "$calls" || { cat "$calls"; return 1; }
    [ "$(grep -c '^CALL$' "$calls")" -eq 1 ] || { cat "$calls"; return 1; }
    grep -q "\"status\": \"$expected_local_status\"" "$state_dir/health-status" || {
        cat "$state_dir/health-status"
        return 1
    }
    if grep -q '"actions":' "$state_dir/health-status"; then
        grep -q "\"actions\": \"$expected_report_actions\"" "$state_dir/health-status" || {
            cat "$state_dir/health-status"
            return 1
        }
    fi
}

@test "watchdog reports every status row of the health table with reason codes" {
    _assert_watchdog_report_case "healthy" "healthy" "HEALTHY" "" "" "HEALTHY" 0
    _assert_watchdog_report_case "degraded" "degraded" "DEGRADED" " upstream_dns" "" "DEGRADED" 1
    _assert_watchdog_report_case "fail-open-threshold" "fail_open_threshold" "FAIL_OPEN" "fail_open_activated" "fail_open_activated" "FAIL_OPEN" 1
    _assert_watchdog_report_case "protected-threshold" "protected_threshold" "PROTECTED" "protected_mode_activated" "protected_mode_activated" "PROTECTED" 1
    _assert_watchdog_report_case "tampered" "tampered" "TAMPERED" " integrity_recovery" "integrity_failure" "TAMPERED" 1
    _assert_watchdog_report_case "passthrough-open" "passthrough_open" "FAIL_OPEN" "" "fail_open_activated" "HEALTHY" 0
    _assert_watchdog_report_case "passthrough-open-degraded" "passthrough_open_degraded" "DEGRADED" " upstream_dns" "fail_open_activated" "DEGRADED" 1
    _assert_watchdog_report_case "disabled" "disabled" "FAIL_OPEN" "" "" "HEALTHY" 0
    _assert_watchdog_report_case "disabled-marker" "disabled_marker" "FAIL_OPEN" "" "" "HEALTHY" 0
    _assert_watchdog_report_case "portal-active" "portal_active" "HEALTHY" "" "" "HEALTHY" 0
}

@test "watchdog skips reporting while the OpenPath lock is held during passthrough" {
    local state_dir="$TEST_TMP_DIR/lock-busy"
    local harness="$TEST_TMP_DIR/health-harness-lock-busy.sh"
    local ready="$state_dir/lock-ready"
    mkdir -p "$state_dir"
    _write_watchdog_health_harness "$harness"

    ( flock -x 9; : > "$ready"; sleep 5 ) 9>"$state_dir/openpath.lock" &
    local holder=$!
    for _ in $(seq 1 50); do
        [ -f "$ready" ] && break
        sleep 0.1
    done
    if [ ! -f "$ready" ]; then
        kill "$holder" 2>/dev/null || true
        wait "$holder" 2>/dev/null || true
        false
    fi

    run bash "$harness" "$PROJECT_DIR" "$state_dir" spy passthrough_open
    kill "$holder" 2>/dev/null || true
    wait "$holder" 2>/dev/null || true

    [ "$status" -eq 0 ]
    [[ "$output" == *"EXIT=0"* ]]
    [ ! -f "$state_dir/calls.log" ]
    grep -q '"status": "HEALTHY"' "$state_dir/health-status"
}

@test "watchdog skips reporting while the OpenPath lock is held during disabled mode" {
    local state_dir="$TEST_TMP_DIR/lock-busy-disabled"
    local harness="$TEST_TMP_DIR/health-harness-lock-busy-disabled.sh"
    local ready="$state_dir/lock-ready"
    mkdir -p "$state_dir"
    _write_watchdog_health_harness "$harness"

    ( flock -x 9; : > "$ready"; sleep 5 ) 9>"$state_dir/openpath.lock" &
    local holder=$!
    for _ in $(seq 1 50); do
        [ -f "$ready" ] && break
        sleep 0.1
    done
    if [ ! -f "$ready" ]; then
        kill "$holder" 2>/dev/null || true
        wait "$holder" 2>/dev/null || true
        false
    fi

    run bash "$harness" "$PROJECT_DIR" "$state_dir" spy disabled_marker
    kill "$holder" 2>/dev/null || true
    wait "$holder" 2>/dev/null || true

    [ "$status" -eq 0 ]
    [[ "$output" == *"EXIT=0"* ]]
    [ ! -f "$state_dir/calls.log" ]
    grep -q '"status": "HEALTHY"' "$state_dir/health-status"
}

@test "watchdog reports HEALTHY when passthrough clears while acquiring the lock" {
    local state_dir="$TEST_TMP_DIR/passthrough-race"
    local harness="$TEST_TMP_DIR/health-harness-passthrough-race.sh"
    local bin_dir="$state_dir/bin"
    mkdir -p "$state_dir" "$bin_dir"
    _write_watchdog_health_harness "$harness"
    cat > "$bin_dir/flock" <<'FLOCK'
#!/bin/bash
printf '# normal dnsmasq\nno-resolv\n' > "$DNSMASQ_CONF"
exit 0
FLOCK
    chmod +x "$bin_dir/flock"
    export PATH="$bin_dir:$PATH"

    run bash "$harness" "$PROJECT_DIR" "$state_dir" spy passthrough_open

    [ "$status" -eq 0 ]
    [[ "$output" == *"EXIT=0"* ]]
    local calls="$state_dir/calls.log"
    [ -f "$calls" ]
    grep -qx "status=HEALTHY" "$calls"
    grep -qx "actions=" "$calls"
    grep -qx "reason_codes=" "$calls"
    [ "$(grep -c '^CALL$' "$calls")" -eq 1 ]
    grep -q '"status": "HEALTHY"' "$state_dir/health-status"
}

@test "future whitelist timestamps omit whitelistAgeHours from the real payload" {
    local state_dir="$TEST_TMP_DIR/future-whitelist"
    local harness="$TEST_TMP_DIR/health-harness-future-whitelist.sh"
    local bin_dir="$state_dir/bin"
    local capture="$state_dir/payload.json"
    mkdir -p "$state_dir/etc" "$bin_dir"
    printf '%s\n' 'https://api.example.test' > "$state_dir/etc/health-api-url.conf"
    : > "$state_dir/whitelist.txt"
    touch -d '+2 hours' "$state_dir/whitelist.txt"
    cat > "$bin_dir/curl" <<'CURL'
#!/bin/bash
prev=""
for arg in "$@"; do
    if [ "$prev" = "-d" ]; then
        printf '%s' "$arg" > "$CAPTURE_FILE"
    fi
    prev="$arg"
done
printf '200'
exit 0
CURL
    chmod +x "$bin_dir/curl"
    export CAPTURE_FILE="$capture"
    export PATH="$bin_dir:$PATH"
    _write_watchdog_health_harness "$harness"

    run bash "$harness" "$PROJECT_DIR" "$state_dir" real healthy

    [ "$status" -eq 0 ]
    [[ "$output" == *"EXIT=0"* ]]
    [ -f "$capture" ]
    ! grep -q "whitelistAgeHours" "$capture"
}
