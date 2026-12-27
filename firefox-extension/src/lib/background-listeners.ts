import type { Browser, Runtime, WebNavigation, WebRequest } from 'webextension-polyfill';
import { getErrorMessage, logger } from './logger.js';
import {
  DEFAULT_LOCAL_RUNTIME_DEPENDENCY_PERSISTENT_SOFT_TIMEOUT_MS,
  LOCAL_RUNTIME_DEPENDENCY_PERSISTENT_SOFT_TIMEOUT_BY_TYPE_MS,
  isPendingRuntimeDependencyResponse,
  resolveRuntimeDependencyReadiness,
} from './runtime-dependency-protocol.js';
import { t } from './i18n.js';
import { shouldClearBlockedMonitorStateOnNavigate } from './blocked-screen-contract.js';
import {
  BLOCKED_SCREEN_PATH,
  ROUTE_BLOCK_REASON,
  extractHostname,
  unwrapViewerUrl,
  isExtensionUrl,
} from './path-blocking.js';
import { BLOCKED_SUBDOMAIN_REASON } from './subdomain-blocking.js';
import { ALLOWED_PATH_BLOCK_REASON } from './allowed-path.js';
import {
  createBlockedScreenNavigationController,
  type BlockedScreenContext,
  type ConfirmBlockedScreenContext,
  type NativeBlockedScreenConfirmation,
} from './blocked-screen-navigation-controller.js';
import { evaluateGoogleGameBlocking, isGoogleGamePolicyOutcome } from './google-game-blocking.js';
import { evaluatePublicIpLiteral } from './background-ip-literal-rules.js';
import {
  classifyLocalDocument,
  getLocalContentDisplayName,
  LOCAL_CONTENT_NOT_ALLOWED_REASON,
  type LocalContentPolicyVerdict,
} from './background-local-content-policy.js';
import {
  evaluateLocalNetworkSubresourcePolicy,
  evaluateLoopbackPolicy,
  isLoopbackOrSelfHostname,
  type LoopbackPolicyVerdict,
  type SelfHostSnapshot,
} from './background-loopback-policy.js';
import type { OpenPathDependencyObservationEventInput } from './dependency-observation-diagnostics.js';
import type { NavigationState } from './navigation-state.js';
import type { MainFrameHistory } from './main-frame-history.js';
import type { EmbeddedOnlyNavigationGuard } from './embedded-only-navigation-guard.js';

const MAX_CAPTIVE_PORTAL_RECOVERY_HOSTS = 16;
/** Window in which an onErrorOccurred event is attributed to our own cancellation. */
const CANCELLED_PENDING_REQUEST_TTL_MS = 15_000;

export interface RuntimeDependencyCancellationContext {
  anchorHost: string;
  dependencyHost: string;
  frameId: number;
  requestType: string;
  tabId: number;
  documentUrl?: string;
  originUrl?: string;
  requestId?: string;
}

export interface MainFrameNavigationContext {
  tabId: number;
  url: string;
  method?: string;
  /** webNavigation.onCommitted transition type (e.g. 'form_submit'). */
  transitionType?: string;
}

interface BackgroundListenersOptions {
  addBlockedDomain: (
    tabId: number,
    hostname: string,
    error: string,
    origin?: string | null
  ) => void;
  allowLocalRuntimeDependency?: (input: {
    anchorHost: string;
    dependencyHost: string;
    requestType: string;
  }) => Promise<unknown>;
  browser: Browser;
  clearTabRuntimeState: (tabId: number) => void;
  disposeTab: (tabId: number) => void;
  evaluateBlockedPath: (
    details: WebRequest.OnBeforeRequestDetailsType
  ) => { cancel?: boolean; redirectUrl?: string; reason?: string } | null;
  evaluateBlockedSubdomain: (
    details: WebRequest.OnBeforeRequestDetailsType
  ) => { cancel?: boolean; redirectUrl?: string; reason?: string } | null;
  evaluateAllowedPath: (
    details: WebRequest.OnBeforeRequestDetailsType
  ) => { cancel?: boolean; redirectUrl?: string; reason?: string } | null;
  evaluateNativeTamper?: (
    details: WebRequest.OnBeforeRequestDetailsType
  ) => { cancel?: boolean; redirectUrl?: string; reason?: string } | null;
  confirmBlockedScreenNavigation?: (
    context: ConfirmBlockedScreenContext
  ) => Promise<boolean | NativeBlockedScreenConfirmation>;
  recoverCaptivePortalNavigation?: (
    context: ConfirmBlockedScreenContext & { portalRecoveryHosts?: string[] },
    options?: { isCurrentNavigation?: () => boolean }
  ) => Promise<boolean>;
  handleRuntimeMessage: (message: unknown, sender: Runtime.MessageSender) => Promise<unknown>;
  localRuntimeDependencyTimeoutMs?: number;
  navigationState?: NavigationState;
  /** Follows each tab's main-frame load: https upgrades and error pages. */
  mainFrameHistory?: MainFrameHistory;
  /** Blocks top-level pages of hosts only learned as dependencies. */
  embeddedOnlyNavigationGuard?: EmbeddedOnlyNavigationGuard;
  noteMainFrameNavigation?: (context: MainFrameNavigationContext) => void;
  noteMainFrameRequest?: (context: MainFrameNavigationContext) => void;
  noteNavigationCommitted?: (context: MainFrameNavigationContext) => void;
  /** Same-document history update (replaceState/pushState), for URL tolerance. */
  noteHistoryStateUpdated?: (context: MainFrameNavigationContext) => void;
  /** Throttled local browser-activity heartbeat callback. */
  noteBrowserActivity?: () => void;
  /** Current cached local-content verdict, if any. */
  getLocalContentPolicyVerdict?: () => LocalContentPolicyVerdict | null;
  /** Waits up to the cold-start budget for a local-content verdict. */
  waitForLocalContentPolicyVerdict?: () => Promise<LocalContentPolicyVerdict | null>;
  /** Phase 2E E1: current persistent transport state for hold diagnostics. */
  getLoopbackPolicyVerdict?: () => LoopbackPolicyVerdict | null;
  getSelfHosts?: () => SelfHostSnapshot | null;
  getTransportState?: () => string;
  /** Phase 2E E1: records a held dependency request and its outcome. */
  recordExtensionDiagnostic?: (event: {
    kind: 'hold' | 'hold-outcome';
    tabId?: number;
    frameId?: number;
    type?: string;
    anchorHost?: string;
    dependencyHost?: string;
    transport?: string;
    outcome?: string;
    ms?: number;
  }) => void;
  onRuntimeDependencyCancelled?: (context: RuntimeDependencyCancellationContext) => void;
  /** Phase 2E: a held request was released by its budget (repairable). */
  onRuntimeDependencyReleased?: (context: RuntimeDependencyCancellationContext) => void;
  /** Pre-warms the persistent native port when a main-frame navigation starts. */
  prewarmNativeTransport?: () => void;
  /**
   * True while the persistent transport is ready or still connecting, so the
   * wider persistent budgets apply even before the capability decision lands.
   */
  usesPersistentBudgets?: () => boolean;
  recordDependencyObservationEvent?: (event: OpenPathDependencyObservationEventInput) => void;
  redirectToBlockedScreen: (context: BlockedScreenContext) => Promise<void>;
  saveBlockedPageContext?: (tabId: number, domain: string, originalUrl: string | undefined) => void;
  shouldCancelPendingRuntimeDependency?: () => boolean;
}

const DEFAULT_LOCAL_RUNTIME_DEPENDENCY_SOFT_TIMEOUT_MS = 5000;
// Budgets cover queue write + agent apply + local DNS reload. They are the
// extension-side release valve: a proven-ready result releases earlier, and
// a cancelled-pending entry is repaired by the single auto-reload. Windows
// measurements (2026-09-27) showed Acrylic fast-apply latencies of ~4.2 s for
// a first batch, so render-blocking types get a wider budget; with the
// persistent transport the budgets are retuned to cover the cold port connect
// (see `runtime-dependency-protocol.ts`).
const LOCAL_RUNTIME_DEPENDENCY_SOFT_TIMEOUT_BY_TYPE_MS = new Map<string, number>([
  ['fetch', 5000],
  ['xmlhttprequest', 5000],
  ['image', 5000],
  ['imageset', 5000],
  ['script', 6000],
  ['stylesheet', 6000],
  ['font', 6000],
]);

function extractRequestHostname(url: string | undefined): string | null {
  if (!url) {
    return null;
  }

  try {
    const parsed = new URL(unwrapViewerUrl(url));
    if (parsed.protocol !== 'http:' && parsed.protocol !== 'https:') {
      return null;
    }
    return parsed.hostname.toLowerCase();
  } catch {
    return null;
  }
}

function sanitizeBlockedOriginUrl(originUrl: string | undefined): string | undefined {
  if (!originUrl) {
    return undefined;
  }
  try {
    const parsed = new URL(originUrl);
    if (parsed.protocol !== 'http:' && parsed.protocol !== 'https:') {
      return undefined;
    }
  } catch {
    return undefined;
  }
  return originUrl;
}

function isDependencyRequestType(type: unknown): type is string {
  return typeof type === 'string' && type.length > 0 && type !== 'main_frame';
}

/**
 * Requests sent by the extension's own pages (blocked screen, popup) are not
 * resources of the site shown before them, so they never enter the
 * runtime-dependency hold.
 */
function isExtensionInitiatedRequest(
  details: Pick<WebRequest.OnBeforeRequestDetailsType, 'documentUrl' | 'originUrl'>
): boolean {
  return (
    (details.documentUrl !== undefined && isExtensionUrl(details.documentUrl)) ||
    (details.originUrl !== undefined && isExtensionUrl(details.originUrl))
  );
}

function normalizeCaptivePortalRecoveryHost(hostname: string | null): string | null {
  const normalized = (hostname ?? '').trim().replace(/\.$/, '').toLowerCase();
  if (!normalized || normalized.length > 253 || normalized.startsWith('*.')) {
    return null;
  }
  if (!normalized.includes('.') || normalized.endsWith('.local')) {
    return null;
  }
  if (/^\d{1,3}(?:\.\d{1,3}){3}$/.test(normalized) || /^\[[0-9a-f:]+\]$/i.test(normalized)) {
    return null;
  }
  if (
    !/^[a-z0-9](?:[a-z0-9-]{0,61}[a-z0-9])?(?:\.[a-z0-9](?:[a-z0-9-]{0,61}[a-z0-9])?)+$/.test(
      normalized
    )
  ) {
    return null;
  }
  return normalized;
}

function rememberCaptivePortalRecoveryHost(
  hostsByTab: Map<number, Set<string>>,
  tabId: number,
  hostname: string | null
): void {
  if (tabId < 0) {
    return;
  }
  const normalized = normalizeCaptivePortalRecoveryHost(hostname);
  if (!normalized) {
    return;
  }
  const hosts = hostsByTab.get(tabId) ?? new Set<string>();
  if (hosts.size < MAX_CAPTIVE_PORTAL_RECOVERY_HOSTS || hosts.has(normalized)) {
    hosts.add(normalized);
    hostsByTab.set(tabId, hosts);
  }
}

function startCaptivePortalRecoveryNavigation(
  hostsByTab: Map<number, Set<string>>,
  tabId: number,
  hostname: string | null
): void {
  if (tabId < 0) {
    return;
  }
  hostsByTab.delete(tabId);
  rememberCaptivePortalRecoveryHost(hostsByTab, tabId, hostname);
}

function getCaptivePortalRecoveryHosts(
  hostsByTab: Map<number, Set<string>>,
  tabId: number,
  triggerHost: string
): string[] {
  const hosts = new Set<string>(hostsByTab.get(tabId) ?? []);
  const normalizedTrigger = normalizeCaptivePortalRecoveryHost(triggerHost);
  if (normalizedTrigger) {
    hosts.add(normalizedTrigger);
  }
  return Array.from(hosts).slice(0, MAX_CAPTIVE_PORTAL_RECOVERY_HOSTS);
}

function resolveAnchorHost(
  details: Pick<WebRequest.OnBeforeRequestDetailsType, 'documentUrl' | 'originUrl' | 'tabId'>,
  tabAnchorHosts: Map<number, string>
): string | null {
  return (
    (details.tabId >= 0 ? (tabAnchorHosts.get(details.tabId) ?? null) : null) ??
    extractRequestHostname(details.documentUrl) ??
    extractRequestHostname(details.originUrl)
  );
}

export function resolveLocalRuntimeDependencySoftTimeoutMs(
  requestType: string,
  overrideTimeoutMs: number | undefined,
  persistentTransportActive: boolean
): number {
  if (overrideTimeoutMs !== undefined) {
    return overrideTimeoutMs;
  }
  const normalizedType = requestType.toLowerCase();
  if (persistentTransportActive) {
    return (
      LOCAL_RUNTIME_DEPENDENCY_PERSISTENT_SOFT_TIMEOUT_BY_TYPE_MS.get(normalizedType) ??
      DEFAULT_LOCAL_RUNTIME_DEPENDENCY_PERSISTENT_SOFT_TIMEOUT_MS
    );
  }
  return (
    LOCAL_RUNTIME_DEPENDENCY_SOFT_TIMEOUT_BY_TYPE_MS.get(normalizedType) ??
    DEFAULT_LOCAL_RUNTIME_DEPENDENCY_SOFT_TIMEOUT_MS
  );
}

interface RuntimeDependencyWaitOptions {
  onCancelled: (context: RuntimeDependencyCancellationContext) => void;
  /** Phase 2E: called when the request is released by its soft budget instead. */
  onReleased?: (context: RuntimeDependencyCancellationContext) => void;
  overrideTimeoutMs?: number;
  /** Live check for the persistent transport + auto-reload capability at expiry. */
  shouldCancel: () => boolean;
  /** Budget family at arm time (persistent while ready OR still connecting). */
  usesPersistentBudgets: () => boolean;
  /** Phase 2E E1: outcome of a held request with its elapsed time. */
  onOutcome?: (outcome: string, elapsedMs: number) => void;
}

/**
 * Waits for the native allow flow to prove readiness within the request's
 * budget. With the persistent transport active, a budget expiry while the
 * entry is still pending cancels the request (no DNS query, no negative
 * answer) so the single auto-reload can repair the page once the dependency
 * becomes ready. Without it the historical release behavior is preserved.
 */
function waitForLocalRuntimeDependencyDecision(
  promise: Promise<unknown>,
  requestType: string,
  context: RuntimeDependencyCancellationContext,
  options: RuntimeDependencyWaitOptions
): Promise<Record<string, never> | { cancel: true }> {
  void promise.catch((error: unknown) => {
    logger.error('[Monitor] Error applying local runtime dependency', {
      error: getErrorMessage(error),
      requestType,
    });
  });

  const timeoutMs = resolveLocalRuntimeDependencySoftTimeoutMs(
    requestType,
    options.overrideTimeoutMs,
    options.usesPersistentBudgets()
  );
  const holdStartedAt = Date.now();

  return new Promise((resolve) => {
    let settled = false;
    let timer: ReturnType<typeof setTimeout> | null = null;
    const settle = (value: Record<string, never> | { cancel: true }): void => {
      if (settled) {
        return;
      }
      settled = true;
      if (timer !== null) {
        clearTimeout(timer);
      }
      resolve(value);
    };
    const notifyOutcome = (outcome: string): void => {
      try {
        options.onOutcome?.(outcome, Math.max(0, Date.now() - holdStartedAt));
      } catch {
        // diagnostics must never break the request flow
      }
    };

    timer = setTimeout(() => {
      if (settled) {
        return;
      }
      if (options.shouldCancel()) {
        logger.debug('[Monitor] Local runtime dependency cancelled at budget', {
          requestType,
          timeoutMs,
          dependencyHost: context.dependencyHost,
        });
        try {
          options.onCancelled(context);
        } catch (error) {
          logger.warn('[Monitor] Error recordando dependencia cancelada', {
            error: getErrorMessage(error),
          });
        }
        notifyOutcome('cancelled-budget');
        settle({ cancel: true });
        return;
      }

      // Local diagnostic only: the request was released before the native host
      // proved readiness, which is the signal used to retune the budgets.
      logger.debug('[Monitor] Local runtime dependency soft timeout reached', {
        requestType,
        timeoutMs,
      });
      notifyOutcome('released-soft-timeout');
      try {
        options.onReleased?.(context);
      } catch (error) {
        logger.warn('[Monitor] Error recordando dependencia liberada', {
          error: getErrorMessage(error),
        });
      }
      settle({});
    }, timeoutMs);

    // Only a proven-ready result releases the request early; pending/queued
    // results keep waiting until the budget, and terminal failures
    // (denied/error) fall through immediately so the request fails fast.
    promise.then(
      (response) => {
        if (isPendingRuntimeDependencyResponse(response)) {
          return;
        }
        notifyOutcome(
          resolveRuntimeDependencyReadiness(response) === 'ready' ? 'ready' : 'terminal'
        );
        settle({});
      },
      () => {
        notifyOutcome('error');
        settle({});
      }
    );
  });
}

function createRuntimeMessageResponder(
  options: Pick<BackgroundListenersOptions, 'allowLocalRuntimeDependency' | 'handleRuntimeMessage'>
): (
  message: unknown,
  sender: Runtime.MessageSender,
  sendResponse: (response: unknown) => void
) => unknown {
  return (message, sender, sendResponse) => {
    const captiveRuntimeDependency = parseCaptivePortalRuntimeDependencyMessage(message);
    const responsePromise =
      captiveRuntimeDependency && options.allowLocalRuntimeDependency
        ? Promise.resolve(options.allowLocalRuntimeDependency(captiveRuntimeDependency)).catch(
            (error: unknown) => ({ success: false, error: getErrorMessage(error) })
          )
        : Promise.resolve(options.handleRuntimeMessage(message, sender)).catch(
            (error: unknown) => ({
              success: false,
              error: getErrorMessage(error),
            })
          );

    void responsePromise.then((response) => {
      sendResponse(response);
    });

    return responsePromise;
  };
}

function parseCaptivePortalRuntimeDependencyMessage(message: unknown): {
  anchorHost: string;
  dependencyHost: string;
  requestType: string;
} | null {
  if (!message || typeof message !== 'object') {
    return null;
  }

  const candidate = message as {
    action?: unknown;
    anchorHost?: unknown;
    dependencyHost?: unknown;
    requestType?: unknown;
  };
  if (candidate.action !== 'openpathCaptivePortalRuntimeDependency') {
    return null;
  }
  if (
    typeof candidate.anchorHost !== 'string' ||
    typeof candidate.dependencyHost !== 'string' ||
    typeof candidate.requestType !== 'string'
  ) {
    return null;
  }

  const anchorHost = candidate.anchorHost.trim().toLowerCase();
  const dependencyHost = candidate.dependencyHost.trim().toLowerCase();
  const requestType = candidate.requestType.trim().toLowerCase();
  if (!anchorHost || !dependencyHost || !isDependencyRequestType(requestType)) {
    return null;
  }

  return {
    anchorHost,
    dependencyHost,
    requestType,
  };
}

export function registerBackgroundListeners(options: BackgroundListenersOptions): void {
  const tabAnchorHosts = new Map<number, string>();
  const captivePortalRecoveryHostsByTab = new Map<number, Set<string>>();
  const cancelledPendingRequests = new Map<string, number>();

  function rememberCancelledPendingRequest(context: RuntimeDependencyCancellationContext): void {
    if (!context.requestId) {
      return;
    }
    const now = Date.now();
    for (const [requestId, cancelledAt] of cancelledPendingRequests) {
      if (now - cancelledAt > CANCELLED_PENDING_REQUEST_TTL_MS) {
        cancelledPendingRequests.delete(requestId);
      }
    }
    cancelledPendingRequests.set(context.requestId, now);
  }

  function wasCancelledPendingRequest(requestId: string | undefined): boolean {
    if (!requestId) {
      return false;
    }
    const cancelledAt = cancelledPendingRequests.get(requestId);
    if (cancelledAt === undefined) {
      return false;
    }
    if (Date.now() - cancelledAt > CANCELLED_PENDING_REQUEST_TTL_MS) {
      cancelledPendingRequests.delete(requestId);
      return false;
    }
    return true;
  }

  const embeddedOnlyGuard = options.embeddedOnlyNavigationGuard;
  const configuredCaptivePortalRecovery = options.recoverCaptivePortalNavigation;
  const recoverCaptivePortalNavigation = configuredCaptivePortalRecovery
    ? (
        context: ConfirmBlockedScreenContext,
        recoveryOptions?: { isCurrentNavigation?: () => boolean }
      ): Promise<boolean> => {
        const portalRecoveryHosts = getCaptivePortalRecoveryHosts(
          captivePortalRecoveryHostsByTab,
          context.tabId,
          context.hostname
        );
        return configuredCaptivePortalRecovery(
          portalRecoveryHosts.length > 1 ? { ...context, portalRecoveryHosts } : context,
          recoveryOptions
        );
      }
    : undefined;
  const blockedScreenNavigation = createBlockedScreenNavigationController({
    addBlockedDomain: options.addBlockedDomain,
    ...(options.confirmBlockedScreenNavigation
      ? { confirmBlockedScreenNavigation: options.confirmBlockedScreenNavigation }
      : {}),
    ...(recoverCaptivePortalNavigation ? { recoverCaptivePortalNavigation } : {}),
    getBlockedScreenUrl: () => options.browser.runtime.getURL(BLOCKED_SCREEN_PATH),
    getCurrentTabUrl: async (tabId) => {
      const tab = await options.browser.tabs.get(tabId);
      return tab.url;
    },
    ...(options.navigationState ? { navigationState: options.navigationState } : {}),
    redirectToBlockedScreen: async (context) => {
      const forgetNote = embeddedOnlyGuard?.noteBlockedScreenRedirect(context.tabId);
      try {
        await options.redirectToBlockedScreen(context);
      } catch (error) {
        forgetNote?.();
        throw error;
      }
    },
    ...(options.saveBlockedPageContext
      ? { saveBlockedPageContext: options.saveBlockedPageContext }
      : {}),
  });
  function handleLocalContentNavigation(details: {
    frameId: number;
    tabId: number;
    url: string;
  }): void {
    if (classifyLocalDocument(details.url) !== 'governed') {
      return;
    }
    let protocol: string;
    try {
      protocol = new URL(details.url).protocol;
    } catch {
      return;
    }
    if (protocol === 'data:' && details.frameId !== 0) {
      return;
    }

    const decide = async (): Promise<void> => {
      let verdict = options.getLocalContentPolicyVerdict?.() ?? null;
      if (!verdict && options.waitForLocalContentPolicyVerdict) {
        try {
          verdict = await options.waitForLocalContentPolicyVerdict();
        } catch {
          verdict = null;
        }
      }
      if (verdict?.decision !== 'blocked') {
        return;
      }

      const hostname = getLocalContentDisplayName(details.url);
      if (details.tabId >= 0) {
        options.addBlockedDomain(details.tabId, hostname, LOCAL_CONTENT_NOT_ALLOWED_REASON, null);
      }
      await options.redirectToBlockedScreen({
        tabId: details.tabId,
        hostname,
        error: LOCAL_CONTENT_NOT_ALLOWED_REASON,
        origin: null,
      });
    };

    void decide().catch((error: unknown) => {
      logger.warn('[Monitor] Falló la gestión de contenido local bloqueado', {
        error: getErrorMessage(error),
      });
    });
  }

  options.browser.webRequest.onBeforeRequest.addListener(
    (details: WebRequest.OnBeforeRequestDetailsType) => {
      const dependencyHost = extractRequestHostname(details.url);
      const anchorHost = resolveAnchorHost(details, tabAnchorHosts);
      if (details.type === 'main_frame' && details.tabId >= 0) {
        options.mainFrameHistory?.noteRequest(details);
        options.noteMainFrameRequest?.({
          tabId: details.tabId,
          url: details.url,
          method: details.method,
        });
        embeddedOnlyGuard?.handleBeforeRequest({
          tabId: details.tabId,
          requestId: details.requestId,
          url: details.url,
        });
      }
      options.recordDependencyObservationEvent?.({
        source: 'webRequest.onBeforeRequest',
        tabId: details.tabId,
        frameId: details.frameId,
        requestId: details.requestId,
        type: details.type,
        ...(anchorHost ? { anchorHost } : {}),
        ...(dependencyHost ? { dependencyHost } : {}),
      });
      const extensionOrigin = options.browser.runtime.getURL('/');
      const loopbackVerdict = options.getLoopbackPolicyVerdict?.() ?? null;
      const selfHosts = options.getSelfHosts?.() ?? null;
      const result =
        options.evaluateNativeTamper?.(details) ??
        options.evaluateBlockedPath(details) ??
        evaluateLoopbackPolicy(details, {
          extensionOrigin,
          verdict: loopbackVerdict,
          selfHosts,
        }) ??
        evaluateLocalNetworkSubresourcePolicy(details, {
          extensionOrigin,
          verdict: loopbackVerdict,
        }) ??
        evaluatePublicIpLiteral(details, { extensionOrigin }) ??
        options.evaluateBlockedSubdomain(details) ??
        options.evaluateAllowedPath(details) ??
        evaluateGoogleGameBlocking(details, { extensionOrigin });
      if (!result) {
        if (details.type === 'main_frame' && details.tabId >= 0 && dependencyHost) {
          tabAnchorHosts.set(details.tabId, dependencyHost);
          startCaptivePortalRecoveryNavigation(
            captivePortalRecoveryHostsByTab,
            details.tabId,
            dependencyHost
          );
          return;
        }

        if (anchorHost && dependencyHost && anchorHost !== dependencyHost) {
          rememberCaptivePortalRecoveryHost(
            captivePortalRecoveryHostsByTab,
            details.tabId,
            anchorHost
          );
          rememberCaptivePortalRecoveryHost(
            captivePortalRecoveryHostsByTab,
            details.tabId,
            dependencyHost
          );
        }

        if (
          !options.allowLocalRuntimeDependency ||
          !isDependencyRequestType(details.type) ||
          details.tabId < 0 ||
          isExtensionInitiatedRequest(details) ||
          !anchorHost ||
          !dependencyHost ||
          anchorHost === dependencyHost
        ) {
          return;
        }

        options.recordExtensionDiagnostic?.({
          kind: 'hold',
          tabId: details.tabId,
          frameId: details.frameId,
          type: details.type,
          anchorHost,
          dependencyHost,
          ...(options.getTransportState ? { transport: options.getTransportState() } : {}),
        });

        return waitForLocalRuntimeDependencyDecision(
          options.allowLocalRuntimeDependency({
            anchorHost,
            dependencyHost,
            requestType: details.type,
          }),
          details.type,
          {
            anchorHost,
            dependencyHost,
            frameId: details.frameId,
            requestType: details.type,
            tabId: details.tabId,
            ...(details.documentUrl ? { documentUrl: details.documentUrl } : {}),
            ...(details.originUrl ? { originUrl: details.originUrl } : {}),
            ...(details.requestId ? { requestId: details.requestId } : {}),
          },
          {
            shouldCancel: options.shouldCancelPendingRuntimeDependency ?? ((): boolean => false),
            usesPersistentBudgets: options.usesPersistentBudgets ?? ((): boolean => false),
            ...(options.localRuntimeDependencyTimeoutMs !== undefined
              ? { overrideTimeoutMs: options.localRuntimeDependencyTimeoutMs }
              : {}),
            onOutcome: (outcome, elapsedMs) => {
              options.recordExtensionDiagnostic?.({
                kind: 'hold-outcome',
                tabId: details.tabId,
                frameId: details.frameId,
                type: details.type,
                anchorHost,
                dependencyHost,
                outcome,
                ms: elapsedMs,
              });
            },
            onReleased: (context) => {
              options.onRuntimeDependencyReleased?.(context);
            },
            onCancelled: (context) => {
              rememberCancelledPendingRequest(context);
              options.recordDependencyObservationEvent?.({
                source: 'webRequest.onBeforeRequest',
                tabId: context.tabId,
                frameId: context.frameId,
                ...(context.requestId ? { requestId: context.requestId } : {}),
                type: context.requestType,
                kind: 'cancelled-pending',
                anchorHost: context.anchorHost,
                dependencyHost: context.dependencyHost,
              });
              options.onRuntimeDependencyCancelled?.(context);
            },
          }
        ).then((decision) => ('cancel' in decision ? { cancel: true } : {}));
      }

      if (details.type === 'main_frame' && details.tabId >= 0 && dependencyHost) {
        tabAnchorHosts.set(details.tabId, dependencyHost);
        startCaptivePortalRecoveryNavigation(
          captivePortalRecoveryHostsByTab,
          details.tabId,
          dependencyHost
        );
      }

      const hostname = extractHostname(details.url) ?? t('blockedUnknownDomain');

      if (details.tabId >= 0) {
        const fallbackReason =
          result.reason?.startsWith(BLOCKED_SUBDOMAIN_REASON) === true
            ? `${BLOCKED_SUBDOMAIN_REASON}:unknown`
            : isGoogleGamePolicyOutcome(result)
              ? 'GOOGLE_GAME_POLICY:unknown'
              : `${ROUTE_BLOCK_REASON}:unknown`;
        const reason = result.reason ?? fallbackReason;
        options.addBlockedDomain(
          details.tabId,
          hostname,
          reason,
          sanitizeBlockedOriginUrl(details.originUrl ?? details.documentUrl)
        );
        options.saveBlockedPageContext?.(details.tabId, hostname, details.url);
      }

      if (result.redirectUrl) {
        return { redirectUrl: result.redirectUrl };
      }

      return { cancel: true };
    },
    { urls: ['<all_urls>', 'ws://*/*', 'wss://*/*'] },
    ['blocking']
  );

  if (embeddedOnlyGuard) {
    const mainFrameFilter: WebRequest.RequestFilter = {
      urls: ['http://*/*', 'https://*/*'],
      types: ['main_frame'],
    };
    options.browser.webRequest.onHeadersReceived.addListener(
      (details: WebRequest.OnHeadersReceivedDetailsType) =>
        embeddedOnlyGuard.handleHeadersReceived(details),
      mainFrameFilter,
      ['blocking', 'responseHeaders']
    );
    options.browser.webRequest.onCompleted.addListener(
      (details: WebRequest.OnCompletedDetailsType) => {
        embeddedOnlyGuard.handleRequestFinished(details);
      },
      mainFrameFilter
    );
  }

  const webRequestOnBeforeRedirect = (
    options.browser.webRequest as unknown as {
      onBeforeRedirect?: {
        addListener: (
          listener: (details: WebRequest.OnBeforeRedirectDetailsType) => void,
          filter: WebRequest.RequestFilter
        ) => void;
      };
    }
  ).onBeforeRedirect;
  webRequestOnBeforeRedirect?.addListener(
    (details: WebRequest.OnBeforeRedirectDetailsType) => {
      options.mainFrameHistory?.noteRedirect(details);
    },
    { urls: ['<all_urls>'], types: ['main_frame'] }
  );

  options.browser.webRequest.onErrorOccurred.addListener(
    (details: WebRequest.OnErrorOccurredDetailsType) => {
      if (details.type === 'main_frame') {
        embeddedOnlyGuard?.handleRequestFinished(details);
      }
      const cancelledPending = wasCancelledPendingRequest(details.requestId);
      const anchorHost = resolveAnchorHost(details, tabAnchorHosts);
      const dependencyHost = extractRequestHostname(details.url);
      if (anchorHost && dependencyHost && anchorHost !== dependencyHost) {
        rememberCaptivePortalRecoveryHost(
          captivePortalRecoveryHostsByTab,
          details.tabId,
          anchorHost
        );
        rememberCaptivePortalRecoveryHost(
          captivePortalRecoveryHostsByTab,
          details.tabId,
          dependencyHost
        );
      } else if (details.frameId === 0 && dependencyHost) {
        rememberCaptivePortalRecoveryHost(
          captivePortalRecoveryHostsByTab,
          details.tabId,
          dependencyHost
        );
      }
      options.recordDependencyObservationEvent?.({
        source: 'webRequest.onErrorOccurred',
        tabId: details.tabId,
        frameId: details.frameId,
        requestId: details.requestId,
        type: details.type,
        ...(anchorHost ? { anchorHost } : {}),
        ...(dependencyHost ? { dependencyHost } : {}),
        ...(cancelledPending ? { kind: 'cancelled-pending' } : {}),
      });
      if (cancelledPending) {
        // Our own budget cancellation is not a blocked domain: it must not
        // feed the badge/blocked screen nor trigger a native policy check.
        return;
      }
      const hostname = extractHostname(details.url);
      if (!hostname) {
        return;
      }

      if (details.tabId >= 0) {
        void blockedScreenNavigation
          .handleBlockedScreenNavigationError(details, {
            recordBlockedDomain: true,
            requestType: details.type,
          })
          .catch((error: unknown) => {
            logger.warn('[Monitor] Falló la gestión del error de navegación', {
              error: getErrorMessage(error),
              tabId: details.tabId,
            });
          });
      }
    },
    { urls: ['<all_urls>'] }
  );

  options.browser.webNavigation.onBeforeNavigate.addListener(
    (details: WebNavigation.OnBeforeNavigateDetailsType) => {
      embeddedOnlyGuard?.handleBeforeNavigate(details);
      handleLocalContentNavigation(details);
      const navigationHost = extractRequestHostname(details.url);
      if (details.frameId === 0 && !navigationHost) {
        // The top frame left http(s) (extension page, file://, about:): the
        // previous site no longer anchors this tab's requests.
        tabAnchorHosts.delete(details.tabId);
      }
      if (details.frameId === 0 && navigationHost) {
        tabAnchorHosts.set(details.tabId, navigationHost);
        startCaptivePortalRecoveryNavigation(
          captivePortalRecoveryHostsByTab,
          details.tabId,
          navigationHost
        );
        options.noteMainFrameNavigation?.({ tabId: details.tabId, url: details.url });
        // Pre-warm the persistent port at navigation start so the first
        // dependency of the page meets a ready host (no-op when connected).
        try {
          options.prewarmNativeTransport?.();
        } catch (error) {
          logger.debug('[Monitor] Native transport prewarm failed', {
            error: getErrorMessage(error),
          });
        }
      }
      options.recordDependencyObservationEvent?.({
        source: 'webNavigation.onBeforeNavigate',
        tabId: details.tabId,
        frameId: details.frameId,
        ...(navigationHost ? { anchorHost: navigationHost } : {}),
      });
      if (
        !navigationHost ||
        !isLoopbackOrSelfHostname(navigationHost, options.getSelfHosts?.() ?? null)
      ) {
        void blockedScreenNavigation
          .handleNativePolicyNavigationPreflight({
            frameId: details.frameId,
            tabId: details.tabId,
            url: details.url,
          })
          .catch((error: unknown) => {
            logger.warn('[Monitor] Falló el preflight de navegación', {
              error: getErrorMessage(error),
              tabId: details.tabId,
            });
          });
      }

      if (
        shouldClearBlockedMonitorStateOnNavigate(
          { frameId: details.frameId, url: details.url },
          options.browser.runtime.getURL(BLOCKED_SCREEN_PATH)
        )
      ) {
        logger.debug(`[Monitor] Limpiando bloqueos para tab ${details.tabId.toString()}`);
        options.clearTabRuntimeState(details.tabId);
      }
    }
  );

  // onCommitted marks the current navigation's document commit; the auto-reload
  // module uses it to keep the navigation identity current without treating it
  // as a newer navigation.
  const webNavigationOnCommitted = (
    options.browser.webNavigation as unknown as {
      onCommitted?: {
        addListener: (listener: (details: WebNavigation.OnCommittedDetailsType) => void) => void;
      };
    }
  ).onCommitted;
  webNavigationOnCommitted?.addListener((details: WebNavigation.OnCommittedDetailsType) => {
    embeddedOnlyGuard?.handleCommitted(details);
    handleLocalContentNavigation(details);
    if (details.frameId !== 0) {
      return;
    }
    options.mainFrameHistory?.noteCommitted(details);
    // A webRequest redirect (e.g. to the blocked screen) reports its final
    // non-http(s) document only here, not through onBeforeNavigate.
    if (!extractRequestHostname(details.url)) {
      tabAnchorHosts.delete(details.tabId);
    }
    options.noteNavigationCommitted?.({
      tabId: details.tabId,
      url: details.url,
      ...(typeof details.transitionType === 'string'
        ? { transitionType: details.transitionType }
        : {}),
    });
  });

  options.browser.webNavigation.onHistoryStateUpdated.addListener(
    (details: WebNavigation.OnHistoryStateUpdatedDetailsType) => {
      if (details.frameId !== 0) {
        return;
      }
      embeddedOnlyGuard?.handleHistoryStateUpdated(details);
      options.noteHistoryStateUpdated?.({ tabId: details.tabId, url: details.url });
      const result = options.evaluateAllowedPath({
        type: 'main_frame',
        url: details.url,
        tabId: details.tabId,
      } as WebRequest.OnBeforeRequestDetailsType);
      if (!result?.redirectUrl) {
        return;
      }
      const hostname = extractHostname(details.url) ?? t('blockedUnknownDomain');
      if (details.tabId >= 0) {
        options.addBlockedDomain(
          details.tabId,
          hostname,
          result.reason ?? `${ALLOWED_PATH_BLOCK_REASON}:unknown`,
          null
        );
      }
      void options.browser.tabs.update(details.tabId, { url: result.redirectUrl });
    }
  );

  options.browser.webNavigation.onErrorOccurred.addListener(
    (details: WebNavigation.OnErrorOccurredDetailsType) => {
      const navigationHost = extractRequestHostname(details.url);
      if (details.frameId === 0 && navigationHost) {
        rememberCaptivePortalRecoveryHost(
          captivePortalRecoveryHostsByTab,
          details.tabId,
          navigationHost
        );
      }
      options.recordDependencyObservationEvent?.({
        source: 'webNavigation.onErrorOccurred',
        tabId: details.tabId,
        frameId: details.frameId,
        ...(navigationHost ? { anchorHost: navigationHost } : {}),
      });
      const maybeError = (details as { error?: unknown }).error;
      if (typeof maybeError !== 'string' || maybeError.length === 0) {
        return;
      }
      if (details.frameId === 0) {
        options.mainFrameHistory?.noteError({
          tabId: details.tabId,
          url: details.url,
          error: maybeError,
        });
      }

      void blockedScreenNavigation
        .handleBlockedScreenNavigationError(
          {
            error: maybeError,
            frameId: details.frameId,
            tabId: details.tabId,
            url: details.url,
          },
          {
            recordBlockedDomain: true,
          }
        )
        .catch((error: unknown) => {
          logger.warn('[Monitor] Falló la gestión del error de navegación', {
            error: getErrorMessage(error),
            tabId: details.tabId,
          });
        });
    }
  );

  options.browser.tabs.onRemoved.addListener((tabId: number) => {
    blockedScreenNavigation.disposeTab(tabId);
    embeddedOnlyGuard?.disposeTab(tabId);
    tabAnchorHosts.delete(tabId);
    captivePortalRecoveryHostsByTab.delete(tabId);
    options.mainFrameHistory?.disposeTab(tabId);
    options.disposeTab(tabId);
    logger.debug(`[Monitor] Tab ${tabId.toString()} cerrada, datos eliminados`);
  });

  const onTabActivated = options.browser.tabs.onActivated as
    | { addListener?: (listener: () => void) => void }
    | undefined;
  if (typeof onTabActivated?.addListener === 'function') {
    onTabActivated.addListener(() => {
      options.noteBrowserActivity?.();
    });
  }

  options.browser.runtime.onMessage.addListener(
    createRuntimeMessageResponder({
      ...(options.allowLocalRuntimeDependency
        ? { allowLocalRuntimeDependency: options.allowLocalRuntimeDependency }
        : {}),
      handleRuntimeMessage: options.handleRuntimeMessage,
    }) as Parameters<typeof options.browser.runtime.onMessage.addListener>[0]
  );
}
