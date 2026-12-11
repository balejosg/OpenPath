#!/usr/bin/env bats
################################################################################
# browser_chromium.bats - Chromium browser integration tests
################################################################################

load 'test_helper'
source "$BATS_TEST_DIRNAME/browser_support.bash"

@test "generate_chromium_policies creates directories" {
    BLOCKED_PATHS=("example.com/ads")

    source "$PROJECT_DIR/linux/lib/browser.sh"

    run generate_chromium_policies
    [ "$status" -eq 0 ]
    [ -d "$CHROMIUM_POLICIES_BASE" ]
}

@test "generate_chromium_policies creates policies file" {
    BLOCKED_PATHS=("example.com/ads")

    source "$PROJECT_DIR/linux/lib/browser.sh"

    run generate_chromium_policies
    [ "$status" -eq 0 ]
    [ -f "$CHROMIUM_POLICIES_BASE/openpath.json" ]
}

@test "generate_chromium_policies JSON contains URLBlocklist" {
    BLOCKED_PATHS=("example.com/ads")

    source "$PROJECT_DIR/linux/lib/browser.sh"

    run generate_chromium_policies

    grep -q "URLBlocklist" "$CHROMIUM_POLICIES_BASE/openpath.json"
}

@test "Chromium policy helpers live in a dedicated module sourced from browser.sh" {
    run test -f "$PROJECT_DIR/linux/lib/chromium-policy.sh"
    [ "$status" -eq 0 ]

    run grep -nF 'source "$_browser_lib_dir/chromium-policy.sh"' "$PROJECT_DIR/linux/lib/browser.sh"
    [ "$status" -eq 0 ]
}

@test "Chromium browser tests consume shared Chromium policy contracts" {
    source "$PROJECT_DIR/linux/lib/browser.sh"

    run browser_contract_fixture_value "browser-chromium-policy.json" "defaultSearchProviderName"
    [ "$status" -eq 0 ]
    [ "$output" = "DuckDuckGo" ]
}

@test "generate_chromium_policies emits DnsOverHttpsMode and pinned default search" {
    BLOCKED_PATHS=("example.com/ads")

    source "$PROJECT_DIR/linux/lib/browser.sh"

    run generate_chromium_policies
    [ "$status" -eq 0 ]

    python3 - <<PYEOF
import json

with open("$CHROMIUM_POLICIES_BASE/openpath.json", "r", encoding="utf-8") as fh:
    policy = json.load(fh)

assert policy["DnsOverHttpsMode"] == "off", policy
assert policy["DnsOverHttpsTemplates"] == "", policy
assert policy["DefaultSearchProviderEnabled"] is True, policy
assert policy["DefaultSearchProviderName"] == "DuckDuckGo", policy
assert "URLBlocklist" in policy, policy
PYEOF
}

@test "generate_chromium_policies never force-installs a Chromium extension" {
    export OPENPATH_CHROMIUM_EXTENSION_DIR="$TEST_TMP_DIR/browser-extension"
    mkdir -p "$OPENPATH_CHROMIUM_EXTENSION_DIR"
    printf '%s\n' "abcdefghijklmnopabcdefghijklmnop" > "$OPENPATH_CHROMIUM_EXTENSION_DIR/extension-id"
    BLOCKED_PATHS=("example.com/ads")

    source "$PROJECT_DIR/linux/lib/browser.sh"

    run generate_chromium_policies
    [ "$status" -eq 0 ]

    python3 - <<PYEOF
import json

with open("$CHROMIUM_POLICIES_BASE/openpath.json", "r", encoding="utf-8") as fh:
    policy = json.load(fh)

assert "ExtensionInstallForcelist" not in policy, policy
PYEOF
}

@test "generate_chromium_policies removes legacy Chromium extension leftovers" {
    local ext_id="abcdefghijklmnopabcdefghijklmnop"
    export OPENPATH_CHROMIUM_EXTENSION_DIR="$TEST_TMP_DIR/browser-extension"
    mkdir -p "$OPENPATH_CHROMIUM_EXTENSION_DIR/openpath-chromium-extension"
    printf '%s\n' "$ext_id" > "$OPENPATH_CHROMIUM_EXTENSION_DIR/extension-id"
    touch "$OPENPATH_CHROMIUM_EXTENSION_DIR/openpath-chromium-extension.crx"
    touch "$OPENPATH_CHROMIUM_EXTENSION_DIR/openpath-chromium-extension.pem"
    touch "$CHROME_EXTERNAL_EXTENSIONS_DIR/$ext_id.json"
    touch "$EDGE_EXTERNAL_EXTENSIONS_DIR/$ext_id.json"
    touch "$CHROME_EXTERNAL_EXTENSIONS_DIR/unrelated.json"
    touch "$CHROMIUM_NATIVE_HOST_DIR/openpath_native_host.json"
    touch "$CHROME_NATIVE_HOST_DIR/openpath_native_host.json"
    touch "$EDGE_NATIVE_HOST_DIR/openpath_native_host.json"
    BLOCKED_PATHS=()

    source "$PROJECT_DIR/linux/lib/browser.sh"

    run generate_chromium_policies
    [ "$status" -eq 0 ]

    [ ! -e "$OPENPATH_CHROMIUM_EXTENSION_DIR" ]
    [ ! -e "$CHROME_EXTERNAL_EXTENSIONS_DIR/$ext_id.json" ]
    [ ! -e "$EDGE_EXTERNAL_EXTENSIONS_DIR/$ext_id.json" ]
    [ -e "$CHROME_EXTERNAL_EXTENSIONS_DIR/unrelated.json" ]
    [ ! -e "$CHROMIUM_NATIVE_HOST_DIR/openpath_native_host.json" ]
    [ ! -e "$CHROME_NATIVE_HOST_DIR/openpath_native_host.json" ]
    [ ! -e "$EDGE_NATIVE_HOST_DIR/openpath_native_host.json" ]
}

@test "install_browser_integrations installs no Chromium extension and ignores legacy Chromium flags" {
    local ext_dir="$TEST_TMP_DIR/firefox-extension"
    local release_dir="$TEST_TMP_DIR/firefox-release"
    mkdir -p "$ext_dir" "$release_dir"

    source "$PROJECT_DIR/linux/lib/browser.sh"

    install_firefox_extension() { echo "install_firefox_extension $1 $2"; return 0; }
    install_native_host() { echo "install_native_host $# $1"; return 0; }

    run install_browser_integrations \
        "$ext_dir" \
        "$release_dir" \
        --native-host \
        --firefox-required \
        --chromium-best-effort
    [ "$status" -eq 0 ]
    [[ "$output" == *"install_firefox_extension $ext_dir $release_dir"* ]]
    [[ "$output" == *"install_native_host 1 $ext_dir/native"* ]]
    [[ "$output" != *"Chrome/Edge extension"* ]]
}
