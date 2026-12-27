import type { Browser } from 'webextension-polyfill';
import { registerBackgroundListeners } from './background-listeners.js';
import { createBackgroundMessageHandler } from './background-message-handler.js';
import { createBackgroundPathRulesController } from './background-path-rules.js';
import { createBackgroundSubdomainRulesController } from './background-subdomain-rules.js';
import { createBackgroundAllowedPathRulesController } from './background-allowed-path-rules.js';
import {
  createBackgroundLoopbackPolicyController,
  createBackgroundSelfHostsController,
} from './background-loopback-policy.js';
import {
  createBackgroundLocalContentPolicyController,
  type LocalContentPolicyResponse,
} from './background-local-content-policy.js';
import type { NativeAllowedPathsResponse } from './allowed-path.js';
import { createBackgroundTabReconciliationController } from './background-tab-reconciliation.js';
import { logger, getErrorMessage } from './logger.js';
import {
  DEFAULT_REQUEST_CONFIG,
  getRequestApiEndpoints,
  hasValidRequestConfig,
  loadRequestConfigWithNativeFallback,
} from './config-storage.js';
import { loadNativeRequestConfigWithSender } from './config-storage-native.js';
import { buildBlockedDomainSubmitBody } from './blocked-request.js';
import { createBlockedMonitorState } from './blocked-monitor-state.js';
import {
  createNativeMessagingClient,
  type NativeResponse,
  type VerifyResponse,
} from './native-messaging-client.js';
import { createRuntimeDependencyAutoReloadController } from './runtime-dependency-auto-reload.js';
import { createNavigationState } from './navigation-state.js';
import { createMainFrameHistory } from './main-frame-history.js';
import { createEmbeddedOnlyNavigationGuard } from './embedded-only-navigation-guard.js';
import { createCaptivePortalRecoveryController } from './captive-portal-recovery-controller.js';
import {
  submitBlockedDomainRequest as submitBlockedDomainRequestViaApi,
  type SubmitBlockedDomainInput,
  type SubmitBlockedDomainResult,
} from './request-api.js';
import {
  BLOCKED_SCREEN_PATH,
  buildBlockedScreenRedirectUrl,
  extractHostname,
  type NativeBlockedPathsResponse,
  unwrapViewerUrl,
} from './path-blocking.js';
import type { NativeBlockedSubdomainsResponse } from './subdomain-blocking.js';
import {
  clearOpenPathDependencyObservationDiagnostics,
  configureOpenPathDependencyObservationDiagnostics,
  getOpenPathDependencyObservationDiagnostics,
  recordOpenPathDependencyObservationEvent,
} from './dependency-observation-diagnostics.js';
import { t } from './i18n.js';
import { createBlockedScreenConfirmer } from './blocked-screen-confirmer.js';
import { createNativeTrustController } from './native-trust-controller.js';
import {
  drainExtensionDiagnostics,
  onExtensionDiagnostic,
  pendingExtensionDiagnostics,
  prependExtensionDiagnostics,
  recordExtensionDiagnostic,
} from './extension-diagnostics.js';
import { createExtensionDiagnosticsReporter } from './extension-diagnostics-reporter.js';
import { createBrowserActivityReporter } from './browser-activity-reporter.js';
import {
  BROWSER_ACTIVITY_INTERVAL_MS,
  EXTENSION_DIAGNOSTICS_BATCH_MAX,
  EXTENSION_DIAGNOSTICS_INTERVAL_MS,
} from './runtime-dependency-protocol.js';

interface BlockedScreenContext {
  tabId: number;
  hostname: string;
  error: string;
  origin: string | null;
}

interface ConfirmBlockedScreenContext extends BlockedScreenContext {
  url: string;
}

interface CaptivePortalBrowserApi {
  canonicalURL?: {
    get: (details: object) => Promise<{ value?: unknown }>;
  };
  getState?: () => Promise<string>;
  onConnectivityAvailable?: {
    addListener: (listener: () => void) => void;
  };
  onStateChanged?: {
    addListener: (listener: (details: { state: string }) => void) => void;
  };
}

const NATIVE_HOST_NAME = 'whitelist_native_host';
const SIGNED_POLICY_CATCHUP_DELAY_MS = 3_000;
interface BackgroundRuntimeOptions {
  hostName?: string;
  now?: () => number;
  signedPolicyCatchupDelayMs?: number;
}

interface BackgroundRuntime {
  init: () => Promise<void>;
}

export function createBackgroundRuntime(
  browser: Browser,
  options: BackgroundRuntimeOptions = {}
): BackgroundRuntime {
  const inFlightAutoRequests = new Map<string, Promise<void>>();
  const blockedPageContextByTabAndDomain = new Map<
    string,
    { domain: string; originalUrl: string }
  >();
  const latestBlockedPageContextByDomain = new Map<
    string,
    { domain: string; originalUrl: string }
  >();
  const portalRecoveryEligibleByHost = new Map<string, boolean>();
  const now = options.now ?? ((): number => Date.now());
  const blockedMonitorState = createBlockedMonitorState(
    {
      setBadgeText: (options) => browser.action.setBadgeText(options),
      setBadgeBackgroundColor: (options) => browser.action.setBadgeBackgroundColor(options),
    },
    {
      extractHostname,
      inFlightAutoRequests,
    }
  );

  const nativeMessagingClient = createNativeMessagingClient({
    hostName: options.hostName ?? NATIVE_HOST_NAME,
    logger,
  });
  const extensionOrigin = browser.runtime.getURL('/');
  const runtimeDependencyAutoReload = createRuntimeDependencyAutoReloadController({
    browserTabs: browser.tabs,
    isCapable: () => nativeMessagingClient.isAutoReloadCapable(),
    isExcludedUrl: (url) =>
      url.startsWith(extensionOrigin) ||
      url.startsWith('moz-extension://') ||
      url.includes(BLOCKED_SCREEN_PATH),
    recordEvent: (event) => {
      recordOpenPathDependencyObservationEvent({
        source: 'runtimeDependencyAutoReload',
        tabId: event.tabId,
        kind: `auto-reload:${event.reason}`,
        ...(event.dependencyHost ? { dependencyHost: event.dependencyHost } : {}),
        ...(event.requestType ? { type: event.requestType } : {}),
      });
    },
  });
  const blockedPathRulesController = createBackgroundPathRulesController({
    extensionOrigin,
    getBlockedPaths: async () =>
      (await nativeMessagingClient.sendCheapRead({
        action: 'get-blocked-paths',
      })) as NativeBlockedPathsResponse,
  });
  const blockedSubdomainRulesController = createBackgroundSubdomainRulesController({
    extensionOrigin,
    getBlockedSubdomains: async () =>
      (await nativeMessagingClient.sendCheapRead({
        action: 'get-blocked-subdomains',
      })) as NativeBlockedSubdomainsResponse,
  });
  const allowedPathRulesController = createBackgroundAllowedPathRulesController({
    extensionOrigin,
    getAllowedPaths: async () =>
      (await nativeMessagingClient.sendCheapRead({
        action: 'get-allowed-paths',
      })) as NativeAllowedPathsResponse,
  });
  const getPolicyVersion = async (): Promise<{
    success: boolean;
    version?: string;
    error?: string;
  }> => {
    const response = (await nativeMessagingClient.sendCheapRead({
      action: 'get-policy-version',
    })) as { success?: boolean; version?: string; error?: string };
    return {
      success: response.success === true,
      version: typeof response.version === 'string' ? response.version : '',
      ...(typeof response.error === 'string' ? { error: response.error } : {}),
    };
  };
  const loopbackPolicyController = createBackgroundLoopbackPolicyController({
    checkDomains: (domains) => nativeMessagingClient.checkDomains(domains),
    getPolicyVersion,
  });
  const localContentPolicyController = createBackgroundLocalContentPolicyController({
    getLocalContentPolicy: async () =>
      (await nativeMessagingClient.sendCheapRead({
        action: 'get-local-content-policy',
      })) as LocalContentPolicyResponse,
    getPolicyVersion,
  });
  const captivePortalRecoveryController = createCaptivePortalRecoveryController({
    getCanonicalUrl: async () => {
      const canonicalUrl = getCaptivePortalApi()?.canonicalURL;
      if (canonicalUrl === undefined) {
        return null;
      }
      const { value } = await canonicalUrl.get({});
      return typeof value === 'string' && value.trim().length > 0 ? value : null;
    },
    getPortalState: async () => getCaptivePortalApi()?.getState?.(),
    isNativePortalRecoveryEligible: ({ hostname }) =>
      Promise.resolve(portalRecoveryEligibleByHost.get(hostname.trim().toLowerCase()) === true),
    isPortalTabOpen: async (url) => {
      const openTabs = await browser.tabs.query({});
      return openTabs.some((tab) => tab.url === url);
    },
    logger,
    openPortalTab: async (url) => {
      await browser.tabs.create({ active: true, url });
    },
    recoverCaptivePortalNavigation: (input) =>
      nativeMessagingClient.recoverCaptivePortalNavigation(input),
    retryNavigation: async (tabId, url) => {
      await browser.tabs.update(tabId, { url });
    },
  });

  async function redirectToBlockedScreen(
    context: BlockedScreenContext & { replaceHistoryEntry?: boolean }
  ): Promise<void> {
    try {
      const redirectUrl = buildBlockedScreenRedirectUrl({
        extensionOrigin: browser.runtime.getURL('/'),
        hostname: context.hostname,
        error: context.error,
        origin: context.origin,
      });
      // A failed load leaves an error page behind the blocked screen: going back
      // would only repeat it.
      const replaceEntry =
        context.replaceHistoryEntry === true ||
        (await mainFrameHistory.settleFailedLoad(context.tabId, context.hostname));
      await browser.tabs.update(context.tabId, {
        url: redirectUrl,
        ...(replaceEntry ? { loadReplace: true } : {}),
      });
    } catch (error) {
      logger.error('[Monitor] No se pudo mostrar pantalla de bloqueo', {
        tabId: context.tabId,
        hostname: context.hostname,
        error: getErrorMessage(error),
      });
      throw error;
    }
  }

  const signedPolicyCatchupDelayMs =
    options.signedPolicyCatchupDelayMs ?? SIGNED_POLICY_CATCHUP_DELAY_MS;
  let runtimeInitialized = false;
  let reconcilingPolicyVersionChange = false;
  let lastAppliedSignedPolicyKey = '';
  let signedPolicyCatchupTimer: ReturnType<typeof setTimeout> | null = null;

  function clearSignedPolicyCatchupTimer(): void {
    if (signedPolicyCatchupTimer !== null) {
      clearTimeout(signedPolicyCatchupTimer);
      signedPolicyCatchupTimer = null;
    }
  }

  function scheduleSignedPolicyCatchup(): void {
    clearSignedPolicyCatchupTimer();
    signedPolicyCatchupTimer = setTimeout(() => {
      signedPolicyCatchupTimer = null;
      void nativeTrustController.refresh();
    }, signedPolicyCatchupDelayMs);
    if (
      typeof signedPolicyCatchupTimer === 'object' &&
      'unref' in signedPolicyCatchupTimer &&
      typeof signedPolicyCatchupTimer.unref === 'function'
    ) {
      signedPolicyCatchupTimer.unref();
    }
  }

  const navigationState = createNavigationState();
  const mainFrameHistory = createMainFrameHistory();
  const nativeTrustController = createNativeTrustController({
    browserApi: browser,
    extensionOrigin,
    getSignedPolicy: () => nativeMessagingClient.getSignedPolicy(),
    isSignedPolicyCapable: () => nativeMessagingClient.isSignedPolicyCapable(),
    getLastPortError: () => nativeMessagingClient.getLastPortError(),
    onSnapshotApplied: (snapshot) => {
      const version = snapshot.policyVersion || 'signed-snapshot';
      blockedPathRulesController.applyVerifiedRules(snapshot.blockedPaths, version);
      blockedSubdomainRulesController.applyVerifiedRules(snapshot.blockedSubdomains, version);
      allowedPathRulesController.applyVerifiedRules(snapshot.allowedPaths, version);
      loopbackPolicyController.applyVerifiedVerdict({
        decision: snapshot.loopbackDecision,
        reason: snapshot.loopbackDecision === 'allowed' ? 'signed-policy' : 'loopback-not-allowed',
        version,
      });
      localContentPolicyController.applyVerifiedVerdict({
        decision: snapshot.localContentDecision,
        reason:
          snapshot.localContentDecision === 'allowed'
            ? 'signed-policy'
            : 'local-content-not-allowed',
        version,
      });
      const nextKey = `${version}|${snapshot.loopbackDecision}|${snapshot.localContentDecision}`;
      const changed = lastAppliedSignedPolicyKey !== '' && nextKey !== lastAppliedSignedPolicyKey;
      lastAppliedSignedPolicyKey = nextKey;
      if (changed) {
        clearSignedPolicyCatchupTimer();
        if (runtimeInitialized && !reconcilingPolicyVersionChange) {
          void tabReconciliationController.refresh(true);
        }
      }
    },
    onStateChange: (trustState, reason) => {
      if (trustState === 'tampered') {
        void browser.action.setBadgeText({ text: '!' });
        void browser.action.setBadgeBackgroundColor({ color: '#b91c1c' });
      } else if (trustState === 'degraded-startup' && reason) {
        void browser.action.setBadgeText({ text: '!' });
        void browser.action.setBadgeBackgroundColor({ color: '#d97706' });
      } else if (trustState === 'verified') {
        void browser.action.setBadgeText({ text: '' });
      }
    },
  });

  const {
    addBlockedDomain,
    clearBlockedDomains,
    clearTabRuntimeState,
    disposeTab,
    domainStatuses,
    getBlockedDomainsForTab,
    getDomainStatusesForTab,
    setDomainStatus,
  } = blockedMonitorState;

  const getNavigationPolicy = (
    hosts: string[]
  ): ReturnType<typeof nativeMessagingClient.getNavigationPolicy> =>
    nativeTrustController.getState() === 'tampered'
      ? Promise.resolve(null)
      : nativeMessagingClient.getNavigationPolicy(hosts);

  const selfHostsController = createBackgroundSelfHostsController({
    getLocalHosts: () =>
      nativeTrustController.getState() === 'tampered'
        ? Promise.resolve(null)
        : nativeMessagingClient.getLocalHosts(),
    onSelfHostsChanged: () => {
      if (
        runtimeInitialized &&
        !reconcilingPolicyVersionChange &&
        loopbackPolicyController.getVerdict()?.decision === 'blocked'
      ) {
        void tabReconciliationController.refresh(true);
      }
    },
  });

  const embeddedOnlyNavigationGuard = createEmbeddedOnlyNavigationGuard({
    extensionOrigin,
    getNavigationPolicy,
    addBlockedDomain,
    saveBlockedPageContext: (tabId, hostname, originalUrl) => {
      saveBlockedPageContext(tabId, hostname, originalUrl);
    },
    redirectToBlockedScreen,
    getCurrentTabUrl: async (tabId) => (await browser.tabs.get(tabId)).url,
    navigationState,
    recordDiagnostic: recordExtensionDiagnostic,
    now,
  });

  const tabReconciliationController = createBackgroundTabReconciliationController({
    getPolicyVersion,
    checkDomains: (domains) => nativeMessagingClient.checkDomains(domains),
    getCurrentTabUrl: async (tabId) => (await browser.tabs.get(tabId)).url,
    navigationState,
    getLocalContentPolicyVerdict: () => localContentPolicyController.getVerdict(),
    getLoopbackPolicyVerdict: () => loopbackPolicyController.getVerdict(),
    getSelfHosts: () => selfHostsController.getSelfHosts(),
    onPolicyVersionChange: async () => {
      reconcilingPolicyVersionChange = true;
      try {
        blockedScreenConfirmer.clearCache();
        if (nativeTrustController.isManaged()) {
          const prevSeq = nativeTrustController.getLastVerifiedSeq();
          const prevSignedKey = lastAppliedSignedPolicyKey;
          await Promise.all([selfHostsController.refresh(), nativeTrustController.refresh()]);
          if (
            nativeTrustController.getState() === 'verified' &&
            nativeTrustController.getLastVerifiedSeq() === prevSeq &&
            lastAppliedSignedPolicyKey === prevSignedKey
          ) {
            scheduleSignedPolicyCatchup();
          }
          return;
        }
        await Promise.all([
          selfHostsController.refresh(),
          loopbackPolicyController.refresh(false),
          localContentPolicyController.refresh(false),
        ]);
      } finally {
        reconcilingPolicyVersionChange = false;
      }
    },
    queryTabs: () => browser.tabs.query({}),
    redirectToBlockedScreen: ({ tabId, hostname, error }) =>
      redirectToBlockedScreen({ tabId, hostname, error, origin: null }),
    embeddedOnly: {
      getNavigationPolicy,
      guard: embeddedOnlyNavigationGuard,
    },
  });

  function buildBlockedPageContextKey(tabId: number, domain: string): string {
    return `${tabId.toString()}:${domain.trim().toLowerCase()}`;
  }

  function saveBlockedPageContext(
    tabId: number,
    domain: string,
    originalUrl: string | undefined
  ): void {
    const normalizedDomain = domain.trim().toLowerCase();
    if (tabId < 0 || normalizedDomain.length === 0 || !originalUrl) {
      return;
    }

    const context = {
      domain: normalizedDomain,
      originalUrl: mainFrameHistory.requestedUrl(tabId, unwrapViewerUrl(originalUrl)),
    };
    blockedPageContextByTabAndDomain.set(
      buildBlockedPageContextKey(tabId, normalizedDomain),
      context
    );
    latestBlockedPageContextByDomain.set(normalizedDomain, context);
  }

  function getBlockedPageContext(
    tabId: number | null,
    domain: string
  ): { domain: string; originalUrl: string } | null {
    const normalizedDomain = domain.trim().toLowerCase();
    if (normalizedDomain.length === 0) {
      return null;
    }

    if (tabId !== null) {
      const byTab = blockedPageContextByTabAndDomain.get(
        buildBlockedPageContextKey(tabId, normalizedDomain)
      );
      if (byTab) {
        return byTab;
      }
    }

    return latestBlockedPageContextByDomain.get(normalizedDomain) ?? null;
  }

  async function checkDomainsWithNative(
    domains: string[],
    context?: { error?: string; source?: string }
  ): Promise<VerifyResponse> {
    return await nativeMessagingClient.checkDomains(domains, context);
  }

  function getCaptivePortalApi(): CaptivePortalBrowserApi | undefined {
    return (browser as unknown as { captivePortal?: CaptivePortalBrowserApi }).captivePortal;
  }

  const blockedScreenConfirmer = createBlockedScreenConfirmer({
    checkDomains: checkDomainsWithNative,
    now,
    // The runtime owns the shared eligibility map (also read by the captive-portal controller) and
    // the recovery limiter, so it decides what an eligibility change means.
    recordPortalRecoveryEligibility: (hostname, eligible) => {
      if (portalRecoveryEligibleByHost.get(hostname) !== eligible) {
        portalRecoveryEligibleByHost.set(hostname, eligible);
        captivePortalRecoveryController.clearLimiter();
      }
    },
  });

  async function recoverCaptivePortalNavigation(
    context: ConfirmBlockedScreenContext,
    options?: { isCurrentNavigation?: () => boolean }
  ): Promise<boolean> {
    return await captivePortalRecoveryController.recoverNavigation(context, options);
  }

  async function registerCaptivePortalListeners(): Promise<void> {
    const captivePortal = getCaptivePortalApi();
    captivePortal?.onConnectivityAvailable?.addListener(() => {
      void captivePortalRecoveryController.handleConnectivityAvailable();
    });
    captivePortal?.onStateChanged?.addListener((details) => {
      void captivePortalRecoveryController.handlePortalStateChanged(details.state);
    });

    if (captivePortal?.getState === undefined) {
      return;
    }
    try {
      const state = await captivePortal.getState();
      if (state === 'locked_portal') {
        await captivePortalRecoveryController.handlePortalStateChanged(state);
      }
    } catch (error) {
      logger.info('[Monitor] Captive portal state unavailable', {
        error: getErrorMessage(error),
      });
    }
  }

  async function isNativeHostAvailable(): Promise<boolean> {
    return await nativeMessagingClient.isAvailable();
  }

  async function getOpenPathDiagnostics(domains: string[]): Promise<unknown> {
    const requestedDomains = domains
      .map((domain) => domain.trim().toLowerCase())
      .filter((domain) => domain.length > 0);
    const [
      nativeAvailable,
      nativeCheck,
      nativeBlockedPaths,
      nativeBlockedSubdomains,
      nativeRequestConfig,
    ] = await Promise.all([
      isNativeHostAvailable().catch(() => false),
      requestedDomains.length > 0
        ? checkDomainsWithNative(requestedDomains).catch((error: unknown) => ({
            success: false,
            results: [],
            error: getErrorMessage(error),
          }))
        : Promise.resolve({ success: true, results: [] }),
      nativeMessagingClient
        .sendMessage({ action: 'get-blocked-paths' })
        .catch((error: unknown) => ({ success: false, error: getErrorMessage(error) })),
      nativeMessagingClient
        .sendMessage({ action: 'get-blocked-subdomains' })
        .catch((error: unknown) => ({ success: false, error: getErrorMessage(error) })),
      (async (): Promise<{
        enabled: boolean;
        endpointCount: number;
        nativeEndpointCount: number;
        valid: boolean;
      }> => {
        const nativeFallback = await loadNativeRequestConfigWithSender((message) =>
          nativeMessagingClient.sendMessage(message)
        );
        const requestConfig = await loadRequestConfigWithNativeFallback(nativeFallback);
        return {
          nativeEndpointCount: getRequestApiEndpoints({
            ...DEFAULT_REQUEST_CONFIG,
            ...nativeFallback,
          }).length,
          endpointCount: getRequestApiEndpoints(requestConfig).length,
          enabled: requestConfig.enableRequests,
          valid: hasValidRequestConfig(requestConfig),
        };
      })().catch((error: unknown) => ({ success: false, error: getErrorMessage(error) })),
    ]);

    return {
      success: true,
      extensionOrigin,
      manifestVersion: browser.runtime.getManifest().version,
      nativeAvailable,
      nativeCheck,
      nativeBlockedPaths,
      nativeBlockedSubdomains,
      nativeRequestConfig,
      pathRules: blockedPathRulesController.getDebugState(),
      subdomainRules: blockedSubdomainRulesController.getDebugState(),
      nativeTrust: {
        managed: nativeTrustController.isManaged(),
        state: nativeTrustController.getState(),
        tamperReason: nativeTrustController.getTamperReason(),
      },
    };
  }

  async function submitBlockedDomainRequest(
    input: SubmitBlockedDomainInput
  ): Promise<SubmitBlockedDomainResult> {
    return await submitBlockedDomainRequestViaApi(input, {
      buildBlockedDomainSubmitBody,
      getClientVersion: () => browser.runtime.getManifest().version,
      getRequestApiEndpoints: (config) =>
        getRequestApiEndpoints({
          ...config,
          debugMode: false,
          sharedSecret: '',
        }),
      loadRequestConfig: async () => {
        const nativeFallback = await loadNativeRequestConfigWithSender((message) =>
          nativeMessagingClient.sendMessage(message)
        );
        return loadRequestConfigWithNativeFallback(nativeFallback);
      },
      sendNativeMessage: (message) => nativeMessagingClient.sendMessage(message),
    });
  }

  async function retryLocalUpdate(tabId: number, hostname: string): Promise<{ success: boolean }> {
    const currentStatus = domainStatuses[tabId]?.get(hostname);
    const requestTypePatch = currentStatus?.requestType
      ? { requestType: currentStatus.requestType }
      : {};

    setDomainStatus(tabId, hostname, {
      state: 'pending',
      updatedAt: Date.now(),
      message: t('popupLocalUpdateRetrying'),
      ...requestTypePatch,
    });

    const nativeUpdate = await nativeMessagingClient
      .requestLocalWhitelistUpdate([hostname])
      .catch(() => false);
    let success: boolean;
    if (nativeTrustController.isManaged()) {
      const signedOk = (await nativeTrustController.refresh()) === 'verified';
      success = nativeUpdate && signedOk;
    } else {
      const [pathRefresh, subdomainRefresh] = await Promise.all([
        blockedPathRulesController.refresh(true).catch(() => false),
        blockedSubdomainRulesController.refresh(true).catch(() => false),
        loopbackPolicyController.refresh(true).catch(() => false),
        localContentPolicyController.refresh(true).catch(() => false),
      ]);
      success = nativeUpdate && pathRefresh && subdomainRefresh;
    }

    setDomainStatus(tabId, hostname, {
      state: success ? 'autoApproved' : 'localUpdateError',
      updatedAt: Date.now(),
      message: success ? t('popupLocalUpdateCompleted') : t('popupLocalUpdateStillFailing'),
      ...requestTypePatch,
    });

    return { success };
  }
  const forceBlockedPathRulesRefresh = async (): Promise<{
    success: boolean;
    error?: string;
  }> => {
    if (nativeTrustController.isManaged()) {
      const trustState = await nativeTrustController.refresh();
      return {
        success: trustState === 'verified',
        ...(trustState !== 'verified'
          ? { error: nativeTrustController.getTamperReason() ?? trustState }
          : {}),
      };
    }
    return await blockedPathRulesController.forceRefresh();
  };
  const forceBlockedSubdomainRulesRefresh = async (): Promise<{
    success: boolean;
    error?: string;
  }> => {
    if (nativeTrustController.isManaged()) {
      const trustState = await nativeTrustController.refresh();
      return {
        success: trustState === 'verified',
        ...(trustState !== 'verified'
          ? { error: nativeTrustController.getTamperReason() ?? trustState }
          : {}),
      };
    }
    return await blockedSubdomainRulesController.forceRefresh();
  };

  const handleRuntimeMessage = createBackgroundMessageHandler({
    clearBlockedDomains,
    evaluateBlockedPathDebug: (input) =>
      blockedPathRulesController.evaluateRequest({ type: input.type, url: input.url } as never),
    evaluateBlockedSubdomainDebug: (input) =>
      blockedSubdomainRulesController.evaluateRequest({
        type: input.type,
        url: input.url,
      } as never),
    forceBlockedPathRulesRefresh,
    forceBlockedSubdomainRulesRefresh,
    getBlockedDomainsForTab,
    getBlockedPageContext,
    getDomainStatusesForTab,
    getErrorMessage,
    getMachineToken: () => nativeMessagingClient.sendMessage({ action: 'get-machine-token' }),
    getNativeBlockedPathsDebug: async () =>
      (await nativeMessagingClient.sendMessage({
        action: 'get-blocked-paths',
      })) as NativeBlockedPathsResponse,
    getNativeBlockedSubdomainsDebug: async () =>
      (await nativeMessagingClient.sendMessage({
        action: 'get-blocked-subdomains',
      })) as NativeBlockedSubdomainsResponse,
    getOpenPathDiagnostics,
    configureOpenPathDependencyObservationDiagnostics: (config) =>
      configureOpenPathDependencyObservationDiagnostics({
        ...config,
        verifyHost: async (hostname) => checkDomainsWithNative([hostname]),
      }),
    getOpenPathDependencyObservationDiagnostics,
    clearOpenPathDependencyObservationDiagnostics,
    recordOpenPathDependencyObservationEvent,
    getPathRulesDebug: blockedPathRulesController.getDebugState,
    getSubdomainRulesDebug: blockedSubdomainRulesController.getDebugState,
    getSystemHostname: () => nativeMessagingClient.sendMessage({ action: 'get-hostname' }),
    isNativeHostAvailable,
    retryLocalUpdate,
    submitBlockedDomainRequest,
    triggerWhitelistUpdate: async (domains: string[] = []): Promise<NativeResponse> => {
      const response = (await nativeMessagingClient.sendMessage({
        action: 'update-whitelist',
        ...(domains.length > 0 ? { domains } : {}),
      })) as NativeResponse;
      if (response.success) {
        // Policy just changed: drop cached block decisions so a freshly-allowed domain is not held
        // on the blocked screen by a stale "blocked" verdict.
        blockedScreenConfirmer.clearCache();
        if (nativeTrustController.isManaged()) {
          await nativeTrustController.refresh();
        } else {
          await Promise.all([
            blockedPathRulesController.refresh(true),
            blockedSubdomainRulesController.refresh(true),
            allowedPathRulesController.refresh(true),
            loopbackPolicyController.refresh(true),
            localContentPolicyController.refresh(true),
          ]);
        }
      }
      return response;
    },
    getNavigationPolicy,
    getLocalPolicyVersion: () =>
      nativeTrustController.getState() === 'tampered'
        ? Promise.resolve(null)
        : nativeMessagingClient.readPolicyVersionOverPort(),
    verifyDomains: checkDomainsWithNative,
    verifyLocalContentAccess: async () => {
      if (nativeTrustController.isManaged()) {
        const trustState = await nativeTrustController.refresh();
        const ok = trustState === 'verified' || trustState === 'degraded-startup';
        return {
          success: ok,
          allowed: ok && localContentPolicyController.getVerdict()?.decision === 'allowed',
          ...(ok ? {} : { error: nativeTrustController.getTamperReason() ?? trustState }),
        };
      }
      const refreshed = await localContentPolicyController.forceRefresh();
      return {
        ...refreshed,
        allowed:
          refreshed.success && localContentPolicyController.getVerdict()?.decision === 'allowed',
      };
    },
  });

  async function init(): Promise<void> {
    // Phase 2E E1: background start time (the first diagnostic event).
    recordExtensionDiagnostic({
      kind: 'background-start',
      ts: Date.now(),
      source: 'background.init',
    });
    const diagnosticsReporter = createExtensionDiagnosticsReporter({
      drain: drainExtensionDiagnostics,
      requeue: prependExtensionDiagnostics,
      pendingCount: pendingExtensionDiagnostics,
      send: (events) => nativeMessagingClient.reportExtensionDiagnostics(events),
      isCapable: () => nativeMessagingClient.isExtensionDiagnosticsCapable(),
      intervalMs: EXTENSION_DIAGNOSTICS_INTERVAL_MS,
      batchSize: EXTENSION_DIAGNOSTICS_BATCH_MAX,
      onError: (error) => {
        logger.debug('[Monitor] Extension diagnostics batch failed', {
          error: getErrorMessage(error),
        });
      },
    });
    onExtensionDiagnostic(() => {
      diagnosticsReporter.notify();
    });
    const browserActivityReporter = createBrowserActivityReporter({
      send: () => nativeMessagingClient.recordBrowserActivity(),
      isCapable: () => nativeMessagingClient.isBrowserActivityCapable(),
      intervalMs: BROWSER_ACTIVITY_INTERVAL_MS,
      now,
      onError: (error) => {
        logger.debug('[Monitor] Browser activity heartbeat failed', {
          error: getErrorMessage(error),
        });
      },
    });
    // Tabs loaded while the port was down were never asked about: re-examine them.
    nativeMessagingClient.onTransportReady(() => {
      void tabReconciliationController.refresh(true);
      void selfHostsController.refresh();
      if (nativeTrustController.isManaged()) {
        void nativeTrustController.refresh();
      }
    });
    if (typeof globalThis.addEventListener === 'function') {
      globalThis.addEventListener('online', () => {
        void selfHostsController.refresh();
      });
    }
    // Pre-warm the native connection so the first blocked-screen confirmation does not pay the
    // connect() cost while the user waits for the page. Fire-and-forget; warmUp never throws.
    void nativeMessagingClient.warmUp();
    registerBackgroundListeners({
      addBlockedDomain: (tabId, hostname, error, origin) => {
        addBlockedDomain(tabId, hostname, error, origin ?? undefined);
      },
      browser,
      allowLocalRuntimeDependency: (input) =>
        nativeMessagingClient.allowLocalRuntimeDependency(input),
      clearTabRuntimeState,
      disposeTab: (tabId) => {
        disposeTab(tabId);
        for (const key of blockedPageContextByTabAndDomain.keys()) {
          if (key.startsWith(`${tabId.toString()}:`)) {
            blockedPageContextByTabAndDomain.delete(key);
          }
        }
        captivePortalRecoveryController.disposeTab(tabId);
        runtimeDependencyAutoReload.disposeTab(tabId);
      },
      evaluateBlockedPath: blockedPathRulesController.evaluateRequest,
      evaluateBlockedSubdomain: blockedSubdomainRulesController.evaluateRequest,
      evaluateAllowedPath: allowedPathRulesController.evaluateRequest,
      evaluateNativeTamper: nativeTrustController.evaluateRequest,
      confirmBlockedScreenNavigation: blockedScreenConfirmer.confirm,
      recoverCaptivePortalNavigation,
      handleRuntimeMessage,
      navigationState,
      mainFrameHistory,
      embeddedOnlyNavigationGuard,
      noteMainFrameNavigation: (context) => {
        runtimeDependencyAutoReload.noteNavigationStarted(context);
        browserActivityReporter.noteActivity();
      },
      noteMainFrameRequest: (context) => {
        runtimeDependencyAutoReload.noteMainFrameRequest(context);
      },
      noteNavigationCommitted: (context) => {
        runtimeDependencyAutoReload.noteNavigationCommitted(context);
        browserActivityReporter.noteActivity();
      },
      noteHistoryStateUpdated: (context) => {
        runtimeDependencyAutoReload.noteHistoryStateUpdated(context);
        browserActivityReporter.noteActivity();
      },
      noteBrowserActivity: () => {
        browserActivityReporter.noteActivity();
      },
      onRuntimeDependencyCancelled: (context) => {
        runtimeDependencyAutoReload.noteDependencyCancelled(context);
      },
      onRuntimeDependencyReleased: (context) => {
        runtimeDependencyAutoReload.noteDependencyReleased(context);
      },
      getLocalContentPolicyVerdict: () => localContentPolicyController.getVerdict(),
      waitForLocalContentPolicyVerdict: () => localContentPolicyController.waitForVerdict(2000),
      getLoopbackPolicyVerdict: () => loopbackPolicyController.getVerdict(),
      getSelfHosts: () => selfHostsController.getSelfHosts(),
      getTransportState: () => nativeMessagingClient.getTransportState(),
      recordExtensionDiagnostic,
      prewarmNativeTransport: () => {
        void nativeMessagingClient.warmUp();
      },
      usesPersistentBudgets: () => nativeMessagingClient.isPersistentTransportPending(),
      recordDependencyObservationEvent: recordOpenPathDependencyObservationEvent,
      redirectToBlockedScreen,
      saveBlockedPageContext,
      shouldCancelPendingRuntimeDependency: () => nativeMessagingClient.isAutoReloadCapable(),
    });
    nativeMessagingClient.onRuntimeDependencyApplied((input) => {
      runtimeDependencyAutoReload.noteDependencyReady(input);
    });
    await registerCaptivePortalListeners();
    await nativeTrustController.init();
    if (nativeTrustController.isManaged()) {
      nativeTrustController.startRefreshLoop();
    } else {
      await blockedPathRulesController.init();
      await blockedSubdomainRulesController.init();
      await allowedPathRulesController.init();
      await loopbackPolicyController.init();
      await localContentPolicyController.init();
      blockedPathRulesController.startRefreshLoop();
      blockedSubdomainRulesController.startRefreshLoop();
      allowedPathRulesController.startRefreshLoop();
      loopbackPolicyController.startRefreshLoop();
      localContentPolicyController.startRefreshLoop();
    }
    await tabReconciliationController.init();
    runtimeInitialized = true;
    selfHostsController.startRefreshLoop();
    tabReconciliationController.startRefreshLoop();
    logger.info('[Blocking Monitor] Background script v2.0.0 (MV3) loaded');
  }

  return {
    init,
  };
}
