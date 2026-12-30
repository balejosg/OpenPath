#!/bin/bash
################################################################################
# test_helper.bash - Funciones comunes para tests bats
################################################################################

# Directorio de tests
TEST_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
PROJECT_DIR="$(cd "$TEST_DIR/.." && pwd)"

# Directorio temporal para tests
TEST_TMP_DIR=""

# Resolves the unified Rust native host binary used by overlay/native-host tests.
openpath_native_host_binary() {
    local candidate
    for candidate in \
        "${OPENPATH_NATIVE_HOST_BIN:-}" \
        "$PROJECT_DIR/linux/build-rust/openpath-native-host" \
        "$PROJECT_DIR/rust/target/release/openpath-native-host" \
        "$PROJECT_DIR/rust/target/debug/openpath-native-host"; do
        [ -n "$candidate" ] || continue
        if [ -x "$candidate" ]; then
            printf '%s\n' "$candidate"
            return 0
        fi
    done
    local cargo_bin="${CARGO:-}"
    if [ -z "$cargo_bin" ] && command -v cargo >/dev/null 2>&1; then
        cargo_bin="$(command -v cargo)"
    fi
    if [ -z "$cargo_bin" ] && [ -x "${HOME:-}/.cargo/bin/cargo" ]; then
        cargo_bin="${HOME}/.cargo/bin/cargo"
    fi
    [ -n "$cargo_bin" ] || return 1
    "$cargo_bin" build --release --manifest-path "$PROJECT_DIR/rust/Cargo.toml" -p openpath-native-host >&2 || return 1
    candidate="$PROJECT_DIR/rust/target/release/openpath-native-host"
    [ -x "$candidate" ] || return 1
    printf '%s\n' "$candidate"
}

# Mount a production-shaped Linux fixture folder for the published native host.
# The binary is copied to a temporary name in the target folder and renamed so
# a cross-device source still works without leaving a symlink that hides the
# fixture path from current_exe().
native_host_mount_fixture() {
    local root="$1"
    mkdir -p \
        "$root/etc/openpath" \
        "$root/var/lib/openpath" \
        "$root/var/lib/openpath/runtime-dependency-queue" \
        "$root/var/lib/openpath/captive-portal-recovery-queue" \
        "$root/var/lib/openpath/captive-portal-recovery-result" \
        "$root/var/lib/openpath/captive-portal-recovery-progress" \
        "$root/usr/local/bin" \
        "$root/tmp" \
        "$root/run/openpath" \
        "$root/home"

    local source binary tmp_copy descriptor
    source="$(openpath_native_host_binary)"
    binary="$root/openpath-native-host"
    tmp_copy="$root/.openpath-native-host.tmp.$$"
    cp "$source" "$tmp_copy"
    chmod 0755 "$tmp_copy"
    mv -f "$tmp_copy" "$binary"

    descriptor="$root/openpath-native-host.fixture.json"
    python3 - "$descriptor" "$root" "$root/native-host.log" "$root/browser-activity.json" <<'PYFIXTURE'
import json
import sys

descriptor, root, log_path, activity_path = sys.argv[1:5]
with open(descriptor, 'w', encoding='utf-8') as handle:
    json.dump({
        'root': root,
        'dnsLookup': False,
        'portalProbe': False,
        'logPath': log_path,
        'activityPath': activity_path,
        'readyTimeoutMs': 300,
        'readyPollMs': 10,
    }, handle)
    handle.write('\n')
PYFIXTURE
    printf '%s\n' "$binary"
}

# Setup antes de cada test
setup() {
    # Crear directorio temporal único para este test
    TEST_TMP_DIR=$(mktemp -d)
    export CONFIG_DIR="$TEST_TMP_DIR/config"
    export INSTALL_DIR="$TEST_TMP_DIR/install"
    mkdir -p "$CONFIG_DIR"
    mkdir -p "$INSTALL_DIR/lib" "$INSTALL_DIR/libexec"
    
    # Copiar librerías al directorio de test
    cp "$PROJECT_DIR/linux/lib/"*.sh "$INSTALL_DIR/lib/" 2>/dev/null || true
    cp "$PROJECT_DIR/linux/libexec/"* "$INSTALL_DIR/libexec/" 2>/dev/null || true

    if [ -z "${OPENPATH_NATIVE_HOST_BIN:-}" ]; then
        local candidate
        for candidate in \
            "$PROJECT_DIR/linux/build-rust/openpath-native-host" \
            "$PROJECT_DIR/rust/target/release/openpath-native-host" \
            "$PROJECT_DIR/rust/target/debug/openpath-native-host"; do
            if [ -x "$candidate" ]; then
                export OPENPATH_NATIVE_HOST_BIN="$candidate"
                break
            fi
        done
    fi
}

# Teardown después de cada test
teardown() {
    if [ -n "$TEST_TMP_DIR" ] && [ -d "$TEST_TMP_DIR" ]; then
        rm -rf "$TEST_TMP_DIR"
    fi
}

# Helper: crear whitelist de prueba
create_test_whitelist() {
    local file="${1:-$TEST_TMP_DIR/whitelist.txt}"
    cat > "$file" << 'EOF'
## WHITELIST
google.com
github.com
example.org

## BLOCKED-SUBDOMAINS
ads.google.com
tracking.example.org

## BLOCKED-PATHS
example.org/ads
google.com/tracking
EOF
    echo "$file"
}

# Helper: crear whitelist desactivada
create_disabled_whitelist() {
    local file="${1:-$TEST_TMP_DIR/whitelist.txt}"
    cat > "$file" << 'EOF'
#DESACTIVADO

## WHITELIST
google.com
EOF
    echo "$file"
}

# Helper: mock de un comando
mock_command() {
    local cmd="$1"
    local output="$2"
    local exit_code="${3:-0}"
    
    eval "$cmd() { echo '$output'; return $exit_code; }"
    export -f "${cmd:?}"
}

# Helper: load non-empty, non-comment lines from shared contract fixtures
load_contract_fixture_lines() {
    local fixture_file="$1"
    local fixture_path="$PROJECT_DIR/tests/contracts/$fixture_file"

    while IFS= read -r line || [ -n "$line" ]; do
        line="${line%$'\r'}"
        [[ -z "${line//[[:space:]]/}" ]] && continue
        [[ "$line" =~ ^[[:space:]]*# ]] && continue
        printf '%s\n' "$line"
    done < "$fixture_path"
}

# Helper: split comma-separated values into normalized lines
csv_to_lines() {
    local csv="$1"
    local entry
    local values=()

    IFS=',' read -r -a values <<< "$csv"
    for entry in "${values[@]}"; do
        entry="${entry//[[:space:]]/}"
        [ -n "$entry" ] && printf '%s\n' "$entry"
    done
}

# Helper: create the standard tmp dir layout used by most linux agent tests.
# Sets TEST_TMP_DIR, CONFIG_DIR, INSTALL_DIR and copies linux/lib/*.sh into
# INSTALL_DIR/lib. Call from within a local setup() before any file-specific work.
setup_std_lib_layout() {
    TEST_TMP_DIR=$(mktemp -d)
    export CONFIG_DIR="$TEST_TMP_DIR/config"
    export INSTALL_DIR="$TEST_TMP_DIR/install"
    mkdir -p "$CONFIG_DIR"
    mkdir -p "$INSTALL_DIR/lib"
    cp "$PROJECT_DIR/linux/lib/"*.sh "$INSTALL_DIR/lib/" 2>/dev/null || true
}

# Helper: install a minimal log() mock into the current shell and export it so
# subprocesses see it. Echoes the message to stdout so tests can still capture
# it, without the timestamps and file writes of the real logger.
setup_mock_log() {
    log() { echo "$1"; }
    export -f log
}
