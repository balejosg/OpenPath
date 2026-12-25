#!/usr/bin/env bats

setup() {
    REPO_ROOT="$(cd "$BATS_TEST_DIRNAME/.." && pwd)"
    TMP_DIR="$(mktemp -d)"
    export ETC_CONFIG_DIR="$TMP_DIR/etc"
    export VAR_STATE_DIR="$TMP_DIR/var"
    mkdir -p "$ETC_CONFIG_DIR" "$VAR_STATE_DIR"
    cat > "$VAR_STATE_DIR/whitelist.txt" <<'EOF'
## WHITELIST
example.edu
## BLOCKED-PATHS
example.edu/games*
## ALLOWED-PATHS
docs.example.edu/guide*
## BLOCKED-SUBDOMAINS
ads.example.edu
EOF
}

teardown() {
    rm -rf "$TMP_DIR"
}

@test "policy-sign.py creates 0600 P-256 key, signs monotonically, and verifies ES256" {
    local key_file="$ETC_CONFIG_DIR/policy-signing-key.pem"
    local seq_file="$ETC_CONFIG_DIR/policy-signing-seq"
    local out_file="$VAR_STATE_DIR/signed-policy.json"
    local tp_file="$VAR_STATE_DIR/3rdparty.json"

    run python3 "$REPO_ROOT/linux/libexec/policy-sign.py" sign-policy \
        --key-file "$key_file" \
        --seq-file "$seq_file" \
        --whitelist-file "$VAR_STATE_DIR/whitelist.txt" \
        --output-file "$out_file" \
        --third-party-out "$tp_file"
    [ "$status" -eq 0 ]

    local mode
    mode="$(stat -c '%a' "$key_file")"
    [ "$mode" = "600" ]
    [ -f "$out_file" ]
    [ -f "$tp_file" ]

    local pub_key
    pub_key="$(python3 -c 'import json,sys; print(json.load(open(sys.argv[1]))["publicKey"])' "$tp_file")"

    run python3 "$REPO_ROOT/linux/libexec/policy-sign.py" verify-envelope \
        --envelope-file "$out_file" \
        --public-key "$pub_key"
    [ "$status" -eq 0 ]

    # Tampered payload must fail verification
    python3 -c 'import json,sys; d=json.load(open(sys.argv[1])); d["payloadB64Url"]+="A"; json.dump(d, open(sys.argv[2],"w"))' \
        "$out_file" "$TMP_DIR/tampered.json"
    run python3 "$REPO_ROOT/linux/libexec/policy-sign.py" verify-envelope \
        --envelope-file "$TMP_DIR/tampered.json" \
        --public-key "$pub_key"
    [ "$status" -ne 0 ]

    # Second sign increments seq monotonically
    run python3 "$REPO_ROOT/linux/libexec/policy-sign.py" sign-policy \
        --key-file "$key_file" \
        --seq-file "$seq_file" \
        --whitelist-file "$VAR_STATE_DIR/whitelist.txt" \
        --output-file "$out_file"
    [ "$status" -eq 0 ]
    [ "$(cat "$seq_file")" = "2" ]
}

@test "browser-json.py sets and removes 3rdparty.Extensions entry without touching foreign extensions" {
    local policies_file="$TMP_DIR/policies.json"
    local tp_file="$TMP_DIR/tp.json"
    printf '{"policies":{"3rdparty":{"Extensions":{"other@ext":{"keep":true}}}}}' > "$policies_file"
    printf '{"schemaVersion":1,"managed":true,"keyId":"abc","publicKey":"xyz","nativeHostExpected":true,"startupPolicy":{"policyVersion":"v1","policyActive":true}}' > "$tp_file"

    run python3 "$REPO_ROOT/linux/libexec/browser-json.py" mutate-firefox-policies \
        --policies-file "$policies_file" \
        --action ensure_managed_extension \
        --extension-id "openpath-block-monitor@openpath" \
        --install-url "file:///opt/openpath.xpi" \
        --third-party-json "$tp_file"
    [ "$status" -eq 0 ]

    python3 -c '
import json, sys
p = json.load(open(sys.argv[1]))["policies"]["3rdparty"]["Extensions"]
assert p["other@ext"] == {"keep": True}
assert p["openpath-block-monitor@openpath"]["managed"] is True
' "$policies_file"

    run python3 "$REPO_ROOT/linux/libexec/browser-json.py" mutate-firefox-policies \
        --policies-file "$policies_file" \
        --action remove_managed_extension \
        --extension-id "openpath-block-monitor@openpath"
    [ "$status" -eq 0 ]

    python3 -c '
import json, sys
p = json.load(open(sys.argv[1]))["policies"]["3rdparty"]["Extensions"]
assert p == {"other@ext": {"keep": True}}
' "$policies_file"
}

@test "clean_user_firefox_native_host_overrides removes hostile user manifests" {
    export OPENPATH_USER_HOMES_ROOT="$TMP_DIR/home"
    mkdir -p "$OPENPATH_USER_HOMES_ROOT/student/.mozilla/native-messaging-hosts"
    mkdir -p "$OPENPATH_USER_HOMES_ROOT/student/.mozilla/managed-storage"
    echo '{}' > "$OPENPATH_USER_HOMES_ROOT/student/.mozilla/native-messaging-hosts/whitelist_native_host.json"
    echo '{}' > "$OPENPATH_USER_HOMES_ROOT/student/.mozilla/managed-storage/openpath-block-monitor@openpath.json"

    log() { printf '%s\n' "$*"; }
    # shellcheck source=/dev/null
    source "$REPO_ROOT/linux/lib/browser-native-host.sh"

    run clean_user_firefox_native_host_overrides
    [ "$status" -eq 0 ]
    [[ "$output" == *"native_host_user_override_detected"* ]]
    [ ! -e "$OPENPATH_USER_HOMES_ROOT/student/.mozilla/native-messaging-hosts/whitelist_native_host.json" ]
    [ ! -e "$OPENPATH_USER_HOMES_ROOT/student/.mozilla/managed-storage/openpath-block-monitor@openpath.json" ]
}
