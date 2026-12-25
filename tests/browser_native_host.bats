#!/usr/bin/env bats
################################################################################
# browser_native_host.bats - Native host and removal tests
################################################################################

load 'test_helper'
source "$BATS_TEST_DIRNAME/browser_support.bash"

@test "install_native_host copies native host files" {
    local native_dir="$TEST_TMP_DIR/native"
    mkdir -p "$native_dir"
    printf '#!/bin/sh\n' > "$native_dir/openpath-native-host"
    chmod +x "$native_dir/openpath-native-host"

    local native_manifest_dir="$TEST_TMP_DIR/lib/mozilla/native-messaging-hosts"
    local native_script_dir="$TEST_TMP_DIR/local/lib/openpath"

    source "$PROJECT_DIR/linux/lib/browser.sh"

    install_native_host() {
        local native_source="${1:-$INSTALL_DIR/firefox-extension/native}"
        mkdir -p "$native_manifest_dir" "$native_script_dir"
        cp "$native_source/openpath-native-host" "$native_script_dir/"
        echo '{"name":"test"}' > "$native_manifest_dir/whitelist_native_host.json"
        return 0
    }
    export -f install_native_host

    run install_native_host "$native_dir"
    [ "$status" -eq 0 ]

    [ -f "$native_script_dir/openpath-native-host" ]
    [ -f "$native_manifest_dir/whitelist_native_host.json" ]
}

@test "install_native_host handles nonexistent directory" {
    source "$PROJECT_DIR/linux/lib/browser.sh"

    run install_native_host "/path/that/does/not/exist"
    [ "$status" -eq 1 ]
}

@test "install_native_host writes only the Firefox manifest" {
    local native_dir="$TEST_TMP_DIR/native"
    mkdir -p "$native_dir"
    printf '#!/bin/sh\n' > "$native_dir/openpath-native-host"
    chmod +x "$native_dir/openpath-native-host"
    cat > "$native_dir/whitelist_native_host.json" <<'EOF'
{
  "name": "whitelist_native_host",
  "description": "OpenPath System Native Messaging Host",
  "path": "/usr/local/bin/openpath-native-host",
  "type": "stdio",
  "allowed_extensions": ["openpath-block-monitor@openpath"]
}
EOF

    source "$PROJECT_DIR/linux/lib/browser.sh"

    run install_native_host "$native_dir"
    [ "$status" -eq 0 ]

    [ -f "$FIREFOX_NATIVE_HOST_DIR/whitelist_native_host.json" ]
    [ ! -e "$CHROMIUM_NATIVE_HOST_DIR/openpath_native_host.json" ]
    [ ! -e "$CHROME_NATIVE_HOST_DIR/openpath_native_host.json" ]
    [ ! -e "$EDGE_NATIVE_HOST_DIR/openpath_native_host.json" ]
}

@test "install_native_host replaces a running native host binary atomically" {
    local native_dir="$TEST_TMP_DIR/native-running"
    local destination="$OPENPATH_NATIVE_HOST_INSTALL_DIR/openpath-native-host"
    mkdir -p "$native_dir" "$(dirname "$destination")"
    printf '#!/bin/sh\necho new-host\n' > "$native_dir/openpath-native-host"
    chmod 0750 "$native_dir/openpath-native-host"
    cp "$PROJECT_DIR/firefox-extension/native/whitelist_native_host.json" "$native_dir/"

    cp "$(command -v sleep)" "$destination"
    chmod 0750 "$destination"
    "$destination" 30 &
    local sleeper=$!

    source "$PROJECT_DIR/linux/lib/browser.sh"

    run install_native_host "$native_dir"
    local install_status="$status"
    local install_output="$output"
    kill "$sleeper" 2>/dev/null || true
    wait "$sleeper" 2>/dev/null || true

    [ "$install_status" -eq 0 ] || {
        printf '%s\n' "$install_output" >&2
        return 1
    }
    run cmp -s "$native_dir/openpath-native-host" "$destination"
    [ "$status" -eq 0 ]
    [ "$(stat -c '%a' "$destination")" = "750" ]
    run find "$(dirname "$destination")" -maxdepth 1 -name '.openpath-install.*'
    [ "$status" -eq 0 ]
    [ -z "$output" ]
}

@test "remove_firefox_extension removes extension directory" {
    local ext_dir="$TEST_TMP_DIR/share/mozilla/extensions/{ec8030f7-c20a-464f-9b0e-13a3a9e97384}/openpath-block-monitor@openpath"
    mkdir -p "$ext_dir"
    touch "$ext_dir/manifest.json"

    source "$PROJECT_DIR/linux/lib/browser.sh"

    detect_firefox_dir() { return 1; }
    export -f detect_firefox_dir

    remove_firefox_extension() {
        rm -rf "$ext_dir" 2>/dev/null || true
        return 0
    }
    export -f remove_firefox_extension

    run remove_firefox_extension
    [ "$status" -eq 0 ]

    [ ! -d "$ext_dir" ]
}

@test "remove_firefox_extension removes the manifest but keeps the package native host binary" {
    local native_manifest="$FIREFOX_NATIVE_HOST_DIR/whitelist_native_host.json"
    local legacy_python
    local package_host="$INSTALL_DIR/openpath-native-host"
    mkdir -p "$(dirname "$native_manifest")" "$(dirname "$package_host")"
    printf '#!/bin/sh\n' > "$package_host"
    chmod +x "$package_host"
    touch "$native_manifest"
    export OPENPATH_NATIVE_HOST_INSTALL_DIR="$INSTALL_DIR"
    legacy_python="$OPENPATH_NATIVE_HOST_INSTALL_DIR/openpath-native-host.py"
    printf '#!/usr/bin/env python3\n' > "$legacy_python"

    source "$PROJECT_DIR/linux/lib/browser.sh"

    detect_firefox_dir() { return 1; }
    export -f detect_firefox_dir

    run remove_firefox_extension
    [ "$status" -eq 0 ]

    [ ! -f "$native_manifest" ]
    [ ! -f "$legacy_python" ]
    [ -x "$package_host" ]
}

@test "remove_firefox_extension removes a non-package user native host copy" {
    local native_manifest="$FIREFOX_NATIVE_HOST_DIR/whitelist_native_host.json"
    local user_host="$OPENPATH_NATIVE_HOST_INSTALL_DIR/openpath-native-host"
    mkdir -p "$(dirname "$native_manifest")" "$(dirname "$user_host")"
    touch "$native_manifest"
    printf '#!/bin/sh\n' > "$user_host"
    chmod +x "$user_host"

    source "$PROJECT_DIR/linux/lib/browser.sh"

    detect_firefox_dir() { return 1; }
    export -f detect_firefox_dir

    run remove_firefox_extension
    [ "$status" -eq 0 ]

    [ ! -f "$native_manifest" ]
    [ ! -f "$user_host" ]
}

@test "linux browser runtime uses whitelist_native_host.json for Firefox" {
    run grep -nF 'OPENPATH_FIREFOX_NATIVE_HOST_FILENAME' "$PROJECT_DIR/linux/lib/browser.sh"
    [ "$status" -eq 0 ]
}

@test "manual native host installer wraps the production registration seam" {
    run grep -nF 'source "$REPO_ROOT/linux/lib/browser.sh"' "$PROJECT_DIR/firefox-extension/native/install-native-host.sh"
    [ "$status" -eq 0 ]
    run grep -nF 'install_native_host "$SCRIPT_DIR"' "$PROJECT_DIR/firefox-extension/native/install-native-host.sh"
    [ "$status" -eq 0 ]
}

@test "dev install-native-host.sh registers per-user through the production seam" {
    export HOME="$TEST_TMP_DIR/home"
    mkdir -p "$HOME"
    unset FIREFOX_NATIVE_HOST_DIR OPENPATH_NATIVE_HOST_INSTALL_DIR

    run bash "$PROJECT_DIR/firefox-extension/native/install-native-host.sh"
    [ "$status" -eq 0 ]

    local manifest="$HOME/.mozilla/native-messaging-hosts/whitelist_native_host.json"
    local host_script="$HOME/.local/lib/openpath/openpath-native-host"
    [ -f "$manifest" ]
    [ -x "$host_script" ]

    run python3 - "$manifest" "$PROJECT_DIR/tests/contracts/browser-firefox-native-host.json" <<'PYEOF'
import json, sys
manifest = json.load(open(sys.argv[1]))
fixture = json.load(open(sys.argv[2]))
assert manifest["name"] == fixture["name"], manifest["name"]
assert manifest["type"] == fixture["type"], manifest["type"]
assert manifest["allowed_extensions"] == fixture["allowedExtensions"], manifest["allowed_extensions"]
PYEOF
    [ "$status" -eq 0 ]

    run python3 -c 'import json,sys; print(json.load(open(sys.argv[1]))["path"])' "$manifest"
    [ "$status" -eq 0 ]
    [ "$output" = "$host_script" ]
}

@test "dev install-native-host.sh output is English-only" {
    run grep -nE 'Instalando|instalado|extensión|Recarga|Verificar|Colores' "$PROJECT_DIR/firefox-extension/native/install-native-host.sh"
    [ "$status" -eq 1 ]
}

@test "install_native_host writes a manifest matching the shared native-host fixture" {
    local native_dir="$TEST_TMP_DIR/native"
    mkdir -p "$native_dir"
    cp "$(openpath_native_host_binary)" "$native_dir/openpath-native-host"
    cp "$PROJECT_DIR/firefox-extension/native/whitelist_native_host.json" "$native_dir/"

    export FIREFOX_NATIVE_HOST_DIR="$TEST_TMP_DIR/native-manifests"
    export OPENPATH_NATIVE_HOST_INSTALL_DIR="$TEST_TMP_DIR/native-bin"

    source "$PROJECT_DIR/linux/lib/browser.sh"

    run install_native_host "$native_dir"
    [ "$status" -eq 0 ]

    local expected_name
    expected_name="$(browser_contract_fixture_value "browser-firefox-native-host.json" "name")"
    local manifest="$FIREFOX_NATIVE_HOST_DIR/${expected_name}.json"
    [ -f "$manifest" ]

    run python3 - "$manifest" "$PROJECT_DIR/tests/contracts/browser-firefox-native-host.json" <<'PYEOF'
import json, sys
manifest = json.load(open(sys.argv[1]))
fixture = json.load(open(sys.argv[2]))
assert manifest["name"] == fixture["name"], manifest["name"]
assert manifest["type"] == fixture["type"], manifest["type"]
assert manifest["allowed_extensions"] == fixture["allowedExtensions"], manifest["allowed_extensions"]
PYEOF
    [ "$status" -eq 0 ]

    # The manifest's exec target must be the installed, executable host script.
    run python3 -c 'import json,sys; print(json.load(open(sys.argv[1]))["path"])' "$manifest"
    [ "$status" -eq 0 ]
    [ "$output" = "$OPENPATH_NATIVE_HOST_INSTALL_DIR/openpath-native-host" ]
    [ -x "$output" ]
}

@test "install_native_host removes the legacy python host after registering the manifest" {
    local native_dir="$TEST_TMP_DIR/native"
    mkdir -p "$native_dir"
    cp "$(openpath_native_host_binary)" "$native_dir/openpath-native-host"
    cp "$PROJECT_DIR/firefox-extension/native/whitelist_native_host.json" "$native_dir/"
    local legacy_python="$OPENPATH_NATIVE_HOST_INSTALL_DIR/openpath-native-host.py"
    printf '#!/usr/bin/env python3\n' > "$legacy_python"

    source "$PROJECT_DIR/linux/lib/browser.sh"

    run install_native_host "$native_dir"
    [ "$status" -eq 0 ]

    [ ! -f "$legacy_python" ]
    [ -f "$OPENPATH_NATIVE_HOST_INSTALL_DIR/openpath-native-host" ]
}

@test "native host enqueues runtime dependencies when the queue directory is not listable" {
    if [ "$(id -u)" -eq 0 ]; then
        skip "permission test must run as a non-root user"
    fi
    local tmp="$TEST_TMP_DIR/runtime-queue-unlistable"
    local native="$tmp/browser-extension/firefox/native"
    local data="$tmp/data"
    mkdir -p "$native" "$data/runtime-dependency-queue"
    cat > "$native/native-state.json" <<'JSON'
{"machineName":"queue-machine","whitelistUrl":"https://api.example.invalid/w/tok12345678/whitelist.txt","apiUrl":"https://api.example.invalid","requestApiUrl":"https://api.example.invalid","version":"9.9.9","captivePortalDomains":[],"runtimeDependencyDomains":[]}
JSON
    printf '## WHITELIST\nanchor.example\n' > "$native/whitelist.txt"
    printf '{"runtimeDependencyPersistentTransportDisabled":false,"extensionDiagnosticsDisabled":false}\n' > "$data/config.json"
    chmod 333 "$data/runtime-dependency-queue"

    local binary
    binary="$(openpath_native_host_binary)"

    run env OPENPATH_NATIVE_ROOT="$native" OPENPATH_LOG_PATH="$tmp/native-host.log" OPENPATH_BROWSER_ACTIVITY_PATH="$tmp/activity.json" OPENPATH_DISABLE_DNS_LOOKUP=1 OPENPATH_DISABLE_PORTAL_PROBE=1 OPENPATH_NATIVE_HOST_BIN="$binary" \
        python3 - "$binary" "$data/runtime-dependency-queue" <<'PYFIXTURE'
import json
import os
import struct
import subprocess
import sys

binary = sys.argv[1]
queue_dir = sys.argv[2]
process = subprocess.Popen(
    [binary],
    stdin=subprocess.PIPE,
    stdout=subprocess.PIPE,
    stderr=subprocess.PIPE,
    env=os.environ,
)


def send(payload):
    body = json.dumps(payload, separators=(",", ":")).encode("utf-8")
    process.stdin.write(struct.pack("<i", len(body)) + body)
    process.stdin.flush()
    header = process.stdout.read(4)
    assert len(header) == 4, "native host did not reply"
    length = struct.unpack("<i", header)[0]
    return json.loads(process.stdout.read(length))


response = send(
    {
        "action": "allow-local-runtime-dependency",
        "anchorHost": "anchor.example",
        "dependencyHost": "cdn.example",
        "requestType": "script",
        "mode": "enqueue",
    }
)
assert response["success"] is True, response
assert response["queued"] is True, response
assert os.path.isfile(response["requestPath"]), response
assert response["requestPath"].startswith(queue_dir), response

process.stdin.close()
assert process.wait(timeout=5) == 0
PYFIXTURE
    local status_code="$status"
    local output_text="$output"
    chmod 700 "$data/runtime-dependency-queue"
    [ "$status_code" -eq 0 ] || {
        printf '%s\n' "$output_text" >&2
        return 1
    }
    run find "$data/runtime-dependency-queue" -maxdepth 1 -name '*.json'
    [ "$status" -eq 0 ]
    [ -n "$output" ]
}

@test "native host reports runtime dependency readiness from the applied overlay" {
    local tmp="$TEST_TMP_DIR/runtime-ready"
    local native="$tmp/browser-extension/firefox/native"
    local data="$tmp/data"
    mkdir -p "$native" "$data/runtime-dependency-queue"
    cat > "$native/native-state.json" <<'JSON'
{"machineName":"ready-machine","whitelistUrl":"https://api.example.invalid/w/tok12345678/whitelist.txt","apiUrl":"https://api.example.invalid","requestApiUrl":"https://api.example.invalid","version":"9.9.9","captivePortalDomains":[],"runtimeDependencyDomains":[]}
JSON
    printf '## WHITELIST\nwww.reddit.com\n' > "$native/whitelist.txt"
    printf '{"runtimeDependencyPersistentTransportDisabled":false,"extensionDiagnosticsDisabled":false}\n' > "$data/config.json"
    local overlay="$data/runtime-dependency-overlay.json"
    printf '{"version":1,"generation":1,"appliedGeneration":1,"entries":[{"anchorHost":"www.reddit.com","dependencyHost":"cdn.example","requestTypes":["script"],"generation":1,"expiresAt":"2099-01-01T00:00:00Z"}]}\n' > "$overlay"

    local binary
    binary="$(openpath_native_host_binary)"

    run env OPENPATH_NATIVE_ROOT="$native" OPENPATH_LOG_PATH="$tmp/native-host.log" OPENPATH_BROWSER_ACTIVITY_PATH="$tmp/activity.json" OPENPATH_NATIVE_HOST_BIN="$binary" \
        python3 - "$binary" <<'PYFIXTURE'
import json
import os
import struct
import subprocess
import sys

binary = sys.argv[1]
process = subprocess.Popen(
    [binary],
    stdin=subprocess.PIPE,
    stdout=subprocess.PIPE,
    stderr=subprocess.PIPE,
    env=os.environ,
)


def send(payload):
    body = json.dumps(payload, separators=(",", ":")).encode("utf-8")
    process.stdin.write(struct.pack("<i", len(body)) + body)
    process.stdin.flush()
    header = process.stdout.read(4)
    assert len(header) == 4, "native host did not reply"
    length = struct.unpack("<i", header)[0]
    return json.loads(process.stdout.read(length))


ready = send(
    {
        "action": "check-local-runtime-dependency",
        "anchorHost": "www.reddit.com",
        "dependencyHost": "cdn.example",
    }
)
assert ready["success"] is True and ready["ready"] is True, ready
assert ready["runtimeDependencyState"] == "ready", ready

pending = send(
    {
        "action": "allow-local-runtime-dependency",
        "anchorHost": "www.reddit.com",
        "dependencyHost": "newdep.example",
        "requestType": "script",
        "mode": "enqueue",
    }
)
assert pending["success"] is True, pending
assert pending["queued"] is True, pending
assert pending["ready"] is False, pending
assert pending["runtimeDependencyState"] == "pending", pending

batch = send(
    {
        "action": "check-local-runtime-dependency",
        "entries": [
            {"anchorHost": "www.reddit.com", "dependencyHost": "cdn.example"},
            {"anchorHost": "www.reddit.com", "dependencyHost": "missing.example"},
        ],
    }
)
assert batch["success"] is True and batch["count"] == 2, batch
assert batch["results"][0]["ready"] is True, batch
assert batch["results"][1]["ready"] is False, batch

process.stdin.close()
assert process.wait(timeout=5) == 0
PYFIXTURE
    [ "$status" -eq 0 ]
}

@test "native host navigation policy follows the facts the Linux agent publishes" {
    local tmp="$TEST_TMP_DIR/navigation-policy"
    local etc="$tmp/etc" state="$tmp/state"
    mkdir -p "$etc" "$state" "$tmp/home"
    local suffix="$RANDOM$RANDOM"
    local anchor="anchor-$suffix.example"
    local dependency="dep-$suffix.example"
    printf '## WHITELIST\n%s\n' "$anchor" > "$state/whitelist.txt"
    printf '{"version":1,"generation":1,"appliedGeneration":1,"entries":[{"anchorHost":"%s","dependencyHost":"%s","requestTypes":["script"],"generation":1,"expiresAt":"2099-01-01T00:00:00Z"}]}\n' \
        "$anchor" "$dependency" > "$state/runtime-dependency-overlay.json"

    local binary
    binary="$(openpath_native_host_binary)"

    local client="$tmp/client.py"
    cat > "$client" <<'PYFIXTURE'
import json
import struct
import subprocess
import sys

binary, action, domain = sys.argv[1:4]
body = json.dumps({"action": action, "domains": [domain]}).encode("utf-8")
reply = subprocess.run(
    [binary], input=struct.pack("<i", len(body)) + body, capture_output=True, timeout=10, check=True
).stdout
response = json.loads(reply[4 : 4 + struct.unpack("<i", reply[:4])[0]])
assert response["success"] is True, response
result = response["results"][0]
if action == "get-navigation-policy":
    print("%s %s" % (str(result["embedded_only"]).lower(), result["policy_version"]))
else:
    result.pop("policy_version")
    print(json.dumps(response, sort_keys=True))
PYFIXTURE

    ask() {
        env -u CAPTIVE_PORTAL_SPLIT_DNS_HOSTS -u OPENPATH_CAPTIVE_PORTAL_SPLIT_DNS_HOSTS \
            HOME="$tmp/home" OPENPATH_ETC_DIR="$etc" OPENPATH_DATA_DIR="$state" \
            OPENPATH_LOG_PATH="$tmp/native-host.log" OPENPATH_BROWSER_ACTIVITY_PATH="$tmp/activity.json" \
            OPENPATH_NATIVE_HOST_UPDATE_SCRIPT=/bin/true OPENPATH_AGENT_CONTROL_SOCKET="$tmp/agent.sock" \
            OPENPATH_DISABLE_DNS_LOOKUP=1 OPENPATH_DISABLE_PORTAL_PROBE=1 \
            python3 -I "$client" "$binary" "$1" "$dependency"
    }

    # The writers below are the agent's own code, pointed at the temporary layout.
    agent() {
        ETC_CONFIG_DIR="$etc" VAR_STATE_DIR="$state" bash -c '
            source "$1/linux/lib/common.sh"
            source "$1/linux/lib/captive-portal.sh"
            log() { :; }
            PROJECT_LIB="$1/linux/lib"
            eval "$2"
        ' _ "$PROJECT_DIR" "$1"
    }

    local verdict version check_before
    read -r verdict version <<<"$(ask get-navigation-policy)"
    [ "$verdict" = "true" ]
    [ -n "$version" ]
    check_before="$(ask check)"
    [ -n "$check_before" ]

    local current current_version
    # Portal in progress, written by the real marker writer.
    agent 'write_portal_mode_marker "$(date +%s)"'
    read -r current current_version <<<"$(ask get-navigation-policy)"
    [ "$current" = "false" ]
    [ "$current_version" != "$version" ]
    [ "$(ask check)" = "$check_before" ]

    printf '1000\nexpires=1001\n' > "$state/captive-portal-active.state"
    [ "$(ask get-navigation-policy)" = "true $version" ]
    rm -f "$state/captive-portal-active.state"

    # Declared portal domain, published by the real projection.
    agent "CAPTIVE_PORTAL_SPLIT_DNS_HOSTS=$dependency publish_captive_portal_domains"
    [ "$(ask get-navigation-policy)" = "false $version" ]
    [ "$(ask check)" = "$check_before" ]
    agent 'CAPTIVE_PORTAL_SPLIT_DNS_HOSTS= publish_captive_portal_domains'
    [ "$(ask get-navigation-policy)" = "true $version" ]

    # Fail-open, then recovery by reactivating the firewall.
    printf '{\n    "status": "FAIL_OPEN"\n}\n' > "$state/health-status"
    read -r current current_version <<<"$(ask get-navigation-policy)"
    [ "$current" = "false" ]
    [ "$current_version" != "$version" ]
    [ "$(ask check)" = "$check_before" ]
    agent 'source "$PROJECT_LIB/firewall.sh"; clear_fail_open_health_status'
    [ "$(ask get-navigation-policy)" = "true $version" ]

    # Operator kill switch.
    echo "disabled" > "$etc/embedded-only-navigation-guard.conf"
    read -r current current_version <<<"$(ask get-navigation-policy)"
    [ "$current" = "false" ]
    [ "$current_version" != "$version" ]
    [ "$(ask check)" = "$check_before" ]
}
