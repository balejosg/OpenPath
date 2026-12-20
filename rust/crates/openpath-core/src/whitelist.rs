//! Single owner of the `whitelist.txt` `## section` wire-format parser.
//! Mirrors `windows/lib/internal/Common.Whitelist.Sections.ps1`.

use serde::{Deserialize, Serialize};
use sha2::{Digest, Sha256};

#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct WhitelistSections {
    pub whitelist: Vec<String>,
    pub explicit_whitelist: Vec<String>,
    pub blocked_subdomains: Vec<String>,
    pub blocked_paths: Vec<String>,
    pub allowed_paths: Vec<String>,
    pub is_disabled: bool,
    pub read_succeeded: bool,
    #[serde(skip)]
    pub origin_recorded: bool,
}

impl Default for WhitelistSections {
    fn default() -> Self {
        Self {
            whitelist: Vec::new(),
            explicit_whitelist: Vec::new(),
            blocked_subdomains: Vec::new(),
            blocked_paths: Vec::new(),
            allowed_paths: Vec::new(),
            is_disabled: false,
            read_succeeded: true,
            origin_recorded: false,
        }
    }
}

impl WhitelistSections {
    pub fn unreadable() -> Self {
        Self {
            read_succeeded: false,
            ..Self::default()
        }
    }

    /// Explicit whitelist rules for policy checks. Linux treats a file without
    /// an origin record (no `IMPLICIT-DOMAINS` section) as all-explicit, like
    /// `parse_whitelist_sections` in `linux/lib/common.sh`; Windows keeps the
    /// C#/PowerShell behavior where a missing origin proves nothing.
    pub fn effective_explicit_whitelist(
        &self,
        treat_missing_origin_as_explicit: bool,
    ) -> &[String] {
        if treat_missing_origin_as_explicit && !self.origin_recorded {
            &self.whitelist
        } else {
            &self.explicit_whitelist
        }
    }
}

fn is_disabled_marker(trimmed: &str) -> bool {
    let Some(rest) = trimmed.strip_prefix('#') else {
        return false;
    };
    let rest = rest.trim_start();
    let bytes = rest.as_bytes();
    if bytes.len() < 11 || !bytes[..11].eq_ignore_ascii_case(b"DESACTIVADO") {
        return false;
    }
    match bytes.get(11) {
        None => true,
        Some(byte) => !byte.is_ascii_alphanumeric() && *byte != b'_',
    }
}

/// Parses whitelist document lines exactly like `Get-OpenPathWhitelistSectionsFromLines`.
pub fn parse_whitelist_sections_from_lines<I, S>(lines: I) -> WhitelistSections
where
    I: IntoIterator<Item = S>,
    S: AsRef<str>,
{
    let mut result = WhitelistSections::default();
    let mut section = "WHITELIST".to_string();
    let mut origin_recorded = false;
    let mut implicit_domains: Vec<String> = Vec::new();

    for line in lines {
        let trimmed = line.as_ref().trim();
        if trimmed.is_empty() {
            continue;
        }
        if is_disabled_marker(trimmed) {
            result.is_disabled = true;
            continue;
        }
        if let Some(rest) = trimmed.strip_prefix("##") {
            let name = rest.trim();
            if !name.is_empty() {
                section = name.to_ascii_uppercase();
                if section == "IMPLICIT-DOMAINS" {
                    origin_recorded = true;
                    result.origin_recorded = true;
                }
                continue;
            }
        }
        if trimmed.starts_with('#') {
            continue;
        }
        match section.as_str() {
            "WHITELIST" => result.whitelist.push(trimmed.to_string()),
            "BLOCKED-SUBDOMAINS" => result.blocked_subdomains.push(trimmed.to_string()),
            "BLOCKED-PATHS" => result.blocked_paths.push(trimmed.to_string()),
            "ALLOWED-PATHS" => result.allowed_paths.push(trimmed.to_string()),
            "IMPLICIT-DOMAINS" => implicit_domains.push(trimmed.to_string()),
            _ => {}
        }
    }

    if origin_recorded {
        result.explicit_whitelist = result
            .whitelist
            .iter()
            .filter(|entry| {
                !implicit_domains
                    .iter()
                    .any(|implicit| implicit.eq_ignore_ascii_case(entry))
            })
            .cloned()
            .collect();
    }

    result
}

/// Parses a full document, accepting LF, CRLF and CR line endings.
pub fn parse_whitelist_sections(text: &str) -> WhitelistSections {
    let normalized = text.replace("\r\n", "\n").replace('\r', "\n");
    parse_whitelist_sections_from_lines(normalized.split('\n'))
}

/// True when the Whitelist section contains the exact `localhost` rule.
pub fn has_loopback_rule(entries: &[String]) -> bool {
    entries.iter().any(|entry| {
        entry
            .trim()
            .trim_end_matches('.')
            .eq_ignore_ascii_case("localhost")
    })
}

/// True when the Whitelist section contains the exact `file://` rule.
pub fn has_local_content_rule(entries: &[String]) -> bool {
    entries
        .iter()
        .any(|entry| entry.trim().eq_ignore_ascii_case("file://"))
}

/// Hashes a section list as the PowerShell host does (empty list -> empty hash).
pub fn section_hash(items: &[String]) -> String {
    if items.is_empty() {
        return String::new();
    }
    let mut hasher = Sha256::new();
    hasher.update(items.join("\n").as_bytes());
    let digest = hasher.finalize();
    digest.iter().map(|byte| format!("{:02x}", byte)).collect()
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn parses_sections_comments_and_disabled_marker() {
        let text = "#DESACTIVADO\n## WHITELIST\r\nexample.com\r\nlocalhost\n## BLOCKED-SUBDOMAINS\nbad.example.com\n## BLOCKED-PATHS\n# comment\nexample.com/app\n## ALLOWED-PATHS\nexample.com/ok\n";
        let parsed = parse_whitelist_sections(text);
        assert!(parsed.is_disabled);
        assert_eq!(parsed.whitelist, vec!["example.com", "localhost"]);
        assert_eq!(parsed.blocked_subdomains, vec!["bad.example.com"]);
        assert_eq!(parsed.blocked_paths, vec!["example.com/app"]);
        assert_eq!(parsed.allowed_paths, vec!["example.com/ok"]);
        assert!(has_loopback_rule(&parsed.whitelist));
    }

    #[test]
    fn explicit_whitelist_removes_implicit_entries() {
        let text =
            "## WHITELIST\nrule.example\nimplicit.example\n## IMPLICIT-DOMAINS\nimplicit.example\n";
        let parsed = parse_whitelist_sections(text);
        assert_eq!(parsed.whitelist, vec!["rule.example", "implicit.example"]);
        assert_eq!(parsed.explicit_whitelist, vec!["rule.example"]);
    }

    #[test]
    fn linux_effective_explicit_whitelist_treats_missing_origin_as_explicit() {
        let without_origin = parse_whitelist_sections("## WHITELIST\ngithub.com\nrule.example\n");
        assert!(without_origin.explicit_whitelist.is_empty());
        assert!(without_origin
            .effective_explicit_whitelist(false)
            .is_empty());
        assert_eq!(
            without_origin.effective_explicit_whitelist(true),
            vec!["github.com", "rule.example"]
        );

        let with_empty_origin =
            parse_whitelist_sections("## WHITELIST\nrule.example\n## IMPLICIT-DOMAINS\n");
        assert_eq!(
            with_empty_origin.effective_explicit_whitelist(true),
            vec!["rule.example"]
        );

        let with_implicit = parse_whitelist_sections(
            "## WHITELIST\nrule.example\nimplicit.example\n## IMPLICIT-DOMAINS\nimplicit.example\n",
        );
        assert_eq!(
            with_implicit.effective_explicit_whitelist(true),
            vec!["rule.example"]
        );
    }

    #[test]
    fn hash_is_empty_for_empty_sections() {
        assert_eq!(section_hash(&[]), "");
        let digest = section_hash(&["a".to_string(), "b".to_string()]);
        assert_eq!(digest.len(), 64);
        assert_eq!(digest, section_hash(&["a".to_string(), "b".to_string()]));
    }
}
