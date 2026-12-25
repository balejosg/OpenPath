import type { Tabs } from 'webextension-polyfill';

import type { EmbeddedOnlyNavigationGuard } from './embedded-only-navigation-guard.js';
import { logger, getErrorMessage } from './logger.js';
import type { VerifyResponse } from './native-messaging-client.js';
import {
  createNavigationState,
  type NavigationIdentity,
  type NavigationState,
} from './navigation-state.js';
import { normalizePolicyDecision, permitsPolicyRedirect } from './policy-decision.js';
import {
  classifyLocalDocument,
  getLocalContentDisplayName,
  LOCAL_CONTENT_NOT_ALLOWED_REASON,
  type LocalContentPolicyVerdict,
} from './background-local-content-policy.js';
import {
  isLoopbackOrSelfHostname,
  LOOPBACK_NOT_ALLOWED_REASON,
  type LoopbackPolicyVerdict,
  type SelfHostSnapshot,
} from './background-loopback-policy.js';
import { unwrapViewerUrl } from './path-blocking.js';

export const TAB_RECONCILE_INTERVAL_MS = 5000;
const TAB_RECONCILE_INITIAL_RETRY_DELAY_MS = 2000;
const TAB_RECONCILE_MAX_RETRIES = 3;
/** Ticks that repeat an unfinished embedded-only pass, per policy version. */
const EMBEDDED_ONLY_MAX_REPEATS = 3;

export const WHITELIST_POLICY_REMOVED_REASON = 'POLICY_BLOCKED';

export interface NativePolicyVersionResponse {
  success: boolean;
  version?: string;
  error?: string;
}

export interface BlockedTabRedirect {
  tabId: number;
  hostname: string;
  error: string;
}

interface BackgroundTabReconciliationControllerOptions {
  getPolicyVersion: () => Promise<NativePolicyVersionResponse>;
  onPolicyVersionChange?: (version: string) => void | Promise<void>;
  checkDomains: (domains: string[]) => Promise<VerifyResponse>;
  getCurrentTabUrl?: (tabId: number) => Promise<string | null | undefined>;
  getLocalContentPolicyVerdict?: () => LocalContentPolicyVerdict | null;
  getLoopbackPolicyVerdict?: () => LoopbackPolicyVerdict | null;
  getSelfHosts?: () => SelfHostSnapshot | null;
  navigationState?: NavigationState;
  queryTabs: () => Promise<Tabs.Tab[]>;
  redirectToBlockedScreen: (redirect: BlockedTabRedirect) => Promise<void>;
  /** Also replaces open pages on hosts known only as page dependencies. */
  embeddedOnly?: {
    /** Resolves `null` when the answer is not available; rejects when it failed. */
    getNavigationPolicy: (
      hosts: string[]
    ) => Promise<ReadonlyMap<string, { embeddedOnly: boolean }> | null>;
    guard: Pick<
      EmbeddedOnlyNavigationGuard,
      | 'blockShownPage'
      | 'getDocumentKind'
      | 'isHoldingResponse'
      | 'isRedirecting'
      | 'noteBlockedScreenRedirect'
      | 'onQueryFailure'
    >;
  };
}

interface OpenWebTab {
  tabId: number;
  url: string;
  host: string;
  identity: NavigationIdentity;
}

interface BackgroundTabReconciliationController {
  init: () => Promise<void>;
  refresh: (force?: boolean) => Promise<boolean>;
  startRefreshLoop: () => void;
}

function extractHttpHost(rawUrl: string | undefined): string | null {
  if (!rawUrl) {
    return null;
  }
  let parsed: URL;
  try {
    parsed = new URL(unwrapViewerUrl(rawUrl));
  } catch {
    return null;
  }
  if (parsed.protocol !== 'http:' && parsed.protocol !== 'https:') {
    return null;
  }
  return parsed.hostname.toLowerCase() || null;
}

export function createBackgroundTabReconciliationController(
  options: BackgroundTabReconciliationControllerOptions
): BackgroundTabReconciliationController {
  const navigationState = options.navigationState ?? createNavigationState();
  let state = { version: '' };
  // The embedded-only pass runs behind the refresh, which never waits for it.
  let latestVersion = '';
  let pass: { lookAgain: boolean } | null = null;
  let unfinished = false;
  let repeats = 0;
  /** Hosts the last check disallowed: theirs is not the embedded-only reason. */
  let disallowedHosts = new Set<string>();
  let refreshTimer: ReturnType<typeof setInterval> | null = null;

  /**
   * The identity of what the tab reports, or `null` when a navigation elsewhere
   * is being redirected: `tabs.query` still reports the old URL then, and a new
   * identity would cancel that redirect.
   */
  function identify(tabId: number, url: string): NavigationIdentity | null {
    const known = navigationState.match(tabId, url);
    if (known) return known;
    if (navigationState.isRedirectingElsewhere(tabId, url)) return null;
    return navigationState.begin(tabId, url, 'reconciliation');
  }

  async function isStillOn(identity: NavigationIdentity): Promise<boolean> {
    if (!navigationState.isCurrent(identity)) return false;
    if (!options.getCurrentTabUrl) return true;
    const currentUrl = await options.getCurrentTabUrl(identity.tabId);
    return currentUrl === identity.url && navigationState.isCurrent(identity);
  }

  async function redirectOnce(
    identity: NavigationIdentity,
    redirect: BlockedTabRedirect
  ): Promise<void> {
    if (!navigationState.reserveRedirect(identity)) return;
    const forgetNote = options.embeddedOnly?.guard.noteBlockedScreenRedirect(identity.tabId);
    try {
      await options.redirectToBlockedScreen(redirect);
      navigationState.markShown(identity);
    } catch (error) {
      forgetNote?.();
      navigationState.releaseRedirect(identity);
      throw error;
    }
  }

  async function redirectDisallowedTab({ tabId, host, identity }: OpenWebTab): Promise<void> {
    try {
      if (options.embeddedOnly?.guard.isRedirecting(tabId) || !(await isStillOn(identity))) return;
      await redirectOnce(identity, {
        tabId,
        hostname: host,
        error: WHITELIST_POLICY_REMOVED_REASON,
      });
    } catch (error) {
      logger.warn('[Monitor] No se pudo redirigir la pestaña bloqueada', {
        tabId,
        host,
        error: getErrorMessage(error),
      });
    }
  }

  /**
   * `false` when a tab may still need the blocked screen. A policy that is not
   * available is no reason to repeat: the ready callback refreshes then.
   */
  async function redirectEmbeddedOnlyTabs(
    openTabs: OpenWebTab[],
    someSkipped: boolean,
    isSuperseded: () => boolean
  ): Promise<boolean> {
    if (!options.embeddedOnly) return true;
    const { getNavigationPolicy, guard } = options.embeddedOnly;
    let complete = !someSkipped;
    const pages = openTabs.filter(({ tabId, url }) => {
      if (guard.isRedirecting(tabId)) {
        complete = false;
        return false;
      }
      return guard.getDocumentKind(tabId, url) !== 'document';
    });
    // With no page but a tab skipped, the empty query sends nothing to the host
    // and still tells whether the policy is available.
    if (pages.length === 0 && complete) return true;

    const startedAt = Date.now();
    let verdicts: ReadonlyMap<string, { embeddedOnly: boolean }> | null;
    try {
      verdicts = await getNavigationPolicy([...new Set(pages.map((page) => page.host))]);
    } catch (error) {
      logger.warn('[Monitor] Navigation policy query failed during reconciliation', {
        error: getErrorMessage(error),
      });
      return false;
    }
    if (!verdicts) return true;

    for (const { tabId, url, host, identity } of pages) {
      if (verdicts.get(host)?.embeddedOnly !== true) continue;
      try {
        const stillOn = await isStillOn(identity);
        if (isSuperseded()) break;
        // A held response is about to replace the page; redirecting would cancel it.
        if (
          !stillOn ||
          guard.isHoldingResponse(tabId) ||
          !navigationState.reserveRedirect(identity)
        ) {
          complete = false;
          continue;
        }
        const blocked = await guard.blockShownPage({
          tabId,
          url,
          hostname: host,
          outcome: 'open-tab-blocked',
          startedAt,
        });
        if (!blocked) {
          complete = false;
          navigationState.releaseRedirect(identity);
        }
      } catch (error) {
        complete = false;
        navigationState.releaseRedirect(identity);
        logger.warn('[Monitor] No se pudo redirigir la pestaña bloqueada', {
          tabId,
          host,
          error: getErrorMessage(error),
        });
      }
    }
    return complete;
  }

  // The guard gave up on a page it let through: the loop asks about it again.
  options.embeddedOnly?.guard.onQueryFailure(() => {
    repeats = 0;
    unfinished = true;
  });

  /** One pass in flight per policy version; a newer version supersedes it. */
  function startEmbeddedOnlyPass(openTabs: OpenWebTab[], someSkipped: boolean): void {
    if (pass) {
      // These tabs are newer than the ones in flight: the next tick takes them.
      pass.lookAgain = true;
      return;
    }
    const started = { lookAgain: false };
    pass = started;
    const finish = (complete: boolean): void => {
      if (pass !== started) return;
      pass = null;
      // `||=`: a query may have failed meanwhile, or before this pass started
      // for a tab that was not in its list.
      unfinished ||= started.lookAgain || !complete;
    };
    void redirectEmbeddedOnlyTabs(openTabs, someSkipped, () => pass !== started).then(
      finish,
      (error: unknown) => {
        logger.warn('[Monitor] Fallo en la pasada de dependencias embebidas', {
          error: getErrorMessage(error),
        });
        finish(false);
      }
    );
  }

  /** `skipped`: a web tab is on its way elsewhere and was left out. */
  function identifyWebTabs(tabs: Tabs.Tab[]): { openTabs: OpenWebTab[]; skipped: boolean } {
    const openTabs: OpenWebTab[] = [];
    let skipped = false;
    for (const { id, url } of tabs) {
      const host = extractHttpHost(url);
      if (host === null || typeof id !== 'number' || !url) continue;
      const identity = identify(id, url);
      if (identity) openTabs.push({ tabId: id, url, host, identity });
      else skipped = true;
    }
    return { openTabs, skipped };
  }

  /** Only the embedded-only pass: the version itself is already reconciled. */
  async function repeatEmbeddedOnlyPass(): Promise<void> {
    // Asked again after the await: a refresh may have run meanwhile.
    const due = (): boolean => unfinished && !pass && repeats < EMBEDDED_ONLY_MAX_REPEATS;
    if (!due()) return;
    const tabs = await options.queryTabs();
    if (!due()) return;
    repeats += 1;
    unfinished = false;
    const { openTabs, skipped } = identifyWebTabs(
      tabs.filter(({ url }) => !disallowedHosts.has(extractHttpHost(url) ?? ''))
    );
    startEmbeddedOnlyPass(openTabs, skipped);
  }

  async function reconcileOpenTabs(policyVersion: string): Promise<boolean> {
    // Everything on screen is listed from here; later failures set it again.
    unfinished = false;
    const tabs = await options.queryTabs();
    const { openTabs, skipped } = identifyWebTabs(tabs);
    const allowed: OpenWebTab[] = [];
    const disallowed = new Set<string>();
    if (openTabs.length > 0) {
      const uniqueHosts = [...new Set(openTabs.map((entry) => entry.host))];
      const checkResponse = await options.checkDomains(uniqueHosts);
      if (!checkResponse.success) {
        logger.warn('[Monitor] check de hosts falló durante la reconciliación', {
          error: checkResponse.error,
        });
        return false;
      }

      const resultByHost = new Map<string, VerifyResponse['results'][number]>();
      for (const result of checkResponse.results) {
        resultByHost.set(result.domain.toLowerCase(), result);
      }

      for (const openTab of openTabs) {
        const result = resultByHost.get(openTab.host);
        if (result && permitsPolicyRedirect(normalizePolicyDecision(result), policyVersion)) {
          disallowed.add(openTab.host);
          await redirectDisallowedTab(openTab);
        } else if (
          options.getLoopbackPolicyVerdict?.()?.decision === 'blocked' &&
          isLoopbackOrSelfHostname(openTab.host, options.getSelfHosts?.() ?? null)
        ) {
          disallowed.add(openTab.host);
          try {
            if (
              !options.embeddedOnly?.guard.isRedirecting(openTab.tabId) &&
              (await isStillOn(openTab.identity))
            ) {
              await redirectOnce(openTab.identity, {
                tabId: openTab.tabId,
                hostname: openTab.host,
                error: `${LOOPBACK_NOT_ALLOWED_REASON}:${openTab.host}`,
              });
            }
          } catch (error) {
            logger.warn('[Monitor] No se pudo redirigir la pestaña de host local', {
              tabId: openTab.tabId,
              host: openTab.host,
              error: getErrorMessage(error),
            });
          }
        } else {
          allowed.push(openTab);
        }
      }
    }

    if (options.getLocalContentPolicyVerdict?.()?.decision === 'blocked') {
      for (const { id, url } of tabs) {
        if (typeof id !== 'number' || !url) continue;
        if (classifyLocalDocument(url) !== 'governed') continue;
        const identity = identify(id, url);
        if (!identity) continue;
        try {
          await redirectOnce(identity, {
            tabId: id,
            hostname: getLocalContentDisplayName(url),
            error: LOCAL_CONTENT_NOT_ALLOWED_REASON,
          });
        } catch (error) {
          logger.warn('[Monitor] No se pudo redirigir la pestaña de contenido local', {
            tabId: id,
            error: getErrorMessage(error),
          });
        }
      }
    }

    // Not awaited: the query can take up to its transport timeout.
    if (policyVersion === latestVersion) {
      disallowedHosts = disallowed;
      startEmbeddedOnlyPass(allowed, skipped);
    }
    return true;
  }

  async function refresh(force = false): Promise<boolean> {
    try {
      const versionResponse = await options.getPolicyVersion();
      if (!versionResponse.success) {
        logger.warn('[Monitor] No se pudo obtener la versión de política', {
          error: versionResponse.error,
        });
        return false;
      }

      const version = versionResponse.version ?? '';
      // A new version or a forced refresh (init, port ready) starts over.
      if (force || version !== latestVersion) repeats = 0;
      if (version !== latestVersion) {
        latestVersion = version;
        pass = null;
        // Back on the reconciled version: the pass dropped for the other one
        // never finished.
        unfinished = version === state.version;
      }
      if (!force && version === state.version) {
        await repeatEmbeddedOnlyPass();
        return true;
      }
      if (version !== state.version) await options.onPolicyVersionChange?.(version);

      let reconciled = false;
      try {
        reconciled = await reconcileOpenTabs(version);
      } finally {
        if (!reconciled) unfinished = true;
      }
      if (!reconciled) {
        return false;
      }

      state = { version };
      return true;
    } catch (error) {
      logger.warn('[Monitor] Fallo al reconciliar pestañas abiertas', {
        error: getErrorMessage(error),
      });
      return false;
    }
  }

  function startRefreshLoop(): void {
    if (refreshTimer) {
      clearInterval(refreshTimer);
    }
    refreshTimer = setInterval(() => {
      void refresh(false);
    }, TAB_RECONCILE_INTERVAL_MS);
  }

  async function init(): Promise<void> {
    for (let attempt = 0; attempt < TAB_RECONCILE_MAX_RETRIES; attempt++) {
      const ok = await refresh(true);
      if (ok) {
        return;
      }
      const delay = TAB_RECONCILE_INITIAL_RETRY_DELAY_MS * Math.pow(2, attempt);
      logger.warn('[Monitor] Reintentando reconciliación de pestañas', {
        attempt: attempt + 1,
        nextRetryMs: delay,
      });
      await new Promise<void>((resolve) => {
        setTimeout(resolve, delay);
      });
    }
    logger.error('[Monitor] No se pudo reconciliar pestañas tras reintentos', {
      maxRetries: TAB_RECONCILE_MAX_RETRIES,
    });
  }

  return { init, refresh, startRefreshLoop };
}
