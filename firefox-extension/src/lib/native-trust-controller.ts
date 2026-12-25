import { NATIVE_HOST_TAMPERED_REASON } from './blocked-screen-contract.js';
import { getErrorMessage, logger } from './logger.js';
import {
  loadManagedTrustConfig,
  type ManagedTrustConfig,
  type PolicySnapshot,
} from './managed-trust.js';
import { buildBlockedScreenRedirectUrl, extractHostname, isExtensionUrl } from './path-blocking.js';
import { importPolicyPublicKey, verifySignedPolicyEnvelope } from './policy-envelope-verifier.js';

export type NativeTrustState = 'unmanaged' | 'verified' | 'degraded-startup' | 'tampered';

export interface SignedPolicyClientResponse {
  success?: boolean;
  action?: string;
  envelope?: unknown;
  error?: string;
}

export interface NativeTrustControllerOptions {
  browserApi: {
    storage?: { managed?: { get?: () => Promise<unknown> } };
  };
  extensionOrigin: string;
  getSignedPolicy: () => Promise<SignedPolicyClientResponse | null>;
  isSignedPolicyCapable?: () => boolean;
  getLastPortError?: () => string | null;
  onSnapshotApplied?: (snapshot: PolicySnapshot) => void;
  onStateChange?: (state: NativeTrustState, reason: string | null) => void;
  now?: () => number;
}

export interface NativeTrustController {
  init: () => Promise<NativeTrustState>;
  refresh: () => Promise<NativeTrustState>;
  startRefreshLoop: () => void;
  isManaged: () => boolean;
  getState: () => NativeTrustState;
  getLastVerifiedSeq: () => number;
  getActiveSnapshot: () => PolicySnapshot | null;
  getTamperReason: () => string | null;
  evaluateRequest: (details: {
    type?: string;
    url: string;
  }) => { cancel?: boolean; redirectUrl?: string; reason: string } | null;
}

const SIGNED_POLICY_REFRESH_INTERVAL_MS = 60_000;

function matchesPortalDomain(hostname: string, portalDomains: readonly string[]): boolean {
  const normalized = hostname.trim().replace(/\.$/, '').toLowerCase();
  if (!normalized) {
    return false;
  }
  return portalDomains.some((raw) => {
    const domain = raw.trim().replace(/\.$/, '').toLowerCase();
    return domain.length > 0 && (normalized === domain || normalized.endsWith(`.${domain}`));
  });
}

export function createNativeTrustController(
  options: NativeTrustControllerOptions
): NativeTrustController {
  const now = options.now ?? ((): number => Date.now());
  let trustConfig: ManagedTrustConfig | null = null;
  let publicKey: CryptoKey | null = null;
  let state: NativeTrustState = 'unmanaged';
  let activeSnapshot: PolicySnapshot | null = null;
  let lastVerifiedSeq = 0;
  let tamperReason: string | null = null;
  let refreshTimer: ReturnType<typeof setInterval> | null = null;

  function setState(next: NativeTrustState, reason: string | null): void {
    const changed = next !== state || reason !== tamperReason;
    state = next;
    tamperReason = reason;
    if (changed) {
      options.onStateChange?.(next, reason);
    }
  }

  function applySnapshot(snapshot: PolicySnapshot): void {
    activeSnapshot = snapshot;
    options.onSnapshotApplied?.(snapshot);
  }

  function handleUnavailableHost(fallbackReason: string): NativeTrustState {
    if (!trustConfig) {
      return state;
    }
    if (trustConfig.nativeHostExpected) {
      const portError = options.getLastPortError?.() ?? null;
      const reason = portError ? `${fallbackReason}:${portError}` : fallbackReason;
      setState('degraded-startup', reason);
      logger.warn('[Monitor] Native host unavailable; keeping last verified/startup policy', {
        reason,
      });
    } else {
      // Known legitimate host absence (#23 Smart App Control, #46 compiled host unavailable).
      setState('degraded-startup', null);
    }
    return state;
  }

  async function refresh(): Promise<NativeTrustState> {
    if (!trustConfig || !publicKey) {
      return 'unmanaged';
    }
    let response: SignedPolicyClientResponse | null;
    try {
      response = await options.getSignedPolicy();
    } catch (error) {
      return handleUnavailableHost(getErrorMessage(error));
    }

    if (!response || typeof response !== 'object') {
      return handleUnavailableHost('signed-policy-empty');
    }

    if (typeof response.success !== 'boolean') {
      logger.error(
        '[Monitor] Live host returned malformed signed-policy response; entering tamper block'
      );
      setState('tampered', 'invalid-shape');
      return state;
    }

    if (!response.success) {
      const errorText = typeof response.error === 'string' ? response.error.trim() : '';
      // A spoofed host returning an unexpected/malformed error is treated as unavailable only
      // for the documented missing-file / transport-error strings; otherwise keep degraded unless
      // an invalid envelope was returned.
      return handleUnavailableHost(errorText || 'signed-policy-unavailable');
    }

    const verification = await verifySignedPolicyEnvelope({
      envelope: response.envelope,
      cryptoKey: publicKey,
      expectedKeyId: trustConfig.keyId,
      minSeq: lastVerifiedSeq,
      nowMs: now(),
    });

    if (verification.ok) {
      lastVerifiedSeq = verification.payload.seq;
      applySnapshot(verification.payload);
      setState('verified', null);
      return state;
    }

    if (verification.reason === 'expired') {
      // Expired envelope keeps last verified/startup policy without dropping to empty rules.
      return handleUnavailableHost('signed-policy-expired');
    }

    // D2: confirmed 60b tampering (invalid signature, key mismatch, seq rollback, malformed envelope).
    logger.error('[Monitor] Signed policy envelope verification failed; entering tamper block', {
      reason: verification.reason,
    });
    setState('tampered', verification.reason);
    return state;
  }

  async function init(): Promise<NativeTrustState> {
    const loaded = await loadManagedTrustConfig(options.browserApi);
    if (!loaded || loaded.killSwitch) {
      trustConfig = null;
      publicKey = null;
      activeSnapshot = null;
      setState('unmanaged', null);
      return state;
    }

    const imported = await importPolicyPublicKey(loaded.publicKey);
    if (!imported) {
      logger.error('[Monitor] Managed 3rdparty public key could not be imported');
      trustConfig = null;
      publicKey = null;
      activeSnapshot = null;
      setState('unmanaged', null);
      return state;
    }

    trustConfig = loaded;
    publicKey = imported;
    lastVerifiedSeq = 0;
    // Immediately seed controllers from the startup baseline so 60a never starts empty.
    applySnapshot(loaded.startupPolicy);
    setState('degraded-startup', loaded.nativeHostExpected ? 'startup-baseline' : null);
    await refresh();
    return state;
  }

  function startRefreshLoop(): void {
    if (refreshTimer) {
      clearInterval(refreshTimer);
    }
    if (!trustConfig) {
      return;
    }
    refreshTimer = setInterval(() => {
      void refresh();
    }, SIGNED_POLICY_REFRESH_INTERVAL_MS);
  }

  function evaluateRequest(details: {
    type?: string;
    url: string;
  }): { cancel?: boolean; redirectUrl?: string; reason: string } | null {
    if (state !== 'tampered' || details.type !== 'main_frame') {
      return null;
    }
    if (isExtensionUrl(details.url)) {
      return null;
    }
    let protocol: string;
    try {
      protocol = new URL(details.url).protocol;
    } catch {
      return null;
    }
    if (
      protocol !== 'http:' &&
      protocol !== 'https:' &&
      protocol !== 'file:' &&
      protocol !== 'data:'
    ) {
      return null;
    }
    const hostname = extractHostname(details.url) ?? '';
    const portalDomains =
      activeSnapshot?.captivePortalDomains ?? trustConfig?.startupPolicy.captivePortalDomains ?? [];
    if (hostname && matchesPortalDomain(hostname, portalDomains)) {
      return null;
    }
    const displayHost = hostname || 'native-host';
    return {
      redirectUrl: buildBlockedScreenRedirectUrl({
        extensionOrigin: options.extensionOrigin,
        hostname: displayHost,
        error: NATIVE_HOST_TAMPERED_REASON,
        origin: null,
      }),
      reason: NATIVE_HOST_TAMPERED_REASON,
    };
  }

  return {
    init,
    refresh,
    startRefreshLoop,
    isManaged: (): boolean => trustConfig !== null,
    getState: (): NativeTrustState => state,
    getLastVerifiedSeq: (): number => lastVerifiedSeq,
    getActiveSnapshot: (): PolicySnapshot | null => activeSnapshot,
    getTamperReason: (): string | null => tamperReason,
    evaluateRequest,
  };
}
