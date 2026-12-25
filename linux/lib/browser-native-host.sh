#!/bin/bash

################################################################################
# browser-native-host.sh - Browser integration and native host helpers
################################################################################

# Replaces a destination binary atomically: copy to a temporary file in the
# same directory and rename over the target. Overwriting a running ELF in
# place fails with ETXTBSY; rename keeps the old inode alive for the running
# process while new launches see the new file. Existing mode and owner are kept.
install_binary_atomic() {
    local source="$1"
    local destination="$2"
    local directory
    directory="$(dirname "$destination")"
    local temporary
    temporary="$(mktemp "$directory/.openpath-install.XXXXXX")" || return 1
    if ! cp "$source" "$temporary"; then
        rm -f "$temporary"
        return 1
    fi
    if [ -e "$destination" ]; then
        if ! chmod --reference="$destination" "$temporary" 2>/dev/null; then
            chmod 0755 "$temporary" || { rm -f "$temporary"; return 1; }
        fi
        chown --reference="$destination" "$temporary" 2>/dev/null || true
    else
        if ! chmod --reference="$source" "$temporary" 2>/dev/null; then
            chmod 0755 "$temporary" || { rm -f "$temporary"; return 1; }
        fi
        chmod +x "$temporary" || { rm -f "$temporary"; return 1; }
    fi
    if ! mv -f "$temporary" "$destination"; then
        rm -f "$temporary"
        return 1
    fi
    return 0
}

install_browser_integrations() {
    local ext_source="${1:-$INSTALL_DIR/firefox-extension}"
    local release_source="${2:-$INSTALL_DIR/firefox-release}"
    local install_native_host_enabled=false
    local firefox_best_effort=false
    local native_host_best_effort=false

    shift 2 || true

    while [ $# -gt 0 ]; do
        case "$1" in
            --native-host) install_native_host_enabled=true ;;
            --skip-native-host) install_native_host_enabled=false ;;
            --firefox-best-effort) firefox_best_effort=true ;;
            --firefox-required) firefox_best_effort=false ;;
            --native-host-best-effort) native_host_best_effort=true ;;
            --native-host-required) native_host_best_effort=false ;;
            # Accepted and ignored: OpenPath no longer ships a Chrome/Edge extension.
            --chromium-best-effort | --chromium-required) ;;
            *)
                log "⚠ Unknown browser integration option: $1"
                return 1
                ;;
        esac
        shift
    done

    if ! install_firefox_extension "$ext_source" "$release_source"; then
        if [ "$firefox_best_effort" = true ]; then
            echo "⚠ Firefox extension not installed (can retry later)"
        else
            return 1
        fi
    fi

    if [ "$install_native_host_enabled" = true ]; then
        if ! install_native_host "$ext_source/native"; then
            if [ "$native_host_best_effort" = true ]; then
                echo "⚠ Native host not installed (can retry later)"
            else
                return 1
            fi
        fi
    fi

    return 0
}

render_firefox_native_host_manifest() {
    local manifest_template="$1"
    local firefox_manifest_path="$2"
    local native_host_path="$3"

    if [ ! -f "$manifest_template" ]; then
        log "⚠ Native host manifest template not found: $manifest_template"
        return 1
    fi

    sed "s|/usr/local/bin/openpath-native-host|$native_host_path|g" \
        "$manifest_template" > "$firefox_manifest_path"
}

install_native_host() {
    local native_source="${1:-$INSTALL_DIR/firefox-extension/native}"
    local native_manifest_dir
    native_manifest_dir="$(get_firefox_native_host_dir)"
    local native_script_dir
    native_script_dir="$(get_native_host_install_dir)"
    local native_host_path="$native_script_dir/$OPENPATH_NATIVE_HOST_SCRIPT_NAME"
    local firefox_manifest_template="$native_source/$OPENPATH_FIREFOX_NATIVE_HOST_FILENAME"
    local firefox_manifest_path="$native_manifest_dir/$OPENPATH_FIREFOX_NATIVE_HOST_FILENAME"

    if [ ! -d "$native_source" ]; then
        log "⚠ Native host directory not found: $native_source"
        return 1
    fi

    log "Installing native messaging host..."

    mkdir -p "$native_manifest_dir" "$native_script_dir"
    local native_host_source="$native_source/$OPENPATH_NATIVE_HOST_SCRIPT_NAME"
    if [ ! -f "$native_host_source" ] && [ -n "${OPENPATH_NATIVE_HOST_BIN:-}" ] && [ -x "${OPENPATH_NATIVE_HOST_BIN}" ]; then
        native_host_source="$OPENPATH_NATIVE_HOST_BIN"
    fi
    if [ -f "$native_host_source" ]; then
        install_binary_atomic "$native_host_source" "$native_host_path" || return 1
    elif [ ! -x "$native_host_path" ]; then
        log "⚠ Native host binary not found: $native_host_path"
        return 1
    fi

    if ! render_firefox_native_host_manifest \
        "$firefox_manifest_template" \
        "$firefox_manifest_path" \
        "$native_host_path"; then
        return 1
    fi

    rm -f "$native_script_dir/openpath-native-host.py" 2>/dev/null || true

    log "✓ Native messaging host installed"
    return 0
}

remove_firefox_extension() {
    local ext_id="$FIREFOX_MANAGED_EXTENSION_ID"
    local firefox_app_id="{ec8030f7-c20a-464f-9b0e-13a3a9e97384}"
    local ext_dir="/usr/share/mozilla/extensions/$firefox_app_id/$ext_id"

    log "Removing Firefox extension..."

    rm -rf "$ext_dir" 2>/dev/null || true

    if [ -f "$FIREFOX_POLICIES" ]; then
        mutate_firefox_policies "remove_managed_extension" "$ext_id"
    fi

    local native_manifest_dir
    native_manifest_dir="$(get_firefox_native_host_dir)"
    local native_script_dir
    native_script_dir="$(get_native_host_install_dir)"
    rm -f "$native_manifest_dir/$OPENPATH_FIREFOX_NATIVE_HOST_FILENAME" \
        "$native_manifest_dir/openpath-native-host.py" 2>/dev/null || true

    # The unified native host binary is also the runtime-dependency overlay
    # CLI and is owned by the package; keep it when the helper resolves to
    # $INSTALL_DIR (uninstall.sh/postrm remove it) and only clean a separate
    # user/dev copy.
    local package_dir_real
    package_dir_real="$(cd "$INSTALL_DIR" 2>/dev/null && pwd -P)"
    if [ -z "$package_dir_real" ]; then
        package_dir_real="${INSTALL_DIR%/}"
    fi
    local native_dir_real
    native_dir_real="$(cd "$native_script_dir" 2>/dev/null && pwd -P)"
    if [ -z "$native_dir_real" ]; then
        native_dir_real="${native_script_dir%/}"
    fi
    rm -f "$native_script_dir/openpath-native-host.py" 2>/dev/null || true
    if [ "$native_dir_real" != "$package_dir_real" ]; then
        rm -f "$native_script_dir/$OPENPATH_NATIVE_HOST_SCRIPT_NAME" 2>/dev/null || true
    fi

    remove_legacy_chromium_extension

    local firefox_dir
    firefox_dir=$(detect_firefox_dir 2>/dev/null)
    if [ -n "$firefox_dir" ]; then
        rm -f "$firefox_dir/defaults/pref/autoconfig.js" 2>/dev/null || true
        rm -f "$firefox_dir/mozilla.cfg" 2>/dev/null || true
    fi

    log "✓ Firefox extension removed"
}

# Scans user home directories for unauthorized Firefox native-messaging-host or
# managed-storage overrides, logs native_host_user_override_detected, and removes
# them. Defense-in-depth alongside 3rdparty policies and signed envelopes.
clean_user_firefox_native_host_overrides() {
    local homes_root="${OPENPATH_USER_HOMES_ROOT:-/home}"
    local ext_id="${FIREFOX_MANAGED_EXTENSION_ID:-openpath-block-monitor@openpath}"
    local host_file="whitelist_native_host.json"
    local found=0

    [ -d "$homes_root" ] || return 0

    local home_dir
    for home_dir in "$homes_root"/*; do
        [ -d "$home_dir" ] || continue
        local candidate
        for candidate in \
            "$home_dir/.mozilla/native-messaging-hosts/$host_file" \
            "$home_dir/.mozilla/managed-storage/${ext_id}.json"; do
            if [ -e "$candidate" ] || [ -L "$candidate" ]; then
                log "⚠ native_host_user_override_detected: removing unauthorized override $candidate"
                rm -f "$candidate" 2>/dev/null || true
                found=$((found + 1))
            fi
        done
    done

    return 0
}
