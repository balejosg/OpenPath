//! Which changes in the data directory wake the agent.

/// Files the agent reads. Its own state files are excluded: reacting to them
/// would turn every heartbeat into a reload.
const POLICY_INPUTS: &[&str] = &[
    "config.json",
    "whitelist.txt",
    "runtime-dependency-overlay.json",
    "captive-portal-active.json",
    "stale-failsafe-state.json",
    "dns-failure-mode.json",
];

pub fn is_policy_input(name: &str) -> bool {
    POLICY_INPUTS
        .iter()
        .any(|input| input.eq_ignore_ascii_case(name))
}
