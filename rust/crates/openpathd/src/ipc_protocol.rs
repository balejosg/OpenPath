//! Wire protocol of `\\.\pipe\OpenPathAgentControl`: one JSON object per line.
//! Input comes from unprivileged users, so lines are bounded and only a fixed
//! set of parameterless events is understood.

use openpath_core::ipc_notify::QUEUE_UPDATED_EVENT;
use serde_json::Value;
use std::time::{Duration, Instant};

pub const MAX_LINE_BYTES: usize = 4096;
pub const RELOAD_COOLDOWN: Duration = Duration::from_millis(100);

/// Splits a byte stream into lines, discarding any line over the quota.
#[derive(Debug, Default)]
pub struct LineFramer {
    buffer: Vec<u8>,
    discarding: bool,
}

impl LineFramer {
    pub fn push(&mut self, chunk: &[u8]) -> Vec<Vec<u8>> {
        let mut lines = Vec::new();
        for segment in chunk.split_inclusive(|byte| *byte == b'\n') {
            let (body, ends) = match segment.strip_suffix(b"\n") {
                Some(body) => (body, true),
                None => (segment, false),
            };
            if !self.discarding && self.buffer.len() + body.len() > MAX_LINE_BYTES {
                self.discarding = true;
                self.buffer.clear();
            }
            if !self.discarding {
                if self.buffer.capacity() == 0 {
                    self.buffer.reserve_exact(MAX_LINE_BYTES);
                }
                self.buffer.extend_from_slice(body);
            }
            if ends {
                if !self.discarding {
                    lines.push(self.buffer.clone());
                }
                self.buffer.clear();
                self.discarding = false;
            }
        }
        lines
    }

    pub fn retained_capacity(&self) -> usize {
        self.buffer.capacity()
    }
}

#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum PipeMessage {
    RuntimeDependencyQueued,
    CaptivePortalRecoveryQueued,
    ReloadDns,
    StatusPing,
}

pub fn parse_message(line: &[u8]) -> Option<PipeMessage> {
    let value: Value = serde_json::from_slice(line).ok()?;
    let object = value.as_object()?;
    match object.get("event")?.as_str()? {
        QUEUE_UPDATED_EVENT => match object.get("kind")?.as_str()? {
            "runtime-dependency" => Some(PipeMessage::RuntimeDependencyQueued),
            "captive-portal-recovery" => Some(PipeMessage::CaptivePortalRecoveryQueued),
            _ => None,
        },
        "reload-dns" => Some(PipeMessage::ReloadDns),
        "status-ping" => Some(PipeMessage::StatusPing),
        _ => None,
    }
}

/// Spaces reloads requested over the pipe so flooding it cannot keep emptying
/// the Windows DNS cache.
#[derive(Debug, Default)]
pub struct ReloadCooldown {
    last: Option<Instant>,
}

impl ReloadCooldown {
    pub fn delay(&self, now: Instant) -> Duration {
        self.last.map_or(Duration::ZERO, |last| {
            RELOAD_COOLDOWN.saturating_sub(now.saturating_duration_since(last))
        })
    }

    pub fn mark(&mut self, now: Instant) {
        self.last = Some(now);
    }
}
