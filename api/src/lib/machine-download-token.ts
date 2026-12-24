/**
 * OpenPath - Strict Internet Access Control
 * Copyright (C) 2025 OpenPath Authors
 *
 * Machine Download Token - Crypto utilities for machine whitelist tokens
 *
 * Tokens are used for unauthenticated whitelist downloads.
 * The server stores only the hash; the token is revealed once at generation.
 */

import crypto from 'node:crypto';

import { logger } from './logger.js';

/**
 * Generate a cryptographically secure machine download token.
 * Returns a 32-byte random value encoded as base64url (43 characters).
 *
 * @returns The token in cleartext (store only the hash!)
 */
export function generateMachineToken(): string {
  return crypto.randomBytes(32).toString('base64url');
}

/**
 * Hash a machine token using SHA-256.
 * The hash is stored in the database for lookup.
 *
 * @param token - The cleartext token
 * @returns SHA-256 hash as lowercase hex (64 characters)
 */
export function hashMachineToken(token: string): string {
  return crypto.createHash('sha256').update(token, 'utf8').digest('hex');
}

/**
 * Build a whitelist download URL for a machine.
 *
 * @param publicUrl - The server's public URL (e.g., "https://api.example.com")
 * @param token - The cleartext machine token
 * @returns Full URL for whitelist download
 */
export function buildWhitelistUrl(publicUrl: string, token: string): string {
  // Ensure no trailing slash on publicUrl
  const baseUrl = publicUrl.replace(/\/+$/, '');
  return `${baseUrl}/w/${token}/whitelist.txt`;
}

/**
 * Warn about unknown machine tokens without letting a client fill the log: each
 * hash is reported once per window, and only up to `maxPerWindow` hashes.
 */
export function createUnknownMachineTokenReporter({
  warn,
  now = Date.now,
  windowMs = 60 * 60 * 1000,
  maxPerWindow = 200,
}: {
  warn: (message: string, meta: Record<string, unknown>) => void;
  now?: () => number;
  windowMs?: number;
  maxPerWindow?: number;
}): (tokenHash: string) => void {
  const seen = new Set<string>();
  let windowStart = now();
  let suppressed = 0;

  return (tokenHash) => {
    if (now() - windowStart >= windowMs) {
      if (suppressed > 0) {
        warn('Unknown machine token warnings were suppressed', { suppressed });
      }
      seen.clear();
      windowStart = now();
      suppressed = 0;
    }

    if (seen.has(tokenHash)) {
      return;
    }
    if (seen.size < maxPerWindow) {
      seen.add(tokenHash);
      warn('Unknown machine token', { tokenHash });
      return;
    }
    if (suppressed === 0) {
      warn('Too many unknown machine tokens; suppressing further warnings', { maxPerWindow });
    }
    suppressed += 1;
  };
}

export const reportUnknownMachineToken = createUnknownMachineTokenReporter({
  warn: (message, meta) => {
    logger.warn(message, meta);
  },
});

export default {
  generateMachineToken,
  hashMachineToken,
  buildWhitelistUrl,
};
