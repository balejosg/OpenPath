#!/usr/bin/env bash
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
PROJECT_ROOT="$(cd "$SCRIPT_DIR/../../.." && pwd)"

IMAGE_TAG="${OPENPATH_APT_CONTRACT_IMAGE_TAG:-openpath-apt-contracts:latest}"
CONTAINER_NAME="${OPENPATH_APT_CONTRACT_CONTAINER_NAME:-openpath-apt-contracts-$$}"
SERVER_PORT="${OPENPATH_APT_CONTRACT_PORT:-18082}"

_context_dir=""
_repo_dir=""
_gnupg_home=""

cleanup() {
    if [ -n "${CONTAINER_NAME:-}" ]; then
        # OpenPath marks resolv.conf immutable; in a container that is Docker's
        # bind-mounted file, which then blocks removing the container.
        docker exec "$CONTAINER_NAME" chattr -i /etc/resolv.conf >/dev/null 2>&1 || true
        docker rm -f "$CONTAINER_NAME" >/dev/null 2>&1 || true
    fi

    if [ -n "${_context_dir:-}" ] && [ -d "$_context_dir" ]; then
        rm -rf "$_context_dir" || true
    fi

    if [ -n "${_repo_dir:-}" ] && [ -d "$_repo_dir" ]; then
        rm -rf "$_repo_dir" || true
    fi

    if [ -n "${_gnupg_home:-}" ] && [ -d "$_gnupg_home" ]; then
        rm -rf "$_gnupg_home" || true
    fi

    return 0
}

debug_container() {
    echo ""
    echo "APT contract container diagnostics..."
    docker ps -a || true
    echo ""
    docker exec "$CONTAINER_NAME" systemctl --no-pager --failed 2>/dev/null || true
    echo ""
    docker exec "$CONTAINER_NAME" journalctl --no-pager -n 200 2>/dev/null || true
}

on_error() {
    local rc=$?
    echo ""
    echo "Linux APT contracts failed (exit code: $rc)"
    debug_container
    exit "$rc"
}

trap cleanup EXIT
trap on_error ERR

require_cmd() {
    local cmd="$1"
    if ! command -v "$cmd" >/dev/null 2>&1; then
        echo "Missing required command: $cmd" >&2
        exit 1
    fi
}

require_file() {
    local path="$1"
    if [ ! -f "$path" ]; then
        echo "Missing required file: $path" >&2
        exit 1
    fi
}

require_dir() {
    local path="$1"
    if [ ! -d "$path" ]; then
        echo "Missing required directory: $path" >&2
        exit 1
    fi
}

wait_for_systemd() {
    local max_iters=24
    local sleep_sec=2

    for _ in $(seq 1 "$max_iters"); do
        state="$(docker exec "$CONTAINER_NAME" systemctl is-system-running 2>/dev/null || true)"
        case "$state" in
            running|degraded)
                return 0
                ;;
        esac
        sleep "$sleep_sec"
    done

    echo "Timed out waiting for systemd to boot" >&2
    return 1
}

create_context() {
    local tmp
    tmp="$(mktemp -d -t openpath-apt-contracts.XXXXXXXX)"

    mkdir -p "$tmp/linux" "$tmp/runtime"
    cp -a "$PROJECT_ROOT/linux/." "$tmp/linux/"
    cp -a "$PROJECT_ROOT/runtime/." "$tmp/runtime/"
    cp -a "$PROJECT_ROOT/VERSION" "$tmp/"
    require_file "$PROJECT_ROOT/runtime/browser-policy-spec.json"

    cat > "$tmp/Dockerfile" <<'EOF'
FROM ubuntu:24.04

ENV DEBIAN_FRONTEND=noninteractive
ENV container=docker

COPY linux/lib/apt.sh /tmp/openpath-apt.sh
RUN . /tmp/openpath-apt.sh \
    && apt_install_with_retry "APT contract base packages" apt-get install -y \
    systemd \
    systemd-sysv \
    iproute2 \
    procps \
    curl \
    gnupg \
    ca-certificates \
    python3 \
    && rm -rf /var/lib/apt/lists/*

RUN rm -f /lib/systemd/system/multi-user.target.wants/* \
    /etc/systemd/system/*.wants/* \
    /lib/systemd/system/local-fs.target.wants/* \
    /lib/systemd/system/sockets.target.wants/*udev* \
    /lib/systemd/system/sockets.target.wants/*initctl* \
    /lib/systemd/system/sysinit.target.wants/systemd-tmpfiles-setup* \
    /lib/systemd/system/systemd-update-utmp*

WORKDIR /openpath
COPY VERSION ./VERSION
COPY linux/ ./linux/
COPY runtime/ ./runtime/

STOPSIGNAL SIGRTMIN+3
VOLUME ["/sys/fs/cgroup"]
CMD ["/lib/systemd/systemd"]
EOF

    echo "$tmp"
}

build_package() {
    local version="$1"

    require_file "$PROJECT_ROOT/firefox-extension/manifest.json"
    require_dir "$PROJECT_ROOT/firefox-extension/dist"
    require_dir "$PROJECT_ROOT/firefox-extension/popup"
    require_dir "$PROJECT_ROOT/firefox-extension/blocked"
    require_dir "$PROJECT_ROOT/firefox-extension/native"
    require_dir "$PROJECT_ROOT/firefox-extension/icons"

    (
        cd "$PROJECT_ROOT"
        ./linux/scripts/build/build-deb.sh "$version" 1
    )
}

create_local_apt_repo() {
    local version="$1"
    local package_path="$PROJECT_ROOT/build/openpath-dnsmasq_${version}-1_amd64.deb"
    local key_id=""
    local release_dir=""
    local pool_dir=""

    require_file "$package_path"

    _repo_dir="$(mktemp -d -t openpath-apt-repo.XXXXXXXX)"
    _gnupg_home="$(mktemp -d -t openpath-apt-gpg.XXXXXXXX)"
    chmod 700 "$_gnupg_home"
    release_dir="$_repo_dir/dists/stable"
    pool_dir="$_repo_dir/pool/main"

    GNUPGHOME="$_gnupg_home" gpg --batch --pinentry-mode loopback --passphrase '' \
        --quick-gen-key "OpenPath Test APT <apt-test@openpath.local>" rsa3072 sign 0

    key_id="$(
        GNUPGHOME="$_gnupg_home" gpg --batch --with-colons --list-secret-keys \
            | awk -F: '/^fpr:/ { print $10; exit }'
    )"

    if [ -z "$key_id" ]; then
        echo "Failed to generate a temporary GPG key for APT contracts" >&2
        exit 1
    fi

    mkdir -p "$release_dir/main/binary-amd64" "$pool_dir"
    cp "$package_path" "$pool_dir/"
    cp "$PROJECT_ROOT/linux/scripts/build/apt-setup.sh" "$_repo_dir/apt-setup.sh"

    (
        cd "$_repo_dir"
        dpkg-scanpackages --arch amd64 pool > "dists/stable/main/binary-amd64/Packages"
    )
    gzip -kf "$release_dir/main/binary-amd64/Packages"

    apt-ftparchive \
        -o APT::FTPArchive::Release::Origin="OpenPath Test APT" \
        -o APT::FTPArchive::Release::Label="OpenPath Test APT" \
        -o APT::FTPArchive::Release::Suite="stable" \
        -o APT::FTPArchive::Release::Codename="stable" \
        -o APT::FTPArchive::Release::Architectures="amd64" \
        -o APT::FTPArchive::Release::Components="main" \
        release "$release_dir" > "$release_dir/Release"

    GNUPGHOME="$_gnupg_home" gpg --batch --yes --pinentry-mode loopback --default-key "$key_id" \
        --armor --detach-sign -o "$release_dir/Release.gpg" "$release_dir/Release"
    GNUPGHOME="$_gnupg_home" gpg --batch --yes --pinentry-mode loopback --default-key "$key_id" \
        --clearsign -o "$release_dir/InRelease" "$release_dir/Release"
    GNUPGHOME="$_gnupg_home" gpg --armor --export "$key_id" > "$_repo_dir/pubkey.gpg"
}

start_container() {
    _context_dir="$(create_context)"
    docker build -t "$IMAGE_TAG" -f "$_context_dir/Dockerfile" "$_context_dir"

    docker rm -f "$CONTAINER_NAME" >/dev/null 2>&1 || true
    docker run -d --name "$CONTAINER_NAME" \
        --privileged \
        --cgroupns=host \
        -v /sys/fs/cgroup:/sys/fs/cgroup:rw \
        "$IMAGE_TAG" >/dev/null

    wait_for_systemd
    docker exec "$CONTAINER_NAME" mkdir -p /tmp/openpath-apt-repo
    docker cp "$_repo_dir/." "$CONTAINER_NAME:/tmp/openpath-apt-repo/"
    docker exec "$CONTAINER_NAME" bash -lc "
        set -euo pipefail
        nohup python3 -m http.server '$SERVER_PORT' --bind 127.0.0.1 --directory /tmp/openpath-apt-repo \
            >/tmp/openpath-apt-http.log 2>&1 &
    "

    docker exec "$CONTAINER_NAME" bash -lc "
        set -euo pipefail
        for _ in \$(seq 1 20); do
            if curl -fsS 'http://127.0.0.1:${SERVER_PORT}/pubkey.gpg' >/dev/null 2>&1; then
                exit 0
            fi
            sleep 0.5
        done
        echo 'Timed out waiting for local in-container APT repository server' >&2
        exit 1
    "
}

run_contracts() {
    local version="$1"
    local repo_url="http://127.0.0.1:${SERVER_PORT}"

    docker exec "$CONTAINER_NAME" bash -lc "
        set -euo pipefail
        export OPENPATH_APT_REPO_URL='$repo_url'
        /openpath/linux/scripts/build/apt-setup.sh --stable
        grep -q \"$repo_url stable main\" /etc/apt/sources.list.d/openpath.list
        test -f /usr/share/keyrings/openpath.gpg
    "

    docker exec "$CONTAINER_NAME" bash -lc "
        set -euo pipefail
        export OPENPATH_APT_REPO_URL='$repo_url'
        /openpath/linux/scripts/build/apt-setup.sh --stable
    "

    docker exec "$CONTAINER_NAME" bash -lc "
        set -euo pipefail
        export OPENPATH_APT_REPO_URL='$repo_url'
        /openpath/linux/scripts/build/apt-bootstrap.sh --skip-setup --package-version '$version'
        dpkg -s openpath-dnsmasq | grep -q 'Version: ${version}-1'
        test -f /etc/dnsmasq.d/openpath.conf
        grep -q 'OPENPATH_DNS_SINKHOLE_IPV4:-192.0.2.1' /usr/local/lib/openpath/lib/defaults.conf
        grep -q 'OPENPATH_DNS_SINKHOLE_IPV6:-100::' /usr/local/lib/openpath/lib/defaults.conf
        test -f /usr/local/lib/openpath/lib/dns-firewall-contract.sh
        ! grep -RsnE '^address=/#/$|blocked-test\.invalid' \
            /etc/dnsmasq.d/openpath.conf \
            /usr/local/lib/openpath \
            /usr/local/bin/openpath \
            /usr/local/bin/openpath-update.sh
        command -v openpath >/dev/null
        test ! -f /usr/lib/mozilla/native-messaging-hosts/whitelist_native_host.json
        systemctl is-enabled openpath-dnsmasq.timer >/dev/null
    "

    run_decommission_contract "$version"

    # A runner left behind by an earlier decommission (failed or unconfirmed)
    # must be cancelled by the reinstall below, never purge the new install.
    docker exec "$CONTAINER_NAME" bash -lc '
        set -euo pipefail
        install -d -m 0700 /var/lib/openpath-decommission
        printf "{}\n" > /var/lib/openpath-decommission/request.json
        printf "#!/bin/bash\nexit 0\n" > /var/lib/openpath-decommission/run.sh
        chmod 0700 /var/lib/openpath-decommission/run.sh
        printf "[Service]\nType=oneshot\nExecStart=/var/lib/openpath-decommission/run.sh\n" \
            > /etc/systemd/system/decommission-openpath.service
        printf "[Timer]\nOnActiveSec=1h\n[Install]\nWantedBy=timers.target\n" \
            > /etc/systemd/system/decommission-openpath.timer
        systemctl daemon-reload
        systemctl enable decommission-openpath.timer >/dev/null 2>&1
    '

    # Reinstall so the classic uninstall.sh contract still runs against a live install.
    docker exec "$CONTAINER_NAME" bash -lc "
        set -euo pipefail
        export OPENPATH_APT_REPO_URL='$repo_url'
        /openpath/linux/scripts/build/apt-setup.sh --stable
        /openpath/linux/scripts/build/apt-bootstrap.sh --skip-setup --package-version '$version'
        dpkg -s openpath-dnsmasq >/dev/null
        test ! -e /var/lib/openpath-decommission
        test ! -e /etc/systemd/system/decommission-openpath.service
        test ! -e /etc/systemd/system/decommission-openpath.timer
    "

    docker exec "$CONTAINER_NAME" bash -lc '
        set -euo pipefail
        /openpath/linux/uninstall.sh --auto-yes
        test ! -e /etc/dnsmasq.d/openpath.conf
        test ! -e /usr/local/bin/openpath-update.sh
        test ! -d /usr/local/lib/openpath
        test ! -e /etc/systemd/system/openpath-sse-listener.service
    '
}

run_decommission_contract() {
    local version="$1"

    # Mirrors what the agent stages for a remote decommission: a state directory
    # outside the install tree, the runner copied there and persistent units.
    docker exec -i "$CONTAINER_NAME" bash -s <<'EOS'
set -euo pipefail
cat > /tmp/ack-server.py <<'PY'
import json
from http.server import BaseHTTPRequestHandler, HTTPServer

class Handler(BaseHTTPRequestHandler):
    def do_POST(self):
        length = int(self.headers.get("Content-Length", "0"))
        body = self.rfile.read(length).decode()
        with open("/tmp/ack.log", "a") as log:
            log.write(self.path + " " + self.headers.get("Authorization", "") + " " + body + "\n")
        payload = json.dumps({"success": True}).encode()
        self.send_response(200)
        self.send_header("Content-Type", "application/json")
        self.send_header("Content-Length", str(len(payload)))
        self.end_headers()
        self.wfile.write(payload)

    def log_message(self, *args):
        pass

HTTPServer(("127.0.0.1", 18091), Handler).serve_forever()
PY
rm -f /tmp/ack.log
nohup python3 /tmp/ack-server.py >/tmp/ack-server.log 2>&1 &
for _ in $(seq 1 20); do
    if python3 -c "import socket; socket.create_connection(('127.0.0.1', 18091), 1)" 2>/dev/null; then
        break
    fi
    sleep 0.5
done

install -d -m 0700 /var/lib/openpath-decommission
cat > /var/lib/openpath-decommission/request.json <<'JSON'
{"apiUrl":"http://127.0.0.1:18091","machineToken":"apt-contract-token","commandId":"123e4567-e89b-42d3-a456-426614174000","ack":"started"}
JSON
chmod 600 /var/lib/openpath-decommission/request.json
install -m 0700 /usr/local/lib/openpath/libexec/openpath-decommission.sh /var/lib/openpath-decommission/run.sh
cat > /etc/systemd/system/decommission-openpath.service <<'UNIT'
[Unit]
Description=OpenPath remote decommission
[Service]
Type=oneshot
ExecStart=/var/lib/openpath-decommission/run.sh
UNIT
cat > /etc/systemd/system/decommission-openpath.timer <<'UNIT'
[Unit]
Description=OpenPath remote decommission retries
[Timer]
OnActiveSec=60s
OnBootSec=2min
OnUnitActiveSec=1h
[Install]
WantedBy=timers.target
UNIT
systemctl daemon-reload

# The purge must restore the resolver from the backup in /var/lib/openpath
# before deleting it (split-DNS networks only resolve their captive portal
# through their own DNS). Plant a recognisable backup; the container's own
# resolver (the install-time backup) is put back after the check so the rest
# of the lane keeps its DNS.
if grep -Eq '^nameserver ' /var/lib/openpath/resolv.conf.backup 2>/dev/null \
    && ! grep -Eq '^nameserver 127\.0\.0\.1' /var/lib/openpath/resolv.conf.backup; then
    cp /var/lib/openpath/resolv.conf.backup /tmp/resolv.conf.lane
else
    printf 'nameserver 8.8.8.8\n' > /tmp/resolv.conf.lane
fi
printf 'nameserver 192.0.2.53\n' > /var/lib/openpath/resolv.conf.backup
rm -f /var/lib/openpath/resolv.conf.symlink.backup
# The runner only removes OpenPath once the network's own DNS answers. Model a
# NetworkManager desktop as far as this container allows: the open state starts
# systemd-resolved with no network DNS, only a FallbackDNS that answers (the
# resolved stub would answer through it, and must not count), and NetworkManager
# pushes the network DNS as a link DNS when the runner asks it to reload. The
# container has no NetworkManager and no DHCP lease, so a stand-in nmcli does the
# push with the container's resolver as the network DNS. Not modelled: a real
# DHCP renewal, NetworkManager's own timing, split DNS.
lane_dns="$(awk '$1 == "nameserver" { print $2; exit }' /tmp/resolv.conf.lane)"
lane_iface="$(ip -o -4 route show default | awk '{ print $5; exit }')"
install -d /etc/systemd/resolved.conf.d
printf '[Resolve]\nDNS=\nFallbackDNS=%s\n' "$lane_dns" > /etc/systemd/resolved.conf.d/openpath-apt-lane.conf
systemctl try-restart systemd-resolved 2>/dev/null || true
cat > /usr/local/bin/nmcli <<NMCLI
#!/bin/bash
# Stand-in for NetworkManager's DNS push (apt lane only).
if [ "\$1 \$2 \$3" = "general reload dns-rc" ]; then
    echo "nmcli \$*" >> /tmp/nmcli.log
    exec resolvectl dns "$lane_iface" "$lane_dns"
fi
exit 0
NMCLI
chmod 0755 /usr/local/bin/nmcli
rm -f /tmp/nmcli.log

# Network first, failed purge: the runner opens the network and checks it
# BEFORE purging, so a purge that fails leaves the PC on the network's DNS with
# no OpenPath rules (never filtered without its agent), and the failed ack
# still arrives. apt-get and dpkg are made to fail for this one firing.
install -d /tmp/fail-purge-bin /etc/systemd/system/decommission-openpath.service.d
printf '#!/bin/bash\necho "E: simulated purge failure" >&2\nexit 100\n' > /tmp/fail-purge-bin/apt-get
printf '#!/bin/bash\necho "dpkg: simulated purge failure" >&2\nexit 2\n' > /tmp/fail-purge-bin/dpkg
chmod 0755 /tmp/fail-purge-bin/apt-get /tmp/fail-purge-bin/dpkg
printf '[Service]\nEnvironment=PATH=/tmp/fail-purge-bin:/usr/local/sbin:/usr/local/bin:/usr/sbin:/usr/bin:/sbin:/bin\n' \
    > /etc/systemd/system/decommission-openpath.service.d/fail-purge.conf
systemctl daemon-reload
systemctl start decommission-openpath.service || true
journalctl --no-pager -u decommission-openpath.service -n 40 | grep -F "answered by the network DNS $lane_dns" || {
    journalctl --no-pager -u decommission-openpath.service -n 80 >&2 || true
    echo "the network check did not pass before the purge" >&2
    exit 1
}
# Behind the resolved stub the check waited for the network DNS instead of
# accepting the FallbackDNS answer.
grep -qF 'nmcli general reload dns-rc' /tmp/nmcli.log
dpkg -s openpath-dnsmasq >/dev/null
grep -q '^/api/machines/decommission/ack Bearer apt-contract-token .*"phase": "failed"' /tmp/ack.log
grep -q '"attempt": 1, "final": false, "error": "apt-get purge openpath-dnsmasq exited 100' /tmp/ack.log
test -f /var/lib/openpath-decommission/request.json
test -f /etc/systemd/system/decommission-openpath.timer
# State B: dnsmasq stopped, no OpenPath rules, the network's resolver answers.
! systemctl is-active --quiet dnsmasq
test -z "$(iptables -S OUTPUT | grep -v '^-P OUTPUT ACCEPT$' || true)"
! ipset list openpath-allow-dst >/dev/null 2>&1
! grep -Eq '^nameserver (127\.0\.0\.1|::1)[[:space:]]*$' /etc/resolv.conf
getent ahosts www.msftconnecttest.com >/dev/null
# The agent was frozen, not removed: its timers are still enabled.
systemctl is-enabled --quiet openpath-dnsmasq.timer
rm -rf /etc/systemd/system/decommission-openpath.service.d /tmp/fail-purge-bin
systemctl daemon-reload
: > /tmp/ack.log

# The purge removes /usr/local/lib/openpath and /var/lib/openpath; the runner
# (and its state directory) must survive that long enough to ack.
if ! systemctl start decommission-openpath.service; then
    journalctl --no-pager -u decommission-openpath.service -n 80 >&2 || true
    exit 1
fi

dpkg -s openpath-dnsmasq >/dev/null 2>&1 && { echo "package still installed" >&2; exit 1; }
test ! -e /etc/dnsmasq.d/openpath.conf
test ! -d /usr/local/lib/openpath
test ! -d /var/lib/openpath
if systemctl list-unit-files --no-legend 'openpath-*' | grep -q .; then
    echo "openpath-* units remain" >&2
    systemctl list-unit-files --no-legend 'openpath-*' >&2
    exit 1
fi
test ! -e /etc/systemd/system/openpath-sse-listener.service
# DNS restored: the resolver no longer points only at the (removed) local dnsmasq.
grep -q '^nameserver' /etc/resolv.conf
! grep -Eq '^nameserver (127\.0\.0\.1|::1)[[:space:]]*$' /etc/resolv.conf
if ! systemctl is-active --quiet systemd-resolved; then
    grep -qx 'nameserver 192.0.2.53' /etc/resolv.conf
fi
cat /tmp/resolv.conf.lane > /etc/resolv.conf
# The runner reached the ack and then removed its own units and directory.
grep -q '^/api/machines/decommission/ack Bearer apt-contract-token .*"phase": "completed"' /tmp/ack.log
test ! -e /var/lib/openpath-decommission
test ! -e /etc/systemd/system/decommission-openpath.service
test ! -e /etc/systemd/system/decommission-openpath.timer
rm -f /etc/systemd/resolved.conf.d/openpath-apt-lane.conf /usr/local/bin/nmcli /tmp/nmcli.log
resolvectl revert "$lane_iface" 2>/dev/null || true
systemctl try-restart systemd-resolved 2>/dev/null || true
pkill -f ack-server.py || true
EOS
    echo "Decommission runner contract passed (version $version)"
}

main() {
    local version

    require_cmd docker
    require_cmd gpg
    require_cmd dpkg-scanpackages
    require_cmd apt-ftparchive

    version="$(cat "$PROJECT_ROOT/VERSION")"

    build_package "$version"
    create_local_apt_repo "$version"
    start_container
    run_contracts "$version"

    echo ""
    echo "Linux APT bootstrap contracts passed"
}

main "$@"
