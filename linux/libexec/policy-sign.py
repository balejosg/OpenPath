#!/usr/bin/env python3
"""OpenPath Linux policy signing helper (ECDSA P-256 / ES256).

Uses only Python 3 stdlib and the openssl CLI (zero third-party pip packages).
Produces the exact same wire format as windows/lib/internal/PolicySigning.ps1:
- Public key: raw 65-byte uncompressed point (0x04 || X || Y), base64url.
- Signature: raw 64-byte IEEE P1363 (r || s), base64url, over UTF-8 payloadB64Url.
- Key ID: first 16 lowercase hex chars of SHA-256(raw65PubKey).
"""

import argparse
import base64
import hashlib
import json
import os
import subprocess
import sys
import tempfile
from datetime import datetime, timedelta, timezone
from pathlib import Path

P256_SPKI_PREFIX = bytes.fromhex(
    "3059301306072a8648ce3d020106082a8648ce3d030107034200"
)
TRUE_TOKENS = {"1", "true", "yes", "on", "disabled"}


def b64u_encode(data: bytes) -> str:
    return base64.urlsafe_b64encode(data).rstrip(b"=").decode("ascii")


def b64u_decode(text: str) -> bytes:
    cleaned = text.strip()
    pad = (-len(cleaned)) % 4
    return base64.urlsafe_b64decode(cleaned + ("=" * pad))


def key_id_from_raw_pub(raw_pub: bytes) -> str:
    return hashlib.sha256(raw_pub).hexdigest()[:16]


def write_atomic(path: Path, content: str, mode: int) -> None:
    path.parent.mkdir(parents=True, exist_ok=True)
    fd, tmp_name = tempfile.mkstemp(prefix=".openpath-sign.", dir=str(path.parent))
    try:
        os.fchmod(fd, mode)
        with os.fdopen(fd, "w", encoding="utf-8") as handle:
            handle.write(content)
        os.replace(tmp_name, path)
    except Exception:
        try:
            os.unlink(tmp_name)
        except OSError:
            pass
        raise


def extract_raw_pub_from_pem(key_file: Path) -> bytes:
    proc = subprocess.run(
        ["openssl", "ec", "-in", str(key_file), "-pubout", "-outform", "DER"],
        check=True,
        capture_output=True,
    )
    spki = proc.stdout
    if len(spki) < 65 or not spki.startswith(P256_SPKI_PREFIX):
        raise ValueError("Unexpected P-256 SPKI DER format")
    raw_pub = spki[len(P256_SPKI_PREFIX) :]
    if len(raw_pub) != 65 or raw_pub[0] != 0x04:
        raise ValueError(f"Unexpected raw P-256 public key length: {len(raw_pub)}")
    return raw_pub


def ensure_key(key_file: Path) -> tuple[bytes, str]:
    if not key_file.is_file():
        key_file.parent.mkdir(parents=True, exist_ok=True)
        proc = subprocess.run(
            ["openssl", "ecparam", "-name", "prime256v1", "-genkey", "-noout"],
            check=True,
            capture_output=True,
        )
        write_atomic(key_file, proc.stdout.decode("utf-8"), 0o600)
    raw_pub = extract_raw_pub_from_pem(key_file)
    return raw_pub, key_id_from_raw_pub(raw_pub)


def der_sig_to_p1363(der: bytes) -> bytes:
    if len(der) < 8 or der[0] != 0x30:
        raise ValueError("Invalid DER ECDSA signature header")
    idx = 1
    seq_len = der[idx]
    idx += 1
    if seq_len & 0x80:
        nbytes = seq_len & 0x7F
        idx += nbytes
    coords = []
    for _ in range(2):
        if der[idx] != 0x02:
            raise ValueError("Invalid DER INTEGER tag")
        idx += 1
        int_len = der[idx]
        idx += 1
        raw = der[idx : idx + int_len]
        idx += int_len
        while len(raw) > 1 and raw[0] == 0:
            raw = raw[1:]
        if len(raw) > 32:
            raise ValueError("DER integer exceeds 32 bytes")
        coords.append(raw.rjust(32, b"\x00"))
    return coords[0] + coords[1]


def p1363_to_der_sig(sig: bytes) -> bytes:
    if len(sig) != 64:
        raise ValueError("P1363 signature must be 64 bytes")

    def enc_int(raw: bytes) -> bytes:
        trimmed = raw.lstrip(b"\x00") or b"\x00"
        if trimmed[0] & 0x80:
            trimmed = b"\x00" + trimmed
        return bytes([0x02, len(trimmed)]) + trimmed

    body = enc_int(sig[:32]) + enc_int(sig[32:])
    return bytes([0x30, len(body)]) + body


def sign_bytes(key_file: Path, data: bytes) -> bytes:
    proc = subprocess.run(
        ["openssl", "dgst", "-sha256", "-sign", str(key_file)],
        input=data,
        check=True,
        capture_output=True,
    )
    return der_sig_to_p1363(proc.stdout)


def parse_conf_switch(path: Path | None, key: str | None = None) -> bool:
    if path is None or not path.is_file():
        return False
    try:
        for line in path.read_text(encoding="utf-8", errors="replace").splitlines():
            stripped = line.strip()
            if not stripped or stripped.startswith("#"):
                continue
            if "=" in stripped:
                k, v = stripped.split("=", 1)
                if key is None or k.strip() == key:
                    return v.strip().strip('"').strip("'").lower() in TRUE_TOKENS
            elif key is None:
                return stripped.lower() in TRUE_TOKENS
    except OSError:
        return False
    return False


def parse_whitelist_sections(whitelist_file: Path) -> dict:
    whitelist: list[str] = []
    blocked_paths: list[str] = []
    allowed_paths: list[str] = []
    blocked_subdomains: list[str] = []
    is_disabled = False
    known = whitelist_file.is_file()
    if known:
        section = "whitelist"
        for line in whitelist_file.read_text(
            encoding="utf-8", errors="replace"
        ).splitlines():
            trimmed = line.strip()
            if not trimmed:
                continue
            if trimmed in ("#DESACTIVADO", "# DESACTIVADO"):
                is_disabled = True
                continue
            upper = trimmed.upper()
            if upper == "## BLOCKED-PATHS":
                section = "blocked_paths"
                continue
            if upper == "## ALLOWED-PATHS":
                section = "allowed_paths"
                continue
            if upper == "## BLOCKED-SUBDOMAINS":
                section = "blocked_subdomains"
                continue
            if upper == "## WHITELIST":
                section = "whitelist"
                continue
            if trimmed.startswith("#"):
                continue
            if section == "blocked_paths":
                blocked_paths.append(trimmed)
            elif section == "allowed_paths":
                allowed_paths.append(trimmed)
            elif section == "blocked_subdomains":
                blocked_subdomains.append(trimmed)
            else:
                whitelist.append(trimmed)
    return {
        "known": known,
        "is_disabled": is_disabled,
        "whitelist": whitelist,
        "blocked_paths": blocked_paths,
        "allowed_paths": allowed_paths,
        "blocked_subdomains": blocked_subdomains,
    }


def parse_iso_utc(text: str) -> datetime | None:
    try:
        cleaned = text.strip()
        if cleaned.endswith("Z"):
            cleaned = cleaned[:-1] + "+00:00"
        dt = datetime.fromisoformat(cleaned)
        if dt.tzinfo is None:
            dt = dt.replace(tzinfo=timezone.utc)
        return dt.astimezone(timezone.utc)
    except Exception:
        return None


def parse_overlay_domains(overlay_file: Path | None, now_utc: datetime) -> list[str]:
    if overlay_file is None or not overlay_file.is_file():
        return []
    try:
        data = json.loads(overlay_file.read_text(encoding="utf-8"))
        if not isinstance(data, dict):
            return []
        applied_gen = data.get("appliedGeneration")
        result: list[str] = []
        seen: set[str] = set()
        for entry in data.get("entries") or []:
            if not isinstance(entry, dict):
                continue
            host = str(entry.get("dependencyHost") or "").strip().rstrip(".").lower()
            if not host or host in seen:
                continue
            gen = entry.get("generation")
            if (
                isinstance(applied_gen, int)
                and isinstance(gen, int)
                and gen > applied_gen
            ):
                continue
            exp_raw = entry.get("expiresAt")
            if isinstance(exp_raw, str) and exp_raw.strip():
                exp = parse_iso_utc(exp_raw)
                if exp is not None and exp <= now_utc:
                    continue
            seen.add(host)
            result.append(host)
            if len(result) >= 300:
                break
        # Cap in overlay order first so the newest domains survive, then sort
        # ordinally so re-learning from another site cannot alter policyVersion.
        return sorted(result)
    except Exception:
        return []


def parse_captive_portal_active(marker_file: Path | None, now_utc: datetime) -> bool:
    if marker_file is None or not marker_file.is_file():
        return False
    try:
        raw = marker_file.read_text(encoding="utf-8", errors="replace").strip()
        if not raw:
            return False
        if raw.startswith("{"):
            data = json.loads(raw)
            if isinstance(data, dict):
                if data.get("active") is False:
                    return False
                exp_raw = data.get("expiresAt")
                if isinstance(exp_raw, str):
                    exp = parse_iso_utc(exp_raw)
                    return exp is not None and exp > now_utc
        for line in raw.splitlines():
            if line.startswith("expires="):
                val = int(line.split("=", 1)[1].strip())
                return val > int(now_utc.timestamp())
    except Exception:
        return False
    return False


def parse_portal_domains(overrides_file: Path | None) -> list[str]:
    if overrides_file is None or not overrides_file.is_file():
        return []
    try:
        for line in overrides_file.read_text(
            encoding="utf-8", errors="replace"
        ).splitlines():
            stripped = line.strip()
            if stripped.startswith("CAPTIVE_PORTAL_SPLIT_DNS_HOSTS="):
                value = stripped.split("=", 1)[1].strip().strip('"').strip("'")
                return [
                    h.strip().rstrip(".").lower()
                    for h in value.replace(";", ",").split(",")
                    if h.strip()
                ]
    except OSError:
        return []
    return []


def next_seq(seq_file: Path) -> int:
    current = 0
    if seq_file.is_file():
        try:
            current = int(seq_file.read_text(encoding="utf-8").strip() or "0")
        except ValueError:
            current = 0
    nxt = current + 1
    write_atomic(seq_file, f"{nxt}\n", 0o600)
    return nxt


def compute_policy_version(body: dict) -> str:
    # Hash the canonical snapshot fields, ignoring any policyVersion already attached.
    material = {key: value for key, value in body.items() if key != "policyVersion"}
    digest_material = json.dumps(material, separators=(",", ":"), sort_keys=True).encode(
        "utf-8"
    )
    return hashlib.sha256(digest_material).hexdigest()


def build_startup_policy(snapshot: dict) -> dict:
    # Startup policy omits learned domains so navigation alone never rewrites
    # Firefox policy; copy the snapshot so the signed payload stays untouched.
    startup = dict(snapshot)
    startup["embeddedOnlyDomains"] = []
    startup["policyVersion"] = compute_policy_version(startup)
    return startup


def build_snapshot(args: argparse.Namespace, now_utc: datetime) -> dict:
    sections = parse_whitelist_sections(Path(args.whitelist_file))
    overrides = Path(args.overrides_file) if args.overrides_file else None
    fail_open = False
    if overrides and overrides.is_file():
        try:
            for line in overrides.read_text(
                encoding="utf-8", errors="replace"
            ).splitlines():
                s = line.strip()
                if s.startswith("FAILURE_MODE=") and s.split("=", 1)[1].strip().strip(
                    '"'
                ).strip("'").lower() == "open":
                    fail_open = True
        except OSError:
            pass
    captive_active = parse_captive_portal_active(
        Path(args.captive_active_file) if args.captive_active_file else None, now_utc
    )
    embedded_guard_disabled = parse_conf_switch(
        Path(args.embedded_guard_conf) if args.embedded_guard_conf else None
    )
    embedded_only_domains = parse_overlay_domains(
        Path(args.overlay_file) if args.overlay_file else None, now_utc
    )
    portal_domains = parse_portal_domains(overrides)

    policy_active = sections["known"] and not sections["is_disabled"] and not fail_open
    has_loopback = any(
        entry.strip().rstrip(".").lower() == "localhost"
        for entry in sections["whitelist"]
    )
    has_local_content = any(
        entry.strip().lower() == "file://" for entry in sections["whitelist"]
    )
    loopback_decision = "allowed" if (not policy_active or has_loopback) else "blocked"
    local_content_decision = (
        "allowed" if (not policy_active or has_local_content) else "blocked"
    )

    body = {
        "policyActive": policy_active,
        "disabled": sections["is_disabled"],
        "failOpen": fail_open,
        "captivePortalActive": captive_active,
        "embeddedOnlyGuardDisabled": embedded_guard_disabled,
        "blockedPaths": sections["blocked_paths"],
        "allowedPaths": sections["allowed_paths"],
        "blockedSubdomains": sections["blocked_subdomains"],
        "loopbackDecision": loopback_decision,
        "localContentDecision": local_content_decision,
        "embeddedOnlyDomains": embedded_only_domains,
        "captivePortalDomains": portal_domains,
    }
    body["policyVersion"] = compute_policy_version(body)
    return body


def cmd_ensure_key(args: argparse.Namespace) -> int:
    raw_pub, key_id = ensure_key(Path(args.key_file))
    print(json.dumps({"keyId": key_id, "publicKeyRawB64Url": b64u_encode(raw_pub)}))
    return 0


def cmd_sign_policy(args: argparse.Namespace) -> int:
    key_file = Path(args.key_file)
    raw_pub, key_id = ensure_key(key_file)
    now_utc = datetime.now(timezone.utc)
    ttl = max(int(args.ttl_seconds), 30)
    expires_utc = now_utc + timedelta(seconds=ttl)

    snapshot = build_snapshot(args, now_utc)
    seq = next_seq(Path(args.seq_file))
    payload = {
        "schemaVersion": 1,
        "seq": seq,
        "issuedAt": now_utc.isoformat().replace("+00:00", "Z"),
        "expiresAt": expires_utc.isoformat().replace("+00:00", "Z"),
        **snapshot,
    }
    payload_json = json.dumps(payload, separators=(",", ":")).encode("utf-8")
    payload_b64u = b64u_encode(payload_json)
    sig_raw = sign_bytes(key_file, payload_b64u.encode("utf-8"))
    envelope = {
        "schemaVersion": 1,
        "alg": "ES256",
        "keyId": key_id,
        "payloadB64Url": payload_b64u,
        "signatureB64Url": b64u_encode(sig_raw),
    }
    write_atomic(
        Path(args.output_file),
        json.dumps(envelope, separators=(",", ":")),
        0o644,
    )

    if args.third_party_out:
        kill_switch = parse_conf_switch(
            Path(args.trust_conf) if args.trust_conf else None
        )
        host_expected = str(args.native_host_expected).strip().lower() not in (
            "false",
            "0",
            "no",
        )
        third_party = {
            "schemaVersion": 1,
            "managed": True,
            "killSwitch": kill_switch,
            "keyId": key_id,
            "publicKey": b64u_encode(raw_pub),
            "nativeHostExpected": host_expected,
            "startupPolicy": build_startup_policy(snapshot),
        }
        write_atomic(
            Path(args.third_party_out),
            json.dumps(third_party, separators=(",", ":")),
            0o644,
        )
    return 0


def cmd_verify_envelope(args: argparse.Namespace) -> int:
    envelope = json.loads(Path(args.envelope_file).read_text(encoding="utf-8"))
    raw_pub = b64u_decode(args.public_key)
    if len(raw_pub) != 65 or raw_pub[0] != 0x04:
        return 1
    if envelope.get("schemaVersion") != 1 or envelope.get("alg") != "ES256":
        return 1
    if envelope.get("keyId") != key_id_from_raw_pub(raw_pub):
        return 1
    sig_der = p1363_to_der_sig(b64u_decode(str(envelope.get("signatureB64Url", ""))))
    spki_der = P256_SPKI_PREFIX + raw_pub
    payload_bytes = str(envelope.get("payloadB64Url", "")).encode("utf-8")

    with tempfile.TemporaryDirectory() as tmpdir:
        pub_path = Path(tmpdir) / "pub.der"
        sig_path = Path(tmpdir) / "sig.der"
        pub_path.write_bytes(spki_der)
        sig_path.write_bytes(sig_der)
        proc = subprocess.run(
            [
                "openssl",
                "dgst",
                "-sha256",
                "-verify",
                str(pub_path),
                "-keyform",
                "DER",
                "-signature",
                str(sig_path),
            ],
            input=payload_bytes,
            capture_output=True,
        )
        return 0 if proc.returncode == 0 else 1


def build_parser() -> argparse.ArgumentParser:
    parser = argparse.ArgumentParser(description="OpenPath ES256 policy signer")
    sub = parser.add_subparsers(dest="command", required=True)

    p_key = sub.add_parser("ensure-key")
    p_key.add_argument("--key-file", required=True)
    p_key.set_defaults(func=cmd_ensure_key)

    p_sign = sub.add_parser("sign-policy")
    p_sign.add_argument("--key-file", required=True)
    p_sign.add_argument("--seq-file", required=True)
    p_sign.add_argument("--whitelist-file", required=True)
    p_sign.add_argument("--output-file", required=True)
    p_sign.add_argument("--overlay-file", default="")
    p_sign.add_argument("--captive-active-file", default="")
    p_sign.add_argument("--overrides-file", default="")
    p_sign.add_argument("--embedded-guard-conf", default="")
    p_sign.add_argument("--trust-conf", default="")
    p_sign.add_argument("--native-host-expected", default="true")
    p_sign.add_argument("--ttl-seconds", type=int, default=600)
    p_sign.add_argument("--third-party-out", default="")
    p_sign.set_defaults(func=cmd_sign_policy)

    p_ver = sub.add_parser("verify-envelope")
    p_ver.add_argument("--envelope-file", required=True)
    p_ver.add_argument("--public-key", required=True)
    p_ver.set_defaults(func=cmd_verify_envelope)
    return parser


def main() -> int:
    parser = build_parser()
    args = parser.parse_args()
    return args.func(args)


if __name__ == "__main__":
    sys.exit(main())
