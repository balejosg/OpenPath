#!/usr/bin/env python3

import argparse
import json
import os
import sys
from pathlib import Path
from urllib.parse import unquote, urlparse

# Used when browser-policy-spec.json has no firefox.restrictedDomains; keep identical to the spec list.
FIREFOX_RESTRICTED_DOMAINS_FALLBACK = (
    "accounts-static.cdn.mozilla.net",
    "accounts.firefox.com",
    "addons.cdn.mozilla.net",
    "addons.mozilla.org",
    "api.accounts.firefox.com",
    "content.cdn.mozilla.net",
    "discovery.addons.mozilla.org",
    "install.mozilla.org",
    "oauth.accounts.firefox.com",
    "profile.accounts.firefox.com",
    "support.mozilla.org",
    "sync.services.mozilla.com",
)


def load_json_file(path: Path, default: dict, warn_prefix: str | None = None) -> dict:
    if path.exists():
        try:
            data = json.loads(path.read_text(encoding="utf-8"))
            if isinstance(data, dict):
                return data
        except Exception as exc:
            if warn_prefix:
                print(f"{warn_prefix}: {exc}", file=sys.stderr)
    return dict(default)


def save_json_file(path: Path, payload: dict) -> None:
    path.parent.mkdir(parents=True, exist_ok=True)
    path.write_text(json.dumps(payload, indent=2), encoding="utf-8")


def env_blocked_paths() -> list[str]:
    return [
        line.strip()
        for line in os.environ.get("OPENPATH_BLOCKED_PATHS", "").splitlines()
        if line.strip()
    ]


def get_browser_policy_spec_path() -> Path:
    override_path = os.environ.get("OPENPATH_BROWSER_POLICY_SPEC", "").strip()
    if override_path:
        return Path(override_path)

    installed_path = Path(__file__).resolve().with_name("browser-policy-spec.json")
    if installed_path.is_file():
        return installed_path

    source_tree_path = Path(__file__).resolve().parents[2] / "runtime" / "browser-policy-spec.json"
    if source_tree_path.is_file():
        return source_tree_path

    raise FileNotFoundError("Browser policy spec not found")


def load_browser_policy_spec() -> dict:
    return json.loads(get_browser_policy_spec_path().read_text(encoding="utf-8"))


def normalize_firefox_path(path: str) -> str:
    clean = path
    for prefix in ("http://", "https://", "*://"):
        if clean.startswith(prefix):
            clean = clean[len(prefix) :]
            break

    if "/" not in clean and "." not in clean and "*" not in clean:
        clean = f"*{clean}*"
    elif not clean.endswith("*"):
        clean = f"{clean}*"

    if clean.startswith("*."):
        return f"*://{clean}"
    if clean.startswith("*/"):
        return f"*://*{clean[1:]}"
    if "." in clean and "/" in clean:
        return f"*://*.{clean}"
    return f"*://{clean}"


def normalize_chromium_path(path: str) -> str:
    clean = path
    for prefix in ("http://", "https://", "*://"):
        if clean.startswith(prefix):
            clean = clean[len(prefix) :]
            break
    if not clean.endswith("*"):
        clean = f"{clean}*"
    return clean


def emit_firefox_policy_contract(
    extension_id: str, install_entry: str, install_url: str, source: str
) -> int:
    print(f"extension_id={extension_id}")
    print(f"install_entry={install_entry}")
    print(f"install_url={install_url}")
    print(f"source={source}")
    return 0


def cmd_read_json_field(args: argparse.Namespace) -> int:
    json_path = Path(args.json_file)
    try:
        payload = json.loads(json_path.read_text(encoding="utf-8"))
    except Exception:
        return 1

    field_value = str(payload.get(args.field, "")).strip()
    if not field_value:
        return 2

    print(field_value)
    return 0


def cmd_read_firefox_managed_install_url(args: argparse.Namespace) -> int:
    policies_path = Path(args.policies_file)
    extension_id = str(args.extension_id or "").strip()
    if not extension_id:
        return 2

    try:
        policies = json.loads(policies_path.read_text(encoding="utf-8"))
    except Exception:
        return 1

    policy_root = policies.get("policies")
    if not isinstance(policy_root, dict):
        return 2

    extension_settings = policy_root.get("ExtensionSettings")
    if not isinstance(extension_settings, dict):
        return 2

    managed_entry = extension_settings.get(extension_id)
    if not isinstance(managed_entry, dict):
        return 2

    install_url = str(managed_entry.get("install_url", "")).strip()
    if not install_url:
        return 2

    print(install_url)
    return 0


def cmd_read_firefox_local_install_entry(args: argparse.Namespace) -> int:
    policies_path = Path(args.policies_file)
    extension_id = str(args.extension_id or "").strip()
    if not extension_id:
        return 2

    try:
        policies = json.loads(policies_path.read_text(encoding="utf-8"))
    except Exception:
        return 1

    policy_root = policies.get("policies")
    if not isinstance(policy_root, dict):
        return 2

    extensions = policy_root.get("Extensions")
    if not isinstance(extensions, dict):
        return 2

    installs = extensions.get("Install", [])
    if not isinstance(installs, list):
        return 2

    for entry in installs:
        install_entry = str(entry or "").strip()
        if install_entry and extension_id in install_entry and Path(install_entry).is_absolute():
            print(install_entry)
            return 0

    return 2


def cmd_resolve_firefox_release_policy(args: argparse.Namespace) -> int:
    release_dir = Path(args.release_dir)
    metadata_path = release_dir / "metadata.json"
    signed_xpi_path = release_dir / "openpath-firefox-extension.xpi"

    try:
        metadata = json.loads(metadata_path.read_text(encoding="utf-8"))
    except Exception:
        return 1

    extension_id = str(metadata.get("extensionId", "")).strip()
    if not extension_id:
        return 2

    if signed_xpi_path.is_file():
        return emit_firefox_policy_contract(
            extension_id=extension_id,
            install_entry=str(signed_xpi_path.resolve()),
            install_url=signed_xpi_path.resolve().as_uri(),
            source="staged-release",
        )

    return 3


def firefox_restricted_domains(spec: dict) -> str:
    """Return the hosts where Firefox disables extensions, comma-joined as the pref expects."""
    firefox_spec = spec.get("firefox") if isinstance(spec, dict) else None
    domains = firefox_spec.get("restrictedDomains") if isinstance(firefox_spec, dict) else None
    if not isinstance(domains, list):
        domains = []
    domains = [str(domain) for domain in domains if domain]
    return ",".join(domains or FIREFOX_RESTRICTED_DOMAINS_FALLBACK)


def cmd_read_firefox_restricted_domains(args: argparse.Namespace) -> int:
    print(firefox_restricted_domains(load_browser_policy_spec()))
    return 0


def apply_firefox_hardening(policy_root: dict, ext_id: str) -> None:
    """Emit the spec-declared Firefox enterprise hardening into policy_root.

    Locks DNS-over-HTTPS off, disables Safe Mode and about:config (which would
    otherwise let a user disable the managed extension or override DNS/proxy),
    pins proxy/TRR/prefetch preferences, and blocks all non-managed add-ons via
    the ExtensionSettings wildcard while keeping the managed extension allowed.

    Unrelated existing keys are preserved; managed-extension force-install and
    lock are applied separately by the caller.
    """
    spec = load_browser_policy_spec()
    firefox_spec = spec.get("firefox", {}) if isinstance(spec, dict) else {}
    if not isinstance(firefox_spec, dict):
        firefox_spec = {}

    doh_spec = firefox_spec.get("dnsOverHttps", {})
    if not isinstance(doh_spec, dict):
        doh_spec = {}
    policy_root["DNSOverHTTPS"] = {
        "Enabled": bool(doh_spec.get("Enabled", False)),
        "Locked": bool(doh_spec.get("Locked", True)),
    }

    policy_root["DisableSafeMode"] = True
    policy_root["BlockAboutConfig"] = True

    # Opt-in only: developer tools (F12) stay available by default. Opting in
    # also closes about:debugging.
    if os.environ.get("OPENPATH_FIREFOX_DISABLE_DEVELOPER_TOOLS", "").strip() == "1":
        policy_root["DisableDeveloperTools"] = True
    else:
        policy_root.pop("DisableDeveloperTools", None)

    # Block every add-on except the managed extension. A specific id entry
    # overrides the "*" catch-all, so the managed extension stays installable.
    extension_settings = policy_root.setdefault("ExtensionSettings", {})
    if isinstance(extension_settings, dict):
        extension_settings["*"] = {"installation_mode": "blocked"}

    # Lock the DNS/proxy/prefetch surface so it cannot be re-pointed at an
    # unfiltered resolver via policy. network.trr.mode=5 == TRR off (DoH off).
    preferences = policy_root.setdefault("Preferences", {})
    if isinstance(preferences, dict):
        locked_prefs = {
            "network.trr.mode": 5,
            "network.trr.uri": "",
            "network.proxy.type": 0,
            "network.proxy.no_proxies_on": "",
            "network.dns.disablePrefetch": True,
            # Refresh cached negative answers on use and disable the Firefox
            # negative DNS cache so a dependency learned after a failed lookup
            # resolves immediately instead of within the 60 s negative TTL.
            "network.dns.refresh_negative_addr_on_use": True,
            "network.dnsNegativeCacheExpiration": 0,
            "network.dnsNegativeCacheExpirationGracePeriod": 0,
            # Block user.js overrides that would stop the extension from running
            # on a host or redirect name resolution.
            "extensions.webextensions.restrictedDomains": firefox_restricted_domains(spec),
            "network.dns.forceResolve": "",
            "network.dns.localDomains": "",
            "network.proxy.autoconfig_url": "",
        }
        for pref_name, pref_value in locked_prefs.items():
            preferences[pref_name] = {"Value": pref_value, "Status": "locked"}


def cmd_mutate_firefox_policies(args: argparse.Namespace) -> int:
    policies_file = Path(args.policies_file)
    action = args.action
    ext_id = (args.extension_id or "").strip()
    install_entry = (args.install_entry or "").strip()
    install_url = (args.install_url or "").strip()

    policies = load_json_file(
        policies_file,
        {"policies": {}},
        warn_prefix="Warning: Failed to read existing policies",
    )
    policy_root = policies.get("policies")
    if not isinstance(policy_root, dict):
        policy_root = {}
        policies["policies"] = policy_root

    if action == "ensure_managed_extension":
        if not ext_id or not install_url:
            return 1

        extension_settings = policy_root.setdefault("ExtensionSettings", {})
        previous_entry = extension_settings.get(ext_id)

        # Purge a stale OpenPath-managed entry left under a different id (for
        # example a legacy extension id from before a rename). Any other
        # force_installed entry that points at the same install_url is the same
        # managed extension under an old id: Firefox can only match the XPI's
        # gecko id to one key, so a leftover sibling becomes a permanently
        # failing force-install. Match on install_url so unrelated
        # admin-managed extensions are never touched.
        stale_ids = [
            other_id
            for other_id, other_entry in list(extension_settings.items())
            if other_id not in (ext_id, "*")
            and isinstance(other_entry, dict)
            and other_entry.get("installation_mode") == "force_installed"
            and other_entry.get("install_url") == install_url
        ]
        stale_install_targets: set[str] = set()
        for stale_id in stale_ids:
            stale_entry = extension_settings.pop(stale_id, None)
            if isinstance(stale_entry, dict):
                stale_url = stale_entry.get("install_url")
                if isinstance(stale_url, str) and stale_url:
                    stale_install_targets.add(stale_url)

        extension_settings[ext_id] = {
            "installation_mode": "force_installed",
            "install_url": install_url,
            # Keep the extension active in private windows (Firefox 136+);
            # otherwise its block monitor and page observers go dark there.
            "private_browsing": True,
        }

        apply_firefox_hardening(policy_root, ext_id)

        extensions = policy_root.setdefault("Extensions", {})
        installs = extensions.setdefault("Install", [])
        install_targets: set[str] = set(stale_install_targets)
        if isinstance(previous_entry, dict):
            previous_install_url = previous_entry.get("install_url")
            if isinstance(previous_install_url, str) and previous_install_url:
                install_targets.add(previous_install_url)
                parsed = urlparse(previous_install_url)
                if parsed.scheme == "file":
                    try:
                        install_targets.add(unquote(parsed.path))
                    except Exception:
                        pass

        if isinstance(installs, list):
            installs = [
                item
                for item in installs
                if item not in install_targets
                and item != ext_id
                and ext_id not in str(item)
                and item not in stale_ids
            ]
            if installs:
                extensions["Install"] = installs
            else:
                extensions.pop("Install", None)

        locked = extensions.setdefault("Locked", [])
        if isinstance(locked, list) and stale_ids:
            locked[:] = [item for item in locked if item not in stale_ids]
        if ext_id not in locked:
            locked.append(ext_id)

        third_party_path = (
            getattr(args, "third_party_json", None)
            or os.environ.get("OPENPATH_FIREFOX_3RDPARTY_JSON", "").strip()
        )
        if third_party_path:
            try:
                tp_data = json.loads(Path(third_party_path).read_text(encoding="utf-8"))
                if isinstance(tp_data, dict):
                    tp_root = policy_root.setdefault("3rdparty", {})
                    if isinstance(tp_root, dict):
                        tp_exts = tp_root.setdefault("Extensions", {})
                        if isinstance(tp_exts, dict):
                            tp_exts[ext_id] = tp_data
            except Exception as exc:
                print(
                    f"Warning: Failed to read 3rdparty policy {third_party_path}: {exc}",
                    file=sys.stderr,
                )

        print(f"Extension {ext_id} added to policies")
    elif action == "remove_managed_extension":
        extension_settings = policy_root.get("ExtensionSettings", {})
        managed_entry = extension_settings.pop(ext_id, None)
        # Drop the catch-all add-on block and the hardening keys the managed
        # extension installed, so removing OpenPath does not leave a policy that
        # blocks every add-on with no managed extension to allow.
        if isinstance(extension_settings, dict):
            extension_settings.pop("*", None)
        for hardening_key in (
            "DNSOverHTTPS",
            "DisableSafeMode",
            "BlockAboutConfig",
            "DisableDeveloperTools",
            "Preferences",
        ):
            policy_root.pop(hardening_key, None)
        if not extension_settings:
            policy_root.pop("ExtensionSettings", None)

        install_targets: set[str] = set()
        if isinstance(managed_entry, dict):
            managed_url = managed_entry.get("install_url")
            if isinstance(managed_url, str) and managed_url:
                install_targets.add(managed_url)

        extensions = policy_root.get("Extensions")
        if isinstance(extensions, dict):
            installs = extensions.get("Install", [])
            if isinstance(installs, list):
                extensions["Install"] = [
                    item
                    for item in installs
                    if item not in install_targets and item != ext_id and ext_id not in item
                ]
                if not extensions["Install"]:
                    extensions.pop("Install", None)

            locked = extensions.get("Locked", [])
            if isinstance(locked, list):
                extensions["Locked"] = [item for item in locked if item != ext_id]
                if not extensions["Locked"]:
                    extensions.pop("Locked", None)

            if not extensions:
                policy_root.pop("Extensions", None)

        tp_root = policy_root.get("3rdparty")
        if isinstance(tp_root, dict):
            tp_exts = tp_root.get("Extensions")
            if isinstance(tp_exts, dict):
                tp_exts.pop(ext_id, None)
                if not tp_exts:
                    tp_root.pop("Extensions", None)
            if not tp_root:
                policy_root.pop("3rdparty", None)
    else:
        raise SystemExit(f"Unsupported Firefox policy action: {action}")

    save_json_file(policies_file, policies)
    return 0


def cmd_write_chromium_policy(args: argparse.Namespace) -> int:
    output_path = Path(args.output)
    blocked_paths = env_blocked_paths()
    spec = load_browser_policy_spec()
    chromium_spec = spec.get("chromium", {})
    google_search_block = chromium_spec.get("googleSearchBlock", "*://www.google.*/search*")
    google_game_blocks = chromium_spec.get(
        "googleGameBlocks",
        [
            "*://www.google.*/fbx?fbx=snake_arcade*",
            "*://doodles.google/*",
            "*://*.doodles.google/*",
            "*://www.google.*/logos/*",
        ],
    )
    policy = {
        "URLBlocklist": [
            *[normalize_chromium_path(path) for path in blocked_paths],
            str(google_search_block),
            *[str(path) for path in google_game_blocks if str(path).strip()],
        ]
    }

    # Lock DNS-over-HTTPS off (OpenPath enforces DNS at the resolver) and clear
    # any user-supplied DoH templates so it cannot be re-enabled via policy gaps.
    dns_over_https_mode = str(chromium_spec.get("dnsOverHttpsMode", "off")).strip() or "off"
    policy["DnsOverHttpsMode"] = dns_over_https_mode
    policy["DnsOverHttpsTemplates"] = ""

    # Pin the default search provider (declared in the spec) so search cannot be
    # silently redirected to an unfiltered engine.
    search_enabled = chromium_spec.get("defaultSearchProviderEnabled")
    search_name = chromium_spec.get("defaultSearchProviderName")
    search_url = chromium_spec.get("defaultSearchProviderSearchURL")
    if search_enabled is not None:
        policy["DefaultSearchProviderEnabled"] = bool(int(search_enabled))
    if search_name:
        policy["DefaultSearchProviderName"] = str(search_name)
    if search_url:
        policy["DefaultSearchProviderSearchURL"] = str(search_url)

    save_json_file(output_path, policy)
    return 0


def build_parser() -> argparse.ArgumentParser:
    parser = argparse.ArgumentParser()
    subparsers = parser.add_subparsers(dest="command", required=True)

    read_field = subparsers.add_parser("read-json-field")
    read_field.add_argument("--json-file", required=True)
    read_field.add_argument("--field", required=True)
    read_field.set_defaults(func=cmd_read_json_field)

    managed_install_url = subparsers.add_parser("read-firefox-managed-install-url")
    managed_install_url.add_argument("--policies-file", required=True)
    managed_install_url.add_argument("--extension-id", required=True)
    managed_install_url.set_defaults(func=cmd_read_firefox_managed_install_url)

    local_install_entry = subparsers.add_parser("read-firefox-local-install-entry")
    local_install_entry.add_argument("--policies-file", required=True)
    local_install_entry.add_argument("--extension-id", required=True)
    local_install_entry.set_defaults(func=cmd_read_firefox_local_install_entry)

    release_policy = subparsers.add_parser("resolve-firefox-release-policy")
    release_policy.add_argument("--release-dir", required=True)
    release_policy.set_defaults(func=cmd_resolve_firefox_release_policy)

    restricted_domains = subparsers.add_parser("read-firefox-restricted-domains")
    restricted_domains.set_defaults(func=cmd_read_firefox_restricted_domains)

    mutate_firefox = subparsers.add_parser("mutate-firefox-policies")
    mutate_firefox.add_argument("--policies-file", required=True)
    mutate_firefox.add_argument("--action", required=True)
    mutate_firefox.add_argument("--extension-id")
    mutate_firefox.add_argument("--install-entry")
    mutate_firefox.add_argument("--install-url")
    mutate_firefox.add_argument("--third-party-json")
    mutate_firefox.set_defaults(func=cmd_mutate_firefox_policies)

    chromium_policy = subparsers.add_parser("write-chromium-policy")
    chromium_policy.add_argument("--output", required=True)
    chromium_policy.set_defaults(func=cmd_write_chromium_policy)

    return parser


def main() -> int:
    parser = build_parser()
    args = parser.parse_args()
    return int(args.func(args))


if __name__ == "__main__":
    raise SystemExit(main())
