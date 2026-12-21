import { LOCAL_CONTENT_NOT_ALLOWED_REASON } from './background-local-content-policy.js';
import { isLoopbackHostname, LOOPBACK_NOT_ALLOWED_REASON } from './background-loopback-policy.js';

export const LOCAL_CONTENT_RULE = 'file://';
export const LOOPBACK_RULE = 'localhost';

function hasReason(error: string, reason: string): boolean {
  const normalized = error.trim();
  return normalized === reason || normalized.startsWith(`${reason}:`);
}

export function isLocalContentBlockedError(error: string): boolean {
  return hasReason(error, LOCAL_CONTENT_NOT_ALLOWED_REASON);
}

export function isLoopbackBlockedError(error: string): boolean {
  return hasReason(error, LOOPBACK_NOT_ALLOWED_REASON);
}

/**
 * Domain to submit in an unblock request. Content from the computer itself is
 * governed by one rule, so the request names that rule: the blocked file name or
 * local address is never sent.
 */
export function resolveUnblockRequestDomain(domain: string, errors: readonly string[]): string {
  if (errors.some(isLocalContentBlockedError)) {
    return LOCAL_CONTENT_RULE;
  }
  if (isLoopbackHostname(domain.trim()) || errors.some(isLoopbackBlockedError)) {
    return LOOPBACK_RULE;
  }
  return domain;
}
