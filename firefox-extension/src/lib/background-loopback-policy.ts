import { isNonPublicIpLiteralHost, parseIpv6 } from './background-ip-literal-rules.js';
import { getErrorMessage, logger } from './logger.js';
import type { VerifyResponse } from './native-messaging-client.js';
import { buildBlockedScreenRedirectUrl, isExtensionUrl } from './path-blocking.js';
import { normalizePolicyDecision } from './policy-decision.js';

export const LOOPBACK_NOT_ALLOWED_REASON = 'LOOPBACK_NOT_ALLOWED';

const LOOPBACK_POLICY_REFRESH_INTERVAL_MS = 60000;
const LOOPBACK_POLICY_INITIAL_RETRY_DELAY_MS = 2000;
const LOOPBACK_POLICY_MAX_RETRIES = 3;

const IPV4_PATTERN = /^(\d{1,3})\.(\d{1,3})\.(\d{1,3})\.(\d{1,3})$/;

function parseIpv4(host: string): number[] | null {
  const match = IPV4_PATTERN.exec(host);
  if (!match) {
    return null;
  }
  const octets = match.slice(1).map(Number);
  return octets.every((octet) => octet <= 255) ? octets : null;
}

function isLoopbackIpv4(octets: readonly number[]): boolean {
  return octets[0] === 127 || octets.every((octet) => octet === 0);
}

function isLoopbackIpv6(groups: readonly number[]): boolean {
  const firstFiveZero = groups.slice(0, 5).every((group) => group === 0);
  if (firstFiveZero && groups[5] === 0xffff) {
    const high = groups[6] ?? 0;
    const low = groups[7] ?? 0;
    return ((high >> 8) & 0xff) === 127 || (high === 0 && low === 0);
  }
  return groups.slice(0, 7).every((group) => group === 0) && (groups[7] ?? 0) <= 1;
}

/**
 * True for the loopback class governed by the `localhost` whitelist rule:
 * localhost and *.localhost, 127.0.0.0/8, 0.0.0.0, ::1, ::, ::ffff:127.0.0.0/104
 * and ::ffff:0.0.0.0. Input is the hostname as returned by URL.hostname.
 */
export function isLoopbackHostname(hostname: string): boolean {
  const host = hostname.toLowerCase();
  if (!host) {
    return false;
  }
  if (host === 'localhost' || host.endsWith('.localhost')) {
    return true;
  }

  const unbracketed = host.startsWith('[') && host.endsWith(']') ? host.slice(1, -1) : host;
  const ipv4 = parseIpv4(unbracketed);
  if (ipv4) {
    return isLoopbackIpv4(ipv4);
  }
  if (!unbracketed.includes(':')) {
    return false;
  }
  const ipv6 = parseIpv6(unbracketed);
  return ipv6 ? isLoopbackIpv6(ipv6) : false;
}

export interface LoopbackPolicyVerdict {
  decision: 'allowed' | 'blocked';
  reason: string;
  version: string;
}

export interface SelfHostSnapshot {
  ips: readonly string[];
  hostnames: readonly string[];
  targets: ReadonlySet<string>;
}

/**
 * Canonicalizes a self-assigned IP address or hostname so URL.hostname values
 * match reliably regardless of casing, trailing dots, brackets, zone IDs, or
 * compressed/IPv4-mapped IPv6 representations.
 */
export function canonicalizeSelfHostTarget(rawHost: string): string | null {
  const trimmed = rawHost.trim().toLowerCase();
  if (!trimmed) {
    return null;
  }
  const unbracketed =
    trimmed.startsWith('[') && trimmed.endsWith(']') ? trimmed.slice(1, -1) : trimmed;
  const zoneIndex = unbracketed.indexOf('%');
  const candidate = zoneIndex >= 0 ? unbracketed.slice(0, zoneIndex) : unbracketed;
  if (!candidate) {
    return null;
  }

  const ipv4 = parseIpv4(candidate);
  if (ipv4) {
    return ipv4.join('.');
  }
  if (candidate.includes(':')) {
    const ipv6 = parseIpv6(candidate);
    if (!ipv6) {
      return null;
    }
    const firstFiveZero = ipv6.slice(0, 5).every((group) => group === 0);
    if (firstFiveZero && ipv6[5] === 0xffff) {
      const high = ipv6[6] ?? 0;
      const low = ipv6[7] ?? 0;
      return `${((high >> 8) & 0xff).toString()}.${(high & 0xff).toString()}.${((low >> 8) & 0xff).toString()}.${(low & 0xff).toString()}`;
    }
    return ipv6.map((group) => group.toString(16).padStart(4, '0')).join(':');
  }

  const normalized = candidate.replace(/\.+$/, '');
  if (!normalized || /[\s/:]/.test(normalized)) {
    return null;
  }
  return normalized;
}

export function createSelfHostSnapshot(input: {
  ips?: readonly string[];
  hostnames?: readonly string[];
}): SelfHostSnapshot {
  const ips = [...(input.ips ?? [])];
  const hostnames = [...(input.hostnames ?? [])];
  const targets = new Set<string>();
  for (const raw of ips) {
    const canonical = canonicalizeSelfHostTarget(raw);
    if (canonical) {
      targets.add(canonical);
    }
  }
  for (const raw of hostnames) {
    const canonical = canonicalizeSelfHostTarget(raw);
    if (canonical) {
      targets.add(canonical);
    }
  }
  return { ips, hostnames, targets };
}

export function isSelfHost(hostname: string, selfHosts?: SelfHostSnapshot | null): boolean {
  if (!selfHosts || selfHosts.targets.size === 0) {
    return false;
  }
  const canonical = canonicalizeSelfHostTarget(hostname);
  return canonical !== null && selfHosts.targets.has(canonical);
}

/**
 * True for both the classic loopback class and any IP/hostname currently
 * assigned to this machine itself.
 */
export function isLoopbackOrSelfHostname(
  hostname: string,
  selfHosts?: SelfHostSnapshot | null
): boolean {
  return isLoopbackHostname(hostname) || isSelfHost(hostname, selfHosts);
}

export interface LoopbackPolicyRequest {
  type?: string;
  url: string;
  originUrl?: string;
  documentUrl?: string;
}

export interface LocalNetworkSubresourcePolicyRequest extends LoopbackPolicyRequest {
  frameAncestors?: readonly { url?: string }[];
}

const LOCAL_DOCUMENT_PROTOCOLS = new Set(['file:', 'jar:', 'data:', 'blob:', 'about:']);

/**
 * True for a non-public, non-loopback target reachable on the local network:
 * private/CGNAT/link-local/ULA IP literals, dotless hostnames and *.local.
 */
export function isLocalNetworkTargetHostname(hostname: string): boolean {
  const host = hostname.trim().toLowerCase();
  if (!host || isLoopbackHostname(host)) {
    return false;
  }
  if (isNonPublicIpLiteralHost(host)) {
    return true;
  }
  if (host.startsWith('[') || host.includes(':')) {
    return false;
  }
  return !host.includes('.') || host.endsWith('.local');
}

function getTopLevelDocumentUrl(details: LocalNetworkSubresourcePolicyRequest): string | undefined {
  const ancestors = details.frameAncestors;
  if (ancestors && ancestors.length > 0) {
    const topLevel = ancestors[ancestors.length - 1];
    return typeof topLevel?.url === 'string' ? topLevel.url : undefined;
  }
  return details.documentUrl ?? details.originUrl;
}

function isLocalDocumentUrl(url: string): boolean {
  try {
    return LOCAL_DOCUMENT_PROTOCOLS.has(new URL(url).protocol);
  } catch {
    return false;
  }
}

export interface LoopbackPolicyOutcome {
  cancel?: boolean;
  redirectUrl?: string;
  reason: string;
}

function extractSafeOriginHostname(
  originUrl: string | undefined,
  documentUrl: string | undefined
): string | null {
  const raw = originUrl ?? documentUrl;
  if (!raw) {
    return null;
  }
  try {
    const parsed = new URL(raw);
    if (parsed.protocol !== 'http:' && parsed.protocol !== 'https:') {
      return null;
    }
    return parsed.hostname.toLowerCase() || null;
  } catch {
    return null;
  }
}

export function evaluateLoopbackPolicy(
  details: LoopbackPolicyRequest,
  options: {
    extensionOrigin?: string;
    verdict?: LoopbackPolicyVerdict | null;
    selfHosts?: SelfHostSnapshot | null;
  }
): LoopbackPolicyOutcome | null {
  const verdict = options.verdict;
  if (verdict?.decision !== 'blocked') {
    return null;
  }
  if (isExtensionUrl(details.url)) {
    return null;
  }
  if (
    (details.originUrl && isExtensionUrl(details.originUrl)) ||
    (details.documentUrl && isExtensionUrl(details.documentUrl))
  ) {
    return null;
  }

  let parsed: URL;
  try {
    parsed = new URL(details.url);
  } catch {
    return null;
  }
  const hostname = parsed.hostname.toLowerCase();
  if (!hostname || !isLoopbackOrSelfHostname(hostname, options.selfHosts)) {
    return null;
  }

  const reason = `${LOOPBACK_NOT_ALLOWED_REASON}:${hostname}`;
  if (details.type === 'main_frame' && options.extensionOrigin) {
    return {
      redirectUrl: buildBlockedScreenRedirectUrl({
        extensionOrigin: options.extensionOrigin,
        hostname,
        error: reason,
        origin: extractSafeOriginHostname(details.originUrl, details.documentUrl),
      }),
      reason,
    };
  }
  return { cancel: true, reason };
}

/**
 * Cancels local-network subresources requested by a local document when the
 * active group has no `localhost` rule. Web pages keep their existing policy.
 */
export function evaluateLocalNetworkSubresourcePolicy(
  details: LocalNetworkSubresourcePolicyRequest,
  options: { extensionOrigin?: string; verdict?: LoopbackPolicyVerdict | null }
): LoopbackPolicyOutcome | null {
  if (options.verdict?.decision !== 'blocked') {
    return null;
  }
  if (details.type === 'main_frame') {
    return null;
  }
  if (isExtensionUrl(details.url)) {
    return null;
  }
  if (
    (details.originUrl && isExtensionUrl(details.originUrl)) ||
    (details.documentUrl && isExtensionUrl(details.documentUrl))
  ) {
    return null;
  }
  if (
    (details.frameAncestors ?? []).some((ancestor) => ancestor.url && isExtensionUrl(ancestor.url))
  ) {
    return null;
  }

  const documentUrl = getTopLevelDocumentUrl(details);
  if (!documentUrl || !isLocalDocumentUrl(documentUrl)) {
    return null;
  }

  let parsed: URL;
  try {
    parsed = new URL(details.url);
  } catch {
    return null;
  }
  const hostname = parsed.hostname.toLowerCase();
  if (!hostname || !isLocalNetworkTargetHostname(hostname)) {
    return null;
  }

  return { cancel: true, reason: `${LOOPBACK_NOT_ALLOWED_REASON}:${hostname}` };
}

interface NativePolicyVersionResponse {
  success: boolean;
  version?: string;
  error?: string;
}

interface BackgroundLoopbackPolicyControllerOptions {
  checkDomains: (domains: string[]) => Promise<VerifyResponse>;
  getPolicyVersion?: () => Promise<NativePolicyVersionResponse>;
}

export interface CachedPolicyRefreshSchedulerOptions {
  initialRetryDelayMs: number;
  intervalMs: number;
  maxRetries: number;
  refresh: (force?: boolean) => Promise<boolean>;
  logLabel: string;
}

export interface CachedPolicyRefreshScheduler {
  init: () => Promise<void>;
  startRefreshLoop: () => void;
}

export function createCachedPolicyRefreshScheduler(
  options: CachedPolicyRefreshSchedulerOptions
): CachedPolicyRefreshScheduler {
  let refreshTimer: ReturnType<typeof setInterval> | null = null;

  function startRefreshLoop(): void {
    if (refreshTimer) {
      clearInterval(refreshTimer);
    }
    refreshTimer = setInterval(() => {
      void options.refresh(false);
    }, options.intervalMs);
  }

  async function init(): Promise<void> {
    for (let attempt = 0; attempt < options.maxRetries; attempt++) {
      const ok = await options.refresh(true);
      if (ok) {
        return;
      }
      const delay = options.initialRetryDelayMs * Math.pow(2, attempt);
      logger.warn(`[Monitor] Reintentando carga de política de ${options.logLabel}`, {
        attempt: attempt + 1,
        nextRetryMs: delay,
      });
      await new Promise<void>((resolve) => {
        setTimeout(resolve, delay);
      });
    }
    logger.error(`[Monitor] No se pudo cargar la política de ${options.logLabel} tras reintentos`, {
      maxRetries: options.maxRetries,
    });
  }

  return { init, startRefreshLoop };
}

export interface BackgroundLoopbackPolicyController {
  applyVerifiedVerdict: (nextVerdict: LoopbackPolicyVerdict) => void;
  forceRefresh: () => Promise<{ success: boolean; error?: string }>;
  getVerdict: () => LoopbackPolicyVerdict | null;
  init: () => Promise<void>;
  refresh: (force?: boolean) => Promise<boolean>;
  startRefreshLoop: () => void;
}

export function createBackgroundLoopbackPolicyController(
  options: BackgroundLoopbackPolicyControllerOptions
): BackgroundLoopbackPolicyController {
  let verdict: LoopbackPolicyVerdict | null = null;

  function extractVerdict(response: VerifyResponse): LoopbackPolicyVerdict | null {
    if (!response.success) {
      return null;
    }
    const result =
      response.results.find((entry) => entry.domain.trim().toLowerCase() === 'localhost') ??
      response.results[0];
    if (!result) {
      return null;
    }
    const normalized = normalizePolicyDecision(result);
    if (normalized.decision === 'unknown' || normalized.version === null) {
      return null;
    }
    return {
      decision: normalized.decision,
      reason: normalized.reason ?? '',
      version: normalized.version,
    };
  }

  async function refresh(force = false): Promise<boolean> {
    try {
      if (!force && verdict) {
        if (!options.getPolicyVersion) {
          return true;
        }
        const versionResponse = await options.getPolicyVersion();
        if (!versionResponse.success) {
          logger.warn('[Monitor] No se pudo consultar la versión de política para loopback', {
            error: versionResponse.error,
          });
          return false;
        }
        if (versionResponse.version === verdict.version) {
          return true;
        }
      }

      const response = await options.checkDomains(['localhost']);
      if (!response.success) {
        logger.warn('[Monitor] No se pudo obtener veredicto de loopback', {
          error: response.error,
        });
        return false;
      }
      const nextVerdict = extractVerdict(response);
      if (!nextVerdict) {
        logger.warn('[Monitor] Veredicto de loopback no disponible', {
          error: response.error,
        });
        return true;
      }

      verdict = nextVerdict;
      logger.info('[Monitor] Loopback policy updated', {
        decision: verdict.decision,
        reason: verdict.reason,
        version: verdict.version,
      });
      return true;
    } catch (error) {
      logger.warn('[Monitor] Fallo al refrescar la política de loopback', {
        error: getErrorMessage(error),
      });
      return false;
    }
  }

  const scheduler = createCachedPolicyRefreshScheduler({
    initialRetryDelayMs: LOOPBACK_POLICY_INITIAL_RETRY_DELAY_MS,
    intervalMs: LOOPBACK_POLICY_REFRESH_INTERVAL_MS,
    maxRetries: LOOPBACK_POLICY_MAX_RETRIES,
    refresh,
    logLabel: 'loopback',
  });

  async function forceRefresh(): Promise<{ success: boolean; error?: string }> {
    try {
      const success = await refresh(true);
      return success
        ? { success: true }
        : { success: false, error: 'No se pudo refrescar la política de loopback' };
    } catch (error) {
      return { success: false, error: getErrorMessage(error) };
    }
  }

  function applyVerifiedVerdict(nextVerdict: LoopbackPolicyVerdict): void {
    verdict = nextVerdict;
  }

  return {
    applyVerifiedVerdict,
    forceRefresh,
    getVerdict: () => verdict,
    init: scheduler.init,
    refresh,
    startRefreshLoop: scheduler.startRefreshLoop,
  };
}

export interface BackgroundSelfHostsControllerOptions {
  getLocalHosts: () => Promise<{ ips: string[]; hostnames: string[] } | null>;
  intervalMs?: number;
  onSelfHostsChanged?: (snapshot: SelfHostSnapshot) => void;
}

export function areSelfHostSnapshotsEqual(
  left: SelfHostSnapshot,
  right: SelfHostSnapshot
): boolean {
  const leftIps = new Set(left.ips);
  const rightIps = new Set(right.ips);
  const leftHosts = new Set(left.hostnames);
  const rightHosts = new Set(right.hostnames);
  if (leftIps.size !== rightIps.size || leftHosts.size !== rightHosts.size) {
    return false;
  }
  for (const ip of leftIps) {
    if (!rightIps.has(ip)) {
      return false;
    }
  }
  for (const hostname of leftHosts) {
    if (!rightHosts.has(hostname)) {
      return false;
    }
  }
  return true;
}

export interface BackgroundSelfHostsController {
  getSelfHosts: () => SelfHostSnapshot | null;
  refresh: () => Promise<boolean>;
  startRefreshLoop: () => void;
  stopRefreshLoop: () => void;
}

/**
 * Periodically refreshes this machine's own non-loopback IPs and hostnames.
 * Preserves the last valid snapshot when a refresh returns `null` or fails.
 */
export function createBackgroundSelfHostsController(
  options: BackgroundSelfHostsControllerOptions
): BackgroundSelfHostsController {
  const intervalMs = options.intervalMs ?? LOOPBACK_POLICY_REFRESH_INTERVAL_MS;
  let snapshot: SelfHostSnapshot | null = null;
  let refreshTimer: ReturnType<typeof setInterval> | null = null;

  async function refresh(): Promise<boolean> {
    try {
      const response = await options.getLocalHosts();
      if (!response) {
        return false;
      }
      const previous = snapshot;
      const next = createSelfHostSnapshot(response);
      snapshot = next;
      if (previous !== null && !areSelfHostSnapshotsEqual(previous, next)) {
        options.onSelfHostsChanged?.(next);
      }
      return true;
    } catch (error) {
      logger.info('[Monitor] Failed to refresh self hosts', {
        error: getErrorMessage(error),
      });
      return false;
    }
  }

  function stopRefreshLoop(): void {
    if (refreshTimer !== null) {
      clearInterval(refreshTimer);
      refreshTimer = null;
    }
  }

  function startRefreshLoop(): void {
    stopRefreshLoop();
    refreshTimer = setInterval(() => {
      void refresh();
    }, intervalMs);
    if (
      typeof refreshTimer === 'object' &&
      'unref' in refreshTimer &&
      typeof refreshTimer.unref === 'function'
    ) {
      refreshTimer.unref();
    }
  }

  return {
    getSelfHosts: () => snapshot,
    refresh,
    startRefreshLoop,
    stopRefreshLoop,
  };
}
