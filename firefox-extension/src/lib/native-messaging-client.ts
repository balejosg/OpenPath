import type { Browser } from 'webextension-polyfill';

import { t } from './i18n.js';
import { getErrorMessage, logger as defaultLogger } from './logger.js';
import type { NativeResponse } from './native-response.types.js';
import {
  createPersistentNativeTransport,
  isProtocolVersionSupported,
  type PersistentNativeTransport,
  type PersistentNativeTransportOptions,
} from './persistent-native-transport.js';
import {
  createRuntimeDependencyProber,
  type RuntimeDependencyProber,
} from './runtime-dependency-prober.js';
import {
  LOCAL_RUNTIME_DEPENDENCY_BATCH_DELAY_MS,
  LOCAL_RUNTIME_DEPENDENCY_BATCH_MAX_ENTRIES,
  LOCAL_RUNTIME_DEPENDENCY_CACHE_MAX_ENTRIES,
  LOCAL_RUNTIME_DEPENDENCY_CACHE_STALE_TTL_MS,
  LOCAL_RUNTIME_DEPENDENCY_CACHE_TTL_MS,
  LOCAL_RUNTIME_DEPENDENCY_PORT_WAIT_FIRST_MS,
  LOCAL_RUNTIME_DEPENDENCY_PORT_WAIT_MS,
  LOCAL_RUNTIME_DEPENDENCY_QUEUED_DEDUPE_TTL_MS,
  BROWSER_ACTIVITY_HOST_TIMEOUT_MS,
  EXTENSION_DIAGNOSTICS_HOST_TIMEOUT_MS,
  NATIVE_HOST_CAPABILITIES,
  NATIVE_TRANSPORT_CHECK_TIMEOUT_MS,
  NATIVE_TRANSPORT_CHEAP_READ_TIMEOUT_MS,
  NATIVE_TRANSPORT_ENQUEUE_TIMEOUT_MS,
  NATIVE_TRANSPORT_NAVIGATION_POLICY_TIMEOUT_MS,
  NATIVE_TRANSPORT_PROBE_TIMEOUT_MS,
  NAVIGATION_POLICY_MAX_DOMAINS,
  RUNTIME_DEPENDENCY_ACTIONS,
  createRuntimeDependencyCacheKey,
  createRuntimeDependencyPendingKey,
  isReadyRuntimeDependencyCheckResponse,
  isReadyRuntimeDependencyResponse,
  resolveRuntimeDependencyReadiness,
  type LocalRuntimeDependencyInput,
} from './runtime-dependency-protocol.js';

export type { NativeResponse } from './native-response.types.js';

declare const browser: Browser;

export interface NativeBlockedSubdomainsResponse extends NativeResponse {
  action?: 'get-blocked-subdomains';
  subdomains?: string[];
  count?: number;
  hash?: string;
  mtime?: number;
  source?: string;
  error?: string;
}

export interface NativeCheckResult {
  domain: string;
  in_whitelist: boolean;
  policy_active?: boolean;
  policy_decision?: 'allowed' | 'blocked' | 'unknown';
  policy_reason?: string;
  policy_version?: string;
  portal_recovery_eligible?: boolean;
  portal_recovery_signal?: string;
  resolves?: boolean;
  resolved_ip?: string;
  error?: string;
}

export interface NativeCheckResponse {
  success: boolean;
  results?: NativeCheckResult[];
  error?: string;
}

export interface VerifyResult {
  domain: string;
  inWhitelist: boolean;
  policyActive?: boolean;
  policyDecision?: 'allowed' | 'blocked' | 'unknown';
  policyReason?: string;
  policyVersion?: string;
  portalRecoveryEligible?: boolean;
  portalRecoverySignal?: string;
  resolves?: boolean;
  resolvedIp?: string;
  /** Only usable inside other pages. Absent when the navigation policy is unknown. */
  embeddedOnly?: boolean;
  error?: string;
}

export interface VerifyResponse {
  success: boolean;
  results: VerifyResult[];
  error?: string;
}

export interface CaptivePortalRecoveryInput {
  operation?: 'open' | 'reconcile';
  portalRecoveryHosts?: string[];
  portalState?: string;
  source?: string;
  tabId?: number;
  triggerHost?: string;
}

export interface CaptivePortalRecoveryResponse extends NativeResponse {
  action?: 'recover-captive-portal-navigation';
  portalModeActive?: boolean;
  requestId?: string;
  state?: string;
  triggerHost?: string;
}

/** What the native policy says about opening a host as a top-level page. */
export interface NavigationPolicyVerdict {
  /** The host is only available because it was learned as a page dependency. */
  embeddedOnly: boolean;
  policyVersion: string;
}

/** This machine's own non-loopback unicast IPs and hostnames. */
export interface NativeLocalHostsResponse {
  ips: string[];
  hostnames: string[];
}

interface NavigationPolicyResponse {
  success?: unknown;
  error?: unknown;
  results?: { domain?: unknown; embedded_only?: unknown; policy_version?: unknown }[];
}

/** The host answers with normalised names (lowercase, no trailing dot). */
function navigationPolicyHostKey(host: string): string {
  return host.toLowerCase().replace(/\.+$/, '');
}

interface LocalRuntimeDependencyBatchResponse extends NativeResponse {
  action?: typeof RUNTIME_DEPENDENCY_ACTIONS.allowLocalBatch;
  results?: NativeResponse[];
  error?: string;
}

interface LocalRuntimeDependencyCheckResponse extends NativeResponse {
  action?: typeof RUNTIME_DEPENDENCY_ACTIONS.checkLocal;
  ready?: boolean;
  runtimeDependencyState?: string;
  /** Advisory overlay expiry supplied by the agent; not consumed for release decisions yet. */
  expiresAt?: number | string;
}

interface RuntimeDependencyCacheEntry {
  /** After this instant the entry must be confirmed before being treated as ready. */
  freshUntil: number;
  /** After this instant the entry is evicted and the normal allow flow runs. */
  expiresAt: number;
}

interface PendingLocalRuntimeDependency {
  input: LocalRuntimeDependencyInput;
  key: string;
  resolve: (response: NativeResponse) => void;
  reject: (error: unknown) => void;
  settled?: boolean;
}

export interface NativeMessagingClient {
  allowLocalRuntimeDependency: (input: LocalRuntimeDependencyInput) => Promise<NativeResponse>;
  checkDomains: (
    domains: string[],
    context?: { error?: string; source?: string }
  ) => Promise<VerifyResponse>;
  connect: () => Promise<boolean>;
  isAvailable: () => Promise<boolean>;
  /** True when the host announced and the port serves the enqueue protocol. */
  isPersistentTransportReady: () => boolean;
  /** True when a cancelled pending dependency may be repaired by one auto-reload. */
  isAutoReloadCapable: () => boolean;
  /** Phase 2E E1: true when the host announced the extension-diagnostics capability. */
  isExtensionDiagnosticsCapable: () => boolean;
  /** True when the host announced the local browser-activity capability. */
  isBrowserActivityCapable: () => boolean;
  /** True when the host announced signed-policy envelope support. */
  isSignedPolicyCapable: () => boolean;
  /** Returns the latest disconnect port.error string, if any. */
  getLastPortError: () => string | null;
  /** Reads the current signed policy envelope verbatim over cheap-read IPC. */
  getSignedPolicy: () => Promise<{
    success?: boolean;
    action?: string;
    envelope?: unknown;
    error?: string;
  }>;
  /** Current persistent transport state (diagnostics/tests). */
  getTransportState: () => string;
  /** Phase 2E E1: best-effort diagnostic batch over the persistent port. */
  reportExtensionDiagnostics: (events: unknown[]) => Promise<unknown>;
  /** Best-effort local browser-activity heartbeat over the persistent port. */
  recordBrowserActivity: () => Promise<unknown>;
  /**
   * Asks which hosts are only available as page dependencies, over the
   * persistent port only. Resolves `null` (not available) at once when the port
   * is not ready or the host did not announce `navigation-policy`; rejects when
   * the exchange fails.
   */
  getNavigationPolicy: (
    hosts: string[]
  ) => Promise<ReadonlyMap<string, NavigationPolicyVerdict> | null>;
  /**
   * Lists this machine's non-loopback unicast IPs and hostnames over the
   * persistent port. Resolves `null` when unavailable or unsupported.
   */
  getLocalHosts: () => Promise<NativeLocalHostsResponse | null>;
  /** Subscribes to the persistent port becoming ready (also after reconnecting). */
  onTransportReady: (listener: () => void) => () => void;
  /**
   * True when the port is ready or a connect/probe is still in flight, i.e. the
   * persistent budget family should apply (the decision is not known yet).
   */
  isPersistentTransportPending: () => boolean;
  /** Subscribes to pending dependencies becoming ready after a cancellation. */
  onRuntimeDependencyApplied: (
    listener: (input: LocalRuntimeDependencyInput) => void
  ) => () => void;
  recoverCaptivePortalNavigation: (
    input: CaptivePortalRecoveryInput
  ) => Promise<CaptivePortalRecoveryResponse>;
  requestLocalWhitelistUpdate: (domains?: string[]) => Promise<boolean>;
  /** Cheap periodic reads (policy version, blocked subdomains, allowed paths). */
  sendCheapRead: (message: unknown) => Promise<unknown>;
  /**
   * The policy version, for callers that ask every few seconds: unlike
   * `sendCheapRead` it never starts a host process. `null` when unavailable.
   */
  readPolicyVersionOverPort: () => Promise<string | null>;
  sendMessage: (message: unknown) => Promise<unknown>;
  warmUp: () => Promise<void>;
}

export function createNativeMessagingClient(options: {
  browserApi?: Browser;
  hostName: string;
  logger?: Pick<typeof defaultLogger, 'error' | 'info'>;
  persistentTransport?: PersistentNativeTransport;
  persistentTransportOptions?: Partial<
    Omit<PersistentNativeTransportOptions, 'browserApi' | 'hostName' | 'logger'>
  >;
  runtimeDependencyCacheMaxEntries?: number;
  runtimeDependencyProber?: RuntimeDependencyProber;
}): NativeMessagingClient {
  const browserApi = options.browserApi ?? browser;
  const logger = options.logger ?? defaultLogger;
  const runtimeDependencyCacheMaxEntries =
    options.runtimeDependencyCacheMaxEntries ?? LOCAL_RUNTIME_DEPENDENCY_CACHE_MAX_ENTRIES;
  const transport =
    options.persistentTransport ??
    createPersistentNativeTransport({
      browserApi,
      hostName: options.hostName,
      logger,
      ...options.persistentTransportOptions,
    });
  let persistentPortWaitUsed = false;
  const runtimeDependencyAppliedListeners = new Set<(input: LocalRuntimeDependencyInput) => void>();
  const runtimeDependencyCache = new Map<string, RuntimeDependencyCacheEntry>();
  const queuedRuntimeDependencyDedupeCache = new Map<
    string,
    { expiresAt: number; response: NativeResponse }
  >();
  const pendingRuntimeDependencies: PendingLocalRuntimeDependency[] = [];
  const pendingRuntimeDependencyByKey = new Map<string, Promise<NativeResponse>>();
  const pendingRuntimeDependencyConfirmationByKey = new Map<
    string,
    Promise<NativeResponse | null>
  >();
  let runtimeDependencyBatchTimer: ReturnType<typeof setTimeout> | null = null;
  const runtimeDependencyProber =
    options.runtimeDependencyProber ??
    createRuntimeDependencyProber({
      checkBatch: (inputs) => checkRuntimeDependencyBatch(inputs),
    });

  function isPersistentTransportReady(): boolean {
    return (
      transport.isReady() &&
      transport.supports(NATIVE_HOST_CAPABILITIES.enqueue) &&
      transport.supports(NATIVE_HOST_CAPABILITIES.idEcho)
    );
  }

  function isAutoReloadCapable(): boolean {
    return isPersistentTransportReady() && transport.supports(NATIVE_HOST_CAPABILITIES.autoReload);
  }

  /** Phase 2E E1: true when the host announced the diagnostics capability. */
  function isExtensionDiagnosticsCapable(): boolean {
    return (
      isPersistentTransportReady() &&
      transport.supports(NATIVE_HOST_CAPABILITIES.extensionDiagnostics)
    );
  }

  /** Phase 2E E1: best-effort diagnostic batch over the persistent port. */
  async function reportExtensionDiagnostics(events: unknown[]): Promise<unknown> {
    if (!isExtensionDiagnosticsCapable() || events.length === 0) {
      return { success: false, skipped: true };
    }
    return transport.call(
      {
        action: RUNTIME_DEPENDENCY_ACTIONS.reportExtensionDiagnostics,
        events,
      },
      { timeoutMs: EXTENSION_DIAGNOSTICS_HOST_TIMEOUT_MS }
    );
  }

  function isBrowserActivityCapable(): boolean {
    return (
      isPersistentTransportReady() && transport.supports(NATIVE_HOST_CAPABILITIES.browserActivity)
    );
  }

  function isSignedPolicyCapable(): boolean {
    return (
      isPersistentTransportReady() && transport.supports(NATIVE_HOST_CAPABILITIES.signedPolicy)
    );
  }

  function getLastPortError(): string | null {
    return transport.getLastDisconnectError();
  }

  async function getSignedPolicy(): Promise<{
    success?: boolean;
    action?: string;
    envelope?: unknown;
    error?: string;
  }> {
    return (await sendCheapRead({
      action: RUNTIME_DEPENDENCY_ACTIONS.getSignedPolicy,
    })) as {
      success?: boolean;
      action?: string;
      envelope?: unknown;
      error?: string;
    };
  }

  async function recordBrowserActivity(): Promise<unknown> {
    if (!isBrowserActivityCapable()) {
      return { success: false, skipped: true };
    }
    return transport.call(
      {
        action: RUNTIME_DEPENDENCY_ACTIONS.recordBrowserActivity,
      },
      { timeoutMs: BROWSER_ACTIVITY_HOST_TIMEOUT_MS }
    );
  }

  async function getNavigationPolicy(
    hosts: string[]
  ): Promise<ReadonlyMap<string, NavigationPolicyVerdict> | null> {
    if (!transport.isReady() || !transport.supports(NATIVE_HOST_CAPABILITIES.navigationPolicy)) {
      if (!transport.isReady() && transport.getState() === 'backoff') {
        void transport.ensureConnected();
      }
      return null;
    }
    const batches: string[][] = [];
    for (let start = 0; start < hosts.length; start += NAVIGATION_POLICY_MAX_DOMAINS) {
      batches.push(hosts.slice(start, start + NAVIGATION_POLICY_MAX_DOMAINS));
    }
    let responses: NavigationPolicyResponse[];
    try {
      responses = (await Promise.all(
        batches.map((domains) =>
          transport.call(
            { action: RUNTIME_DEPENDENCY_ACTIONS.getNavigationPolicy, domains },
            { timeoutMs: NATIVE_TRANSPORT_NAVIGATION_POLICY_TIMEOUT_MS }
          )
        )
      )) as NavigationPolicyResponse[];
    } catch (error) {
      logger.info('[Monitor] Navigation policy query failed', {
        hosts,
        error: getErrorMessage(error),
      });
      throw error;
    }
    const failed = responses.find((response) => response.success !== true);
    if (failed) {
      logger.info('[Monitor] Navigation policy query unsuccessful', {
        hosts,
        error: failed.error,
      });
      // Not `null`: the policy is there and asking again can work.
      throw new Error(
        typeof failed.error === 'string' ? failed.error : 'Navigation policy query unsuccessful'
      );
    }

    const answered = new Map<string, NavigationPolicyVerdict>();
    for (const result of responses.flatMap((response) => response.results ?? [])) {
      if (typeof result.domain === 'string') {
        answered.set(navigationPolicyHostKey(result.domain), {
          embeddedOnly: result.embedded_only === true,
          policyVersion: typeof result.policy_version === 'string' ? result.policy_version : '',
        });
      }
    }
    return new Map(
      hosts.map((host) => [
        host,
        answered.get(navigationPolicyHostKey(host)) ?? { embeddedOnly: false, policyVersion: '' },
      ])
    );
  }

  async function getLocalHosts(): Promise<NativeLocalHostsResponse | null> {
    if (!transport.isReady() || !transport.supports(NATIVE_HOST_CAPABILITIES.localHosts)) {
      if (!transport.isReady() && transport.getState() === 'backoff') {
        void transport.ensureConnected();
      }
      return null;
    }
    try {
      const response = (await transport.call(
        { action: RUNTIME_DEPENDENCY_ACTIONS.getLocalHosts },
        { timeoutMs: NATIVE_TRANSPORT_CHEAP_READ_TIMEOUT_MS }
      )) as { success?: unknown; ips?: unknown; hostnames?: unknown; error?: unknown };
      if (response.success !== true) {
        logger.info('[Monitor] Local hosts query unsuccessful', { error: response.error });
        return null;
      }
      const ips = Array.isArray(response.ips)
        ? response.ips.filter((entry): entry is string => typeof entry === 'string')
        : [];
      const hostnames = Array.isArray(response.hostnames)
        ? response.hostnames.filter((entry): entry is string => typeof entry === 'string')
        : [];
      return { ips, hostnames };
    } catch (error) {
      logger.info('[Monitor] Local hosts query failed', { error: getErrorMessage(error) });
      return null;
    }
  }

  function getTransportState(): string {
    return transport.getState();
  }

  function isPersistentTransportPending(): boolean {
    return transport.isReady() || transport.isConnecting();
  }

  function supportsCheapReads(): boolean {
    return transport.isReady() && isProtocolVersionSupported(transport.getProtocolVersion());
  }

  async function readPolicyVersionOverPort(): Promise<string | null> {
    if (!supportsCheapReads()) {
      if (transport.getState() === 'backoff') {
        void transport.ensureConnected();
      }
      return null;
    }
    try {
      const response = (await transport.call(
        { action: 'get-policy-version' },
        { timeoutMs: NATIVE_TRANSPORT_CHEAP_READ_TIMEOUT_MS }
      )) as { success?: unknown; version?: unknown };
      return response.success === true && typeof response.version === 'string' && response.version
        ? response.version
        : null;
    } catch {
      return null;
    }
  }

  async function sendCheapRead(message: unknown): Promise<unknown> {
    if (!supportsCheapReads() && transport.isConnecting()) {
      // While the capability probe is in flight the decision is unknown: wait
      // for it instead of spawning a one-shot host that duplicates the port
      // (Phase 2D D1).
      await transport.waitUntilReady(resolvePortConnectSettleWaitMs());
    }
    if (!supportsCheapReads()) {
      if (transport.getState() === 'backoff') {
        void transport.ensureConnected();
      }
      return await sendMessage(message);
    }
    try {
      return await transport.call(message as Record<string, unknown>, {
        timeoutMs: NATIVE_TRANSPORT_CHEAP_READ_TIMEOUT_MS,
      });
    } catch (error) {
      logger.info('[Monitor] Persistent native read failed; using one-shot host', {
        error: getErrorMessage(error),
      });
      return await sendMessage(message);
    }
  }

  function onRuntimeDependencyApplied(
    listener: (input: LocalRuntimeDependencyInput) => void
  ): () => void {
    runtimeDependencyAppliedListeners.add(listener);
    return () => {
      runtimeDependencyAppliedListeners.delete(listener);
    };
  }

  function notifyRuntimeDependencyApplied(input: LocalRuntimeDependencyInput): void {
    for (const listener of [...runtimeDependencyAppliedListeners]) {
      try {
        listener(input);
      } catch (error) {
        logger.error('[Monitor] Error notificando dependencia aplicada', {
          error: getErrorMessage(error),
        });
      }
    }
  }

  function isCheckBatchUnsupported(response: unknown): boolean {
    if (!response || typeof response !== 'object') {
      return true;
    }
    const candidate = response as { success?: unknown; error?: unknown };
    if (candidate.success === true) {
      return false;
    }
    const error = typeof candidate.error === 'string' ? candidate.error.toLowerCase() : '';
    return error.includes('unknown action') || error.includes('unsupported');
  }

  async function checkRuntimeDependencyBatch(
    inputs: LocalRuntimeDependencyInput[]
  ): Promise<{ success: boolean; results?: NativeResponse[]; error?: string }> {
    const canUsePort = (): boolean =>
      transport.isReady() && transport.supports(NATIVE_HOST_CAPABILITIES.checkBatch);
    if (!canUsePort() && transport.isConnecting()) {
      await transport.waitUntilReady(resolvePortConnectSettleWaitMs());
    }
    if (!canUsePort() && transport.isConnecting()) {
      // Still probing: report the entries as pending instead of spawning a
      // one-shot host while the port may become ready (Phase 2D D1).
      return {
        success: true,
        results: inputs.map((input) => ({
          success: true,
          anchorHost: input.anchorHost,
          dependencyHost: input.dependencyHost,
          ready: false,
          runtimeDependencyState: 'pending',
        })),
      };
    }
    if (canUsePort()) {
      const response = (await transport.call(
        {
          action: RUNTIME_DEPENDENCY_ACTIONS.checkLocal,
          entries: inputs.map((input) => ({
            anchorHost: input.anchorHost,
            dependencyHost: input.dependencyHost,
          })),
        },
        { timeoutMs: NATIVE_TRANSPORT_CHECK_TIMEOUT_MS }
      )) as { success?: unknown; results?: unknown };
      if (!isCheckBatchUnsupported(response) && Array.isArray(response.results)) {
        return { success: true, results: response.results as NativeResponse[] };
      }
    }

    const results: NativeResponse[] = [];
    for (const input of inputs) {
      try {
        const response = (await sendMessage({
          action: RUNTIME_DEPENDENCY_ACTIONS.checkLocal,
          anchorHost: input.anchorHost,
          dependencyHost: input.dependencyHost,
        })) as NativeResponse;
        results.push(response);
      } catch (error) {
        results.push({
          success: false,
          error: getErrorMessage(error),
          runtimeDependencyState: 'error',
        });
      }
    }
    return { success: results.length > 0, results };
  }

  async function checkRuntimeDependency(
    input: LocalRuntimeDependencyInput
  ): Promise<NativeResponse> {
    const batch = await checkRuntimeDependencyBatch([input]);
    const results = batch.results ?? [];
    const normalized = input.dependencyHost.toLowerCase();
    const match = results.find((candidate) => {
      const host = (candidate as { dependencyHost?: unknown }).dependencyHost;
      return typeof host === 'string' && host.toLowerCase() === normalized;
    });
    return match ?? results[0] ?? { success: false, runtimeDependencyState: 'error' };
  }

  function resolvePersistentPortWaitMs(): number {
    if (!persistentPortWaitUsed) {
      persistentPortWaitUsed = true;
      return LOCAL_RUNTIME_DEPENDENCY_PORT_WAIT_FIRST_MS;
    }
    return LOCAL_RUNTIME_DEPENDENCY_PORT_WAIT_MS;
  }

  /**
   * Bounded wait for an in-flight capability probe to settle. The probe has its
   * own timeout, so this only needs enough headroom to observe the result.
   */
  function resolvePortConnectSettleWaitMs(): number {
    return NATIVE_TRANSPORT_PROBE_TIMEOUT_MS + 1_000;
  }

  type PersistentFlowDecision = 'ready' | 'connecting' | 'legacy';

  /**
   * Decides how a runtime dependency batch may travel (Phase 2D D1):
   * - `ready`: the persistent port serves the enqueue protocol;
   * - `connecting`: a probe is still in flight, so the batch must wait (the
   *   one-shot path is forbidden while the port may still be live);
   * - `legacy`: no persistent transport is possible (older host or the backoff
   *   window after a real disconnect), so the one-shot path is the documented
   *   fallback.
   */
  async function resolvePersistentFlowDecision(): Promise<PersistentFlowDecision> {
    if (isPersistentTransportReady()) {
      return 'ready';
    }
    if (!transport.isReady() && !transport.isConnecting()) {
      await transport.waitUntilReady(resolvePersistentPortWaitMs());
    }
    if (isPersistentTransportReady()) {
      return 'ready';
    }
    if (transport.isConnecting()) {
      await transport.waitUntilReady(resolvePortConnectSettleWaitMs());
    }
    if (isPersistentTransportReady()) {
      return 'ready';
    }
    return transport.isConnecting() ? 'connecting' : 'legacy';
  }

  async function connect(): Promise<boolean> {
    return await transport.ensureConnected();
  }

  async function sendMessage(message: unknown): Promise<unknown> {
    return new Promise((resolve, reject) => {
      const attempt = async (): Promise<void> => {
        try {
          const response = await browserApi.runtime.sendNativeMessage(
            options.hostName,
            message as object
          );

          resolve(response);
        } catch (error) {
          logger.error('[Monitor] Error en Native Messaging', { error: getErrorMessage(error) });
          reject(error instanceof Error ? error : new Error(String(error)));
        }
      };

      void attempt();
    });
  }

  async function checkDomains(
    domains: string[],
    context?: { error?: string; source?: string }
  ): Promise<VerifyResponse> {
    try {
      const response = await sendMessage({
        action: 'check',
        domains,
        ...(context?.error ? { error: context.error } : {}),
        ...(context?.source ? { source: context.source } : {}),
      });
      const nativeResponse = response as NativeCheckResponse;
      const results: VerifyResult[] = (nativeResponse.results ?? []).map((result) => {
        const mapped: VerifyResult = {
          domain: result.domain,
          inWhitelist: result.in_whitelist,
        };

        if (result.policy_active !== undefined) {
          mapped.policyActive = result.policy_active;
        }
        if (result.policy_decision !== undefined) {
          mapped.policyDecision = result.policy_decision;
        }
        if (result.policy_reason !== undefined) {
          mapped.policyReason = result.policy_reason;
        }
        if (result.policy_version !== undefined) {
          mapped.policyVersion = result.policy_version;
        }
        if (result.portal_recovery_eligible !== undefined) {
          mapped.portalRecoveryEligible = result.portal_recovery_eligible;
        }
        if (result.portal_recovery_signal !== undefined) {
          mapped.portalRecoverySignal = result.portal_recovery_signal;
        }
        if (result.resolves !== undefined) {
          mapped.resolves = result.resolves;
        }
        if (result.resolved_ip !== undefined) {
          mapped.resolvedIp = result.resolved_ip;
        }
        if (result.error !== undefined) {
          mapped.error = result.error;
        }

        return mapped;
      });

      return {
        success: nativeResponse.success,
        results,
        ...(nativeResponse.error !== undefined ? { error: nativeResponse.error } : {}),
      };
    } catch (error) {
      return {
        success: false,
        results: [],
        error: error instanceof Error ? error.message : t('popupUnknownError'),
      };
    }
  }

  async function isAvailable(): Promise<boolean> {
    try {
      const response = (await sendMessage({ action: 'ping' })) as NativeResponse;
      return response.success;
    } catch {
      return false;
    }
  }

  async function requestLocalWhitelistUpdate(domains: string[] = []): Promise<boolean> {
    try {
      const response = (await sendMessage({
        action: 'update-whitelist',
        ...(domains.length > 0 ? { domains } : {}),
      })) as NativeResponse;
      return response.success;
    } catch {
      return false;
    }
  }

  async function recoverCaptivePortalNavigation(
    input: CaptivePortalRecoveryInput
  ): Promise<CaptivePortalRecoveryResponse> {
    return (await sendMessage({
      action: 'recover-captive-portal-navigation',
      operation: input.operation ?? 'open',
      ...(input.triggerHost !== undefined ? { triggerHost: input.triggerHost } : {}),
      ...(input.portalRecoveryHosts && input.portalRecoveryHosts.length > 0
        ? { portalRecoveryHosts: input.portalRecoveryHosts }
        : {}),
      ...(input.portalState !== undefined ? { portalState: input.portalState } : {}),
      ...(input.source !== undefined ? { source: input.source } : {}),
      ...(input.tabId !== undefined ? { tabId: input.tabId } : {}),
    })) as CaptivePortalRecoveryResponse;
  }

  function pruneExpiredRuntimeDependencyEntries<T extends number | { expiresAt: number }>(
    cache: Map<string, T>,
    now: number
  ): void {
    for (const [key, value] of cache) {
      const expiresAt = typeof value === 'number' ? value : value.expiresAt;
      if (expiresAt <= now) {
        cache.delete(key);
      }
    }
  }

  function trimOldestRuntimeDependencyEntries<T>(cache: Map<string, T>): void {
    while (cache.size > runtimeDependencyCacheMaxEntries) {
      const oldestKey = cache.keys().next().value;
      if (oldestKey === undefined) {
        return;
      }
      cache.delete(oldestKey);
    }
  }

  function createReadyRuntimeDependencyResponse(
    input: LocalRuntimeDependencyInput,
    extra: Record<string, unknown> = {}
  ): NativeResponse {
    return {
      success: true,
      action: RUNTIME_DEPENDENCY_ACTIONS.allowLocal,
      anchorHost: input.anchorHost,
      dependencyHost: input.dependencyHost,
      runtimeDependencyState: 'ready',
      ...extra,
    };
  }

  function getFreshCachedRuntimeDependency(
    input: LocalRuntimeDependencyInput
  ): NativeResponse | null {
    const now = Date.now();
    pruneExpiredRuntimeDependencyEntries(runtimeDependencyCache, now);
    const entry = runtimeDependencyCache.get(createRuntimeDependencyCacheKey(input));
    if (entry === undefined || entry.freshUntil <= now) {
      return null;
    }

    return createReadyRuntimeDependencyResponse(input, { cached: true });
  }

  function hasStaleCachedRuntimeDependency(input: LocalRuntimeDependencyInput): boolean {
    const now = Date.now();
    pruneExpiredRuntimeDependencyEntries(runtimeDependencyCache, now);
    const entry = runtimeDependencyCache.get(createRuntimeDependencyCacheKey(input));
    return entry !== undefined && entry.freshUntil <= now;
  }

  async function confirmCachedRuntimeDependency(
    input: LocalRuntimeDependencyInput
  ): Promise<NativeResponse | null> {
    const cacheKey = createRuntimeDependencyCacheKey(input);
    const existingConfirmation = pendingRuntimeDependencyConfirmationByKey.get(cacheKey);
    if (existingConfirmation) {
      return existingConfirmation;
    }

    const confirmation = (async (): Promise<NativeResponse | null> => {
      try {
        const response = (await checkRuntimeDependency(
          input
        )) as LocalRuntimeDependencyCheckResponse;
        if (isReadyRuntimeDependencyCheckResponse(response)) {
          cacheReadyRuntimeDependency(input);
          return createReadyRuntimeDependencyResponse(input, { confirmed: true });
        }
      } catch (error) {
        logger.error('[Monitor] Error confirmando dependencia runtime local', {
          error: getErrorMessage(error),
        });
      }

      // The agent could not confirm readiness (not applied yet, unsupported
      // action on an older host, or messaging failure): drop the entry and
      // re-run the normal allow flow instead of assuming the domain is ready.
      runtimeDependencyCache.delete(cacheKey);
      return null;
    })().finally(() => {
      pendingRuntimeDependencyConfirmationByKey.delete(cacheKey);
    });

    pendingRuntimeDependencyConfirmationByKey.set(cacheKey, confirmation);
    return confirmation;
  }

  function cacheReadyRuntimeDependency(input: LocalRuntimeDependencyInput): void {
    const now = Date.now();
    pruneExpiredRuntimeDependencyEntries(runtimeDependencyCache, now);
    runtimeDependencyCache.set(createRuntimeDependencyCacheKey(input), {
      freshUntil: now + LOCAL_RUNTIME_DEPENDENCY_CACHE_TTL_MS,
      expiresAt: now + LOCAL_RUNTIME_DEPENDENCY_CACHE_STALE_TTL_MS,
    });
    trimOldestRuntimeDependencyEntries(runtimeDependencyCache);
  }

  function getQueuedRuntimeDependencyDedupe(
    input: LocalRuntimeDependencyInput
  ): NativeResponse | null {
    const now = Date.now();
    pruneExpiredRuntimeDependencyEntries(queuedRuntimeDependencyDedupeCache, now);
    const pendingKey = createRuntimeDependencyPendingKey(input);
    const cached = queuedRuntimeDependencyDedupeCache.get(pendingKey);
    if (!cached) {
      return null;
    }

    return { ...cached.response, deduped: true };
  }

  function cacheRuntimeDependencySuccess(
    input: LocalRuntimeDependencyInput,
    response: NativeResponse
  ): void {
    switch (resolveRuntimeDependencyReadiness(response)) {
      case 'ready':
        cacheReadyRuntimeDependency(input);
        return;
      case 'pending': {
        const now = Date.now();
        pruneExpiredRuntimeDependencyEntries(queuedRuntimeDependencyDedupeCache, now);
        queuedRuntimeDependencyDedupeCache.set(createRuntimeDependencyPendingKey(input), {
          expiresAt: now + LOCAL_RUNTIME_DEPENDENCY_QUEUED_DEDUPE_TTL_MS,
          response,
        });
        trimOldestRuntimeDependencyEntries(queuedRuntimeDependencyDedupeCache);
        return;
      }
      default:
        return;
    }
  }

  async function sendSingleLocalRuntimeDependency(
    input: LocalRuntimeDependencyInput
  ): Promise<NativeResponse> {
    const response = (await sendMessage({
      action: RUNTIME_DEPENDENCY_ACTIONS.allowLocal,
      anchorHost: input.anchorHost,
      dependencyHost: input.dependencyHost,
      requestType: input.requestType,
    })) as NativeResponse;
    cacheRuntimeDependencySuccess(input, response);
    return response;
  }

  function isBatchUnsupported(response: LocalRuntimeDependencyBatchResponse): boolean {
    const error = typeof response.error === 'string' ? response.error.toLowerCase() : '';
    return (
      !response.success &&
      (error.includes('unknown action') || error.includes('unsupported')) &&
      !Array.isArray(response.results)
    );
  }

  function findBatchResult(
    response: LocalRuntimeDependencyBatchResponse,
    input: LocalRuntimeDependencyInput,
    index: number
  ): NativeResponse {
    const results = Array.isArray(response.results) ? response.results : [];
    const exactResult = results.find((candidate) => {
      const result = candidate as {
        anchorHost?: unknown;
        dependencyHost?: unknown;
        requestType?: unknown;
      };
      return (
        result.anchorHost === input.anchorHost &&
        result.dependencyHost === input.dependencyHost &&
        result.requestType === input.requestType
      );
    });

    return exactResult ?? results[index] ?? response;
  }

  function scheduleRuntimeDependencyFlush(): void {
    if (runtimeDependencyBatchTimer !== null) {
      return;
    }

    runtimeDependencyBatchTimer = setTimeout(() => {
      runtimeDependencyBatchTimer = null;
      void flushRuntimeDependencyBatch();
    }, LOCAL_RUNTIME_DEPENDENCY_BATCH_DELAY_MS);
  }

  function settleRuntimeDependencyRequest(
    request: PendingLocalRuntimeDependency,
    response: NativeResponse
  ): void {
    if (request.settled) {
      return;
    }
    request.settled = true;
    pendingRuntimeDependencyByKey.delete(request.key);
    request.resolve(response);
  }

  function rejectRuntimeDependencyRequest(
    request: PendingLocalRuntimeDependency,
    error: unknown
  ): void {
    if (request.settled) {
      return;
    }
    request.settled = true;
    pendingRuntimeDependencyByKey.delete(request.key);
    request.reject(error);
  }

  function registerBatchWithProber(batch: PendingLocalRuntimeDependency[]): void {
    batch.forEach((request) => {
      // The host accepted (or may still accept) the entry but has not proven it
      // yet. Keep the request promise open so the prober can release it on
      // `ready` (or the caller's budget can cancel it), and let the auto-reload
      // module observe the eventual application.
      runtimeDependencyProber.register(request.input, (finalResponse) => {
        if (isReadyRuntimeDependencyResponse(finalResponse)) {
          cacheReadyRuntimeDependency(request.input);
        }
        settleRuntimeDependencyRequest(request, finalResponse);
        if (isReadyRuntimeDependencyResponse(finalResponse)) {
          notifyRuntimeDependencyApplied(request.input);
        }
      });
    });
  }

  async function flushRuntimeDependencyBatch(): Promise<void> {
    const batch = pendingRuntimeDependencies.splice(0, LOCAL_RUNTIME_DEPENDENCY_BATCH_MAX_ENTRIES);
    if (pendingRuntimeDependencies.length > 0) {
      scheduleRuntimeDependencyFlush();
    }
    if (batch.length === 0) {
      return;
    }

    const decision = await resolvePersistentFlowDecision();
    if (decision === 'connecting') {
      // The capability probe is still in flight: keep the entries pending on
      // the prober instead of spawning one-shot hosts (Phase 2D D1). The
      // checks will use the port as soon as the probe settles.
      registerBatchWithProber(batch);
      return;
    }

    if (decision === 'ready') {
      try {
        const persistentBatchResponse = (await transport.call(
          {
            action: RUNTIME_DEPENDENCY_ACTIONS.allowLocalBatch,
            mode: 'enqueue',
            entries: batch.map((request) => request.input),
          },
          { timeoutMs: NATIVE_TRANSPORT_ENQUEUE_TIMEOUT_MS }
        )) as LocalRuntimeDependencyBatchResponse;

        if (!isBatchUnsupported(persistentBatchResponse)) {
          batch.forEach((request, index) => {
            const response = findBatchResult(persistentBatchResponse, request.input, index);
            if (resolveRuntimeDependencyReadiness(response) !== 'pending') {
              cacheRuntimeDependencySuccess(request.input, response);
              settleRuntimeDependencyRequest(request, response);
              return;
            }

            cacheRuntimeDependencySuccess(request.input, response);
            registerBatchWithProber([request]);
          });
          return;
        }
      } catch (error) {
        if (transport.isReady() || transport.isConnecting()) {
          // A slow enqueue is not proof of death (Phase 2D D1): keep the port
          // and its entries, and let the prober confirm readiness when the host
          // catches up. The request budget still bounds the caller's wait.
          logger.info(
            '[Monitor] Persistent dependency enqueue was slow; keeping the port and pending entries',
            { error: getErrorMessage(error) }
          );
          registerBatchWithProber(batch);
          return;
        }
        logger.info('[Monitor] Persistent dependency enqueue failed; using the one-shot path', {
          error: getErrorMessage(error),
        });
      }
    }

    try {
      const batchResponse = (await sendMessage({
        action: RUNTIME_DEPENDENCY_ACTIONS.allowLocalBatch,
        entries: batch.map((request) => request.input),
      })) as LocalRuntimeDependencyBatchResponse;

      if (isBatchUnsupported(batchResponse)) {
        await Promise.all(
          batch.map(async (request) => {
            try {
              settleRuntimeDependencyRequest(
                request,
                await sendSingleLocalRuntimeDependency(request.input)
              );
            } catch (error) {
              rejectRuntimeDependencyRequest(request, error);
            }
          })
        );
        return;
      }

      batch.forEach((request, index) => {
        const response = findBatchResult(batchResponse, request.input, index);
        cacheRuntimeDependencySuccess(request.input, response);
        settleRuntimeDependencyRequest(request, response);
      });
    } catch (error) {
      batch.forEach((request) => {
        rejectRuntimeDependencyRequest(request, error);
      });
    }
  }

  async function allowLocalRuntimeDependency(
    input: LocalRuntimeDependencyInput
  ): Promise<NativeResponse> {
    const cachedResponse = getFreshCachedRuntimeDependency(input);
    if (cachedResponse) {
      return cachedResponse;
    }

    if (hasStaleCachedRuntimeDependency(input)) {
      const confirmedResponse = await confirmCachedRuntimeDependency(input);
      if (confirmedResponse) {
        return confirmedResponse;
      }
    }

    const pendingKey = createRuntimeDependencyPendingKey(input);
    // An in-flight operation owns the settled state of the entry: a queued
    // dependency registered with the prober must share the same promise so it
    // is released by `ready` instead of its soft budget.
    const existingRequest = pendingRuntimeDependencyByKey.get(pendingKey);
    if (existingRequest) {
      return existingRequest;
    }

    const queuedDedupeResponse = getQueuedRuntimeDependencyDedupe(input);
    if (queuedDedupeResponse) {
      return queuedDedupeResponse;
    }

    const pendingRequest = new Promise<NativeResponse>((resolve, reject) => {
      pendingRuntimeDependencies.push({
        input,
        key: pendingKey,
        resolve,
        reject,
      });
    });
    pendingRuntimeDependencyByKey.set(pendingKey, pendingRequest);

    if (pendingRuntimeDependencies.length >= LOCAL_RUNTIME_DEPENDENCY_BATCH_MAX_ENTRIES) {
      if (runtimeDependencyBatchTimer !== null) {
        clearTimeout(runtimeDependencyBatchTimer);
        runtimeDependencyBatchTimer = null;
      }
      void flushRuntimeDependencyBatch();
    } else {
      scheduleRuntimeDependencyFlush();
    }

    return pendingRequest;
  }

  function warmUp(): Promise<void> {
    // Fire-and-forget pre-warm: opening the port (and probing capabilities) here
    // keeps the first blocked dependency from paying the native host cold start.
    try {
      void transport.ensureConnected();
    } catch {
      // best-effort pre-warm; errors are intentionally swallowed
    }
    return Promise.resolve();
  }

  return {
    allowLocalRuntimeDependency,
    checkDomains,
    connect,
    isAvailable,
    isAutoReloadCapable,
    isBrowserActivityCapable,
    isExtensionDiagnosticsCapable,
    isPersistentTransportPending,
    isPersistentTransportReady,
    isSignedPolicyCapable,
    getLastPortError,
    getSignedPolicy,
    getTransportState,
    getNavigationPolicy,
    getLocalHosts,
    onRuntimeDependencyApplied,
    onTransportReady: (listener: () => void): (() => void) => transport.onReady(listener),
    recordBrowserActivity,
    recoverCaptivePortalNavigation,
    reportExtensionDiagnostics,
    requestLocalWhitelistUpdate,
    sendCheapRead,
    readPolicyVersionOverPort,
    sendMessage,
    warmUp,
  };
}
