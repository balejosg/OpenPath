#!/usr/bin/env python3
"""
Native Messaging Host para Monitor de Bloqueos de Red

Este script actúa como puente entre la extensión de Firefox y el sistema
de whitelist. Recibe solicitudes de la extensión y ejecuta comandos del
sistema para verificar o añadir dominios.

Instalación:
  1. Copiar a /usr/local/bin/openpath-native-host.py
  2. Hacer ejecutable: chmod +x /usr/local/bin/openpath-native-host.py
  3. Registrar el manifest en Firefox

Protocolo:
  - Recibe: JSON con estructura {"action": "...", "domains": [...]}
  - Envía: JSON con estructura {"success": bool, "results": [...]}
"""

import sys
import json
import struct
import subprocess
import os
import re
import socket
import hashlib
import fcntl
import threading
import time
from pathlib import Path
from datetime import datetime, timezone

WHITELIST_CMD_CANDIDATES = ["/usr/local/bin/openpath", "/usr/local/bin/whitelist"]
MAX_DOMAINS = 50
MAX_PATH_RULES = 500
MAX_LOG_SIZE_MB = 5
BLOCKED_DNS_SENTINELS = {"0.0.0.0", "::", "192.0.2.1", "100::"}
ANSI_ESCAPE_RE = re.compile(r"\x1b\[[0-9;]*m")
UPDATE_TRIGGER_LOCK = threading.Lock()
RUNTIME_DEPENDENCY_BATCH_LIMIT = 20
RUNTIME_DEPENDENCY_SOURCE = "firefox-webrequest-local"
RUNTIME_DEPENDENCY_READY_TIMEOUT_MS_DEFAULT = 8000
RUNTIME_DEPENDENCY_READY_POLL_MS_DEFAULT = 100
# Phase 2C persistent transport protocol version and retirement switch.
NATIVE_HOST_PROTOCOL_VERSION = 2
RUNTIME_DEPENDENCY_TRANSPORT_CONF_DEFAULT = "/etc/openpath/runtime-dependency-persistent-transport.conf"
EXTENSION_DIAGNOSTICS_CONF_DEFAULT = "/etc/openpath/extension-diagnostics.conf"
CHATTY_ACTIONS = {
    "check-local-runtime-dependency",
    "get-policy-version",
    "get-local-content-policy",
    "get-blocked-paths",
    "get-blocked-subdomains",
    "get-allowed-paths",
}
RUNTIME_DEPENDENCY_HOST_RE = re.compile(
    r"^[a-z0-9](?:[a-z0-9-]{0,61}[a-z0-9])?(?:\.[a-z0-9](?:[a-z0-9-]{0,61}[a-z0-9])?)+$"
)
PROTECTED_POLICY_HOSTS = {
    "raw.githubusercontent.com",
    "github.com",
    "githubusercontent.com",
    "api.github.com",
    "release-assets.githubusercontent.com",
    "objects.githubusercontent.com",
    "sourceforge.net",
    "downloads.sourceforge.net",
    "detectportal.firefox.com",
    "firefox-portal-detection.com",
    "connectivity-check.ubuntu.com",
    "captive.apple.com",
    "www.msftconnecttest.com",
    "clients3.google.com",
    "ntp.ubuntu.com",
    "time.google.com",
    "pool.ntp.org",
    "security.ubuntu.com",
    "archive.ubuntu.com",
    "changelogs.ubuntu.com",
    "aus5.mozilla.org",
    "firefox.settings.services.mozilla.com",
    "firefox-settings-attachments.cdn.mozilla.net",
    "content-signature-2.cdn.mozilla.net",
    "download.mozilla.org",
    "download.cdn.mozilla.net",
    "archive.mozilla.org",
    "ftp.mozilla.org",
    "safebrowsing.googleapis.com",
    "addons.mozilla.org",
    "versioncheck.addons.mozilla.org",
    "services.addons.mozilla.org",
    "ciscobinary.openh264.org",
    "redirector.gvt1.com",
    "clients2.googleusercontent.com",
}


def get_log_path():
    xdg_data = os.environ.get("XDG_DATA_HOME")
    if xdg_data:
        log_dir = Path(xdg_data) / "openpath"
    else:
        log_dir = Path.home() / ".local" / "share" / "openpath"

    try:
        log_dir.mkdir(parents=True, exist_ok=True)
        return log_dir / "native-host.log"
    except (PermissionError, OSError):
        return Path("/tmp/openpath-native-host.log")


LOG_FILE = get_log_path()


def normalize_runtime_dependency_host(value):
    if not isinstance(value, str):
        return ""
    normalized = value.strip().strip(".").lower()
    if normalized.endswith(".local"):
        return ""
    if len(normalized) < 4 or len(normalized) > 253:
        return ""
    if not RUNTIME_DEPENDENCY_HOST_RE.match(normalized):
        return ""
    return normalized


def get_runtime_dependency_queue_dir():
    return Path(
        os.environ.get(
            "OPENPATH_RUNTIME_DEPENDENCY_QUEUE_DIR",
            "/var/lib/openpath/runtime-dependency-queue",
        )
    )


def format_utc_timestamp():
    return datetime.now(timezone.utc).replace(microsecond=0).isoformat().replace(
        "+00:00", "Z"
    )


def validate_runtime_dependency_entry(entry):
    """Validates and normalizes a runtime dependency payload.

    Returns (error_response_or_None, anchor_host, dependency_host, request_type).
    """
    if not isinstance(entry, dict):
        return (
            {
                "success": False,
                "action": "allow-local-runtime-dependency",
                "error": "Invalid runtime dependency payload",
            },
            "",
            "",
            "",
        )

    anchor_host = normalize_runtime_dependency_host(entry.get("anchorHost"))
    dependency_host = normalize_runtime_dependency_host(entry.get("dependencyHost"))
    request_type = str(entry.get("requestType", "")).strip().lower()
    if not anchor_host or not dependency_host or not request_type:
        return (
            {
                "success": False,
                "action": "allow-local-runtime-dependency",
                "error": "Invalid runtime dependency payload",
            },
            "",
            "",
            "",
        )
    if request_type == "main_frame":
        return (
            {
                "success": False,
                "action": "allow-local-runtime-dependency",
                "anchorHost": anchor_host,
                "dependencyHost": dependency_host,
                "requestType": request_type,
                "error": "main_frame dependencies are not supported",
            },
            anchor_host,
            dependency_host,
            request_type,
        )
    return (None, anchor_host, dependency_host, request_type)


def write_runtime_dependency_request(entry):
    error_response, anchor_host, dependency_host, request_type = validate_runtime_dependency_entry(entry)
    if error_response is not None:
        return error_response

    queue_dir = get_runtime_dependency_queue_dir()
    if not queue_dir.is_dir():
        return {
            "success": False,
            "action": "allow-local-runtime-dependency",
            "anchorHost": anchor_host,
            "dependencyHost": dependency_host,
            "requestType": request_type,
            "error": "Queue directory not configured",
        }

    request_id = f"{int(time.time() * 1000)}-{os.getpid()}-{os.urandom(8).hex()}"
    request_path = queue_dir / f"{request_id}.json"
    payload = {
        "version": 1,
        "queuedAt": format_utc_timestamp(),
        "anchorHost": anchor_host,
        "dependencyHost": dependency_host,
        "requestType": request_type,
        "source": RUNTIME_DEPENDENCY_SOURCE,
    }
    flags = os.O_WRONLY | os.O_CREAT | os.O_EXCL
    if hasattr(os, "O_NOFOLLOW"):
        flags |= os.O_NOFOLLOW
    fd = os.open(request_path, flags, 0o600)
    with os.fdopen(fd, "w", encoding="utf-8") as handle:
        json.dump(payload, handle, separators=(",", ":"))
        handle.write("\n")

    return {
        "success": True,
        "action": "allow-local-runtime-dependency",
        "anchorHost": anchor_host,
        "dependencyHost": dependency_host,
        "requestType": request_type,
        "queued": True,
        "source": RUNTIME_DEPENDENCY_SOURCE,
    }


def enqueue_runtime_dependency_request(entry):
    """Non-blocking allow: validate, queue, and answer with the per-entry state.

    The systemd path unit (`openpath-runtime-dependency-apply.path`) observes the new
    queue file and applies the batch; no explicit worker nudge is required here.
    """
    error_response, anchor_host, dependency_host, request_type = validate_runtime_dependency_entry(entry)
    if error_response is not None:
        return error_response

    state = get_runtime_dependency_entry_states({(anchor_host, dependency_host)})[(anchor_host, dependency_host)]
    if state["ready"]:
        return {
            "success": True,
            "action": "allow-local-runtime-dependency",
            "anchorHost": anchor_host,
            "dependencyHost": dependency_host,
            "requestType": request_type,
            "queued": False,
            "ready": True,
            "runtimeDependencyState": "ready",
            "mode": "enqueue",
            "source": RUNTIME_DEPENDENCY_SOURCE,
        }

    response = write_runtime_dependency_request(entry)
    if response.get("success") is not True:
        return response

    response = dict(response)
    response.update(
        {
            "mode": "enqueue",
            "queued": True,
            "ready": False,
            "runtimeDependencyState": "pending",
        }
    )
    return response


def enqueue_runtime_dependency_batch(entries):
    """Non-blocking batch allow: validate and queue entries, answering per-entry states."""
    if not isinstance(entries, list) or not entries:
        return {
            "success": False,
            "action": "allow-local-runtime-dependency-batch",
            "error": "Invalid runtime dependency batch payload",
            "results": [],
        }

    validated = []
    for entry in entries[:RUNTIME_DEPENDENCY_BATCH_LIMIT]:
        error_response, anchor_host, dependency_host, request_type = validate_runtime_dependency_entry(entry)
        validated.append((entry, error_response, anchor_host, dependency_host, request_type))

    pairs = {
        (anchor_host, dependency_host)
        for (_, error_response, anchor_host, dependency_host, _) in validated
        if error_response is None
    }
    states = get_runtime_dependency_entry_states(pairs) if pairs else {}

    results = []
    queued_count = 0
    for entry, error_response, anchor_host, dependency_host, request_type in validated:
        if error_response is not None:
            results.append(error_response)
            continue

        if states[(anchor_host, dependency_host)]["ready"]:
            results.append(
                {
                    "success": True,
                    "action": "allow-local-runtime-dependency",
                    "anchorHost": anchor_host,
                    "dependencyHost": dependency_host,
                    "requestType": request_type,
                    "queued": False,
                    "ready": True,
                    "runtimeDependencyState": "ready",
                    "mode": "enqueue",
                    "source": RUNTIME_DEPENDENCY_SOURCE,
                }
            )
            continue

        response = write_runtime_dependency_request(entry)
        if response.get("success") is not True:
            results.append(response)
            continue

        result = dict(response)
        result.update(
            {
                "mode": "enqueue",
                "queued": True,
                "ready": False,
                "runtimeDependencyState": "pending",
            }
        )
        results.append(result)
        queued_count += 1

    if len(entries) > RUNTIME_DEPENDENCY_BATCH_LIMIT:
        results.append(
            {
                "success": False,
                "action": "allow-local-runtime-dependency",
                "error": "Runtime dependency batch limit exceeded",
            }
        )

    return {
        "success": all(result.get("success") is True for result in results),
        "action": "allow-local-runtime-dependency-batch",
        "mode": "enqueue",
        "count": len(results),
        "queuedCount": queued_count,
        "results": results,
    }


def get_runtime_dependency_overlay_path():
    return Path(
        os.environ.get(
            "OPENPATH_RUNTIME_DEPENDENCY_OVERLAY_FILE",
            "/var/lib/openpath/runtime-dependency-overlay.json",
        )
    )


def read_runtime_dependency_overlay_state():
    """Devuelve (generation, appliedGeneration, entries) del overlay local."""
    overlay_path = get_runtime_dependency_overlay_path()
    try:
        if not overlay_path.is_file():
            return 0, 0, []
        parsed = json.loads(overlay_path.read_text(encoding="utf-8"))
    except (OSError, UnicodeDecodeError, json.JSONDecodeError):
        return 0, 0, []
    if not isinstance(parsed, dict):
        return 0, 0, []

    generation = parsed.get("generation", 0)
    applied_generation = parsed.get("appliedGeneration", 0)
    if not isinstance(generation, int) or isinstance(generation, bool):
        generation = 0
    if not isinstance(applied_generation, int) or isinstance(applied_generation, bool):
        applied_generation = 0
    entries = [entry for entry in parsed.get("entries", []) if isinstance(entry, dict)]
    return max(generation, 0), max(applied_generation, 0), entries


def find_runtime_dependency_entry(anchor_host, dependency_host, entries):
    for entry in entries:
        entry_anchor = normalize_runtime_dependency_host(entry.get("anchorHost"))
        entry_dependency = normalize_runtime_dependency_host(entry.get("dependencyHost"))
        if entry_anchor == anchor_host and entry_dependency == dependency_host:
            return entry
    return None


def entry_is_ready(entry, generation, applied_generation):
    """Per-entry readiness rule: stamped entries gate on their own generation.

    Legacy entries without a per-entry generation fall back to the document-level
    rule (applied >= generation) so overlays written before this change keep the
    historical behavior.
    """
    if not isinstance(entry, dict):
        return False
    entry_generation = entry.get("generation")
    if isinstance(entry_generation, int) and not isinstance(entry_generation, bool) and entry_generation > 0:
        return applied_generation >= entry_generation
    return generation > 0 and applied_generation >= generation


def get_runtime_dependency_entry_states(pairs):
    """Reads the overlay once and returns per-pair readiness states.

    `pairs` is an iterable of (anchor_host, dependency_host). The result maps each
    pair to {"ready", "runtimeDependencyState", maybe "expiresAt"}.
    """
    generation, applied_generation, entries = read_runtime_dependency_overlay_state()
    states = {}
    for anchor_host, dependency_host in pairs:
        entry = find_runtime_dependency_entry(anchor_host, dependency_host, entries)
        ready = entry_is_ready(entry, generation, applied_generation)
        state = {
            "ready": bool(ready),
            "runtimeDependencyState": "ready" if ready else "pending",
        }
        if isinstance(entry, dict) and isinstance(entry.get("expiresAt"), str):
            state["expiresAt"] = entry["expiresAt"]
        states[(anchor_host, dependency_host)] = state
    return states


def is_runtime_dependency_ready(anchor_host, dependency_host):
    states = get_runtime_dependency_entry_states({(anchor_host, dependency_host)})
    return bool(states[(anchor_host, dependency_host)]["ready"])


def get_runtime_dependency_ready_timeout_ms():
    raw = os.environ.get("OPENPATH_RUNTIME_DEPENDENCY_READY_TIMEOUT_MS", "")
    try:
        value = int(raw)
    except ValueError:
        value = RUNTIME_DEPENDENCY_READY_TIMEOUT_MS_DEFAULT
    return max(value, 0)


def get_runtime_dependency_ready_poll_ms():
    raw = os.environ.get("OPENPATH_RUNTIME_DEPENDENCY_READY_POLL_MS", "")
    try:
        value = int(raw)
    except ValueError:
        value = RUNTIME_DEPENDENCY_READY_POLL_MS_DEFAULT
    return min(max(value, 10), 1000)


def wait_for_runtime_dependencies_ready(pairs, timeout_ms=None):
    """Espera acotada a que cada par (anchor, dependency) figure aplicado en el overlay."""
    pending = set(pairs)
    if not pending:
        return True

    if timeout_ms is None:
        timeout_ms = get_runtime_dependency_ready_timeout_ms()
    poll_ms = get_runtime_dependency_ready_poll_ms()
    deadline = time.monotonic() + max(timeout_ms, 0) / 1000.0

    while pending:
        pending = {
            pair for pair in pending if not is_runtime_dependency_ready(pair[0], pair[1])
        }
        if not pending:
            return True
        remaining = deadline - time.monotonic()
        if remaining <= 0:
            return False
        time.sleep(min(poll_ms / 1000.0, remaining))
    return True


def rotate_log_if_needed():
    try:
        if (
            LOG_FILE.exists()
            and LOG_FILE.stat().st_size > MAX_LOG_SIZE_MB * 1024 * 1024
        ):
            backup = LOG_FILE.with_suffix(".log.old")
            if backup.exists():
                backup.unlink()
            LOG_FILE.rename(backup)
    except Exception:
        pass


def log_debug(message):
    try:
        with open(LOG_FILE, "a") as f:
            timestamp = datetime.now().strftime("%Y-%m-%d %H:%M:%S")
            f.write(f"[{timestamp}] {message}\n")
    except Exception:
        pass


def get_runtime_dependency_transport_conf_path():
    return Path(
        os.environ.get(
            "OPENPATH_RUNTIME_DEPENDENCY_TRANSPORT_CONF",
            RUNTIME_DEPENDENCY_TRANSPORT_CONF_DEFAULT,
        )
    )


def persistent_transport_disabled():
    """Retirement switch for the Phase 2C persistent transport.

    Reads /etc/openpath/runtime-dependency-persistent-transport.conf (or the
    OPENPATH_RUNTIME_DEPENDENCY_TRANSPORT_CONF override) so turning the new
    transport off never requires a new XPI. Default: enabled.
    """
    try:
        path = get_runtime_dependency_transport_conf_path()
        if not path.is_file():
            return False
        content = path.read_text(encoding="utf-8", errors="replace").strip().lower()
    except OSError:
        return False
    if not content:
        return False
    if "=" in content:
        _, _, content = content.partition("=")
        content = content.strip()
    return content in {"1", "true", "yes", "on", "disabled"}


def get_native_host_capabilities():
    capabilities = []
    if not persistent_transport_disabled():
        capabilities.append("runtime-dependency-enqueue")
    capabilities.append("runtime-dependency-check-batch")
    capabilities.append("message-id-echo")
    if not persistent_transport_disabled():
        capabilities.append("runtime-dependency-auto-reload")
    if not persistent_transport_disabled() and not extension_diagnostics_disabled():
        capabilities.append("extension-diagnostics")
    if not persistent_transport_disabled():
        capabilities.append("browser-activity")
    return capabilities


def get_browser_activity_path():
    override = os.environ.get("OPENPATH_BROWSER_ACTIVITY_PATH", "").strip()
    if override:
        return Path(override)
    xdg_state = os.environ.get("XDG_STATE_HOME", "").strip()
    if xdg_state:
        return Path(xdg_state) / "openpath" / "browser-activity.json"
    home = os.environ.get("HOME", "").strip()
    if home:
        return Path(home) / ".local" / "state" / "openpath" / "browser-activity.json"
    return Path("/tmp") / f"openpath-browser-activity-{os.getuid()}.json"


def handle_record_browser_activity():
    path = get_browser_activity_path()
    count = 0
    try:
        if path.exists():
            existing = json.loads(path.read_text(encoding="utf-8"))
            if isinstance(existing, dict) and isinstance(existing.get("activityCount"), int) and existing["activityCount"] > 0:
                count = existing["activityCount"]
    except (OSError, ValueError):
        count = 0

    count += 1
    now_iso = datetime.now(timezone.utc).strftime("%Y-%m-%dT%H:%M:%SZ")
    payload = {"lastActivityAt": now_iso, "activityCount": count}
    try:
        path.parent.mkdir(parents=True, exist_ok=True)
        temp_path = path.with_name(f".{path.name}.{os.getpid()}.tmp")
        temp_path.write_text(json.dumps(payload, separators=(",", ":")), encoding="utf-8")
        os.replace(temp_path, path)
    except OSError as exc:
        return {
            "success": False,
            "action": "record-browser-activity",
            "error": f"browser activity failed: {exc}",
        }

    return {
        "success": True,
        "action": "record-browser-activity",
        "lastActivityAt": now_iso,
        "activityCount": count,
    }


def get_extension_diagnostics_conf_path():
    return Path(
        os.environ.get(
            "OPENPATH_EXTENSION_DIAGNOSTICS_CONF",
            EXTENSION_DIAGNOSTICS_CONF_DEFAULT,
        )
    )


def extension_diagnostics_disabled():
    """Retirement switch for the Phase 2E extension diagnostics action.

    Reads /etc/openpath/extension-diagnostics.conf (or the
    OPENPATH_EXTENSION_DIAGNOSTICS_CONF override) so turning the diagnostics off
    never requires a new XPI. Default: enabled.
    """
    try:
        path = get_extension_diagnostics_conf_path()
        if not path.is_file():
            return False
        content = path.read_text(encoding="utf-8", errors="replace").strip().lower()
    except OSError:
        return False
    if not content:
        return False
    if "=" in content:
        _, _, content = content.partition("=")
        content = content.strip()
    return content in {"1", "true", "yes", "on", "disabled"}


EXTENSION_DIAGNOSTIC_ALLOWED_FIELDS = (
    "ts", "kind", "tabId", "frameId", "type", "anchorHost", "dependencyHost",
    "host", "transport", "from", "to", "outcome", "ms", "reason", "navigationId",
    "methodKnown", "committed", "source",
)
_extension_diagnostic_window = {"start": time.time(), "messages": 0}

_URL_LIKE = re.compile(r"^[a-zA-Z][a-zA-Z0-9+.-]*://")


def sanitize_extension_diagnostic_event(event):
    """Phase 2E E1 sanitizer: hosts, types, reason codes, ids and ms only.

    URLs, free text and unknown fields are dropped so a compromised or buggy
    caller cannot leak page data into the user's native-host.log.
    """
    sanitized = {}
    if not isinstance(event, dict):
        return sanitized
    for field in EXTENSION_DIAGNOSTIC_ALLOWED_FIELDS:
        if field not in event:
            continue
        value = event[field]
        if isinstance(value, bool):
            sanitized[field] = value
            continue
        if isinstance(value, (int, float)):
            sanitized[field] = int(value)
            continue
        text = str(value).strip()
        if not text or _URL_LIKE.match(text):
            continue
        sanitized[field] = text[:120]
    return sanitized


def handle_report_extension_diagnostics(message):
    """Writes the extension diagnostics batch as stage=extension-diagnostic lines."""
    written = 0
    dropped = 0
    try:
        now = time.time()
        if now - _extension_diagnostic_window["start"] >= 60:
            _extension_diagnostic_window["start"] = now
            _extension_diagnostic_window["messages"] = 0
        _extension_diagnostic_window["messages"] += 1
        if _extension_diagnostic_window["messages"] > 60:
            return {
                "success": True,
                "action": "report-extension-diagnostics",
                "written": 0,
                "rateLimited": True,
            }

        events = message.get("events", [])
        if not isinstance(events, list):
            events = []
        for event in events[:50]:
            sanitized = sanitize_extension_diagnostic_event(event)
            if not sanitized:
                continue
            log_debug("stage=extension-diagnostic " + json.dumps(sanitized, separators=(",", ":")))
            written += 1
        if len(events) > 50:
            dropped = len(events) - 50
    except Exception as error:  # pragma: no cover - defensive
        return {
            "success": False,
            "action": "report-extension-diagnostics",
            "error": f"extension diagnostics failed: {error}",
        }
    return {
        "success": True,
        "action": "report-extension-diagnostics",
        "written": written,
        "dropped": dropped,
    }


_chatty_action_state = {"counts": {}, "last_summary": time.time()}


def record_chatty_action(action):
    """Counts poll-style actions and logs a summary instead of one line per poll."""
    try:
        counts = _chatty_action_state["counts"]
        counts[action] = counts.get(action, 0) + 1
        now = time.time()
        elapsed = now - _chatty_action_state["last_summary"]
        if elapsed >= 60 or sum(counts.values()) >= 500:
            summary = " ".join(f"{key}={value}" for key, value in sorted(counts.items()))
            log_debug(f"chatty-aggregate windowSeconds={int(elapsed)} {summary}")
            _chatty_action_state["counts"] = {}
            _chatty_action_state["last_summary"] = now
    except Exception:
        pass


_dependency_ready_state = {}


def update_dependency_ready_state(anchor_host, dependency_host, ready):
    """Logs only false->true readiness transitions for runtime dependencies."""
    key = f"{str(anchor_host).lower()}|{str(dependency_host).lower()}"
    previous = _dependency_ready_state.get(key)
    _dependency_ready_state[key] = bool(ready)
    if ready and previous is not True:
        log_debug(
            f"runtime-dependency-ready-transition anchorHost={anchor_host} dependencyHost={dependency_host}"
        )


def get_machine_token():
    whitelist_url_path = Path("/etc/openpath/whitelist-url.conf")

    try:
        whitelist_url = whitelist_url_path.read_text(encoding="utf-8").strip()
    except OSError as exc:
        return {
            "success": False,
            "action": "get-machine-token",
            "error": f"Could not read {whitelist_url_path}: {exc}",
        }

    match = re.search(r"/w/([^/]+)/", whitelist_url)
    if not match:
        return {
            "success": False,
            "action": "get-machine-token",
            "error": "Whitelist URL does not contain a machine token",
        }

    return {
        "success": True,
        "action": "get-machine-token",
        "token": match.group(1),
    }


def read_optional_text(path_str):
    path = Path(path_str)
    try:
        return path.read_text(encoding="utf-8").strip()
    except OSError:
        return ""


def get_optional_config_host(path_str):
    value = read_optional_text(path_str)
    if not value:
        return ""
    try:
        return normalize_runtime_dependency_host(value.split("://", 1)[-1].split("/", 1)[0].split(":", 1)[0])
    except (AttributeError, ValueError):
        return ""


def read_runtime_policy_inputs():
    overlay_path = get_runtime_dependency_overlay_path()
    overlay_raw = b""
    dependencies = []
    try:
        if overlay_path.is_file():
            overlay_raw = overlay_path.read_bytes()
            parsed = json.loads(overlay_raw.decode("utf-8"))
            dependencies = [
                host
                for entry in parsed.get("entries", [])
                if isinstance(entry, dict)
                for host in [normalize_runtime_dependency_host(entry.get("dependencyHost"))]
                if host
            ]
    except (OSError, UnicodeDecodeError, json.JSONDecodeError, AttributeError):
        # The overlay is optional and fail-closed: malformed entries grant no permission.
        overlay_raw = b""
        dependencies = []

    protected_hosts = set(PROTECTED_POLICY_HOSTS)
    for path in (
        "/etc/openpath/whitelist-url.conf",
        "/etc/openpath/api-url.conf",
        "/etc/openpath/health-api-url.conf",
    ):
        host = get_optional_config_host(path)
        if host:
            protected_hosts.add(host)

    captive_hosts = {
        host
        for raw in os.environ.get("CAPTIVE_PORTAL_SPLIT_DNS_HOSTS", "").split(",")
        for host in [normalize_runtime_dependency_host(raw)]
        if host
    }
    material = overlay_raw + b"\0" + "\n".join(sorted(protected_hosts | captive_hosts)).encode()
    return {
        "runtime_dependencies": dependencies,
        "protected_hosts": sorted(protected_hosts),
        "captive_hosts": sorted(captive_hosts),
        "version_material": material,
    }


def get_native_config():
    api_url = read_optional_text("/etc/openpath/api-url.conf")
    whitelist_url = read_optional_text("/etc/openpath/whitelist-url.conf")
    machine_token = ""

    if whitelist_url:
        match = re.search(r"/w/([^/]+)/", whitelist_url)
        if match:
            machine_token = match.group(1)

    if not api_url:
        return {
            "success": False,
            "action": "get-config",
            "error": "API URL is not configured",
        }

    normalized_api_url = api_url.rstrip("/")
    return {
        "success": True,
        "action": "get-config",
        "apiUrl": normalized_api_url,
        "requestApiUrl": normalized_api_url,
        "fallbackApiUrls": [],
        "hostname": socket.gethostname(),
        "machineToken": machine_token,
        "whitelistUrl": whitelist_url,
    }


def read_message():
    """Lee un mensaje del stdin en formato Native Messaging"""
    raw_length = sys.stdin.buffer.read(4)
    if len(raw_length) == 0:
        return None

    message_length = struct.unpack("@I", raw_length)[0]

    # Límite de seguridad: max 1MB
    if message_length > 1024 * 1024:
        return None

    message = sys.stdin.buffer.read(message_length).decode("utf-8")
    return json.loads(message)


def send_message(message):
    """Envía un mensaje al stdout en formato Native Messaging"""
    encoded_message = json.dumps(message).encode("utf-8")
    encoded_length = struct.pack("@I", len(encoded_message))

    sys.stdout.buffer.write(encoded_length)
    sys.stdout.buffer.write(encoded_message)
    sys.stdout.buffer.flush()


def get_system_disabled_flag_path():
    env_path = os.environ.get("OPENPATH_SYSTEM_DISABLED_FLAG")
    if env_path:
        return Path(env_path)
    return Path("/var/lib/openpath/system-disabled.flag")


def get_whitelist_command_path():
    env_path = os.environ.get("OPENPATH_WHITELIST_CMD")
    if env_path:
        return env_path

    for candidate in WHITELIST_CMD_CANDIDATES:
        if os.path.exists(candidate) and os.access(candidate, os.X_OK):
            return candidate

    return None


def whitelist_marks_system_disabled(whitelist_file):
    try:
        with open(whitelist_file, "r", encoding="utf-8", errors="ignore") as f:
            for raw_line in f:
                line = raw_line.strip()
                if not line:
                    continue
                return line.startswith("#") and "DESACTIVADO" in line.upper()
    except Exception as e:
        log_debug(f"Error checking whitelist disabled marker: {e}")

    return False


def is_dns_policy_active():
    if get_system_disabled_flag_path().exists():
        return False

    whitelist_file = get_whitelist_file_path()
    if whitelist_file is None:
        return False

    return not whitelist_marks_system_disabled(whitelist_file)


def whitelist_file_contains_domain(whitelist_file, domain):
    try:
        expected = domain.strip().strip(".").lower()
        with open(whitelist_file, "r", encoding="utf-8", errors="ignore") as f:
            for raw_line in f:
                line = raw_line.strip().lower()
                if not line or line.startswith("#"):
                    continue
                if line == expected or expected.endswith(f".{line}"):
                    return True
    except Exception as e:
        log_debug(f"Error reading whitelist file for {domain}: {e}")

    return False


def read_policy_snapshot():
    whitelist_file = get_whitelist_file_path()
    if whitelist_file is None:
        return {"known": False, "version": "", "error": "policy-file-unavailable"}
    try:
        raw = whitelist_file.read_bytes()
        disabled = get_system_disabled_flag_path().exists()
        text = raw.decode("utf-8", errors="ignore")
        whitelist = []
        blocked_subdomains = []
        section = "whitelist"
        marker_disabled = False
        for raw_line in text.splitlines():
            line = raw_line.strip()
            upper = line.upper()
            if upper.startswith("#") and "DESACTIVADO" in upper:
                marker_disabled = True
                continue
            if upper == "## WHITELIST":
                section = "whitelist"
                continue
            if upper == "## BLOCKED-SUBDOMAINS":
                section = "blocked_subdomains"
                continue
            if upper.startswith("## "):
                section = "other"
                continue
            if not line or line.startswith("#"):
                continue
            normalized = line.strip().strip(".").lower()
            if section == "whitelist":
                whitelist.append(normalized)
            elif section == "blocked_subdomains":
                blocked_subdomains.append(normalized)
        runtime_inputs = read_runtime_policy_inputs()
        policy_active = not (disabled or marker_disabled)
        version_material = (
            raw
            + (b"\0disabled" if disabled else b"\0active")
            + runtime_inputs["version_material"]
        )
        return {
            "known": True,
            "active": policy_active,
            "whitelist": whitelist,
            "blocked_subdomains": blocked_subdomains,
            **runtime_inputs,
            "version": hashlib.sha256(version_material).hexdigest(),
        }
    except OSError as exc:
        return {"known": False, "version": "", "error": f"policy-read-failed:{exc.errno}"}


def is_loopback_host(host):
    """Loopback never leaves the machine nor uses DNS, so policy does not cover it."""
    normalized = host.strip().strip(".").lower()
    if normalized == "localhost" or normalized.endswith(".localhost"):
        return True
    if normalized == "0.0.0.0":
        return True
    octets = normalized.split(".")
    return (
        len(octets) == 4
        and octets[0] == "127"
        and all(re.fullmatch(r"[0-9]{1,3}", octet) and int(octet) <= 255 for octet in octets)
    )


def has_loopback_rule(entries):
    """True when the Whitelist entries contain the exact localhost rule."""
    for entry in entries or []:
        if isinstance(entry, str) and entry.strip().strip(".").lower() == "localhost":
            return True
    return False


def has_local_content_rule(entries):
    """True when the Whitelist entries contain the exact file:// rule."""
    for entry in entries or []:
        if isinstance(entry, str) and entry.strip().lower() == "file://":
            return True
    return False


def policy_covers_host(host, entries):
    return any(host == entry or host.endswith(f".{entry}") for entry in entries)


def policy_blocks_subdomain(host, entries):
    return any(host == entry or host.endswith(f".{entry}") for entry in entries)


def get_valid_domains(domains):
    valid_domains = []
    for domain in domains[:MAX_DOMAINS]:
        if not domain or not isinstance(domain, str):
            continue

        normalized = domain.strip().lower()
        if not normalized:
            continue
        if not all(c.isalnum() or c in '.-' for c in normalized):
            continue

        valid_domains.append(normalized)

    return valid_domains


def whitelist_contains_domains(whitelist_file, domains):
    if not domains:
        return True
    if whitelist_file is None:
        return False

    return all(whitelist_file_contains_domain(whitelist_file, domain) for domain in domains)


def get_update_script_path():
    env_path = os.environ.get("OPENPATH_NATIVE_HOST_UPDATE_SCRIPT")
    if env_path:
        return env_path
    return "/usr/local/bin/openpath-update.sh"


def get_update_timeout_ms():
    raw_value = os.environ.get("OPENPATH_NATIVE_HOST_UPDATE_TIMEOUT_MS", "45000")
    try:
        parsed = int(raw_value)
    except (TypeError, ValueError):
        return 45000

    return max(parsed, 0)


def get_update_lock_path():
    env_path = os.environ.get("OPENPATH_NATIVE_HOST_UPDATE_LOCK")
    if env_path:
        return env_path
    return "/tmp/openpath-native-host-update.lock"


def wait_for_whitelist_domains(domains, timeout_ms):
    if not domains:
        return True

    deadline = time.monotonic() + (timeout_ms / 1000)
    while time.monotonic() <= deadline:
        whitelist_file = get_whitelist_file_path()
        if whitelist_contains_domains(whitelist_file, domains):
            return True
        remaining = deadline - time.monotonic()
        if remaining <= 0:
            break
        time.sleep(min(1, remaining))

    whitelist_file = get_whitelist_file_path()
    return whitelist_contains_domains(whitelist_file, domains)


def run_update_script(update_script, timeout_ms):
    return subprocess.run(
        [update_script, "--update"],
        capture_output=True,
        text=True,
        timeout=max(timeout_ms / 1000, 0.001),
    )


def trigger_update_whitelist(domains):
    update_script = get_update_script_path()
    timeout_ms = get_update_timeout_ms()
    requires_domain_convergence = len(domains) > 0

    if requires_domain_convergence and whitelist_contains_domains(get_whitelist_file_path(), domains):
        return {
            "success": True,
            "action": "update-whitelist",
            "message": "OpenPath update wrote expected domains",
            "domains": domains,
        }

    try:
        with UPDATE_TRIGGER_LOCK:
            lock_path = get_update_lock_path()
            with open(lock_path, "a+", encoding="utf-8") as lock_file:
                fcntl.flock(lock_file.fileno(), fcntl.LOCK_EX)
                try:
                    if requires_domain_convergence and whitelist_contains_domains(
                        get_whitelist_file_path(), domains
                    ):
                        return {
                            "success": True,
                            "action": "update-whitelist",
                            "message": "OpenPath update wrote expected domains",
                            "domains": domains,
                        }

                    if not os.path.exists(update_script):
                        return {
                            "success": False,
                            "action": "update-whitelist",
                            "domains": domains,
                            "error": "Update script not found",
                        }

                    deadline = time.monotonic() + (timeout_ms / 1000)
                    proc = run_update_script(update_script, timeout_ms)
                    if proc.returncode != 0:
                        return {
                            "success": False,
                            "action": "update-whitelist",
                            "domains": domains,
                            "output": proc.stdout,
                            "error": proc.stderr or f"Update exited with code {proc.returncode}",
                        }

                    if not requires_domain_convergence:
                        return {
                            "success": True,
                            "action": "update-whitelist",
                            "domains": domains,
                            "message": "OpenPath update triggered",
                            "output": proc.stdout,
                        }

                    remaining_timeout_ms = max(int((deadline - time.monotonic()) * 1000), 0)
                    if wait_for_whitelist_domains(domains, remaining_timeout_ms):
                        return {
                            "success": True,
                            "action": "update-whitelist",
                            "domains": domains,
                            "message": "OpenPath update wrote expected domains",
                            "output": proc.stdout,
                        }

                    return {
                        "success": False,
                        "action": "update-whitelist",
                        "domains": domains,
                        "output": proc.stdout,
                        "error": f"OpenPath update did not write expected domains: {', '.join(domains)}",
                    }
                finally:
                    fcntl.flock(lock_file.fileno(), fcntl.LOCK_UN)
    except subprocess.TimeoutExpired:
        return {
            "success": False,
            "action": "update-whitelist",
            "domains": domains,
            "error": "Update timed out",
        }
    except Exception as e:
        return {
            "success": False,
            "action": "update-whitelist",
            "domains": domains,
            "error": str(e),
        }


def resolve_domain_with_system_dns(domain):
    try:
        addresses = socket.getaddrinfo(domain, None)
    except socket.gaierror:
        return False, None
    except Exception as e:
        log_debug(f"Error resolving domain {domain}: {e}")
        return False, None

    first_blocked_sentinel = None
    for address in addresses:
        ip = address[4][0]
        if ip in BLOCKED_DNS_SENTINELS:
            if first_blocked_sentinel is None:
                first_blocked_sentinel = ip
            continue
        return True, ip

    return False, first_blocked_sentinel


def is_blocked_dns_sentinel(ip):
    return ip in BLOCKED_DNS_SENTINELS


def clean_cli_token(value):
    return ANSI_ESCAPE_RE.sub("", value).strip()


def check_domain(domain):
    """
    Verifica si un dominio está en la whitelist y si resuelve.

    Returns:
        dict: {
            "domain": str,
            "in_whitelist": bool,
            "resolves": bool,
            "resolved_ip": str or None
        }
    """
    normalized_domain = domain.strip().strip(".").lower()
    loopback_host = is_loopback_host(normalized_domain)
    whitelist_cmd = get_whitelist_command_path()
    snapshot = read_policy_snapshot()
    result = {
        "domain": normalized_domain,
        "in_whitelist": False,
        "policy_active": snapshot.get("active") if snapshot.get("known") else None,
        "policy_decision": "unknown",
        "policy_reason": snapshot.get("error", "policy-unavailable"),
        "policy_version": snapshot.get("version", ""),
        "resolves": False,
        "resolved_ip": None,
    }

    if snapshot.get("known"):
        if not snapshot["active"]:
            result.update(
                in_whitelist=True,
                policy_decision="allowed",
                policy_reason="policy-inactive",
            )
        elif policy_covers_host(normalized_domain, snapshot["protected_hosts"]):
            result.update(
                in_whitelist=True,
                policy_decision="allowed",
                policy_reason="protected-infrastructure",
            )
        elif loopback_host:
            if has_loopback_rule(snapshot["whitelist"]):
                result.update(
                    in_whitelist=True,
                    policy_decision="allowed",
                    policy_reason="loopback",
                )
            else:
                result.update(
                    in_whitelist=False,
                    policy_decision="blocked",
                    policy_reason="loopback-not-allowed",
                )
        elif policy_blocks_subdomain(normalized_domain, snapshot["blocked_subdomains"]):
            result.update(policy_decision="blocked", policy_reason="blocked-subdomain")
        elif policy_covers_host(normalized_domain, snapshot["whitelist"]):
            result.update(
                in_whitelist=True,
                policy_decision="allowed",
                policy_reason="whitelist-domain",
            )
        elif normalized_domain in snapshot["runtime_dependencies"]:
            result.update(
                in_whitelist=True,
                policy_decision="allowed",
                policy_reason="runtime-dependency-exact",
            )
        elif policy_covers_host(normalized_domain, snapshot["captive_hosts"]):
            result.update(
                in_whitelist=True,
                policy_decision="allowed",
                policy_reason="captive-portal-domain",
            )
        else:
            result.update(policy_decision="blocked", policy_reason="default-deny")

    if loopback_host:
        return result

    if whitelist_cmd is None:
        resolves, resolved_ip = resolve_domain_with_system_dns(normalized_domain)
        result["resolves"] = resolves
        result["resolved_ip"] = resolved_ip
        return result

    try:
        # Ejecutar whitelist check
        proc = subprocess.run(
            [whitelist_cmd, "check", normalized_domain], capture_output=True, text=True, timeout=10
        )

        output = proc.stdout

        # Parsear resultado
        if "→" in output:
            # Extraer IP
            ip_match = re.search(r"→\s*(\S+)", output)
            if ip_match:
                resolved_ip = clean_cli_token(ip_match.group(1))
                result["resolved_ip"] = resolved_ip
                result["resolves"] = not is_blocked_dns_sentinel(resolved_ip)
            else:
                result["resolves"] = True

    except subprocess.TimeoutExpired:
        log_debug(f"Timeout checking domain: {domain}")
    except Exception as e:
        log_debug(f"Error checking domain {domain}: {e}")

    return result


def check_domains(domains):
    """Verifica múltiples dominios"""
    results = []

    for domain in get_valid_domains(domains):

        result = check_domain(domain)
        results.append(result)

    return results


def get_whitelist_domains():
    """Obtiene la lista de dominios en la whitelist"""
    whitelist_cmd = get_whitelist_command_path()
    if whitelist_cmd is None:
        log_debug("OpenPath whitelist command not found")
        return []

    try:
        proc = subprocess.run(
            [whitelist_cmd, "domains"], capture_output=True, text=True, timeout=10
        )

        domains = [d.strip() for d in proc.stdout.split("\n") if d.strip()]
        return domains

    except Exception as e:
        log_debug(f"Error getting domains: {e}")
        return []


def get_system_status():
    """Obtiene el estado del sistema whitelist"""
    whitelist_cmd = get_whitelist_command_path()
    if whitelist_cmd is None:
        return {"output": "", "active": False}

    try:
        proc = subprocess.run(
            [whitelist_cmd, "status"], capture_output=True, text=True, timeout=10
        )

        return {
            "output": proc.stdout,
            "active": "activo" in proc.stdout.lower()
            or "active" in proc.stdout.lower(),
        }

    except Exception as e:
        log_debug(f"Error getting status: {e}")
        return {"output": "", "active": False}


def get_whitelist_file_path():
    """Detecta la ruta activa del archivo whitelist local"""
    candidates = []

    env_path = os.environ.get("OPENPATH_WHITELIST_FILE")
    if env_path:
        candidates.append(Path(env_path))

    candidates.extend(
        [Path("/var/lib/openpath/whitelist.txt"), Path("/etc/openpath/whitelist.txt")]
    )

    for candidate in candidates:
        if candidate.exists() and candidate.is_file():
            return candidate

    return None


def get_blocked_paths():
    """Obtiene reglas de ## BLOCKED-PATHS del whitelist local"""
    whitelist_file = get_whitelist_file_path()
    if whitelist_file is None:
        return {
            "success": False,
            "action": "get-blocked-paths",
            "error": "Whitelist file not found",
        }

    blocked_paths = []
    section = ""
    found_blocked_path_section = False

    try:
        with open(whitelist_file, "r", encoding="utf-8", errors="ignore") as f:
            for raw_line in f:
                line = raw_line.strip()
                line_upper = line.upper()

                if line_upper == "## WHITELIST":
                    section = "whitelist"
                    continue
                if line_upper == "## BLOCKED-SUBDOMAINS":
                    section = "blocked_sub"
                    continue
                if line_upper == "## BLOCKED-PATHS":
                    section = "blocked_path"
                    found_blocked_path_section = True
                    continue
                if line_upper == "## ALLOWED-PATHS":
                    section = "allowed_path"
                    continue

                if not line or line.startswith("#"):
                    continue

                if not section:
                    section = "whitelist"

                if section == "blocked_path":
                    blocked_paths.append(line)
                    if len(blocked_paths) >= MAX_PATH_RULES:
                        break

        if not found_blocked_path_section:
            log_debug("Warning: ## BLOCKED-PATHS section not found in whitelist file")

        digest = hashlib.sha256("\n".join(blocked_paths).encode("utf-8")).hexdigest()
        mtime = int(whitelist_file.stat().st_mtime)

        return {
            "success": True,
            "action": "get-blocked-paths",
            "paths": blocked_paths,
            "count": len(blocked_paths),
            "hash": digest,
            "mtime": mtime,
            "source": str(whitelist_file),
        }
    except Exception as e:
        log_debug(f"Error getting blocked paths: {e}")
        return {"success": False, "action": "get-blocked-paths", "error": str(e)}


def get_allowed_paths():
    """Obtiene reglas de ## ALLOWED-PATHS del whitelist local (allow-por-ruta).

    El DNS/firewall ignoran esta seccion; solo la usa la extension del navegador.
    """
    whitelist_file = get_whitelist_file_path()
    if whitelist_file is None:
        return {
            "success": False,
            "action": "get-allowed-paths",
            "error": "Whitelist file not found",
        }

    allowed_paths = []
    section = ""
    found_allowed_path_section = False

    try:
        with open(whitelist_file, "r", encoding="utf-8", errors="ignore") as f:
            for raw_line in f:
                line = raw_line.strip()
                line_upper = line.upper()

                if line_upper == "## WHITELIST":
                    section = "whitelist"
                    continue
                if line_upper == "## BLOCKED-SUBDOMAINS":
                    section = "blocked_sub"
                    continue
                if line_upper == "## BLOCKED-PATHS":
                    section = "blocked_path"
                    continue
                if line_upper == "## ALLOWED-PATHS":
                    section = "allowed_path"
                    found_allowed_path_section = True
                    continue

                if not line or line.startswith("#"):
                    continue

                if not section:
                    section = "whitelist"

                if section == "allowed_path":
                    allowed_paths.append(line)
                    if len(allowed_paths) >= MAX_PATH_RULES:
                        break

        if not found_allowed_path_section:
            log_debug("Warning: ## ALLOWED-PATHS section not found in whitelist file")

        digest = hashlib.sha256("\n".join(allowed_paths).encode("utf-8")).hexdigest()
        mtime = int(whitelist_file.stat().st_mtime)

        return {
            "success": True,
            "action": "get-allowed-paths",
            "paths": allowed_paths,
            "count": len(allowed_paths),
            "hash": digest,
            "mtime": mtime,
            "source": str(whitelist_file),
        }
    except Exception as e:
        log_debug(f"Error getting allowed paths: {e}")
        return {"success": False, "action": "get-allowed-paths", "error": str(e)}


def get_blocked_subdomains():
    """Obtiene reglas de ## BLOCKED-SUBDOMAINS del whitelist local"""
    whitelist_file = get_whitelist_file_path()
    if whitelist_file is None:
        return {
            "success": False,
            "action": "get-blocked-subdomains",
            "error": "Whitelist file not found",
        }

    blocked_subdomains = []
    section = ""

    try:
        with open(whitelist_file, "r", encoding="utf-8", errors="ignore") as f:
            for raw_line in f:
                line = raw_line.strip()
                line_upper = line.upper()

                if line_upper == "## BLOCKED-SUBDOMAINS":
                    section = "blocked_sub"
                    continue
                if line_upper in ("## WHITELIST", "## BLOCKED-PATHS", "## ALLOWED-PATHS"):
                    section = "other"
                    continue
                if not line or line.startswith("#"):
                    continue
                if section == "blocked_sub":
                    blocked_subdomains.append(line)

        digest = hashlib.sha256("\n".join(blocked_subdomains).encode("utf-8")).hexdigest()
        return {
            "success": True,
            "action": "get-blocked-subdomains",
            "subdomains": blocked_subdomains,
            "count": len(blocked_subdomains),
            "hash": digest,
            "mtime": int(whitelist_file.stat().st_mtime),
            "source": str(whitelist_file),
        }
    except Exception as e:
        log_debug(f"Error getting blocked subdomains: {e}")
        return {"success": False, "action": "get-blocked-subdomains", "error": str(e)}


def get_policy_version():
    """Returns the opaque revision of the same local snapshot used by check."""
    snapshot = read_policy_snapshot()
    if not snapshot.get("known"):
        return {
            "success": False,
            "action": "get-policy-version",
            "error": snapshot.get("error", "policy-unavailable"),
        }
    return {"success": True, "action": "get-policy-version", "version": snapshot["version"]}


def get_local_content_policy():
    """Returns the group's local-content verdict from the same snapshot as check."""
    snapshot = read_policy_snapshot()
    if not snapshot.get("known"):
        return {
            "success": False,
            "action": "get-local-content-policy",
            "error": snapshot.get("error", "policy-unavailable"),
        }
    if not snapshot.get("active"):
        decision, reason = "allowed", "policy-inactive"
    elif has_local_content_rule(snapshot.get("whitelist", [])):
        decision, reason = "allowed", "local-content"
    else:
        decision, reason = "blocked", "local-content-not-allowed"
    return {
        "success": True,
        "action": "get-local-content-policy",
        "policy_decision": decision,
        "policy_reason": reason,
        "policy_version": snapshot["version"],
    }


def dispatch_message(message):
    """Procesa un mensaje y devuelve la respuesta"""

    if not isinstance(message, dict):
        return {"success": False, "error": "Invalid message format"}

    action = message.get("action", "")

    if action == "check":
        domains = message.get("domains", [])
        if not domains:
            return {"success": False, "error": "No domains provided"}

        results = check_domains(domains)
        success = all(result.get("policy_decision") != "unknown" for result in results)
        return {"success": success, "action": "check", "results": results}

    elif action == "list":
        domains = get_whitelist_domains()
        return {"success": True, "action": "list", "domains": domains}

    elif action == "status":
        status = get_system_status()
        return {"success": True, "action": "status", "status": status}

    elif action == "ping":
        return {
            "success": True,
            "action": "ping",
            "message": "pong",
            "protocolVersion": NATIVE_HOST_PROTOCOL_VERSION,
            "capabilities": get_native_host_capabilities(),
        }

    elif action == "get-hostname":
        # Return the system hostname for token generation
        hostname = socket.gethostname()
        return {"success": True, "action": "get-hostname", "hostname": hostname}

    elif action == "get-machine-token":
        return get_machine_token()

    elif action == "get-config":
        return get_native_config()

    elif action == "update-whitelist":
        return trigger_update_whitelist(get_valid_domains(message.get("domains", [])))

    elif action == "get-blocked-paths":
        return get_blocked_paths()

    elif action == "get-allowed-paths":
        return get_allowed_paths()

    elif action == "get-blocked-subdomains":
        return get_blocked_subdomains()

    elif action == "get-policy-version":
        return get_policy_version()

    elif action == "get-local-content-policy":
        return get_local_content_policy()

    elif action == "allow-local-runtime-dependency":
        mode = str(message.get("mode", "")).strip().lower()
        if mode not in ("", "blocking", "enqueue"):
            return {
                "success": False,
                "action": "allow-local-runtime-dependency",
                "error": "Unsupported runtime dependency mode",
            }
        if mode == "enqueue":
            return enqueue_runtime_dependency_request(message)

        response = write_runtime_dependency_request(message)
        anchor_host = response.get("anchorHost")
        dependency_host = response.get("dependencyHost")
        if response.get("success") is True and anchor_host and dependency_host:
            wait_started = time.monotonic()
            ready = wait_for_runtime_dependencies_ready({(anchor_host, dependency_host)})
            log_debug(
                "runtime-dependency ready=%s waitMs=%d dependency=%s"
                % (
                    bool(ready),
                    int((time.monotonic() - wait_started) * 1000),
                    dependency_host,
                )
            )
            response["ready"] = bool(ready)
            response["runtimeDependencyState"] = "ready" if ready else "pending"
        return response

    elif action == "check-local-runtime-dependency":
        entries = message.get("entries")
        if isinstance(entries, list) and entries:
            pairs = []
            normalized_entries = []
            results = []
            for entry in entries[:RUNTIME_DEPENDENCY_BATCH_LIMIT]:
                anchor_host = normalize_runtime_dependency_host(entry.get("anchorHost")) if isinstance(entry, dict) else ""
                dependency_host = normalize_runtime_dependency_host(entry.get("dependencyHost")) if isinstance(entry, dict) else ""
                if not anchor_host or not dependency_host:
                    results.append(
                        {
                            "success": False,
                            "action": "check-local-runtime-dependency",
                            "error": "Invalid runtime dependency payload",
                        }
                    )
                    continue
                pairs.append((anchor_host, dependency_host))
                normalized_entries.append((anchor_host, dependency_host))

            # One overlay read for the whole batch.
            states = get_runtime_dependency_entry_states(set(pairs)) if pairs else {}
            for anchor_host, dependency_host in normalized_entries:
                state = states[(anchor_host, dependency_host)]
                update_dependency_ready_state(anchor_host, dependency_host, state["ready"])
                result = {
                    "success": True,
                    "action": "check-local-runtime-dependency",
                    "anchorHost": anchor_host,
                    "dependencyHost": dependency_host,
                    "ready": state["ready"],
                    "runtimeDependencyState": state["runtimeDependencyState"],
                }
                if "expiresAt" in state:
                    result["expiresAt"] = state["expiresAt"]
                results.append(result)

            if len(entries) > RUNTIME_DEPENDENCY_BATCH_LIMIT:
                results.append(
                    {
                        "success": False,
                        "action": "check-local-runtime-dependency",
                        "error": "Runtime dependency batch limit exceeded",
                    }
                )

            return {
                "success": all(result.get("success") is True for result in results),
                "action": "check-local-runtime-dependency",
                "count": len(results),
                "results": results,
            }

        anchor_host = normalize_runtime_dependency_host(message.get("anchorHost"))
        dependency_host = normalize_runtime_dependency_host(message.get("dependencyHost"))
        if not anchor_host or not dependency_host:
            return {
                "success": False,
                "action": "check-local-runtime-dependency",
                "error": "Invalid runtime dependency payload",
            }

        state = get_runtime_dependency_entry_states({(anchor_host, dependency_host)})[(anchor_host, dependency_host)]
        update_dependency_ready_state(anchor_host, dependency_host, state["ready"])
        response = {
            "success": True,
            "action": "check-local-runtime-dependency",
            "anchorHost": anchor_host,
            "dependencyHost": dependency_host,
            "ready": state["ready"],
            "runtimeDependencyState": state["runtimeDependencyState"],
        }
        if "expiresAt" in state:
            response["expiresAt"] = state["expiresAt"]
        return response

    elif action == "report-extension-diagnostics":
        return handle_report_extension_diagnostics(message)

    elif action == "record-browser-activity":
        return handle_record_browser_activity()

    elif action == "allow-local-runtime-dependency-batch":
        mode = str(message.get("mode", "")).strip().lower()
        if mode not in ("", "blocking", "enqueue"):
            return {
                "success": False,
                "action": "allow-local-runtime-dependency-batch",
                "error": "Unsupported runtime dependency mode",
            }
        entries = message.get("entries", [])
        if mode == "enqueue":
            return enqueue_runtime_dependency_batch(entries)
        if not isinstance(entries, list) or not entries:
            return {
                "success": False,
                "action": "allow-local-runtime-dependency-batch",
                "error": "Invalid runtime dependency batch payload",
                "results": [],
            }

        results = [
            write_runtime_dependency_request(entry)
            for entry in entries[:RUNTIME_DEPENDENCY_BATCH_LIMIT]
        ]
        if len(entries) > RUNTIME_DEPENDENCY_BATCH_LIMIT:
            results.append(
                {
                    "success": False,
                    "action": "allow-local-runtime-dependency",
                    "error": "Runtime dependency batch limit exceeded",
                }
            )

        queued_pairs = {
            (result.get("anchorHost"), result.get("dependencyHost"))
            for result in results
            if result.get("success") is True
            and result.get("queued") is True
            and result.get("anchorHost")
            and result.get("dependencyHost")
        }
        if queued_pairs:
            # Una sola espera compartida para todo el lote; luego se marca cada
            # resultado con su estado individual.
            wait_started = time.monotonic()
            batch_ready = wait_for_runtime_dependencies_ready(queued_pairs)
            log_debug(
                "runtime-dependency batch ready=%s waitMs=%d count=%d"
                % (
                    bool(batch_ready),
                    int((time.monotonic() - wait_started) * 1000),
                    len(queued_pairs),
                )
            )
            for result in results:
                anchor_host = result.get("anchorHost")
                dependency_host = result.get("dependencyHost")
                if (
                    result.get("success") is True
                    and result.get("queued") is True
                    and anchor_host
                    and dependency_host
                ):
                    ready = is_runtime_dependency_ready(anchor_host, dependency_host)
                    result["ready"] = bool(ready)
                    result["runtimeDependencyState"] = "ready" if ready else "pending"

        return {
            "success": all(result.get("success") is True for result in results),
            "action": "allow-local-runtime-dependency-batch",
            "count": len(results),
            "queuedCount": len(
                [result for result in results if result.get("queued") is True]
            ),
            "results": results,
        }

    else:
        return {"success": False, "error": f"Unknown action: {action}"}


def handle_message(message):
    """Dispatch a message and echo the optional correlation id back in the response."""
    response = dispatch_message(message)
    if isinstance(message, dict) and isinstance(response, dict):
        message_id = message.get("id")
        if message_id not in (None, ""):
            response["id"] = message_id
    return response


def main():
    rotate_log_if_needed()
    log_debug("Native host started")

    while True:
        message = read_message()

        if message is None:
            log_debug("No message received, exiting")
            break

        action = message.get("action", "") if isinstance(message, dict) else ""
        chatty = action in CHATTY_ACTIONS
        if not chatty:
            log_debug(f"Received: {message}")

        response = handle_message(message)

        if chatty:
            # Poll-style actions are served continuously over the persistent
            # port: log aggregates instead of one line per message.
            record_chatty_action(action)
        else:
            log_debug(f"Sending: {response}")
        send_message(response)


if __name__ == "__main__":
    main()
