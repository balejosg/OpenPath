#!/usr/bin/env bats
################################################################################
# port-53.bats - Linux port 53 release contract
#
# Covers lib/port-53.sh and the three update/remove paths that must not kill
# DNS servers owned by other programs (libvirt, LXD, NetworkManager sharing).
################################################################################

load 'test_helper'

setup() {
    setup_std_lib_layout
}

PRERM="$PROJECT_DIR/linux/debian-package/DEBIAN/prerm"
UNINSTALL="$PROJECT_DIR/linux/uninstall.sh"
SELF_UPDATE_PACKAGE="$PROJECT_DIR/linux/lib/openpath-self-update-package.sh"

write_release_driver() {
    cat > "$TEST_TMP_DIR/release-driver.sh" <<'DRIVER'
#!/bin/bash
set -euo pipefail

if [ "${DRIVER_NO_SS:-0}" != "1" ]; then
    ss() {
        if [ -n "${SS_EMPTY_AFTER_TERM:-}" ] && [ -f "$TERM_MARKER" ]; then
            printf '%s\n' "Netid State  Recv-Q Send-Q Local Address:Port Peer Address:Port Process"
            return 0
        fi
        if [ -n "${SS_AFTER_TERM_FILE:-}" ] && [ -f "$TERM_MARKER" ]; then
            cat "$SS_AFTER_TERM_FILE"
            return 0
        fi
        cat "$SS_FILE"
    }
fi

kill() {
    printf 'kill %s\n' "$*" >> "$CALL_LOG"
    if [ "${1:-}" = "-TERM" ]; then
        : > "$TERM_MARKER"
    fi
    return 0
}

sleep() {
    printf 'sleep %s\n' "$*" >> "$CALL_LOG"
}

# shellcheck source=/dev/null
source "$PORT53_LIB"
release_openpath_port_53
echo "rc=$?"
DRIVER
    chmod +x "$TEST_TMP_DIR/release-driver.sh"
}

init_release_test() {
    export PORT53_LIB="$PROJECT_DIR/linux/lib/port-53.sh"
    export CALL_LOG="$TEST_TMP_DIR/calls.log"
    export TERM_MARKER="$TEST_TMP_DIR/term.marker"
    export SS_FILE="$TEST_TMP_DIR/ss.txt"
    : > "$CALL_LOG"
    rm -f "$TERM_MARKER"
    write_release_driver
}

assert_log_has() {
    if ! grep -qF -- "$1" "$CALL_LOG"; then
        echo "expected '$1' in calls log:" >&2
        cat "$CALL_LOG" >&2
        return 1
    fi
}

assert_log_has_no() {
    if grep -qF -- "$1" "$CALL_LOG"; then
        echo "unexpected '$1' in calls log:" >&2
        cat "$CALL_LOG" >&2
        return 1
    fi
}

@test "release ignores dnsmasq neighbors on other addresses without sleeping or killing" {
    init_release_test
    cat > "$SS_FILE" <<'EOF'
Netid State  Recv-Q Send-Q Local Address:Port Peer Address:Port Process
udp UNCONN 0 0 192.168.122.1:53 0.0.0.0:* users:(("dnsmasq",pid=1001,fd=4))
udp UNCONN 0 0 127.0.0.100:53 0.0.0.0:* users:(("dnsmasq",pid=1002,fd=5))
udp UNCONN 0 0 [fe80::1]%virbr0:53 [::]:* users:(("dnsmasq",pid=1003,fd=6))
EOF

    run "$TEST_TMP_DIR/release-driver.sh"

    [ "$status" -eq 0 ]
    [[ "$output" == *"rc=0"* ]]
    assert_log_has_no "kill "
    assert_log_has_no "sleep "
}

@test "release sends TERM only to the conflicting 127.0.0.1:53 pid and no KILL if it exits" {
    init_release_test
    cat > "$SS_FILE" <<'EOF'
Netid State  Recv-Q Send-Q Local Address:Port Peer Address:Port Process
udp UNCONN 0 0 127.0.0.1:53 0.0.0.0:* users:(("dnsmasq",pid=4242,fd=4))
EOF
    export SS_EMPTY_AFTER_TERM=1

    run "$TEST_TMP_DIR/release-driver.sh"

    [ "$status" -eq 0 ]
    [[ "$output" == *"rc=0"* ]]
    assert_log_has "kill -TERM 4242"
    assert_log_has_no "kill -KILL"
    assert_log_has_no "4243"
    [ "$(grep -c '^kill ' "$CALL_LOG")" -eq 1 ]
}

@test "release sends KILL to the conflicting pid that survives TERM" {
    init_release_test
    cat > "$SS_FILE" <<'EOF'
Netid State  Recv-Q Send-Q Local Address:Port Peer Address:Port Process
udp UNCONN 0 0 127.0.0.1:53 0.0.0.0:* users:(("dnsmasq",pid=4242,fd=4))
EOF

    run "$TEST_TMP_DIR/release-driver.sh"

    [ "$status" -eq 0 ]
    [[ "$output" == *"rc=0"* ]]
    assert_log_has "kill -TERM 4242"
    assert_log_has "kill -KILL 4242"
    assert_log_has_no "4243"
    [ "$(grep -c '^kill ' "$CALL_LOG")" -eq 2 ]
}

@test "release with a neighbor and a conflict only acts on the conflicting process" {
    init_release_test
    cat > "$SS_FILE" <<'EOF'
Netid State  Recv-Q Send-Q Local Address:Port Peer Address:Port Process
udp UNCONN 0 0 127.0.0.100:53 0.0.0.0:* users:(("dnsmasq",pid=2027,fd=4))
udp UNCONN 0 0 127.0.0.1:53 0.0.0.0:* users:(("dnsmasq",pid=4242,fd=5))
tcp LISTEN 0 4096 192.168.122.1:53 0.0.0.0:* users:(("dnsmasq",pid=2028,fd=6))
EOF

    run "$TEST_TMP_DIR/release-driver.sh"

    [ "$status" -eq 0 ]
    [[ "$output" == *"rc=0"* ]]
    assert_log_has "kill -TERM 4242"
    assert_log_has "kill -KILL 4242"
    assert_log_has_no "2027"
    assert_log_has_no "2028"
}

@test "release handles both processes listed on a wildcard 0.0.0.0:53 line" {
    init_release_test
    cat > "$SS_FILE" <<'EOF'
Netid State  Recv-Q Send-Q Local Address:Port Peer Address:Port Process
udp UNCONN 0 0 0.0.0.0:53 0.0.0.0:* users:(("dnsmasq",pid=1111,fd=4),("dnsmasq",pid=2222,fd=5))
EOF

    run "$TEST_TMP_DIR/release-driver.sh"

    [ "$status" -eq 0 ]
    [[ "$output" == *"rc=0"* ]]
    assert_log_has "kill -TERM 1111 2222"
    assert_log_has "kill -KILL 1111 2222"
    assert_log_has_no "3333"
    [[ "$output" == *"1111"* ]]
    [[ "$output" == *"2222"* ]]
    [[ "$output" == *"0.0.0.0:53"* ]]
}

@test "release leaves the systemd-resolved stub 127.0.0.53 alone" {
    init_release_test
    cat > "$SS_FILE" <<'EOF'
Netid State  Recv-Q Send-Q Local Address:Port Peer Address:Port Process
udp UNCONN 0 0 127.0.0.53%lo:53 0.0.0.0:* users:(("systemd-resolve",pid=7171,fd=13))
EOF

    run "$TEST_TMP_DIR/release-driver.sh"

    [ "$status" -eq 0 ]
    [[ "$output" == *"rc=0"* ]]
    assert_log_has_no "kill "
    assert_log_has_no "sleep "
}

@test "release returns 0 when a conflicting line has no users or pid" {
    init_release_test
    cat > "$SS_FILE" <<'EOF'
Netid State  Recv-Q Send-Q Local Address:Port Peer Address:Port Process
udp UNCONN 0 0 127.0.0.1:53 0.0.0.0:*
EOF

    run "$TEST_TMP_DIR/release-driver.sh"

    [ "$status" -eq 0 ]
    [[ "$output" == *"rc=0"* ]]
    assert_log_has_no "kill "
}

@test "release returns 0 when ss is unavailable" {
    init_release_test
    local no_ss_bin="$TEST_TMP_DIR/no-ss-bin"
    mkdir -p "$no_ss_bin"
    ln -s "$(command -v awk)" "$no_ss_bin/awk"

    run env DRIVER_NO_SS=1 PATH="$no_ss_bin" "$TEST_TMP_DIR/release-driver.sh"

    [ "$status" -eq 0 ]
    [[ "$output" == *"rc=0"* ]]
    assert_log_has_no "kill "
    assert_log_has_no "sleep "
}

@test "update, prerm and uninstall no longer kill dnsmasq by name or use fuser on port 53" {
    local file
    for file in "$SELF_UPDATE_PACKAGE" "$PRERM" "$UNINSTALL"; do
        [ -f "$file" ]
        if grep -nE '(pkill|pgrep)[[:space:]].*dnsmasq|dnsmasq.*(pkill|pgrep)|fuser[[:space:]].*53|fuser.*(udp|tcp)' "$file"; then
            echo "forbidden process killer remains in $file" >&2
            return 1
        fi
    done
}

@test "prerm and uninstall load the shared port 53 library" {
    grep -qF 'source /usr/local/lib/openpath/lib/port-53.sh' "$PRERM"
    grep -qF 'release_openpath_port_53' "$PRERM"
    grep -qF 'release_openpath_port_53' "$SELF_UPDATE_PACKAGE"
    grep -qF 'lib/port-53.sh' "$UNINSTALL"
    grep -qF 'release_openpath_port_53' "$UNINSTALL"
}

extract_port_53_block() {
    sed -n '/^[[:space:]]*# BEGIN openpath_port_53_release$/,/^[[:space:]]*# END openpath_port_53_release$/p' "$1"
}

write_missing_library_driver() {
    local kind="$1"
    local block_file="$TEST_TMP_DIR/port-53-block.sh"
    local driver="$TEST_TMP_DIR/missing-library-driver.sh"
    extract_port_53_block "$2" > "$block_file"
    [ -s "$block_file" ]

    if [ "$kind" = "prerm" ]; then
        sed -i "s#/usr/local/lib/openpath/lib/port-53.sh#$TEST_TMP_DIR/does-not-exist/port-53.sh#g" "$block_file"
    fi

    cat > "$driver" <<'DRIVER'
#!/bin/bash
set -euo pipefail
kill() { echo "kill $*" >> "$FAKE_KILL_LOG"; }
pkill() { echo "pkill $*" >> "$FAKE_KILL_LOG"; }
pgrep() { echo "pgrep $*" >> "$FAKE_KILL_LOG"; }
fuser() { echo "fuser $*" >> "$FAKE_KILL_LOG"; }
DRIVER
    if [ "$kind" = "uninstall" ]; then
        mkdir -p "$TEST_TMP_DIR/without-lib"
        driver="$TEST_TMP_DIR/without-lib/uninstall-driver.sh"
        cat > "$driver" <<'DRIVER'
#!/bin/bash
set -euo pipefail
kill() { echo "kill $*" >> "$FAKE_KILL_LOG"; }
pkill() { echo "pkill $*" >> "$FAKE_KILL_LOG"; }
pgrep() { echo "pgrep $*" >> "$FAKE_KILL_LOG"; }
fuser() { echo "fuser $*" >> "$FAKE_KILL_LOG"; }
DRIVER
    fi
    cat "$block_file" >> "$driver"
    printf '\necho "continued"\n' >> "$driver"
    chmod +x "$driver"
}

@test "prerm without the port 53 library kills nobody and continues" {
    export FAKE_KILL_LOG="$TEST_TMP_DIR/fake-kill.log"
    : > "$FAKE_KILL_LOG"
    write_missing_library_driver "prerm" "$PRERM"

    run "$TEST_TMP_DIR/missing-library-driver.sh"

    [ "$status" -eq 0 ]
    [[ "$output" == *"continued"* ]]
    [ ! -s "$FAKE_KILL_LOG" ]
}

@test "uninstall without the port 53 library kills nobody and continues" {
    export FAKE_KILL_LOG="$TEST_TMP_DIR/fake-kill.log"
    : > "$FAKE_KILL_LOG"
    write_missing_library_driver "uninstall" "$UNINSTALL"

    run "$TEST_TMP_DIR/without-lib/uninstall-driver.sh"

    [ "$status" -eq 0 ]
    [[ "$output" == *"continued"* ]]
    [ ! -s "$FAKE_KILL_LOG" ]
}
