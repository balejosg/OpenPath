#!/bin/bash

# Generate Chromium/Chrome policies
generate_chromium_policies() {
    log "Generating Chromium policies..."

    local dirs=(
        "$CHROMIUM_POLICIES_BASE"
        "/etc/chromium-browser/policies/managed"
        "/etc/opt/chrome/policies/managed"
    )

    for dir in "${dirs[@]}"; do
        mkdir -p "$dir"

        # browser-json.py write-chromium-policy
        OPENPATH_BLOCKED_PATHS="$(printf '%s\n' "${BLOCKED_PATHS[@]}")" \
        run_browser_json_helper \
            write-chromium-policy \
            --output "$dir/openpath.json"
    done

    remove_legacy_chromium_extension

    log "✓ Chromium policies generated"
}

# OpenPath no longer ships a Chrome/Edge extension. Older installs packaged a
# CRX, dropped external-extension descriptors and registered a Chromium native
# messaging host; remove whatever is left so updated machines converge.
remove_legacy_chromium_extension() {
    local artifacts_dir="${OPENPATH_CHROMIUM_EXTENSION_DIR:-$VAR_STATE_DIR/browser-extension}"
    local ext_id_file="$artifacts_dir/extension-id"
    local host_file="${OPENPATH_CHROMIUM_NATIVE_HOST_FILENAME:-openpath_native_host.json}"

    if [ -f "$ext_id_file" ]; then
        local ext_id
        ext_id="$(tr -d '\r\n' < "$ext_id_file" 2>/dev/null || true)"
        if [[ "$ext_id" =~ ^[a-p]{32}$ ]]; then
            rm -f "${CHROME_EXTERNAL_EXTENSIONS_DIR:-/usr/share/google-chrome/extensions}/$ext_id.json" 2>/dev/null || true
            rm -f "${EDGE_EXTERNAL_EXTENSIONS_DIR:-/usr/share/microsoft-edge/extensions}/$ext_id.json" 2>/dev/null || true
        fi
    fi

    rm -f "${CHROMIUM_NATIVE_HOST_DIR:-/etc/chromium/native-messaging-hosts}/$host_file" 2>/dev/null || true
    rm -f "${CHROME_NATIVE_HOST_DIR:-/etc/opt/chrome/native-messaging-hosts}/$host_file" 2>/dev/null || true
    rm -f "${EDGE_NATIVE_HOST_DIR:-/etc/opt/edge/native-messaging-hosts}/$host_file" 2>/dev/null || true

    if [ -d "$artifacts_dir" ]; then
        rm -rf "$artifacts_dir/openpath-chromium-extension" 2>/dev/null || true
        rm -f "$artifacts_dir/openpath-chromium-extension.crx" \
            "$artifacts_dir/openpath-chromium-extension.pem" \
            "$ext_id_file" 2>/dev/null || true
        rmdir "$artifacts_dir" 2>/dev/null || true
    fi
}
