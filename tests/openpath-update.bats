#!/usr/bin/env bats
################################################################################
# openpath-update.bats - Tests for scripts/runtime/openpath-update.sh
################################################################################

load 'test_helper'

@test "validate_whitelist_content accepts disabled whitelist content below minimum domain threshold" {
    local whitelist_file="$TEST_TMP_DIR/disabled-whitelist.txt"
    local helper_script="$TEST_TMP_DIR/run-validate-whitelist.sh"
    cat > "$whitelist_file" <<'EOF'
#DESACTIVADO

## WHITELIST
google.com
EOF

    cat > "$helper_script" <<'EOF'
#!/bin/bash
set -euo pipefail

project_dir="$1"
whitelist_file="$2"
extracted_script="${TMPDIR:-/tmp}/openpath-update-validate.$$.$RANDOM.sh"

log_warn() { :; }

cp "$project_dir/linux/lib/openpath-update-whitelist.sh" "$extracted_script"
source "$extracted_script"

MIN_VALID_DOMAINS=5
MAX_DOMAINS=500

validate_whitelist_content "$whitelist_file"
EOF
    chmod +x "$helper_script"

    run "$helper_script" "$PROJECT_DIR" "$whitelist_file"

    [ "$status" -eq 0 ]
}

@test "validate_whitelist_content accepts structured whitelist content below minimum domain threshold" {
    local whitelist_file="$TEST_TMP_DIR/structured-whitelist.txt"
    local helper_script="$TEST_TMP_DIR/run-validate-structured-whitelist.sh"
    cat > "$whitelist_file" <<'EOF'
## WHITELIST
google.com
github.com
mozilla.org
wikipedia.org
EOF

    cat > "$helper_script" <<'EOF'
#!/bin/bash
set -euo pipefail

project_dir="$1"
whitelist_file="$2"
extracted_script="${TMPDIR:-/tmp}/openpath-update-validate.$$.$RANDOM.sh"

log_warn() { :; }

cp "$project_dir/linux/lib/openpath-update-whitelist.sh" "$extracted_script"
source "$extracted_script"

MIN_VALID_DOMAINS=5
MAX_DOMAINS=500

validate_whitelist_content "$whitelist_file"
EOF
    chmod +x "$helper_script"

    run "$helper_script" "$PROJECT_DIR" "$whitelist_file"

    [ "$status" -eq 0 ]
}

@test "validate_whitelist_content accepts a structured whitelist whose only rule is localhost" {
    local whitelist_file="$TEST_TMP_DIR/localhost-whitelist.txt"
    local helper_script="$TEST_TMP_DIR/run-validate-localhost-whitelist.sh"
    cat > "$whitelist_file" <<'EOF'
## WHITELIST
localhost
EOF

    cat > "$helper_script" <<'EOF'
#!/bin/bash
set -euo pipefail

project_dir="$1"
whitelist_file="$2"
extracted_script="${TMPDIR:-/tmp}/openpath-update-validate-localhost.$$.$RANDOM.sh"

log_warn() { :; }

cp "$project_dir/linux/lib/openpath-update-whitelist.sh" "$extracted_script"
source "$extracted_script"

MIN_VALID_DOMAINS=5
MAX_DOMAINS=500

validate_whitelist_content "$whitelist_file"
EOF
    chmod +x "$helper_script"

    run "$helper_script" "$PROJECT_DIR" "$whitelist_file"

    [ "$status" -eq 0 ]
}

@test "validate_whitelist_content accepts a structured whitelist whose only rule is file://" {
    local whitelist_file="$TEST_TMP_DIR/local-content-whitelist.txt"
    local helper_script="$TEST_TMP_DIR/run-validate-local-content-whitelist.sh"
    cat > "$whitelist_file" <<'EOF'
## WHITELIST
file://
EOF

    cat > "$helper_script" <<'EOF'
#!/bin/bash
set -euo pipefail

project_dir="$1"
whitelist_file="$2"
extracted_script="${TMPDIR:-/tmp}/openpath-update-validate-local-content.$$.$RANDOM.sh"

log_warn() { :; }

cp "$project_dir/linux/lib/openpath-update-whitelist.sh" "$extracted_script"
source "$extracted_script"

MIN_VALID_DOMAINS=5
MAX_DOMAINS=500

validate_whitelist_content "$whitelist_file"
EOF
    chmod +x "$helper_script"

    run "$helper_script" "$PROJECT_DIR" "$whitelist_file"

    [ "$status" -eq 0 ]
}

@test "validate_whitelist_content rejects zero-domain content without integer expression errors" {
    local whitelist_file="$TEST_TMP_DIR/empty-whitelist.txt"
    local helper_script="$TEST_TMP_DIR/run-validate-empty-whitelist.sh"
    cat > "$whitelist_file" <<'EOF'
not a domain
EOF

    cat > "$helper_script" <<'EOF'
#!/bin/bash
set -euo pipefail

project_dir="$1"
whitelist_file="$2"
extracted_script="${TMPDIR:-/tmp}/openpath-update-validate.$$.$RANDOM.sh"

log_warn() { printf '%s\n' "$*"; }

cp "$project_dir/linux/lib/openpath-update-whitelist.sh" "$extracted_script"
source "$extracted_script"

MIN_VALID_DOMAINS=5
MAX_DOMAINS=500

validate_whitelist_content "$whitelist_file"
EOF
    chmod +x "$helper_script"

    run "$helper_script" "$PROJECT_DIR" "$whitelist_file"

    [ "$status" -ne 0 ]
    [[ "$output" == *"Downloaded whitelist does not look valid"* ]]
    [[ "$output" != *"integer expression expected"* ]]
}

@test "main falls back to permissive mode when firewall activation fails after DNS recovery" {
    local helper_script="$TEST_TMP_DIR/run-main-firewall-fallback.sh"
    local state_dir="$TEST_TMP_DIR/update-state"

    mkdir -p "$state_dir"

    cat > "$helper_script" <<'EOF'
#!/bin/bash
set -uo pipefail

project_dir="$1"
state_dir="$2"
extracted_script="$state_dir/openpath-update-main.sh"

export WHITELIST_FILE="$state_dir/whitelist.txt"
export DNSMASQ_CONF="$state_dir/openpath.conf"
export DNSMASQ_CONF_HASH="$state_dir/openpath.conf.hash"
export BROWSER_POLICIES_HASH="$state_dir/browser.hash"
export SYSTEM_DISABLED_FLAG="$state_dir/system-disabled.flag"
export INSTALL_DIR="$state_dir/install"
export LOG_FILE="$state_dir/openpath.log"

mkdir -p "$state_dir"
: > "$WHITELIST_FILE"
: > "$DNSMASQ_CONF"
mkdir -p "$INSTALL_DIR/lib"
cp "$project_dir/linux/lib/common.sh" "$INSTALL_DIR/lib/"
: > "$INSTALL_DIR/VERSION"
: > "$INSTALL_DIR/lib/defaults.conf"

source "$project_dir/linux/lib/common.sh"

activate_calls=0
deactivate_calls=0

log() { echo "$1"; }
log_warn() { echo "$1"; }
init_directories() { :; }
detect_primary_dns() { echo "8.8.8.8"; }
publish_captive_portal_domains() { :; }
check_captive_portal() { return 1; }
download_whitelist() { return 0; }
check_emergency_disable() { return 1; }
parse_whitelist_sections() { :; }
check_firewall_status() { echo "inactive"; }
save_checkpoint() { :; }
generate_dnsmasq_config() { :; }
require_openpath_request_setup_complete() { :; }
generate_chromium_policies() { :; }
get_policies_hash() { echo "policies-hash"; }
has_config_changed() { return 0; }
restart_dnsmasq() { return 0; }
verify_dns() { return 0; }
activate_firewall() { activate_calls=$((activate_calls + 1)); return 1; }
deactivate_firewall() { deactivate_calls=$((deactivate_calls + 1)); echo "deactivate_firewall called"; return 0; }
cleanup_system() { :; }
flush_connections() { :; }
force_browser_close() { :; }
sha256sum() { printf 'deadbeef  %s\n' "$1"; }

{
    cat "$project_dir/linux/lib/openpath-update-runtime.sh"
    awk '/^main\(\) \{/,/^}/' \
        "$project_dir/linux/scripts/runtime/openpath-update.sh"
} > "$extracted_script"
source "$extracted_script"

main

printf 'activate_calls=%s\n' "$activate_calls"
printf 'deactivate_calls=%s\n' "$deactivate_calls"
EOF
    chmod +x "$helper_script"

    run "$helper_script" "$PROJECT_DIR" "$state_dir"

    [ "$status" -eq 0 ]
    [[ "$output" == *"activate_calls=1"* ]]
    [[ "$output" == *"deactivate_calls=1"* ]]
}

@test "openpath update processes runtime dependency queue before dnsmasq render" {
    local helper_script="$TEST_TMP_DIR/run-main-runtime-dependency-order.sh"
    local state_dir="$TEST_TMP_DIR/update-runtime-dependency-state"

    mkdir -p "$state_dir"

    cat > "$helper_script" <<'EOF'
#!/bin/bash
set -uo pipefail

project_dir="$1"
state_dir="$2"
extracted_script="$state_dir/openpath-update-main.sh"

export WHITELIST_FILE="$state_dir/whitelist.txt"
export DNSMASQ_CONF="$state_dir/openpath.conf"
export DNSMASQ_CONF_HASH="$state_dir/openpath.conf.hash"
export BROWSER_POLICIES_HASH="$state_dir/browser.hash"
export SYSTEM_DISABLED_FLAG="$state_dir/system-disabled.flag"
export INSTALL_DIR="$state_dir/install"
export LOG_FILE="$state_dir/openpath.log"

mkdir -p "$state_dir" "$INSTALL_DIR/lib"
cat > "$WHITELIST_FILE" <<'WHITELIST'
## WHITELIST
allowed.example
WHITELIST
: > "$DNSMASQ_CONF"
cp "$project_dir/linux/lib/common.sh" "$INSTALL_DIR/lib/"
: > "$INSTALL_DIR/VERSION"
: > "$INSTALL_DIR/lib/defaults.conf"

source "$project_dir/linux/lib/common.sh"

events=()
log() { :; }
log_warn() { echo "$1"; }
init_directories() { :; }
detect_primary_dns() { echo "8.8.8.8"; }
publish_captive_portal_domains() { :; }
get_captive_portal_state() { echo "CLEAR"; }
download_whitelist() { return 0; }
check_emergency_disable() { return 1; }
parse_whitelist_sections() { events+=("parse"); WHITELIST_DOMAINS=("allowed.example"); BLOCKED_SUBDOMAINS=(); }
process_runtime_dependency_queue() { events+=("queue"); }
check_firewall_status() { echo "active"; }
save_checkpoint() { :; }
generate_dnsmasq_config() { events+=("dns"); }
sync_runtime_browser_integrations() { :; }
get_policies_hash() { echo "policies-hash"; }
has_config_changed() { return 1; }
restart_dnsmasq() { events+=("restart"); return 0; }
verify_dns() { return 0; }
activate_firewall() { :; }
deactivate_firewall() { :; }
cleanup_system() { :; }
flush_connections() { :; }
force_browser_close() { :; }
sha256sum() { printf 'deadbeef  %s\n' "$1"; }

{
    cat "$project_dir/linux/lib/openpath-update-runtime.sh"
    awk '/^main\(\) \{/,/^}/' \
        "$project_dir/linux/scripts/runtime/openpath-update.sh"
} > "$extracted_script"
source "$extracted_script"

main
printf '%s\n' "${events[*]}"
EOF
    chmod +x "$helper_script"

    run "$helper_script" "$PROJECT_DIR" "$state_dir"

    [ "$status" -eq 0 ]
    [[ "$output" == *"parse queue dns"* ]]
}

@test "openpath update marks runtime dependency overlay applied on reload or unchanged config, not on restart failure" {
    local helper_script="$TEST_TMP_DIR/run-main-runtime-dependency-mark.sh"
    local state_dir="$TEST_TMP_DIR/update-runtime-dependency-mark-state"

    mkdir -p "$state_dir"

    cat > "$helper_script" <<'EOF'
#!/bin/bash
set -uo pipefail

project_dir="$1"
state_dir="$2"
config_changed="$3"
restart_result="$4"
extracted_script="$state_dir/openpath-update-main.sh"

export VAR_STATE_DIR="$state_dir/var/lib/openpath"
export RUNTIME_DEPENDENCY_QUEUE_DIR="$VAR_STATE_DIR/runtime-dependency-queue"
export RUNTIME_DEPENDENCY_OVERLAY_FILE="$VAR_STATE_DIR/runtime-dependency-overlay.json"
export WHITELIST_FILE="$state_dir/whitelist.txt"
export DNSMASQ_CONF="$state_dir/openpath.conf"
export DNSMASQ_CONF_HASH="$state_dir/openpath.conf.hash"
export BROWSER_POLICIES_HASH="$state_dir/browser.hash"
export SYSTEM_DISABLED_FLAG="$state_dir/system-disabled.flag"
export INSTALL_DIR="$state_dir/install"
export LOG_FILE="$state_dir/openpath.log"

rm -rf "$state_dir"
mkdir -p "$RUNTIME_DEPENDENCY_QUEUE_DIR" "$INSTALL_DIR/lib" "$INSTALL_DIR/libexec"
chmod 1733 "$RUNTIME_DEPENDENCY_QUEUE_DIR"
cat > "$WHITELIST_FILE" <<'WHITELIST'
## WHITELIST
allowed.example
WHITELIST
: > "$DNSMASQ_CONF"
cp "$project_dir/linux/lib/common.sh" "$INSTALL_DIR/lib/"
cp "$(openpath_native_host_binary)" "$INSTALL_DIR/openpath-native-host"
: > "$INSTALL_DIR/VERSION"
: > "$INSTALL_DIR/lib/defaults.conf"

source "$project_dir/linux/lib/common.sh"
source "$project_dir/linux/lib/runtime-dependency-policy.sh"
source "$project_dir/linux/lib/runtime-dependency-overlay.sh"
source "$project_dir/linux/lib/runtime-dependency-queue.sh"

write_runtime_dependency_queue_request "allowed.example" "cdn.example" "fetch" >/dev/null

{
    cat "$project_dir/linux/lib/openpath-update-runtime.sh"
    awk '/^main\(\) \{/,/^}/' \
        "$project_dir/linux/scripts/runtime/openpath-update.sh"
} > "$extracted_script"
source "$extracted_script"

events=()
log() { :; }
log_warn() { echo "$1"; }
init_directories() { :; }
detect_primary_dns() { echo "8.8.8.8"; }
publish_captive_portal_domains() { :; }
get_captive_portal_state() { echo "CLEAR"; }
download_whitelist() { return 0; }
check_emergency_disable() { return 1; }
parse_whitelist_sections() { WHITELIST_DOMAINS=("allowed.example"); BLOCKED_SUBDOMAINS=(); }
check_firewall_status() { echo "active"; }
save_checkpoint() { :; }
generate_dnsmasq_config() { events+=("dns"); }
sync_runtime_browser_integrations() { :; }
get_policies_hash() { echo "policies-hash"; }
has_config_changed() { return "$config_changed"; }
restart_dnsmasq() { events+=("restart"); return "$restart_result"; }
verify_dns() { return 0; }
activate_firewall() { :; }
deactivate_firewall() { :; }
cleanup_system() { events+=("cleanup"); }
flush_connections() { :; }
force_browser_close() { :; }
sha256sum() { printf 'deadbeef  %s\n' "$1"; }

main

python3 - "$RUNTIME_DEPENDENCY_OVERLAY_FILE" <<'PY'
import json, sys
data = json.load(open(sys.argv[1]))
print(f"gen={data['generation']} applied={data['appliedGeneration']}")
PY
printf 'events=%s\n' "${events[*]}"
EOF
    chmod +x "$helper_script"

    # Case 1: config changed and restart_dnsmasq fails -> appliedGeneration remains 0
    run "$helper_script" "$PROJECT_DIR" "$state_dir-fail" 0 1
    [ "$status" -eq 0 ]
    [[ "$output" == *"gen=1 applied=0"* ]]
    [[ "$output" == *"events=dns restart cleanup"* ]]

    # Case 2: config changed and restart_dnsmasq succeeds -> appliedGeneration advances to 1
    run "$helper_script" "$PROJECT_DIR" "$state_dir-reload" 0 0
    [ "$status" -eq 0 ]
    [[ "$output" == *"gen=1 applied=1"* ]]
    [[ "$output" == *"events=dns restart"* ]]

    # Case 3: config unchanged -> appliedGeneration advances to 1 without restarting
    run "$helper_script" "$PROJECT_DIR" "$state_dir-unchanged" 1 0
    [ "$status" -eq 0 ]
    [[ "$output" == *"gen=1 applied=1"* ]]
    [[ "$output" == *"events=dns"* ]]
    [[ "$output" != *"restart"* ]]
}

@test "main keeps enforcement path when captive portal state is NO_NETWORK" {
    local helper_script="$TEST_TMP_DIR/run-main-no-network.sh"
    local state_dir="$TEST_TMP_DIR/update-state-no-network"

    mkdir -p "$state_dir"

    cat > "$helper_script" <<'EOF'
#!/bin/bash
set -uo pipefail

project_dir="$1"
state_dir="$2"
extracted_script="$state_dir/openpath-update-main.sh"

export WHITELIST_FILE="$state_dir/whitelist.txt"
export DNSMASQ_CONF="$state_dir/openpath.conf"
export DNSMASQ_CONF_HASH="$state_dir/openpath.conf.hash"
export BROWSER_POLICIES_HASH="$state_dir/browser.hash"
export SYSTEM_DISABLED_FLAG="$state_dir/system-disabled.flag"
export INSTALL_DIR="$state_dir/install"
export LOG_FILE="$state_dir/openpath.log"

mkdir -p "$state_dir"
: > "$WHITELIST_FILE"
: > "$DNSMASQ_CONF"
mkdir -p "$INSTALL_DIR/lib"
cp "$project_dir/linux/lib/common.sh" "$INSTALL_DIR/lib/"
: > "$INSTALL_DIR/VERSION"
: > "$INSTALL_DIR/lib/defaults.conf"

source "$project_dir/linux/lib/common.sh"

activate_calls=0
deactivate_calls=0
download_calls=0

log() { echo "$1"; }
log_warn() { echo "$1"; }
init_directories() { :; }
detect_primary_dns() { echo "8.8.8.8"; }
publish_captive_portal_domains() { :; }
get_captive_portal_state() { echo "NO_NETWORK"; }
download_whitelist() { download_calls=$((download_calls + 1)); return 0; }
check_emergency_disable() { return 1; }
parse_whitelist_sections() { :; }
check_firewall_status() { echo "active"; }
save_checkpoint() { :; }
generate_dnsmasq_config() { :; }
generate_chromium_policies() { :; }
sync_firefox_managed_extension_policy() { :; }
get_policies_hash() { echo "policies-hash"; }
has_config_changed() { return 0; }
restart_dnsmasq() { return 0; }
verify_dns() { return 0; }
activate_firewall() { activate_calls=$((activate_calls + 1)); return 0; }
deactivate_firewall() { deactivate_calls=$((deactivate_calls + 1)); echo "deactivate_firewall called"; return 0; }
cleanup_system() { echo "cleanup_system called"; }
flush_connections() { :; }
force_browser_close() { :; }
sha256sum() { printf 'deadbeef  %s\n' "$1"; }

{
    cat "$project_dir/linux/lib/openpath-update-runtime.sh"
    awk '/^main\(\) \{/,/^}/' \
        "$project_dir/linux/scripts/runtime/openpath-update.sh"
} > "$extracted_script"
source "$extracted_script"

main

printf 'activate_calls=%s\n' "$activate_calls"
printf 'deactivate_calls=%s\n' "$deactivate_calls"
printf 'download_calls=%s\n' "$download_calls"
EOF
    chmod +x "$helper_script"

    run "$helper_script" "$PROJECT_DIR" "$state_dir"

    [ "$status" -eq 0 ]
    [[ "$output" == *"download_calls=1"* ]]
    [[ "$output" == *"activate_calls=0"* ]]
    [[ "$output" == *"deactivate_calls=0"* ]]
    [[ "$output" != *"cleanup_system called"* ]]
}

@test "cleanup_system preserves Firefox managed extension baseline through reactivation" {
    local helper_script="$TEST_TMP_DIR/run-cleanup-reactivation-firefox.sh"
    local state_dir="$TEST_TMP_DIR/update-state"

    mkdir -p "$state_dir"

    cat > "$helper_script" <<'EOF'
#!/bin/bash
set -euo pipefail

project_dir="$1"
state_dir="$2"
cleanup_script="$state_dir/openpath-update-cleanup.sh"

export CONFIG_DIR="$state_dir/config"
export INSTALL_DIR="$state_dir/install"
export FIREFOX_POLICIES="$state_dir/firefox/policies/policies.json"
export CHROMIUM_POLICIES_BASE="$state_dir/chromium/policies/managed"
export FIREFOX_EXTENSIONS_ROOT="$state_dir/share/mozilla/extensions"
export DNSMASQ_CONF="$state_dir/openpath.conf"
export DNSMASQ_CONF_HASH="$state_dir/openpath.conf.hash"
export BROWSER_POLICIES_HASH="$state_dir/browser.hash"
export PRIMARY_DNS="8.8.8.8"
export LOG_FILE="$state_dir/openpath.log"

mkdir -p "$CONFIG_DIR" "$INSTALL_DIR/lib" "$(dirname "$FIREFOX_POLICIES")" "$CHROMIUM_POLICIES_BASE" "$FIREFOX_EXTENSIONS_ROOT"

log() { :; }
deactivate_firewall() { :; }
flush_connections() { :; }
systemctl() { :; }

source "$project_dir/linux/lib/browser.sh"
source "$project_dir/linux/lib/common.sh"

add_extension_to_policies \
  "openpath-block-monitor@openpath" \
  "$state_dir/openpath.xpi" \
  "https://downloads.example/openpath-managed.xpi"

cp "$project_dir/linux/lib/openpath-update-runtime.sh" "$cleanup_script"
source "$cleanup_script"

cleanup_system

python3 - <<PYEOF
import json

with open("$FIREFOX_POLICIES", "r", encoding="utf-8") as fh:
    policies = json.load(fh)

policy_root = policies["policies"]
assert "openpath-block-monitor@openpath" in policy_root.get("ExtensionSettings", {})
assert "https://downloads.example/openpath-managed.xpi" not in policy_root.get("Extensions", {}).get("Install", [])
assert "openpath-block-monitor@openpath" in policy_root.get("Extensions", {}).get("Locked", [])
assert "WebsiteFilter" not in policy_root
assert "SearchEngines" not in policy_root
# Fail-open relaxes OpenPath's own firewall/dnsmasq enforcement but deliberately
# leaves the Firefox managed-extension policy intact: cleanup_browser_policies only
# clears Chromium policy files, so the managed extension and its DNS/SafeMode
# hardening baseline persist (the locked DoH-off is benign once dnsmasq is in
# passthrough, and prevents the browser from bypassing system DNS).
assert policy_root.get("DNSOverHTTPS", {}).get("Locked") is True, policy_root.get("DNSOverHTTPS")
PYEOF
EOF
    chmod +x "$helper_script"

    run "$helper_script" "$PROJECT_DIR" "$state_dir"

    [ "$status" -eq 0 ]
}

@test "openpath-update reuses shared fail-open transition and runtime reconciliation helpers" {
    run grep -n "enter_fail_open_mode" "$PROJECT_DIR/linux/lib/openpath-update-runtime.sh"
    [ "$status" -eq 0 ]

    run grep -n "build_runtime_reconciliation_plan" "$PROJECT_DIR/linux/scripts/runtime/openpath-update.sh"
    [ "$status" -eq 0 ]

    run grep -n "apply_runtime_reconciliation_plan" "$PROJECT_DIR/linux/scripts/runtime/openpath-update.sh"
    [ "$status" -eq 0 ]
}

@test "openpath-update extracts browser integration synchronization into a dedicated helper" {
    run grep -n "sync_runtime_browser_integrations()" "$PROJECT_DIR/linux/lib/openpath-update-runtime.sh"
    [ "$status" -eq 0 ]
}

@test "openpath-update extracts captive portal preflight into explicit decision helpers" {
    run grep -n "resolve_captive_portal_preflight()" "$PROJECT_DIR/linux/lib/openpath-update-runtime.sh"
    [ "$status" -eq 0 ]

    run grep -n "apply_captive_portal_preflight()" "$PROJECT_DIR/linux/lib/openpath-update-runtime.sh"
    [ "$status" -eq 0 ]
}

@test "openpath-update extracts whitelist download fallback into explicit decision helpers" {
    run grep -n "resolve_whitelist_download_plan()" "$PROJECT_DIR/linux/lib/openpath-update-runtime.sh"
    [ "$status" -eq 0 ]

    run grep -n "apply_whitelist_download_plan()" "$PROJECT_DIR/linux/lib/openpath-update-runtime.sh"
    [ "$status" -eq 0 ]
}

@test "fail-safe whitelist expiry falls back before writing stale loopback upstream" {
    local helper_script="$TEST_TMP_DIR/run-fail-safe-upstream.sh"
    local state_dir="$TEST_TMP_DIR/fail-safe-upstream"

    mkdir -p "$state_dir"

    cat > "$helper_script" <<'EOF'
#!/bin/bash
set -euo pipefail

project_dir="$1"
state_dir="$2"

export DNSMASQ_CONF="$state_dir/openpath.conf"
export DNSMASQ_CONF_HASH="$state_dir/openpath.conf.hash"
export WHITELIST_MAX_AGE_HOURS="24"
export PRIMARY_DNS="127.0.0.1"
export OPENPATH_FALLBACK_DNS="9.9.9.9"

log() { :; }
log_warn() { :; }
systemctl() { :; }
append_fail_safe_allow_domain() { :; }

source "$project_dir/linux/lib/common.sh"
source "$project_dir/linux/lib/dns.sh"
source "$project_dir/linux/lib/openpath-update-runtime.sh"

set +e
apply_whitelist_download_plan fail_safe 30 0 updates.openpath.local
status=$?
set -e

printf 'status=%s\n' "$status"
cat "$DNSMASQ_CONF"
EOF
    chmod +x "$helper_script"

    run "$helper_script" "$PROJECT_DIR" "$state_dir"

    [ "$status" -eq 0 ]
    [[ "$output" == *"status=1"* ]]
    [[ "$output" == *"server=9.9.9.9"* ]]
    [[ "$output" != *"server=127.0.0.1"* ]]
}

@test "openpath-update relies on shared get_url_host from common.sh" {
    run grep -n "^get_url_host()" "$PROJECT_DIR/linux/scripts/runtime/openpath-update.sh"
    [ "$status" -ne 0 ]
}

@test "runtime dependency queue writes valid dependency into overlay" {
    source "$PROJECT_DIR/linux/lib/common.sh"
    source "$PROJECT_DIR/linux/lib/runtime-dependency-policy.sh"
    source "$PROJECT_DIR/linux/lib/runtime-dependency-overlay.sh"
    source "$PROJECT_DIR/linux/lib/runtime-dependency-queue.sh"

    export VAR_STATE_DIR="$TEST_TMP_DIR/var/lib/openpath"
    export RUNTIME_DEPENDENCY_QUEUE_DIR="$VAR_STATE_DIR/runtime-dependency-queue"
    export RUNTIME_DEPENDENCY_OVERLAY_FILE="$VAR_STATE_DIR/runtime-dependency-overlay.json"
    mkdir -p "$RUNTIME_DEPENDENCY_QUEUE_DIR"
    chmod 1733 "$RUNTIME_DEPENDENCY_QUEUE_DIR"

    WHITELIST_DOMAINS=("allowed.example")
    BLOCKED_SUBDOMAINS=()
    write_runtime_dependency_queue_request "allowed.example" "cdn.example" "fetch"

    run process_runtime_dependency_queue

    [ "$status" -eq 0 ]
    [[ "$output" == *"processed=1"* ]]
    grep -q '"dependencyHost": "cdn.example"' "$RUNTIME_DEPENDENCY_OVERLAY_FILE"
}

@test "runtime dependency overlay tracks content and applied generations" {
    source "$PROJECT_DIR/linux/lib/common.sh"
    source "$PROJECT_DIR/linux/lib/runtime-dependency-policy.sh"
    source "$PROJECT_DIR/linux/lib/runtime-dependency-overlay.sh"
    source "$PROJECT_DIR/linux/lib/runtime-dependency-queue.sh"

    export VAR_STATE_DIR="$TEST_TMP_DIR/var/lib/openpath"
    export RUNTIME_DEPENDENCY_QUEUE_DIR="$VAR_STATE_DIR/runtime-dependency-queue"
    export RUNTIME_DEPENDENCY_OVERLAY_FILE="$VAR_STATE_DIR/runtime-dependency-overlay.json"
    mkdir -p "$RUNTIME_DEPENDENCY_QUEUE_DIR"
    chmod 1733 "$RUNTIME_DEPENDENCY_QUEUE_DIR"

    WHITELIST_DOMAINS=("allowed.example")
    BLOCKED_SUBDOMAINS=()

    write_runtime_dependency_queue_request "allowed.example" "cdn-one.example" "fetch"
    run process_runtime_dependency_queue
    [ "$status" -eq 0 ]

    run python3 - "$RUNTIME_DEPENDENCY_OVERLAY_FILE" <<'PY'
import json, sys
data = json.load(open(sys.argv[1]))
assert data["generation"] == 1, data
assert data["appliedGeneration"] == 0, data
PY
    [ "$status" -eq 0 ]

    # A net-new dependency bumps the content generation and preserves the applied one.
    write_runtime_dependency_queue_request "allowed.example" "cdn-two.example" "script"
    run process_runtime_dependency_queue
    [ "$status" -eq 0 ]

    run python3 - "$RUNTIME_DEPENDENCY_OVERLAY_FILE" <<'PY'
import json, sys
data = json.load(open(sys.argv[1]))
assert data["generation"] == 2, data
assert data["appliedGeneration"] == 0, data
PY
    [ "$status" -eq 0 ]

    run mark_runtime_dependency_overlay_applied
    [ "$status" -eq 0 ]

    run python3 - "$RUNTIME_DEPENDENCY_OVERLAY_FILE" <<'PY'
import json, sys
data = json.load(open(sys.argv[1]))
assert data["generation"] == 2, data
assert data["appliedGeneration"] == 2, data
PY
    [ "$status" -eq 0 ]

    # Marking an already-applied overlay is a no-op.
    run mark_runtime_dependency_overlay_applied
    [ "$status" -eq 0 ]

    run python3 - "$RUNTIME_DEPENDENCY_OVERLAY_FILE" <<'PY'
import json, sys
data = json.load(open(sys.argv[1]))
assert data["generation"] == 2, data
assert data["appliedGeneration"] == 2, data
PY
    [ "$status" -eq 0 ]
}

@test "runtime dependency overlay prunes expired and blocked entries" {
    source "$PROJECT_DIR/linux/lib/common.sh"
    source "$PROJECT_DIR/linux/lib/runtime-dependency-policy.sh"
    source "$PROJECT_DIR/linux/lib/runtime-dependency-overlay.sh"

    export VAR_STATE_DIR="$TEST_TMP_DIR/var/lib/openpath"
    export RUNTIME_DEPENDENCY_OVERLAY_FILE="$VAR_STATE_DIR/runtime-dependency-overlay.json"
    mkdir -p "$VAR_STATE_DIR"
    cat > "$RUNTIME_DEPENDENCY_OVERLAY_FILE" <<'JSON'
{"version":1,"entries":[
  {"anchorHost":"allowed.example","dependencyHost":"cdn.example","requestTypes":["fetch"],"firstSeen":"2099-01-01T00:00:00Z","lastSeen":"2099-01-01T00:00:00Z","expiresAt":"2099-01-02T00:00:00Z","source":"firefox-webrequest-local"},
  {"anchorHost":"allowed.example","dependencyHost":"blocked.example","requestTypes":["script"],"firstSeen":"2099-01-01T00:00:00Z","lastSeen":"2099-01-01T00:00:00Z","expiresAt":"2099-01-02T00:00:00Z","source":"firefox-webrequest-local"}
]}
JSON
    WHITELIST_DOMAINS=("allowed.example")
    BLOCKED_SUBDOMAINS=("blocked.example")

    run get_runtime_dependency_domains --prune

    [ "$status" -eq 0 ]
    [[ "$output" == *"cdn.example"* ]]
    [[ "$output" != *"blocked.example"* ]]
}

@test "runtime dependency queue rejects or quarantines malformed and unsafe artifacts without losing new files" {
    source "$PROJECT_DIR/linux/lib/common.sh"
    source "$PROJECT_DIR/linux/lib/runtime-dependency-policy.sh"
    source "$PROJECT_DIR/linux/lib/runtime-dependency-overlay.sh"
    source "$PROJECT_DIR/linux/lib/runtime-dependency-queue.sh"

    export VAR_STATE_DIR="$TEST_TMP_DIR/var/lib/openpath"
    export RUNTIME_DEPENDENCY_QUEUE_DIR="$VAR_STATE_DIR/runtime-dependency-queue"
    export RUNTIME_DEPENDENCY_REJECTED_DIR="$VAR_STATE_DIR/runtime-dependency-rejected"
    export RUNTIME_DEPENDENCY_OVERLAY_FILE="$VAR_STATE_DIR/runtime-dependency-overlay.json"
    mkdir -p "$RUNTIME_DEPENDENCY_QUEUE_DIR"
    chmod 1733 "$RUNTIME_DEPENDENCY_QUEUE_DIR"
    printf '{bad json}\n' > "$RUNTIME_DEPENDENCY_QUEUE_DIR/bad.json"
    printf '{"anchorHost":"allowed.example","dependencyHost":"cdn.example","requestType":"fetch","url":"https://cdn.example/private"}\n' > "$RUNTIME_DEPENDENCY_QUEUE_DIR/sensitive.json"
    mkdir "$RUNTIME_DEPENDENCY_QUEUE_DIR/not-a-file.json"
    ln -s /etc/passwd "$RUNTIME_DEPENDENCY_QUEUE_DIR/link.json"
    dd if=/dev/zero of="$RUNTIME_DEPENDENCY_QUEUE_DIR/too-large.json" bs=5000 count=1 2>/dev/null

    WHITELIST_DOMAINS=("allowed.example")
    BLOCKED_SUBDOMAINS=()

    run process_runtime_dependency_queue

    [ "$status" -eq 0 ]
    [[ "$output" == *"rejected="* ]]
    [ ! -e "$RUNTIME_DEPENDENCY_QUEUE_DIR/bad.json" ]
    [ ! -e "$RUNTIME_DEPENDENCY_QUEUE_DIR/sensitive.json" ]
    [ ! -e "$RUNTIME_DEPENDENCY_QUEUE_DIR/not-a-file.json" ]
    [ ! -e "$RUNTIME_DEPENDENCY_QUEUE_DIR/link.json" ]
    [ ! -e "$RUNTIME_DEPENDENCY_QUEUE_DIR/too-large.json" ]
}

@test "runtime dependency queue processes a bounded batch and leaves overflow for convergence" {
    source "$PROJECT_DIR/linux/lib/common.sh"
    source "$PROJECT_DIR/linux/lib/runtime-dependency-policy.sh"
    source "$PROJECT_DIR/linux/lib/runtime-dependency-overlay.sh"
    source "$PROJECT_DIR/linux/lib/runtime-dependency-queue.sh"

    export VAR_STATE_DIR="$TEST_TMP_DIR/var/lib/openpath"
    export RUNTIME_DEPENDENCY_QUEUE_DIR="$VAR_STATE_DIR/runtime-dependency-queue"
    export RUNTIME_DEPENDENCY_OVERLAY_FILE="$VAR_STATE_DIR/runtime-dependency-overlay.json"
    export OPENPATH_RUNTIME_DEPENDENCY_QUEUE_PROCESS_LIMIT=2
    mkdir -p "$RUNTIME_DEPENDENCY_QUEUE_DIR"
    chmod 1733 "$RUNTIME_DEPENDENCY_QUEUE_DIR"

    WHITELIST_DOMAINS=("allowed.example")
    BLOCKED_SUBDOMAINS=()
    write_runtime_dependency_queue_request "allowed.example" "cdn1.example" "fetch"
    write_runtime_dependency_queue_request "allowed.example" "cdn2.example" "fetch"
    write_runtime_dependency_queue_request "allowed.example" "cdn3.example" "fetch"

    run process_runtime_dependency_queue

    [ "$status" -eq 0 ]
    [ "$(find "$RUNTIME_DEPENDENCY_QUEUE_DIR" -maxdepth 1 -type f -name '*.json' | wc -l)" -eq 1 ]
}

@test "sync_runtime_browser_integrations applies managed Firefox sync before browser policy hashing" {
    local helper_script="$TEST_TMP_DIR/run-sync-runtime-browser-integrations.sh"
    local state_dir="$TEST_TMP_DIR/update-state"

    mkdir -p "$state_dir"

    cat > "$helper_script" <<'EOF'
#!/bin/bash
set -euo pipefail

project_dir="$1"
state_dir="$2"
extracted_script="$state_dir/sync-runtime-browser-integrations.sh"

CALLS=()
record_call() {
    CALLS+=("$1")
}

generate_chromium_policies() { record_call "generate_chromium_policies"; }
sync_firefox_managed_extension_policy() {
    record_call "sync_firefox_managed_extension_policy:$1"
}
require_openpath_request_setup_complete() { record_call "require_openpath_request_setup_complete:$1"; }

cp "$project_dir/linux/lib/openpath-update-runtime.sh" "$extracted_script"
source "$extracted_script"

sync_runtime_browser_integrations

printf '%s\n' "${CALLS[@]}"
EOF
    chmod +x "$helper_script"

    run "$helper_script" "$PROJECT_DIR" "$state_dir"

    [ "$status" -eq 0 ]
    [ "${lines[0]}" = "require_openpath_request_setup_complete:runtime browser integration" ]
    [ "${lines[1]}" = "generate_chromium_policies" ]
    [ "${lines[2]}" = "sync_firefox_managed_extension_policy:/usr/share/openpath/firefox-release" ]
}

@test "sync_runtime_browser_integrations aborts before policy writes when request setup is incomplete" {
    local helper_script="$TEST_TMP_DIR/run-sync-runtime-browser-integrations-incomplete.sh"
    local state_dir="$TEST_TMP_DIR/update-state-incomplete"

    mkdir -p "$state_dir"

    cat > "$helper_script" <<'EOF'
#!/bin/bash
set -euo pipefail

project_dir="$1"
state_dir="$2"
extracted_script="$state_dir/sync-runtime-browser-integrations.sh"

CALLS=()
record_call() {
    CALLS+=("$1")
}

generate_chromium_policies() { record_call "generate_chromium_policies"; }
sync_firefox_managed_extension_policy() { record_call "sync_firefox_managed_extension_policy:$1"; }
require_openpath_request_setup_complete() {
    record_call "require_openpath_request_setup_complete:$1"
    return 1
}

cp "$project_dir/linux/lib/openpath-update-runtime.sh" "$extracted_script"
source "$extracted_script"

set +e
sync_runtime_browser_integrations
status=$?
set -e

printf 'status=%s\n' "$status"
printf '%s\n' "${CALLS[@]}"
EOF
    chmod +x "$helper_script"

    run "$helper_script" "$PROJECT_DIR" "$state_dir"

    [ "$status" -eq 0 ]
    [ "${lines[0]}" = "status=1" ]
    [ "${lines[1]}" = "require_openpath_request_setup_complete:runtime browser integration" ]
    [ "${#lines[@]}" -eq 2 ]
}

################################################################################
# Rejected machine token (ADR 0011): a PC left open by a remote-disable marker
# must close once the server keeps rejecting its token.
################################################################################

# Writes a 127.0.0.1 whitelist server and a runner that drives main() against it,
# one cycle per mode, with the clock under test control.
write_token_rejection_harness() {
    local state_dir="$1"

    mkdir -p "$state_dir/etc"

    cat > "$state_dir/server.py" <<'EOF'
import http.server
import pathlib
import sys

state = pathlib.Path(sys.argv[1])
REJECTED = b'{"success":false,"code":"MACHINE_TOKEN_REJECTED","error":"Invalid machine token"}'
OTHER = b'{"success":false,"code":"SOMETHING_ELSE","error":"Forbidden"}'
MARKER = ("X-OpenPath-Token-Status", "rejected")
MODES = {
    "rejected": (403, [MARKER], REJECTED),
    "rejected-lowercase": (403, [("x-openpath-token-status", "rejected")], REJECTED),
    "no-header": (403, [], REJECTED),
    "other-code": (403, [MARKER], OTHER),
    "header-on-401": (401, [MARKER], REJECTED),
    "unavailable": (503, [], b"unavailable"),
    "not-modified": (304, [], b""),
    "valid": (200, [("ETag", '"fresh"')], b"## WHITELIST\nfresh-one.example.org\nfresh-two.example.org\n"),
}


class Handler(http.server.BaseHTTPRequestHandler):
    def do_GET(self):
        status, headers, body = MODES[(state / "mode").read_text().strip()]
        self.send_response(status)
        for name, value in headers:
            self.send_header(name, value)
        self.send_header("Content-Length", str(len(body)))
        self.end_headers()
        self.wfile.write(body)

    def log_message(self, *args):
        pass


server = http.server.HTTPServer(("127.0.0.1", 0), Handler)
(state / "port").write_text(str(server.server_address[1]))
server.serve_forever()
EOF

    cat > "$state_dir/run.sh" <<'EOF'
#!/bin/bash
# usage: run.sh <project_dir> <state_dir> <cached: disabled|filtered|missing> <step>...
# A step is <mode> or <mode>@<seconds after the previous step> (default 300).
set -uo pipefail

project_dir="$1"
state_dir="$2"
cached="$3"
shift 3

export ETC_CONFIG_DIR="$state_dir/etc"
export VAR_STATE_DIR="$state_dir"
export INSTALL_DIR="$state_dir/install"
export LOG_FILE="$state_dir/openpath.log"
mkdir -p "$INSTALL_DIR/lib"
: > "$INSTALL_DIR/VERSION"
: > "$INSTALL_DIR/lib/defaults.conf"
cp "$project_dir/linux/lib/common.sh" "$INSTALL_DIR/lib/"

source "$project_dir/linux/lib/common.sh"
source "$project_dir/linux/lib/dns-validation.sh"

export WHITELIST_FILE="$state_dir/whitelist.txt"
export DNSMASQ_CONF="$state_dir/openpath.conf"
export DNSMASQ_CONF_HASH="$state_dir/openpath.conf.hash"
export BROWSER_POLICIES_HASH="$state_dir/browser.hash"
export SYSTEM_DISABLED_FLAG="$state_dir/system-disabled.flag"

python3 "$state_dir/server.py" "$state_dir" &
server_pid=$!
trap 'kill "$server_pid" 2>/dev/null || true' EXIT
for _ in $(seq 1 100); do
    [ -s "$state_dir/port" ] && break
    sleep 0.1
done
WHITELIST_URL="http://127.0.0.1:$(cat "$state_dir/port")/w/secret-machine-token/whitelist.txt"
printf '%s\n' "http://api.control.example.org:3000" > "$ETC_CONFIG_DIR/api-url.conf"

if [ "$cached" = disabled ]; then
    printf '#DESACTIVADO\n' > "$WHITELIST_FILE"
    : > "$SYSTEM_DISABLED_FLAG"
elif [ "$cached" = filtered ]; then
    printf '## WHITELIST\ncached.example.org\n' > "$WHITELIST_FILE"
fi
# Ages the cached list without waiting: the fail-safe decision reads its mtime.
if [ -n "${FAKE_CACHE_AGE_HOURS:-}" ]; then
    touch -d "@$(($(command date +%s) - FAKE_CACHE_AGE_HOURS * 3600))" "$WHITELIST_FILE"
fi
printf '"old-etag"\n' > "${WHITELIST_FILE}.etag"
: > "$DNSMASQ_CONF"

activate_calls=0

log() { echo "$1"; }
log_warn() { echo "$1"; }
init_directories() { :; }
detect_primary_dns() { echo "8.8.8.8"; }
publish_captive_portal_domains() { :; }
get_captive_portal_state() { echo "${FAKE_PORTAL_STATE:-AUTHENTICATED}"; }
parse_whitelist_sections() { :; }
check_firewall_status() { echo "inactive"; }
save_checkpoint() { :; }
generate_dnsmasq_config() { :; }
require_openpath_request_setup_complete() { [ "${FAKE_SETUP_INCOMPLETE:-}" != 1 ]; }
generate_chromium_policies() { echo "browser-policies-written"; }
sync_firefox_managed_extension_policy() { :; }
get_policies_hash() { echo "policies-hash"; }
restart_dnsmasq() { return 0; }
verify_dns() { return 0; }
activate_firewall() { activate_calls=$((activate_calls + 1)); return 0; }
deactivate_firewall() { :; }
enter_fail_open_mode() { :; }
flush_connections() { :; }
flush_dns_cache() { :; }
force_browser_close() { :; }
systemctl() { :; }

FAKE_NOW=$(command date +%s)
date() {
    if [ "${1:-}" = "+%s" ]; then
        echo "$FAKE_NOW"
    else
        command date "$@"
    fi
}

{
    cat "$project_dir/linux/lib/openpath-update-whitelist.sh"
    cat "$project_dir/linux/lib/openpath-update-runtime.sh"
    awk '/^main\(\) \{/,/^}/' "$project_dir/linux/scripts/runtime/openpath-update.sh"
} > "$state_dir/openpath-update-main.sh"
source "$state_dir/openpath-update-main.sh"
apply_runtime_reconciliation_plan() { activate_firewall; }

step_number=0
for step in "$@"; do
    mode="${step%@*}"
    advance=300
    [ "$mode" != "$step" ] && advance="${step#*@}"
    FAKE_NOW=$((FAKE_NOW + advance))
    step_number=$((step_number + 1))
    printf '%s\n' "$mode" > "$state_dir/mode"
    main
    status=$?
    state=open
    head -n 1 "$WHITELIST_FILE" | grep -q DESACTIVADO || state=filtering
    flag=absent
    [ -f "$SYSTEM_DISABLED_FLAG" ] && flag=present
    printf 'step=%s mode=%s state=%s flag=%s activations=%s status=%s\n' \
        "$step_number" "$mode" "$state" "$flag" "$activate_calls" "$status"
done
EOF
    chmod +x "$state_dir/run.sh"
}

run_token_rejection_cycles() {
    local state_dir="$TEST_TMP_DIR/token-rejection"
    write_token_rejection_harness "$state_dir"
    run "$state_dir/run.sh" "$PROJECT_DIR" "$state_dir" "$@"
}

@test "rejected token keeps a remote-disabled PC open for five cycles and closes it on the sixth" {
    run_token_rejection_cycles disabled rejected rejected rejected rejected rejected rejected rejected
    local state_dir="$TEST_TMP_DIR/token-rejection"

    [ "$status" -eq 0 ]
    [[ "$output" == *"step=5 mode=rejected state=open flag=present activations=0"* ]]
    [[ "$output" == *"step=6 mode=rejected state=filtering flag=absent activations=1"* ]]
    [[ "$output" == *"step=7 mode=rejected state=filtering flag=absent"* ]]
    [ "$(cat "$state_dir/whitelist.txt")" = "$(printf '## WHITELIST\n127.0.0.1\napi.control.example.org')" ] \
        || [ "$(cat "$state_dir/whitelist.txt")" = "$(printf '## WHITELIST\napi.control.example.org')" ]
    [ ! -f "$state_dir/whitelist.txt.etag" ]
    [ "$(grep -c 'leaving the remote-disabled state' <<< "$output")" -eq 1 ]
}

@test "rejected token is never written to the update log" {
    run_token_rejection_cycles disabled rejected rejected rejected rejected rejected rejected

    [ "$status" -eq 0 ]
    [[ "$output" != *"secret-machine-token"* ]]
    ! grep -q 'secret-machine-token' "$TEST_TMP_DIR/token-rejection/openpath.log" 2>/dev/null
}

@test "rejected token header name is matched without regard to case" {
    run_token_rejection_cycles disabled \
        rejected-lowercase rejected-lowercase rejected-lowercase \
        rejected-lowercase rejected-lowercase rejected-lowercase

    [ "$status" -eq 0 ]
    [[ "$output" == *"step=6 mode=rejected-lowercase state=filtering"* ]]
}

@test "rejected token counts answers closer than four minutes only once" {
    run_token_rejection_cycles disabled \
        rejected rejected@60 rejected@60 rejected@60 rejected@60 rejected@60 rejected@60

    [ "$status" -eq 0 ]
    [[ "$output" == *"step=7 mode=rejected state=open flag=present"* ]]
}

@test "rejected token is not inferred from a 403 without the header, another code or another status" {
    local mode
    for mode in no-header other-code header-on-401 unavailable; do
        rm -rf "$TEST_TMP_DIR/token-rejection"
        run_token_rejection_cycles disabled "$mode" "$mode" "$mode" "$mode" "$mode" "$mode" "$mode"
        [ "$status" -eq 0 ]
        [[ "$output" == *"step=7 mode=$mode state=open flag=present activations=0"* ]]
        [ ! -f "$TEST_TMP_DIR/token-rejection/whitelist.txt.rejections" ]
    done
}

@test "rejected token count is reset by a 304 in between" {
    run_token_rejection_cycles disabled \
        rejected rejected rejected rejected rejected not-modified \
        rejected rejected rejected rejected rejected

    [ "$status" -eq 0 ]
    [[ "$output" == *"step=11 mode=rejected state=open flag=present"* ]]
}

@test "rejected token count survives a failure that is not a rejection" {
    run_token_rejection_cycles disabled \
        rejected rejected rejected unavailable rejected rejected rejected

    [ "$status" -eq 0 ]
    [[ "$output" == *"step=6 mode=rejected state=open flag=present"* ]]
    [[ "$output" == *"step=7 mode=rejected state=filtering flag=absent"* ]]
}

@test "rejected token restriction is replaced by the next valid whitelist" {
    run_token_rejection_cycles disabled \
        rejected rejected rejected rejected rejected rejected valid
    local state_dir="$TEST_TMP_DIR/token-rejection"

    [ "$status" -eq 0 ]
    [[ "$output" == *"step=7 mode=valid state=filtering flag=absent"* ]]
    grep -qx 'fresh-one.example.org' "$state_dir/whitelist.txt"
    [ ! -f "$state_dir/whitelist.txt.rejections" ]
}

@test "rejected token leaves a filtered cached whitelist as it is" {
    run_token_rejection_cycles filtered \
        rejected rejected rejected rejected rejected rejected rejected

    [ "$status" -eq 0 ]
    [ "$(cat "$TEST_TMP_DIR/token-rejection/whitelist.txt")" = "$(printf '## WHITELIST\ncached.example.org')" ]
    [ -f "$TEST_TMP_DIR/token-rejection/whitelist.txt.etag" ]
}

@test "rejected token is not counted while a captive portal is being authenticated" {
    FAKE_PORTAL_STATE=PORTAL run_token_rejection_cycles disabled \
        rejected rejected rejected rejected rejected rejected

    [ "$status" -eq 0 ]
    [[ "$output" == *"step=6 mode=rejected state=open flag=present activations=0"* ]]
    [ ! -f "$TEST_TMP_DIR/token-rejection/whitelist.txt.rejections" ]
}

@test "rejected token count starts from zero when its state file is unreadable" {
    local state_dir="$TEST_TMP_DIR/token-rejection"
    mkdir -p "$state_dir"
    printf 'not a counter\n' > "$state_dir/whitelist.txt.rejections"

    run_token_rejection_cycles disabled rejected rejected rejected rejected rejected rejected

    [ "$status" -eq 0 ]
    [[ "$output" == *"step=5 mode=rejected state=open"* ]]
    [[ "$output" == *"step=6 mode=rejected state=filtering"* ]]
}

################################################################################
# Update cycle: DNS and firewall, the remote-disabled state and cache freshness
################################################################################

@test "openpath update applies DNS and firewall when browser request setup is incomplete" {
    FAKE_SETUP_INCOMPLETE=1 run_token_rejection_cycles filtered valid

    [ "$status" -eq 0 ]
    [[ "$output" == *"Browser request setup is incomplete"* ]]
    [[ "$output" != *"browser-policies-written"* ]]
    [[ "$output" == *"step=1 mode=valid state=filtering flag=absent activations=1 status=1"* ]]
}

@test "rejected token closes a PC whose browser request setup is incomplete" {
    FAKE_SETUP_INCOMPLETE=1 run_token_rejection_cycles disabled \
        rejected rejected rejected rejected rejected rejected

    [ "$status" -eq 0 ]
    [[ "$output" == *"step=6 mode=rejected state=filtering flag=absent activations=1 status=1"* ]]
}

@test "ordinary download failure keeps a long remote-disabled PC open" {
    FAKE_CACHE_AGE_HOURS=25 run_token_rejection_cycles disabled unavailable unavailable
    local state_dir="$TEST_TMP_DIR/token-rejection"

    [ "$status" -eq 0 ]
    [[ "$output" != *"Whitelist expired"* ]]
    [[ "$output" == *"step=2 mode=unavailable state=open flag=present activations=0 status=0"* ]]
    ! grep -q 'FAIL-SAFE' "$state_dir/openpath.conf"
}

@test "ordinary download failure still enters fail-safe on an expired filtered list" {
    FAKE_CACHE_AGE_HOURS=25 run_token_rejection_cycles filtered unavailable
    local state_dir="$TEST_TMP_DIR/token-rejection"

    [ "$status" -eq 0 ]
    [[ "$output" == *"Whitelist expired"* ]]
    grep -q 'FAIL-SAFE' "$state_dir/openpath.conf"
}

@test "a 304 answer counts as a fresh list for the next download failure" {
    FAKE_CACHE_AGE_HOURS=25 run_token_rejection_cycles filtered not-modified unavailable
    local state_dir="$TEST_TMP_DIR/token-rejection"

    [ "$status" -eq 0 ]
    [[ "$output" != *"Whitelist expired"* ]]
    ! grep -q 'FAIL-SAFE' "$state_dir/openpath.conf"
    [ "$(cat "$state_dir/whitelist.txt")" = "$(printf '## WHITELIST\ncached.example.org')" ]
}

@test "a 304 answer without a cached list does not create an empty one" {
    run_token_rejection_cycles missing not-modified

    [ "$status" -eq 0 ]
    [ ! -e "$TEST_TMP_DIR/token-rejection/whitelist.txt" ]
}

@test "reset_cached_whitelist_state forgets the rejected token count" {
    local state_dir="$TEST_TMP_DIR/reset-rejections"
    mkdir -p "$state_dir"
    export WHITELIST_FILE="$state_dir/whitelist.txt"
    export SYSTEM_DISABLED_FLAG="$state_dir/disabled.flag"
    export DNSMASQ_CONF_HASH="$state_dir/conf.hash"
    export BROWSER_POLICIES_HASH="$state_dir/browser.hash"
    printf '6 1000\n' > "${WHITELIST_FILE}.rejections"

    eval "$(awk '/^reset_cached_whitelist_state\(\) \{/,/^}/' "$PROJECT_DIR/linux/lib/runtime-cli-commands.sh")"
    reset_cached_whitelist_state

    [ ! -f "${WHITELIST_FILE}.rejections" ]
}

# Runs the real script, sourcing prologue included, with its install directory
# moved under TEST_TMP_DIR. Only the network-facing steps are replaced, and the
# cycle stops at the captive portal preflight.
_run_update_cycle_prologue() {
    local script_source="$1" install_dir="$2" script_copy="$3"
    sed -e "s#^INSTALL_DIR=.*#INSTALL_DIR=\"$install_dir\"#" \
        -e '/^main "\$@"$/i detect_primary_dns() { echo 192.0.2.53; }\
resolve_captive_portal_preflight() { echo "CAPTIVE_PORTAL_ACTION=stop"; }\
apply_captive_portal_preflight() { echo "preflight-reached"; return 1; }' \
        "$script_source" > "$script_copy"

    run env INSTALL_DIR="$install_dir" \
        ETC_CONFIG_DIR="$TEST_TMP_DIR/etc" \
        VAR_STATE_DIR="$TEST_TMP_DIR/state" \
        LOG_FILE="$TEST_TMP_DIR/openpath.log" \
        OPENPATH_LOCK_FILE="$TEST_TMP_DIR/openpath.lock" \
        OPENPATH_CAPTIVE_PORTAL_SPLIT_DNS_HOSTS="${DECLARED_HOSTS}" \
        bash "$script_copy"
}

_make_installed_layout() {
    local install_dir="$1"
    mkdir -p "$install_dir"
    cp -r "$PROJECT_DIR/linux/lib" "$PROJECT_DIR/linux/libexec" "$install_dir/"
    cp "$PROJECT_DIR/runtime/browser-policy-spec.json" "$install_dir/libexec/"
}

@test "openpath-update publishes the portal domains from the installed layout" {
    local install_dir="$TEST_TMP_DIR/install"
    DECLARED_HOSTS="portal-$RANDOM.example"
    _make_installed_layout "$install_dir"

    _run_update_cycle_prologue "$PROJECT_DIR/linux/scripts/runtime/openpath-update.sh" \
        "$install_dir" "$TEST_TMP_DIR/openpath-update.sh"

    [ "$status" -eq 0 ]
    [[ "$output" == *"preflight-reached"* ]]
    [ "$(cat "$TEST_TMP_DIR/etc/captive-portal-domains.conf")" = "$DECLARED_HOSTS" ]
}

@test "openpath-update publishes the portal domains from the repository fallback" {
    # Not $TEST_TMP_DIR/install: setup() fills that one with every library.
    local install_dir="$TEST_TMP_DIR/bare-install"
    local repo="$TEST_TMP_DIR/repo/linux"
    DECLARED_HOSTS="portal-$RANDOM.example"
    mkdir -p "$install_dir/lib" "$repo/scripts/runtime"
    cp -r "$PROJECT_DIR/linux/lib" "$repo/"
    # An install directory without the updater libraries selects the fallback;
    # the real load_libraries would refuse it, so only that function is replaced.
    printf 'source "%s"\nload_libraries() { return 0; }\n' "$repo/lib/common.sh" \
        > "$install_dir/lib/common.sh"
    # This is what makes the script take the fallback branch.
    [ ! -e "$install_dir/lib/openpath-update-whitelist.sh" ]

    _run_update_cycle_prologue "$PROJECT_DIR/linux/scripts/runtime/openpath-update.sh" \
        "$install_dir" "$repo/scripts/runtime/openpath-update.sh"

    [ "$status" -eq 0 ]
    [[ "$output" == *"preflight-reached"* ]]
    [ "$(cat "$TEST_TMP_DIR/etc/captive-portal-domains.conf")" = "$DECLARED_HOSTS" ]
}

@test "openpath-update continues its cycle when the portal domains cannot be published" {
    local install_dir="$TEST_TMP_DIR/install"
    DECLARED_HOSTS="portal-$RANDOM.example"
    _make_installed_layout "$install_dir"

    OPENPATH_CAPTIVE_PORTAL_DOMAINS_CONF="$TEST_TMP_DIR/missing/domains.conf" \
        _run_update_cycle_prologue "$PROJECT_DIR/linux/scripts/runtime/openpath-update.sh" \
        "$install_dir" "$TEST_TMP_DIR/openpath-update.sh"

    [ "$status" -eq 0 ]
    [[ "$output" == *"Could not publish the captive portal domains"* ]]
    [[ "$output" == *"preflight-reached"* ]]
}

_write_reactivation_harness() {
    local script="$1"
    cat > "$script" <<'HARNESS'
#!/bin/bash
set -uo pipefail

project_dir="$1"
state_dir="$2"
scenario="$3"

export VAR_STATE_DIR="$state_dir/var"
export ETC_CONFIG_DIR="$state_dir/etc"
export INSTALL_DIR="$state_dir/inst"
export CONFIG_DIR="$VAR_STATE_DIR"
export LOG_FILE="$state_dir/log"
export WHITELIST_FILE="$state_dir/whitelist.txt"
export DNSMASQ_CONF="$state_dir/openpath.conf"
export DNSMASQ_CONF_HASH="$VAR_STATE_DIR/dnsmasq.hash"
export BROWSER_POLICIES_HASH="$VAR_STATE_DIR/browser.hash"
export SYSTEM_DISABLED_FLAG="$VAR_STATE_DIR/disabled.flag"
export LOADED_CONF="$state_dir/loaded.conf"

mkdir -p "$VAR_STATE_DIR" "$ETC_CONFIG_DIR" "$INSTALL_DIR/lib"
printf '## WHITELIST\nexample.org\n' > "$WHITELIST_FILE"

source "$project_dir/linux/lib/common.sh"
source "$project_dir/linux/lib/dns.sh"
source "$project_dir/linux/lib/openpath-update-runtime.sh"

log() { :; }
log_warn() { :; }
log_debug() { :; }
log_error() { echo "ERR $*" >&2; }

restart_count=0
vivo() {
    cp "$DNSMASQ_CONF" "$LOADED_CONF"
    restart_count=$((restart_count + 1))
}
systemctl() {
    if [ "${1:-} ${2:-}" = "restart dnsmasq" ]; then
        vivo
    fi
    return 0
}
restart_dnsmasq() { vivo; }
init_directories() { :; }
detect_primary_dns() { echo 9.9.9.9; }
select_usable_upstream_dns() { echo 9.9.9.9; }
publish_captive_portal_domains() { :; }
get_captive_portal_state() { echo CLEAR; }
download_whitelist() { return 0; }
handle_rejected_machine_token() { return 1; }
resolve_whitelist_download_plan() { echo 'WHITELIST_DOWNLOAD_PLAN=x'; }
apply_whitelist_download_plan() { return 0; }
check_emergency_disable() { return 1; }
save_checkpoint() { :; }
sync_runtime_browser_integrations() { :; }
get_policies_hash() { echo h; }
verify_dns() { return 0; }
cleanup_browser_policies() { :; }
cleanup_system() { :; }
FW=inactive
activate_firewall() { FW=active; }
deactivate_firewall() { FW=inactive; }
check_firewall_status() { echo "$FW"; }
flush_connections() { :; }
flush_dns_cache() { :; }
force_browser_close() { :; }

eval "$(awk '/^main\(\) \{/,/^}/' "$project_dir/linux/scripts/runtime/openpath-update.sh")"

case "$scenario" in
    disable_enable)
        main >/dev/null
        enter_disabled_mode 9.9.9.9
        main >/dev/null
        ;;
    protected)
        main >/dev/null
        write_dnsmasq_protected_mode_config 9.9.9.9 "$DNSMASQ_CONF"
        systemctl restart dnsmasq
        main >/dev/null
        ;;
    postinst)
        main >/dev/null
        cat > "$DNSMASQ_CONF" <<'POSTINST'
# Initial configuration - will be overwritten by openpath-update.sh
no-resolv
resolv-file=/run/dnsmasq/resolv.conf
listen-address=127.0.0.1
bind-interfaces
cache-size=1000
server=9.9.9.9
POSTINST
        systemctl restart dnsmasq
        main >/dev/null
        ;;
    two_updates)
        main >/dev/null
        main >/dev/null
        ;;
    *)
        echo "unknown scenario: $scenario" >&2
        exit 2
        ;;
esac

printf 'restarts=%s\n' "$restart_count"
if grep -q '^address=/#/192.0.2.1$' "$LOADED_CONF" 2>/dev/null && \
    grep -q '^server=/example.org/9.9.9.9$' "$LOADED_CONF" 2>/dev/null; then
    echo "loaded_filters=yes"
else
    echo "loaded_filters=no"
fi
if grep -q 'OPENPATH PROTECTED MODE' "$LOADED_CONF" 2>/dev/null; then
    echo "loaded_protected=yes"
else
    echo "loaded_protected=no"
fi
HARNESS
    chmod +x "$script"
}

@test "openpath update reloads filtering config after disable and enable" {
    local harness="$TEST_TMP_DIR/update-reactivation-disable-enable.sh"
    local state_dir="$TEST_TMP_DIR/disable-enable-state"
    _write_reactivation_harness "$harness"

    run "$harness" "$PROJECT_DIR" "$state_dir" disable_enable

    [ "$status" -eq 0 ]
    [[ "$output" == *"loaded_filters=yes"* ]]
}

@test "openpath update reloads full config after watchdog protected mode" {
    local harness="$TEST_TMP_DIR/update-reactivation-protected.sh"
    local state_dir="$TEST_TMP_DIR/protected-state"
    _write_reactivation_harness "$harness"

    run "$harness" "$PROJECT_DIR" "$state_dir" protected

    [ "$status" -eq 0 ]
    [[ "$output" == *"loaded_filters=yes"* ]]
    [[ "$output" == *"loaded_protected=no"* ]]
}

@test "openpath update reloads filtering config after postinst initial config with old hash" {
    local harness="$TEST_TMP_DIR/update-reactivation-postinst.sh"
    local state_dir="$TEST_TMP_DIR/postinst-state"
    _write_reactivation_harness "$harness"

    run "$harness" "$PROJECT_DIR" "$state_dir" postinst

    [ "$status" -eq 0 ]
    [[ "$output" == *"loaded_filters=yes"* ]]
}

@test "consecutive unchanged openpath updates restart dnsmasq once" {
    local harness="$TEST_TMP_DIR/update-reactivation-unchanged.sh"
    local state_dir="$TEST_TMP_DIR/unchanged-state"
    _write_reactivation_harness "$harness"

    run "$harness" "$PROJECT_DIR" "$state_dir" two_updates

    [ "$status" -eq 0 ]
    [[ "$output" == *"restarts=1"* ]]
    [[ "$output" == *"loaded_filters=yes"* ]]
}
