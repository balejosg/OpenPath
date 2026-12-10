#!/usr/bin/env bats
################################################################################
# apt-lib.bats - Behavior of the resilient APT helpers in linux/lib/apt.sh
################################################################################

load 'test_helper'

setup_apt_lib() {
    export OPENPATH_APT_MIRRORS="http://mirror-a/ubuntu http://mirror-b/ubuntu http://mirror-c/ubuntu"
    export OPENPATH_APT_RETRIES=2
    export OPENPATH_APT_CONF_FILE="$TEST_TMP_DIR/apt.conf.d/80openpath"
    export APT_CALLS="$TEST_TMP_DIR/apt-calls.log"
    export INSTALL_FAILURES_LEFT="$TEST_TMP_DIR/install-failures-left"
    : > "$APT_CALLS"

    # shellcheck source=/dev/null
    source "$PROJECT_DIR/linux/lib/apt.sh"

    rewrite_ubuntu_sources_for_mirror() { printf 'mirror %s\n' "$1" >> "$APT_CALLS"; }
    reset_apt_package_indexes() { :; }
    run_apt_command_with_timeout() { shift; "$@"; }
    sleep() { :; }
    apt-get() {
        if [ "$1" = "update" ] || [ "$1" = "-qq" ] || [ "$2" = "update" ]; then
            printf 'update\n' >> "$APT_CALLS"
            return 0
        fi
        printf 'install\n' >> "$APT_CALLS"
        local left
        left="$(cat "$INSTALL_FAILURES_LEFT")"
        if [ "$left" -gt 0 ]; then
            printf '%s\n' "$((left - 1))" > "$INSTALL_FAILURES_LEFT"
            return 124
        fi
        return 0
    }
}

@test "apt_install_with_retry downloads the retry from the next mirror after a stalled install" {
    setup_apt_lib
    printf '1\n' > "$INSTALL_FAILURES_LEFT"

    apt_install_with_retry "demo packages" apt-get install -y demo

    run cat "$APT_CALLS"
    [ "$output" = "$(printf 'mirror http://mirror-a/ubuntu\nupdate\ninstall\nmirror http://mirror-b/ubuntu\nupdate\ninstall')" ]
}

@test "apt_install_with_retry wraps around the mirror list" {
    setup_apt_lib
    export OPENPATH_APT_RETRIES=4
    printf '3\n' > "$INSTALL_FAILURES_LEFT"

    apt_install_with_retry "demo packages" apt-get install -y demo

    run grep '^mirror' "$APT_CALLS"
    [ "$output" = "$(printf 'mirror http://mirror-a/ubuntu\nmirror http://mirror-b/ubuntu\nmirror http://mirror-c/ubuntu\nmirror http://mirror-a/ubuntu')" ]
}

@test "apt_update_with_retry still starts from the first mirror" {
    setup_apt_lib

    apt_update_with_retry

    run cat "$APT_CALLS"
    [ "$output" = "$(printf 'mirror http://mirror-a/ubuntu\nupdate')" ]
}

@test "apt.sh rotates mirrors when sourced by dash (the e2e Dockerfiles use /bin/sh)" {
    command -v dash >/dev/null 2>&1 || skip "dash not installed"

    mkdir -p "$TEST_TMP_DIR/bin"
    INSTALL_FAILURES_LEFT="$TEST_TMP_DIR/install-failures-left"
    printf '1\n' > "$INSTALL_FAILURES_LEFT"
    cat > "$TEST_TMP_DIR/bin/apt-get" <<'FAKE'
#!/bin/sh
case "$*" in *update*) exit 0 ;; esac
left="$(cat "$INSTALL_FAILURES_LEFT")"
if [ "$left" -gt 0 ]; then echo "$((left - 1))" > "$INSTALL_FAILURES_LEFT"; exit 124; fi
echo installed
FAKE
    chmod +x "$TEST_TMP_DIR/bin/apt-get"

    cat > "$TEST_TMP_DIR/dash-run.sh" <<'SCRIPT'
. "$APT_LIB"
rewrite_ubuntu_sources_for_mirror() { printf 'mirror %s\n' "$1"; }
reset_apt_package_indexes() { :; }
sleep() { :; }
apt_install_with_retry demo apt-get install -y demo
SCRIPT

    run env PATH="$TEST_TMP_DIR/bin:$PATH" APT_LIB="$PROJECT_DIR/linux/lib/apt.sh" \
        INSTALL_FAILURES_LEFT="$INSTALL_FAILURES_LEFT" \
        OPENPATH_APT_MIRRORS="http://mirror-a/ubuntu http://mirror-b/ubuntu" \
        OPENPATH_APT_CONF_FILE="$TEST_TMP_DIR/apt.conf.d/80openpath" \
        dash "$TEST_TMP_DIR/dash-run.sh"
    [ "$status" -eq 0 ]
    [[ "$output" == *"mirror http://mirror-a/ubuntu"*"mirror http://mirror-b/ubuntu"* ]]
}
