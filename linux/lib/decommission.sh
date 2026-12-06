#!/bin/bash

# OpenPath - Strict Internet Access Control
# Copyright (C) 2025 OpenPath Authors
#
# This program is free software: you can redistribute it and/or modify
# it under the terms of the GNU Affero General Public License as
# published by the Free Software Foundation, either version 3 of the
# License, or (at your option) any later version.
#
# This program is distributed in the hope that it will be useful,
# but WITHOUT ANY WARRANTY; without even the implied warranty of
# MERCHANTABILITY or FITNESS FOR A PARTICULAR PURPOSE.  See the
# GNU Affero General Public License for more details.
#
# You should have received a copy of the GNU Affero General Public License
# along with this program.  If not, see <https://www.gnu.org/licenses/>.

################################################################################
# decommission.sh - accept the server's decommission directive
#
# The update cycle asks GET /api/machines/client-config for a decommission
# directive and hands it to request_decommission, which:
#   1. hardens /var/lib/openpath-decommission (0700, no symlink),
#   2. writes request.json (0600: apiUrl, machineToken, commandId),
#   3. acknowledges "started" -- the server MUST accept it before anything runs,
#   4. copies the runner to run.sh,
#   5. writes the persistent decommission-openpath.{service,timer} units and
#      enables the timer (units survive a reboot; systemd-run would not).
# The runner (libexec/openpath-decommission.sh) is self-contained and lives
# outside the install tree, so purging the package cannot remove it.
#
# Test/override environment (defaults are the production values):
#   OPENPATH_DECOMMISSION_DIR            state directory
#   OPENPATH_DECOMMISSION_UNIT_DIR       systemd unit directory
#   OPENPATH_DECOMMISSION_RUNNER_SOURCE  runner script to copy to run.sh
################################################################################

DECOMMISSION_UUID_REGEX='^[0-9a-fA-F]{8}-[0-9a-fA-F]{4}-[0-9a-fA-F]{4}-[0-9a-fA-F]{4}-[0-9a-fA-F]{12}$'
DECOMMISSION_UNIT_BASENAME="decommission-openpath"

# Set by request_decommission: scheduled | already-scheduled (staged, runner idle
# between attempts) | in-progress (staged, an attempt is running) | invalid-command-id |
# unsafe-directory | runner-missing | no-credentials | ack-rejected |
# ack-unreachable | stage-failed
DECOMMISSION_OUTCOME=""
DECOMMISSION_ACK_STATUS=""

# Credentials for the current call; never logged and never put in argv.
DECOMMISSION_API_URL=""
DECOMMISSION_MACHINE_TOKEN=""

_decommission_dir() {
    printf '%s' "${OPENPATH_DECOMMISSION_DIR:-/var/lib/openpath-decommission}"
}

_decommission_unit_dir() {
    printf '%s' "${OPENPATH_DECOMMISSION_UNIT_DIR:-/etc/systemd/system}"
}

_decommission_runner_source() {
    printf '%s' "${OPENPATH_DECOMMISSION_RUNNER_SOURCE:-${INSTALL_DIR:-/usr/local/lib/openpath}/libexec/openpath-decommission.sh}"
}

_decommission_log() {
    if declare -F log >/dev/null 2>&1; then
        log "[DECOMMISSION] $*"
    else
        echo "[DECOMMISSION] $*" >&2
    fi
}

_decommission_log_warn() {
    if declare -F log_warn >/dev/null 2>&1; then
        log_warn "[DECOMMISSION] $*"
    else
        echo "[DECOMMISSION] WARN: $*" >&2
    fi
}

# Prints the commandId of a positive directive in the given client-config JSON
# file, or nothing. Only a JSON object whose success is not false and whose
# decommission.commandId is a UUID counts; HTML, garbage and anything else
# yields nothing.
get_decommission_directive() {
    local json_file="${1:-}"
    [[ -n "$json_file" && -f "$json_file" ]] || return 0
    python3 -I - "$json_file" 2>/dev/null <<'PY' || true
import json, re, sys
try:
    with open(sys.argv[1], encoding="utf-8") as handle:
        data = json.load(handle)
    if not isinstance(data, dict) or data.get("success") is False:
        sys.exit(0)
    directive = data.get("decommission")
    if not isinstance(directive, dict):
        sys.exit(0)
    command_id = directive.get("commandId")
    if isinstance(command_id, str) and re.fullmatch(
        r"[0-9a-fA-F]{8}-[0-9a-fA-F]{4}-[0-9a-fA-F]{4}-[0-9a-fA-F]{4}-[0-9a-fA-F]{12}", command_id
    ):
        print(command_id)
except Exception:
    pass
PY
}

# Sets DECOMMISSION_API_URL and DECOMMISSION_MACHINE_TOKEN from the local
# config. The API URL comes from api-url.conf (enrollment), then
# health-api-url.conf, then the prefix of the tokenized whitelist URL.
_decommission_load_credentials() {
    local api_url="" whitelist_url="" token=""
    DECOMMISSION_API_URL=""
    DECOMMISSION_MACHINE_TOKEN=""

    if declare -F get_machine_token_from_whitelist_url_file >/dev/null 2>&1; then
        token="$(get_machine_token_from_whitelist_url_file 2>/dev/null || true)"
    fi
    [[ -n "$token" ]] || return 1

    api_url="$(read_single_line_file "${ETC_CONFIG_DIR:-/etc/openpath}/api-url.conf" 2>/dev/null || true)"
    if [[ -z "$api_url" && -n "${HEALTH_API_URL_CONF:-}" ]]; then
        api_url="$(read_single_line_file "$HEALTH_API_URL_CONF" 2>/dev/null || true)"
    fi
    if [[ -z "$api_url" ]]; then
        whitelist_url="$(read_single_line_file "${WHITELIST_URL_CONF:-}" 2>/dev/null || true)"
        if [[ "$whitelist_url" == *"/w/"* ]]; then
            api_url="${whitelist_url%%/w/*}"
        fi
    fi
    api_url="${api_url%/}"

    # The runner enforces the same shapes; refuse early what it would reject.
    [[ "$api_url" =~ ^https?://[^[:space:]\"\\\']+$ ]] || return 1
    [[ "$token" =~ ^[A-Za-z0-9._~+/=-]+$ ]] || return 1

    DECOMMISSION_API_URL="$api_url"
    DECOMMISSION_MACHINE_TOKEN="$token"
    return 0
}

# _decommission_http <GET|POST> <path> <out_file> [json_payload]
# Prints the HTTP status. The token goes through a curl config on stdin so it
# never shows in `ps`; redirects are never followed.
_decommission_http() {
    local method="$1" path="$2" out_file="$3" payload="${4:-}"
    local -a args=(-sS -K - --connect-timeout 10 --max-time 15 --max-redirs 0 -o "$out_file" -w '%{http_code}')
    if [[ "$method" == "POST" ]]; then
        args+=(-X POST -H 'Content-Type: application/json' --data-binary "$payload")
    fi
    local status
    status="$(printf 'header = "Authorization: Bearer %s"\n' "$DECOMMISSION_MACHINE_TOKEN" |
        curl "${args[@]}" "$DECOMMISSION_API_URL$path" 2>/dev/null)" || status="000"
    printf '%s' "$status"
}

# Asks the server for a decommission directive and prints its commandId, or
# nothing. Only a 200 JSON answer can carry one: a 401/403/404, a timeout or a
# captive-portal page never does.
fetch_decommission_directive() {
    _decommission_load_credentials || return 0
    local body status
    body="$(mktemp)" || return 0
    status="$(_decommission_http GET /api/machines/client-config "$body")"
    if [[ "$status" == "200" ]]; then
        get_decommission_directive "$body"
    fi
    rm -f "${body:?}"
    return 0
}

# Creates/validates the state directory: root-owned 0700 and never a symlink.
_decommission_prepare_dir() {
    local dir
    dir="$(_decommission_dir)"
    if [[ -L "$dir" ]]; then
        _decommission_log_warn "Refusing symlinked decommission directory: $dir"
        return 1
    fi
    if [[ -e "$dir" && ! -d "$dir" ]]; then
        return 1
    fi
    if [[ ! -d "$dir" ]]; then
        (umask 077 && mkdir -m 0700 "$dir") || return 1
    fi
    # Re-check after creation, then pin owner and mode.
    [[ -d "$dir" && ! -L "$dir" ]] || return 1
    chmod 0700 "$dir" || return 1
    if [[ "$(stat -c '%u' "$dir" 2>/dev/null)" != "$(id -u)" ]]; then
        chown root:root "$dir" 2>/dev/null || return 1
    fi
    return 0
}

_decommission_remove_request() {
    local dir
    dir="$(_decommission_dir)"
    rm -f "${dir:?}/request.json" "${dir:?}/request.json.tmp"
}

# True if request.json already names this command and the units are in place.
_decommission_already_scheduled() {
    local command_id="$1" dir unit_dir existing
    dir="$(_decommission_dir)"
    unit_dir="$(_decommission_unit_dir)"
    [[ -d "$dir" && ! -L "$dir" && -f "$dir/request.json" && ! -L "$dir/request.json" ]] || return 1
    [[ -f "$dir/run.sh" && -f "$unit_dir/$DECOMMISSION_UNIT_BASENAME.service" && -f "$unit_dir/$DECOMMISSION_UNIT_BASENAME.timer" ]] || return 1
    existing="$(python3 -I - "$dir/request.json" 2>/dev/null <<'PY' || true
import json, sys
try:
    with open(sys.argv[1], encoding="utf-8") as handle:
        print(json.load(handle)["commandId"])
except Exception:
    pass
PY
)"
    [[ "${existing,,}" == "${command_id,,}" ]]
}

# True while the runner's oneshot service is running an attempt.
_decommission_attempt_in_progress() {
    local state
    state="$(systemctl show --property=ActiveState --value "$DECOMMISSION_UNIT_BASENAME.service" 2>/dev/null || true)"
    [[ "$state" == "activating" || "$state" == "active" ]]
}

# Writes request.json (0600) as a fresh file: any leftover is removed first and
# the create is exclusive, so the token never lands in a pre-existing file.
_decommission_write_request() {
    local command_id="$1" dir request
    dir="$(_decommission_dir)"
    request="$dir/request.json"
    rm -f "${request:?}" "${request:?}.tmp"
    (
        umask 077
        set -o noclobber
        OP_API_URL="$DECOMMISSION_API_URL" OP_TOKEN="$DECOMMISSION_MACHINE_TOKEN" OP_COMMAND_ID="$command_id" \
            python3 -I -c '
import json, os
print(json.dumps({
    "apiUrl": os.environ["OP_API_URL"],
    "machineToken": os.environ["OP_TOKEN"],
    "commandId": os.environ["OP_COMMAND_ID"],
    "ack": "started",
}))
' >"$request.tmp"
    ) || {
        rm -f "${request:?}.tmp"
        return 1
    }
    chmod 0600 "$request.tmp" && mv -f "$request.tmp" "$request"
}

# Returns 0 only for HTTP 200 with a JSON body whose success is true; the HTTP
# status is left in DECOMMISSION_ACK_STATUS.
_decommission_ack_started() {
    local command_id="$1" dir body payload status
    dir="$(_decommission_dir)"
    payload="$(printf '{"commandId":"%s","phase":"started"}' "$command_id")"
    body="$(mktemp "$dir/ack-body.XXXXXX")" || return 1
    status="$(_decommission_http POST /api/machines/decommission/ack "$body" "$payload")"
    DECOMMISSION_ACK_STATUS="$status"
    if [[ "$status" == "200" ]] && python3 -I - "$body" 2>/dev/null <<'PY'; then
import json, sys
with open(sys.argv[1], encoding="utf-8") as handle:
    sys.exit(0 if json.load(handle).get("success") is True else 1)
PY
        rm -f "${body:?}"
        return 0
    fi
    rm -f "${body:?}"
    return 1
}

_decommission_write_units() {
    local dir unit_dir service timer
    dir="$(_decommission_dir)"
    unit_dir="$(_decommission_unit_dir)"
    service="$unit_dir/$DECOMMISSION_UNIT_BASENAME.service"
    timer="$unit_dir/$DECOMMISSION_UNIT_BASENAME.timer"
    mkdir -p "$unit_dir" || return 1
    rm -f "${service:?}" "${timer:?}"

    cat >"$service" <<UNIT || return 1
[Unit]
Description=OpenPath decommission runner

[Service]
Type=oneshot
ExecStart=$dir/run.sh
UNIT
    cat >"$timer" <<UNIT || return 1
[Unit]
Description=OpenPath decommission retry timer

[Timer]
OnActiveSec=60s
OnBootSec=2min
OnUnitInactiveSec=1h
Unit=$DECOMMISSION_UNIT_BASENAME.service

[Install]
WantedBy=timers.target
UNIT
    chmod 0644 "$service" "$timer"
}

# Undo a partly staged request (units, runner, request.json) so that the next
# update cycle starts over instead of finding a half-installed runner.
_decommission_rollback_staging() {
    local dir unit_dir
    dir="$(_decommission_dir)"
    unit_dir="$(_decommission_unit_dir)"
    systemctl disable --now "$DECOMMISSION_UNIT_BASENAME.timer" >/dev/null 2>&1 || true
    _decommission_remove_request
    rm -f "${dir:?}/run.sh"
    rm -f "${unit_dir:?}/${DECOMMISSION_UNIT_BASENAME:?}.service" "${unit_dir:?}/${DECOMMISSION_UNIT_BASENAME:?}.timer"
}

# A reinstall supersedes any pending decommission (the server cancels it when
# the machine registers again). A runner left behind by a failed or unconfirmed
# decommission would otherwise purge the new installation on its next firing:
# stop and remove its units and delete its state directory. A symlink at the
# state directory is removed as a link, never followed. Always returns 0.
cancel_pending_decommission() {
    local dir unit_dir
    dir="$(_decommission_dir)"
    unit_dir="$(_decommission_unit_dir)"
    systemctl disable --now "$DECOMMISSION_UNIT_BASENAME.timer" >/dev/null 2>&1 || true
    systemctl stop "$DECOMMISSION_UNIT_BASENAME.service" >/dev/null 2>&1 || true
    rm -f "${unit_dir:?}/${DECOMMISSION_UNIT_BASENAME:?}.service" "${unit_dir:?}/${DECOMMISSION_UNIT_BASENAME:?}.timer"
    systemctl daemon-reload >/dev/null 2>&1 || true
    if [[ -L "$dir" ]]; then
        _decommission_log_warn "Removing the symlink at $dir without following it"
        rm -f "$dir"
    elif [[ -e "$dir" ]]; then
        rm -rf "${dir:?}"
        _decommission_log "Cancelled a pending decommission runner"
    fi
    rm -f "${dir:?}.finished"
    return 0
}

# Returns 0 if the decommission is scheduled (now or already), 1 otherwise;
# DECOMMISSION_OUTCOME says which. Nothing but the hardened directory and
# request.json is written before the server accepts the "started" ack; if it
# does not, request.json is removed again and no unit is ever created.
request_decommission() {
    local command_id="${1:-}"
    local dir runner_source
    DECOMMISSION_OUTCOME=""
    DECOMMISSION_ACK_STATUS=""

    if [[ ! "$command_id" =~ $DECOMMISSION_UUID_REGEX ]]; then
        DECOMMISSION_OUTCOME="invalid-command-id"
        return 1
    fi

    # An unconfirmed final failure exhausted its ack retries. Do not start the
    # same command again even though the runner and request were removed.
    local finished_file finished_id
    finished_file="$(_decommission_dir).finished"
    if [[ -f "$finished_file" && ! -L "$finished_file" ]]; then
        finished_id="$(cat "$finished_file" 2>/dev/null || true)"
        if [[ "${finished_id,,}" == "${command_id,,}" ]]; then
            DECOMMISSION_OUTCOME="already-finished"
            return 1
        fi
    fi

    if _decommission_already_scheduled "$command_id"; then
        if _decommission_attempt_in_progress; then
            DECOMMISSION_OUTCOME="in-progress"
        else
            DECOMMISSION_OUTCOME="already-scheduled"
        fi
        return 0
    fi

    runner_source="$(_decommission_runner_source)"
    if [[ ! -f "$runner_source" ]]; then
        _decommission_log_warn "Decommission runner not found: $runner_source"
        DECOMMISSION_OUTCOME="runner-missing"
        return 1
    fi

    if ! _decommission_load_credentials; then
        _decommission_log_warn "Decommission directive ignored: API URL or machine token missing from the local config"
        DECOMMISSION_OUTCOME="no-credentials"
        return 1
    fi

    dir="$(_decommission_dir)"
    if ! _decommission_prepare_dir; then
        DECOMMISSION_OUTCOME="unsafe-directory"
        return 1
    fi

    if ! _decommission_write_request "$command_id"; then
        _decommission_remove_request
        DECOMMISSION_OUTCOME="stage-failed"
        return 1
    fi

    if ! _decommission_ack_started "$command_id"; then
        _decommission_remove_request
        _decommission_log_warn "Decommission 'started' acknowledgement not accepted (HTTP ${DECOMMISSION_ACK_STATUS:-000})"
        case "${DECOMMISSION_ACK_STATUS:-}" in
            200 | 400 | 401 | 403) DECOMMISSION_OUTCOME="ack-rejected" ;;
            *) DECOMMISSION_OUTCOME="ack-unreachable" ;;
        esac
        return 1
    fi

    # The server accepted: stage the runner and the persistent units.
    if ! { rm -f "${dir:?}/run.sh" &&
        cp "$runner_source" "$dir/run.sh" &&
        chmod 0700 "$dir/run.sh" &&
        _decommission_write_units &&
        systemctl daemon-reload &&
        systemctl enable --now "$DECOMMISSION_UNIT_BASENAME.timer"; } >/dev/null 2>&1; then
        _decommission_log_warn "Could not stage the decommission runner or enable its timer"
        _decommission_rollback_staging
        DECOMMISSION_OUTCOME="stage-failed"
        return 1
    fi

    _decommission_log "Decommission $command_id scheduled"
    DECOMMISSION_OUTCOME="scheduled"
    return 0
}

# Update-cycle entry point. Returns 0 when a decommission was just scheduled or
# an attempt is running, and the cycle must stop without touching the
# filtering; 1 in every other case (no directive, runner idle between attempts,
# rejected ack, unsafe directory...), so the normal cycle continues and the PC
# keeps filtering with its regular policy.
process_decommission_directive() {
    local command_id
    command_id="$(fetch_decommission_directive)"
    [[ -n "$command_id" ]] || return 1

    if request_decommission "$command_id"; then
        # A fresh runner starts within a minute and a running attempt freezes the
        # agent: the cycle yields. Between attempts (already-scheduled, e.g. after
        # a rollback to the protected state) the agent keeps its normal cycles; a
        # cycle racing an attempt that starts is stopped by its freeze before the
        # network is touched.
        if [[ "$DECOMMISSION_OUTCOME" == "already-scheduled" ]]; then
            _decommission_log "Decommission directive $command_id: already-scheduled; the runner is idle, continuing this update cycle"
            return 1
        fi
        _decommission_log "Decommission directive $command_id: $DECOMMISSION_OUTCOME; skipping this update cycle"
        return 0
    fi
    _decommission_log_warn "Decommission directive $command_id not scheduled: ${DECOMMISSION_OUTCOME:-error}"
    return 1
}
