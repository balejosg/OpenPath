/**
 * Keeps hosts that are only available because they were learned as page
 * dependencies (`embedded_only`) from being opened as top-level pages.
 *
 * The decision is taken on the response headers, so documents that are not
 * pages keep opening. The response is held for a bounded time; a later answer
 * replaces the tab if it is still on that navigation.
 *
 * Pages shown without response headers (service worker answer, back/forward
 * cache, Reader View) are examined when they commit.
 */
import { EMBEDDED_ONLY_NAVIGATION_ERROR } from './blocked-screen-contract.js';
import type { WebRequest } from 'webextension-polyfill';

import {
  classifyMainFrameResponse,
  type MainFrameResponseHeaders,
  type MainFrameResponseKind,
} from './main-frame-response-kind.js';
import type { NavigationState } from './navigation-state.js';
import {
  buildBlockedScreenRedirectUrl,
  extractHostname,
  isExtensionUrl,
  isReaderViewUrl,
  unwrapViewerUrl,
} from './path-blocking.js';

export const EMBEDDED_ONLY_HOLD_TIMEOUT_MS = 4000;
export const REDIRECT_IN_FLIGHT_TTL_MS = 4000;
export { EMBEDDED_ONLY_NAVIGATION_ERROR };

const MAX_DOCUMENT_KINDS_PER_TAB = 50;

export type DocumentKind = Exclude<MainFrameResponseKind, 'ignore'>;

export interface MainFrameHeadersDetails extends MainFrameResponseHeaders {
  tabId: number;
  requestId: string;
  url: string;
  originUrl?: string | undefined;
  documentUrl?: string | undefined;
}

export interface NavigationGuardDiagnostic {
  kind: 'navigation-guard';
  host: string;
  outcome: 'blocked' | 'late-blocked' | 'hold-timeout' | ShownPageOutcome;
  ms: number;
  tabId: number;
}

/** How a page that was already on screen got blocked. */
export type ShownPageOutcome = 'open-tab-blocked' | 'commit-blocked';

export interface ShownPage {
  tabId: number;
  /** As the tab reports it, `view-source:` or Reader View included. */
  url: string;
  hostname: string;
  outcome: ShownPageOutcome;
  /** When the policy was asked, for the diagnostic. */
  startedAt: number;
}

export interface EmbeddedOnlyNavigationGuardDeps {
  extensionOrigin: string;
  /** Resolves `null` when the answer is not available. */
  getNavigationPolicy: (
    hosts: string[]
  ) => Promise<ReadonlyMap<string, { embeddedOnly: boolean }> | null>;
  addBlockedDomain: (tabId: number, hostname: string, error: string, originUrl?: string) => void;
  saveBlockedPageContext: (tabId: number, hostname: string, originalUrl: string) => void;
  redirectToBlockedScreen: (context: {
    tabId: number;
    hostname: string;
    error: string;
    origin: string | null;
    /** The page being replaced is on screen; "back" must not return to it. */
    replaceHistoryEntry?: boolean;
  }) => Promise<void>;
  getCurrentTabUrl: (tabId: number) => Promise<string | null | undefined>;
  /** The preflight's per-tab state; dropped so it cannot redirect a second time. */
  navigationState: Pick<NavigationState, 'dispose'>;
  recordDiagnostic?: (event: NavigationGuardDiagnostic) => void;
  now?: () => number;
}

export interface EmbeddedOnlyNavigationGuard {
  /** `main_frame` requests only; every hop of a redirect chain. */
  handleBeforeRequest: (details: { tabId: number; requestId: string; url: string }) => void;
  /** `main_frame` responses only. */
  handleHeadersReceived: (details: MainFrameHeadersDetails) => Promise<WebRequest.BlockingResponse>;
  handleBeforeNavigate: (details: { tabId: number; frameId: number; url: string }) => void;
  handleCommitted: (details: {
    tabId: number;
    frameId: number;
    url: string;
    transitionQualifiers?: readonly string[] | undefined;
  }) => void;
  /** The page changed its URL without loading another document. */
  handleHistoryStateUpdated: (details: { tabId: number; frameId: number; url: string }) => void;
  /**
   * The request completed or failed. A backstop: the queries of a request remove
   * themselves when they settle.
   */
  handleRequestFinished: (details: { requestId: string }) => void;
  /**
   * Someone else is already showing the blocked screen in this tab. Returns how
   * to take the note back if that redirect fails.
   */
  noteBlockedScreenRedirect: (tabId: number) => () => void;
  /** True while the blocked screen is on its way to this tab. */
  isRedirecting: (tabId: number) => boolean;
  /** True while the response of the tab's current navigation is held. */
  isHoldingResponse: (tabId: number) => boolean;
  /** Replaces a page on screen; `false` if the tab is already being redirected. */
  blockShownPage: (page: ShownPage) => Promise<boolean>;
  /** Called whenever a query to the policy fails: nothing was decided. */
  onQueryFailure: (listener: () => void) => void;
  disposeTab: (tabId: number) => void;
  /**
   * The kind of the document the tab shows, when it reports this URL;
   * `undefined` when in doubt. Before the tab commits anything, what the
   * response headers for the URL announced.
   */
  getDocumentKind: (tabId: number, url: string) => DocumentKind | undefined;
  getDebugState: () => { pendingQueries: number; tabs: number };
}

interface Navigation {
  requestId: string;
  /** Every hop URL, without fragment. */
  urls: Set<string>;
  decidedUrls: Set<string>;
  /** URLs whose headers arrived and whose verdict has not. */
  awaitingUrls: Set<string>;
  /** What the response headers announced for each URL answered. */
  kinds: Map<string, DocumentKind>;
  holding: boolean;
  committed: boolean;
  /** The blocked screen is already on its way. */
  blocked: boolean;
}

interface TabState {
  navigation: Navigation | null;
  /** Inner URL while the tab is loading `view-source:`. */
  viewSourceUrl: string | null;
  /**
   * URLs that last committed as a document, for commits without a request
   * (history cache).
   */
  documentUrls: Set<string>;
  /** The committed document, under the URL the tab reports for it. */
  shown: { key: string; kind: DocumentKind } | null;
  /** When the blocked screen was sent (epoch ms); expires after REDIRECT_IN_FLIGHT_TTL_MS. */
  redirectedAt: number | null;
  /**
   * The commit check still entitled to act, named by its page. Dropped when a
   * navigation elsewhere starts: the tab reports the old URL until that commits.
   */
  commitCheck: { key: string } | null;
}

interface Target {
  navigation: Navigation;
  hostname: string;
  details: MainFrameHeadersDetails;
}

/** The URL of the page shown, without fragment, as both event families name it. */
function documentKey(url: string): string {
  const inner = unwrapViewerUrl(url);
  const fragment = inner.indexOf('#');
  return fragment === -1 ? inner : inner.slice(0, fragment);
}

function isWebUrl(url: string | undefined): url is string {
  return url !== undefined && /^https?:\/\//i.test(url);
}

export function createEmbeddedOnlyNavigationGuard(
  deps: EmbeddedOnlyNavigationGuardDeps
): EmbeddedOnlyNavigationGuard {
  const now = deps.now ?? ((): number => Date.now());
  const tabs = new Map<number, TabState>();
  /** Recently closed tab IDs so a late commit cannot recreate zombie state. */
  const disposedTabs = new Set<number>();
  const MAX_DISPOSED_TABS = 256;
  /** In-flight queries by `requestId|host`. Verdicts are never cached. */
  const queries = new Map<string, Promise<boolean | null>>();
  let queryFailed: () => void = () => undefined;

  function tabState(tabId: number): TabState {
    let state = tabs.get(tabId);
    if (!state) {
      state = {
        navigation: null,
        viewSourceUrl: null,
        documentUrls: new Set(),
        shown: null,
        redirectedAt: null,
        commitCheck: null,
      };
      tabs.set(tabId, state);
    }
    return state;
  }

  function isTabRedirecting(state: TabState | undefined): boolean {
    if (state?.redirectedAt === undefined || state.redirectedAt === null) {
      return false;
    }
    if (now() - state.redirectedAt >= REDIRECT_IN_FLIGHT_TTL_MS) {
      state.redirectedAt = null;
      return false;
    }
    return true;
  }

  function trackRequest(tabId: number, requestId: string, url: string): Navigation {
    disposedTabs.delete(tabId);
    const state = tabState(tabId);
    if (state.navigation?.requestId !== requestId) {
      state.navigation = {
        requestId,
        urls: new Set(),
        decidedUrls: new Set(),
        awaitingUrls: new Set(),
        kinds: new Map(),
        holding: false,
        committed: false,
        blocked: false,
      };
      if (!isExtensionUrl(url)) {
        state.redirectedAt = null;
      }
    }
    state.navigation.urls.add(documentKey(url));
    return state.navigation;
  }

  function isCurrent(tabId: number, navigation: Navigation): boolean {
    return tabs.get(tabId)?.navigation === navigation;
  }

  /** The committed document takes the URL the tab reports for it. */
  function rememberKind(state: TabState, key: string, kind: DocumentKind): void {
    const { documentUrls } = state;
    documentUrls.delete(key);
    if (kind === 'page') {
      return;
    }
    documentUrls.add(key);
    for (const oldest of documentUrls) {
      if (documentUrls.size <= MAX_DOCUMENT_KINDS_PER_TAB) {
        break;
      }
      documentUrls.delete(oldest);
    }
  }

  function shownKind(tabId: number, url: string): DocumentKind | undefined {
    const state = tabs.get(tabId);
    const key = documentKey(url);
    if (!state?.shown) {
      return state?.navigation?.kinds.get(key);
    }
    return state.shown.key === key ? state.shown.kind : undefined;
  }

  function askPolicy(
    hostname: string
  ): ReturnType<EmbeddedOnlyNavigationGuardDeps['getNavigationPolicy']> {
    return deps.getNavigationPolicy([hostname]).catch((error: unknown) => {
      queryFailed();
      throw error;
    });
  }

  /** `null` when there is no verdict. */
  function queryEmbeddedOnly(requestId: string, hostname: string): Promise<boolean | null> {
    const key = `${requestId}|${hostname}`;
    const pending = queries.get(key);
    if (pending) {
      return pending;
    }
    const query: Promise<boolean | null> = askPolicy(hostname)
      .then(
        (results) => (results ? results.get(hostname)?.embeddedOnly === true : null),
        () => null
      )
      .finally(() => {
        if (queries.get(key) === query) {
          queries.delete(key);
        }
      });
    queries.set(key, query);
    return query;
  }

  function report(
    tabId: number,
    host: string,
    outcome: NavigationGuardDiagnostic['outcome'],
    startedAt: number
  ): void {
    deps.recordDiagnostic?.({
      kind: 'navigation-guard',
      host,
      outcome,
      ms: Math.max(0, now() - startedAt),
      tabId,
    });
  }

  function webOriginUrl({ originUrl, documentUrl }: MainFrameHeadersDetails): string | undefined {
    const source = originUrl ?? documentUrl;
    return isWebUrl(source) ? source : undefined;
  }

  /** The origin host shown on the blocked screen. */
  function originHost(details: MainFrameHeadersDetails): string | null {
    const originUrl = webOriginUrl(details);
    return originUrl ? extractHostname(originUrl) : null;
  }

  /** The bookkeeping of a block of what the tab is loading or showing. */
  function recordBlock(tabId: number, hostname: string, url: string, originUrl?: string): void {
    tabState(tabId).redirectedAt = now();
    deps.addBlockedDomain(tabId, hostname, EMBEDDED_ONLY_NAVIGATION_ERROR, originUrl);
    deps.saveBlockedPageContext(tabId, hostname, url);
    deps.navigationState.dispose(tabId);
  }

  /** Only for the tab's current navigation. */
  function recordNavigationBlock({ navigation, hostname, details }: Target): void {
    navigation.blocked = true;
    recordBlock(details.tabId, hostname, details.url, webOriginUrl(details));
  }

  async function blockShownPage(page: ShownPage): Promise<boolean> {
    const { tabId, url, hostname, outcome, startedAt } = page;
    const state = tabState(tabId);
    if (isTabRedirecting(state)) {
      return false;
    }
    // A newer load in flight is another navigation, decided on its own.
    const matchedNavigation = state.navigation?.urls.has(documentKey(url))
      ? state.navigation
      : null;
    const previousBlocked = matchedNavigation?.blocked === true;
    if (matchedNavigation) {
      matchedNavigation.blocked = true;
    }
    recordBlock(tabId, hostname, url);
    report(tabId, hostname, outcome, startedAt);
    try {
      await deps.redirectToBlockedScreen({
        tabId,
        hostname,
        error: EMBEDDED_ONLY_NAVIGATION_ERROR,
        origin: null,
        replaceHistoryEntry: true,
      });
    } catch (error) {
      state.redirectedAt = null;
      if (matchedNavigation) {
        matchedNavigation.blocked = previousBlocked;
      }
      throw error;
    }
    return true;
  }

  /** For a page shown without response headers; nothing can be held here. */
  async function checkCommittedPage(state: TabState, tabId: number, url: string): Promise<void> {
    const hostname = extractHostname(url);
    if (!hostname || shownKind(tabId, url) === 'document') {
      return;
    }
    const startedAt = now();
    const check = { key: documentKey(url) };
    state.commitCheck = check;
    try {
      const results = await askPolicy(hostname);
      if (results?.get(hostname)?.embeddedOnly !== true) {
        return;
      }
      const currentUrl = await deps.getCurrentTabUrl(tabId);
      if (state.commitCheck !== check || tabs.get(tabId) !== state) {
        return;
      }
      // By host: history.pushState and replaceState do not leave the page.
      if (
        !currentUrl ||
        extractHostname(currentUrl) !== hostname ||
        shownKind(tabId, currentUrl) === 'document'
      ) {
        return;
      }
      await blockShownPage({ tabId, url, hostname, outcome: 'commit-blocked', startedAt });
    } catch {
      // No answer, a closed tab, or a failed redirect (logged by the redirect).
    }
  }

  function showInTab({ navigation, hostname, details }: Target): void {
    void deps
      .redirectToBlockedScreen({
        tabId: details.tabId,
        hostname,
        error: EMBEDDED_ONLY_NAVIGATION_ERROR,
        origin: originHost(details),
        replaceHistoryEntry: true,
      })
      .catch(() => {
        const currentState = tabs.get(details.tabId);
        if (currentState?.navigation === navigation) {
          navigation.blocked = false;
          currentState.redirectedAt = null;
        }
        // Already logged by the redirect itself.
      });
  }

  /** `current`: the tab has not moved on to a newer navigation. */
  function blockHeldResponse(target: Target, current: boolean): WebRequest.BlockingResponse {
    const { navigation, hostname, details } = target;
    const viewSourceUrl = tabs.get(details.tabId)?.viewSourceUrl;
    // A header redirect of a view-source load ends in about:blank on ESR.
    if (viewSourceUrl && navigation.urls.has(viewSourceUrl)) {
      if (current) {
        showInTab(target);
      }
      return { cancel: true };
    }
    return {
      redirectUrl: buildBlockedScreenRedirectUrl({
        extensionOrigin: deps.extensionOrigin,
        hostname,
        error: EMBEDDED_ONLY_NAVIGATION_ERROR,
        origin: originHost(details),
      }),
    };
  }

  function applyLateVerdict(target: Target, embeddedOnly: boolean | null, startedAt: number): void {
    const { navigation, details } = target;
    if (embeddedOnly === null || !isCurrent(details.tabId, navigation) || navigation.blocked) {
      return;
    }
    navigation.decidedUrls.add(documentKey(details.url));
    if (embeddedOnly) {
      recordNavigationBlock(target);
      showInTab(target);
      report(details.tabId, target.hostname, 'late-blocked', startedAt);
    }
  }

  async function decidePage(target: Target): Promise<WebRequest.BlockingResponse> {
    const { navigation, hostname, details } = target;
    const startedAt = now();
    const key = documentKey(details.url);
    navigation.awaitingUrls.add(key);
    navigation.holding = true;
    const query = queryEmbeddedOnly(details.requestId, hostname);
    let timer: ReturnType<typeof setTimeout> | undefined;
    const expired = new Promise<'expired'>((resolve) => {
      timer = setTimeout(() => {
        resolve('expired');
      }, EMBEDDED_ONLY_HOLD_TIMEOUT_MS);
    });
    const verdict = await Promise.race([query, expired]);
    clearTimeout(timer);
    navigation.holding = false;

    if (verdict === 'expired') {
      report(details.tabId, hostname, 'hold-timeout', startedAt);
      void query.then((late) => {
        navigation.awaitingUrls.delete(key);
        applyLateVerdict(target, late, startedAt);
      });
      return {};
    }
    navigation.awaitingUrls.delete(key);
    if (verdict === null) {
      return {};
    }
    navigation.decidedUrls.add(key);
    if (!verdict || navigation.blocked) {
      return {};
    }
    // A superseded load stays blocked, but the tab's record belongs to the newer
    // navigation: the user never saw this block.
    const current = isCurrent(details.tabId, navigation);
    if (current) {
      recordNavigationBlock(target);
      report(details.tabId, hostname, 'blocked', startedAt);
    }
    return blockHeldResponse(target, current);
  }

  return {
    handleBeforeRequest: ({ tabId, requestId, url }): void => {
      if (tabId >= 0) {
        trackRequest(tabId, requestId, url);
      }
    },
    handleHeadersReceived: async (details): Promise<WebRequest.BlockingResponse> => {
      const kind = classifyMainFrameResponse(details);
      if (details.tabId < 0 || kind === 'ignore') {
        return {};
      }
      const navigation = trackRequest(details.tabId, details.requestId, details.url);
      navigation.kinds.set(documentKey(details.url), kind);
      if (kind === 'document') {
        navigation.decidedUrls.add(documentKey(details.url));
        return {};
      }
      const hostname = extractHostname(details.url);
      return hostname ? await decidePage({ navigation, hostname, details }) : {};
    },
    handleBeforeNavigate: ({ tabId, frameId, url }): void => {
      if (frameId !== 0 || tabId < 0) {
        return;
      }
      disposedTabs.delete(tabId);
      const state = tabState(tabId);
      const key = documentKey(url);
      state.viewSourceUrl = /^view-source:/i.test(url) ? key : null;
      if (state.commitCheck?.key !== key) {
        state.commitCheck = null;
      }
      // Firefox repeats the event for a load in progress, and may deliver it
      // after the request events: only another URL, or anything once the page
      // committed, is a newer navigation.
      if (state.navigation && (state.navigation.committed || !state.navigation.urls.has(key))) {
        state.navigation = null;
      }
      if (!state.navigation && !isExtensionUrl(url)) {
        state.redirectedAt = null;
      }
    },
    handleCommitted: ({ tabId, frameId, url, transitionQualifiers }): void => {
      if (frameId !== 0 || tabId < 0) {
        return;
      }
      if (isExtensionUrl(url)) {
        deps.navigationState.dispose(tabId);
        const existing = tabs.get(tabId);
        if (existing) {
          existing.navigation = null;
          existing.redirectedAt = null;
        }
        return;
      }
      if (!tabs.has(tabId) && disposedTabs.has(tabId)) {
        return;
      }
      const state = tabState(tabId);
      const key = documentKey(url);
      const readerView = isReaderViewUrl(url);
      let navigation = state.navigation?.urls.has(key) ? state.navigation : null;
      // "Back" during a load of the same URL restores the page from history:
      // that load, still unanswered, is not the one committing. Its error comes
      // too late to say so. Accepted limit: a history commit that a service worker
      // answers without headers takes the remembered kind of the URL.
      if (
        navigation &&
        transitionQualifiers?.includes('forward_back') &&
        !navigation.kinds.has(key)
      ) {
        navigation = state.navigation = null;
      }
      if (!navigation?.blocked) {
        state.redirectedAt = null;
      }
      // A load is what its own headers say; without one, what the URL was.
      // Reader View fetches the article itself: no headers speak for it.
      const remembered = state.documentUrls.has(key) ? 'document' : 'page';
      const kind = readerView
        ? 'page'
        : navigation
          ? (navigation.kinds.get(key) ?? 'page')
          : remembered;
      state.shown = { key, kind };
      if (!readerView) {
        rememberKind(state, key, kind);
      }
      // Headers seen for this load: decided, or a late answer will decide it.
      let examined = false;
      if (navigation) {
        navigation.committed = true;
        examined =
          !readerView && (navigation.decidedUrls.has(key) || navigation.awaitingUrls.has(key));
      }
      if (!examined && !isTabRedirecting(state) && isWebUrl(unwrapViewerUrl(url))) {
        void checkCommittedPage(state, tabId, url);
      }
    },
    handleHistoryStateUpdated: ({ tabId, frameId, url }): void => {
      const state = tabs.get(tabId);
      if (frameId !== 0 || !state) {
        return;
      }
      // The document on screen stays: its new URL takes its kind.
      const kind = state.shown?.kind ?? 'page';
      const key = documentKey(url);
      state.shown = { key, kind };
      rememberKind(state, key, kind);
    },
    handleRequestFinished: ({ requestId }): void => {
      for (const key of queries.keys()) {
        if (key.startsWith(`${requestId}|`)) {
          queries.delete(key);
        }
      }
    },
    noteBlockedScreenRedirect: (tabId): (() => void) => {
      const state = tabs.get(tabId);
      if (!state) {
        return () => undefined;
      }
      const { navigation, redirectedAt: previousRedirectedAt } = state;
      const previousBlocked = navigation?.blocked === true;
      state.redirectedAt = now();
      if (navigation) {
        navigation.blocked = true;
      }
      return () => {
        state.redirectedAt = previousRedirectedAt;
        if (navigation) {
          navigation.blocked = previousBlocked;
        }
      };
    },
    isRedirecting: (tabId): boolean => isTabRedirecting(tabs.get(tabId)),
    isHoldingResponse: (tabId): boolean => tabs.get(tabId)?.navigation?.holding === true,
    blockShownPage,
    onQueryFailure: (listener): void => {
      queryFailed = listener;
    },
    disposeTab: (tabId): void => {
      tabs.delete(tabId);
      disposedTabs.delete(tabId);
      disposedTabs.add(tabId);
      for (const oldest of disposedTabs) {
        if (disposedTabs.size <= MAX_DISPOSED_TABS) {
          break;
        }
        disposedTabs.delete(oldest);
      }
    },
    getDocumentKind: shownKind,
    getDebugState: (): { pendingQueries: number; tabs: number } => ({
      pendingQueries: queries.size,
      tabs: tabs.size,
    }),
  };
}
