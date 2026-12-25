import { describe, test } from 'node:test';
import assert from 'node:assert/strict';
import type { Browser, WebRequest } from 'webextension-polyfill';

import {
  registerBackgroundListeners,
  resolveLocalRuntimeDependencySoftTimeoutMs,
  type RuntimeDependencyCancellationContext,
} from '../src/lib/background-listeners.js';
import {
  createEmbeddedOnlyNavigationGuard,
  type EmbeddedOnlyNavigationGuard,
} from '../src/lib/embedded-only-navigation-guard.js';
import { createNavigationState, type NavigationState } from '../src/lib/navigation-state.js';

interface BlockedScreenContext {
  tabId: number;
  hostname: string;
  error: string;
  origin: string | null;
}

interface ConfirmBlockedScreenContext extends BlockedScreenContext {
  url: string;
}

type WebRequestErrorListener = (details: WebRequest.OnErrorOccurredDetailsType) => void;
type WebRequestBeforeListener = (details: WebRequest.OnBeforeRequestDetailsType) => unknown;
type EvaluateBlockedPath = Parameters<typeof registerBackgroundListeners>[0]['evaluateBlockedPath'];
type EvaluateBlockedSubdomain = Parameters<
  typeof registerBackgroundListeners
>[0]['evaluateBlockedSubdomain'];
type WebNavigationBeforeListener = (details: {
  frameId: number;
  tabId: number;
  url: string;
}) => void;
type WebNavigationErrorListener = (details: {
  error: string;
  frameId: number;
  tabId: number;
  url: string;
}) => void;

function waitForAsyncListeners(): Promise<void> {
  return new Promise((resolve) => {
    setTimeout(resolve, 0);
  });
}

function waitForMs(ms: number): Promise<void> {
  return new Promise((resolve) => {
    setTimeout(resolve, ms);
  });
}

async function hasPromiseResolved(promise: Promise<unknown>): Promise<boolean> {
  const pendingMarker = Symbol('pending');
  const result = await Promise.race([promise, waitForAsyncListeners().then(() => pendingMarker)]);
  return result !== pendingMarker;
}

function createListenerHarness(
  options: {
    confirmBlockedScreenNavigation?: (
      context: ConfirmBlockedScreenContext
    ) => Promise<boolean | { blocked: boolean; portalRecoveryEligible?: boolean }>;
    currentTabUrl?: string | null;
    evaluateBlockedPath?: EvaluateBlockedPath;
    evaluateBlockedSubdomain?: EvaluateBlockedSubdomain;
    handleRuntimeMessage?: (message: unknown, sender: unknown) => unknown;
    recoverCaptivePortalNavigation?: (context: ConfirmBlockedScreenContext) => Promise<boolean>;
    redirectFailure?: Error;
    allowLocalRuntimeDependency?: (input: {
      anchorHost: string;
      dependencyHost: string;
      requestType: string;
    }) => Promise<unknown>;
    localRuntimeDependencyTimeoutMs?: number;
    recordDependencyObservationEvent?: Parameters<
      typeof registerBackgroundListeners
    >[0]['recordDependencyObservationEvent'];
    getLoopbackPolicyVerdict?: () => {
      decision: 'allowed' | 'blocked';
      reason: string;
      version: string;
    } | null;
    getLocalContentPolicyVerdict?: () => {
      decision: 'allowed' | 'blocked';
      reason: string;
      version: string;
    } | null;
    waitForLocalContentPolicyVerdict?: () => Promise<{
      decision: 'allowed' | 'blocked';
      reason: string;
      version: string;
    } | null>;
    prewarmNativeTransport?: () => void;
    shouldCancelPendingRuntimeDependency?: () => boolean;
    usesPersistentBudgets?: () => boolean;
    embeddedOnlyNavigationGuard?: EmbeddedOnlyNavigationGuard;
    navigationState?: NavigationState;
  } = {}
): {
  clearedTabs: number[];
  headersRegistration: { filter: unknown; extraInfoSpec: unknown }[];
  completedFilters: unknown[];
  webRequestHeaders: ((details: unknown) => unknown) | null;
  webRequestCompleted: ((details: unknown) => void) | null;
  historyStateUpdated: ((details: unknown) => void) | null;
  tabRemoved: ((tabId: number) => void) | null;
  addedBlocks: BlockedScreenContext[];
  autoAllowCalls: unknown[];
  cancelledRuntimeDependencies: RuntimeDependencyCancellationContext[];
  releasedRuntimeDependencies: RuntimeDependencyCancellationContext[];
  localRuntimeDependencyCalls: unknown[];
  beforeRequestFilters: unknown[];
  confirmCalls: ConfirmBlockedScreenContext[];
  mainFrameNavigations: { tabId: number; url: string }[];
  mainFrameRequests: { tabId: number; url: string; method?: string }[];
  navigationCommits: { tabId: number; url: string }[];
  redirects: BlockedScreenContext[];
  runtimeMessage:
    | ((message: unknown, sender: unknown, sendResponse: (response: unknown) => void) => unknown)
    | null;
  webRequestBefore: WebRequestBeforeListener | null;
  webNavigationBefore: WebNavigationBeforeListener | null;
  webNavigationCommitted:
    | ((details: { frameId: number; tabId: number; url: string }) => void)
    | null;
  webNavigationError: WebNavigationErrorListener | null;
  webRequestError: WebRequestErrorListener | null;
} {
  const addedBlocks: BlockedScreenContext[] = [];
  const autoAllowCalls: unknown[] = [];
  const localRuntimeDependencyCalls: unknown[] = [];
  const beforeRequestFilters: unknown[] = [];
  const confirmCalls: ConfirmBlockedScreenContext[] = [];
  const redirects: BlockedScreenContext[] = [];
  const cancelledRuntimeDependencies: RuntimeDependencyCancellationContext[] = [];
  const releasedRuntimeDependencies: RuntimeDependencyCancellationContext[] = [];
  const mainFrameNavigations: { tabId: number; url: string }[] = [];
  const mainFrameRequests: { tabId: number; url: string; method?: string }[] = [];
  const navigationCommits: { tabId: number; url: string }[] = [];
  const clearedTabs: number[] = [];
  const headersRegistration: { filter: unknown; extraInfoSpec: unknown }[] = [];
  const completedFilters: unknown[] = [];
  let webRequestHeaders: ((details: unknown) => unknown) | null = null;
  let webRequestCompleted: ((details: unknown) => void) | null = null;
  let historyStateUpdated: ((details: unknown) => void) | null = null;
  let tabRemoved: ((tabId: number) => void) | null = null;
  let webRequestBefore: WebRequestBeforeListener | null = null;
  let webRequestError: WebRequestErrorListener | null = null;
  let webNavigationBefore: WebNavigationBeforeListener | null = null;
  let webNavigationCommitted:
    | ((details: { frameId: number; tabId: number; url: string }) => void)
    | null = null;
  let webNavigationError: WebNavigationErrorListener | null = null;
  let runtimeMessage:
    | ((message: unknown, sender: unknown, sendResponse: (response: unknown) => void) => unknown)
    | null = null;

  const browser = {
    webRequest: {
      onBeforeRequest: {
        addListener: (listener: WebRequestBeforeListener, filter: unknown) => {
          webRequestBefore = listener;
          beforeRequestFilters.push(filter);
        },
      },
      onErrorOccurred: {
        addListener: (listener: WebRequestErrorListener) => {
          webRequestError = listener;
        },
      },
      onHeadersReceived: {
        addListener: (
          listener: (details: unknown) => unknown,
          filter: unknown,
          extraInfoSpec: unknown
        ) => {
          webRequestHeaders = listener;
          headersRegistration.push({ filter, extraInfoSpec });
        },
      },
      onCompleted: {
        addListener: (listener: (details: unknown) => void, filter: unknown) => {
          webRequestCompleted = listener;
          completedFilters.push(filter);
        },
      },
    },
    webNavigation: {
      onBeforeNavigate: {
        addListener: (listener: WebNavigationBeforeListener) => {
          webNavigationBefore = listener;
        },
      },
      onCommitted: {
        addListener: (
          listener: (details: { frameId: number; tabId: number; url: string }) => void
        ) => {
          webNavigationCommitted = listener;
        },
      },
      onErrorOccurred: {
        addListener: (listener: WebNavigationErrorListener) => {
          webNavigationError = listener;
        },
      },
      onHistoryStateUpdated: {
        addListener: (listener: (details: unknown) => void) => {
          historyStateUpdated = listener;
        },
      },
    },
    runtime: {
      getURL: (path: string) => `moz-extension://unit-test/${path}`,
      onMessage: {
        addListener: (listener: unknown): void => {
          runtimeMessage = listener as (
            message: unknown,
            sender: unknown,
            sendResponse: (response: unknown) => void
          ) => unknown;
        },
      },
    },
    tabs: {
      get: () =>
        Promise.resolve({
          id: 1,
          url: options.currentTabUrl ?? undefined,
        }),
      onRemoved: {
        addListener: (listener: (tabId: number) => void) => {
          tabRemoved = listener;
        },
      },
    },
  } as unknown as Browser;

  const listenerOptions = {
    addBlockedDomain: (tabId: number, hostname: string, error: string, origin?: string | null) => {
      addedBlocks.push({
        tabId,
        hostname,
        error,
        origin: origin ?? null,
      });
    },
    browser,
    clearTabRuntimeState: (tabId: number) => {
      clearedTabs.push(tabId);
    },
    ...(options.embeddedOnlyNavigationGuard
      ? { embeddedOnlyNavigationGuard: options.embeddedOnlyNavigationGuard }
      : {}),
    ...(options.navigationState ? { navigationState: options.navigationState } : {}),
    disposeTab: () => undefined,
    evaluateBlockedPath:
      options.evaluateBlockedPath ?? ((): ReturnType<EvaluateBlockedPath> => null),
    evaluateBlockedSubdomain:
      options.evaluateBlockedSubdomain ?? ((): ReturnType<EvaluateBlockedSubdomain> => null),
    evaluateAllowedPath: (): null => null,
    allowLocalRuntimeDependency: async (input) => {
      localRuntimeDependencyCalls.push(input);
      return options.allowLocalRuntimeDependency
        ? await options.allowLocalRuntimeDependency(input)
        : { success: true, runtimeDependencyState: 'ready' };
    },
    handleRuntimeMessage:
      options.handleRuntimeMessage ?? ((): Promise<undefined> => Promise.resolve(undefined)),
    ...(options.getLoopbackPolicyVerdict
      ? { getLoopbackPolicyVerdict: options.getLoopbackPolicyVerdict }
      : {}),
    ...(options.getLocalContentPolicyVerdict
      ? { getLocalContentPolicyVerdict: options.getLocalContentPolicyVerdict }
      : {}),
    ...(options.waitForLocalContentPolicyVerdict
      ? { waitForLocalContentPolicyVerdict: options.waitForLocalContentPolicyVerdict }
      : {}),
    ...(options.localRuntimeDependencyTimeoutMs !== undefined
      ? { localRuntimeDependencyTimeoutMs: options.localRuntimeDependencyTimeoutMs }
      : {}),
    ...(options.recordDependencyObservationEvent
      ? { recordDependencyObservationEvent: options.recordDependencyObservationEvent }
      : {}),
    ...(options.shouldCancelPendingRuntimeDependency
      ? { shouldCancelPendingRuntimeDependency: options.shouldCancelPendingRuntimeDependency }
      : {}),
    ...(options.usesPersistentBudgets
      ? { usesPersistentBudgets: options.usesPersistentBudgets }
      : {}),
    prewarmNativeTransport: () => {
      options.prewarmNativeTransport?.();
    },
    onRuntimeDependencyCancelled: (context: RuntimeDependencyCancellationContext): void => {
      cancelledRuntimeDependencies.push(context);
    },
    onRuntimeDependencyReleased: (context: RuntimeDependencyCancellationContext): void => {
      releasedRuntimeDependencies.push(context);
    },
    noteMainFrameNavigation: (context: { tabId: number; url: string }): void => {
      mainFrameNavigations.push(context);
    },
    noteMainFrameRequest: (context: { tabId: number; url: string; method?: string }): void => {
      mainFrameRequests.push(context);
    },
    noteNavigationCommitted: (context: { tabId: number; url: string }): void => {
      navigationCommits.push(context);
    },
    redirectToBlockedScreen: (context: BlockedScreenContext) => {
      redirects.push(context);
      return options.redirectFailure ? Promise.reject(options.redirectFailure) : Promise.resolve();
    },
    confirmBlockedScreenNavigation: async (context: ConfirmBlockedScreenContext) => {
      confirmCalls.push(context);
      return options.confirmBlockedScreenNavigation
        ? await options.confirmBlockedScreenNavigation(context)
        : false;
    },
    ...(options.recoverCaptivePortalNavigation
      ? { recoverCaptivePortalNavigation: options.recoverCaptivePortalNavigation }
      : {}),
  } as Parameters<typeof registerBackgroundListeners>[0] & {
    confirmBlockedScreenNavigation: (
      context: ConfirmBlockedScreenContext
    ) => Promise<boolean | { blocked: boolean; portalRecoveryEligible?: boolean }>;
  };

  registerBackgroundListeners(listenerOptions);

  return {
    clearedTabs,
    headersRegistration,
    completedFilters,
    get webRequestHeaders(): ((details: unknown) => unknown) | null {
      return webRequestHeaders;
    },
    get webRequestCompleted(): ((details: unknown) => void) | null {
      return webRequestCompleted;
    },
    get historyStateUpdated(): ((details: unknown) => void) | null {
      return historyStateUpdated;
    },
    get tabRemoved(): ((tabId: number) => void) | null {
      return tabRemoved;
    },
    addedBlocks,
    autoAllowCalls,
    localRuntimeDependencyCalls,
    beforeRequestFilters,
    confirmCalls,
    redirects,
    get webRequestBefore(): WebRequestBeforeListener | null {
      return webRequestBefore;
    },
    get runtimeMessage():
      | ((message: unknown, sender: unknown, sendResponse: (response: unknown) => void) => unknown)
      | null {
      return runtimeMessage;
    },
    cancelledRuntimeDependencies,
    releasedRuntimeDependencies,
    mainFrameNavigations,
    mainFrameRequests,
    navigationCommits,
    get webNavigationBefore(): WebNavigationBeforeListener | null {
      return webNavigationBefore;
    },
    get webNavigationCommitted():
      | ((details: { frameId: number; tabId: number; url: string }) => void)
      | null {
      return webNavigationCommitted;
    },
    get webNavigationError(): WebNavigationErrorListener | null {
      return webNavigationError;
    },
    get webRequestError(): WebRequestErrorListener | null {
      return webRequestError;
    },
  };
}

void describe('background listeners blocked-screen routing', () => {
  void test('returns runtime message promises while still supporting callback responses', async () => {
    const harness = createListenerHarness({
      handleRuntimeMessage: () => Promise.resolve({ success: true, id: 'request-1' }),
    });
    assert.ok(harness.runtimeMessage);

    const responses: unknown[] = [];
    const responsePromise = harness.runtimeMessage(
      { action: 'submitBlockedDomainRequest' },
      { tab: { id: 1 } },
      (response) => {
        responses.push(response);
      }
    );

    assert.equal(typeof (responsePromise as Promise<unknown>).then, 'function');
    assert.deepEqual(await responsePromise, { success: true, id: 'request-1' });
    await waitForAsyncListeners();
    assert.deepEqual(responses, [{ success: true, id: 'request-1' }]);
  });

  void test('does not auto-allow page resource candidates reported by content scripts', async () => {
    const harness = createListenerHarness();
    assert.ok(harness.runtimeMessage);

    const responses: unknown[] = [];
    const responsePromise = harness.runtimeMessage(
      {
        action: 'openpathPageResourceCandidate',
        kind: 'fetch',
        pageUrl: 'http://allowed.example/app',
        resourceUrl: 'http://api.allowed-cdn.example/data.json',
        tabId: 1,
      },
      { tab: { id: 9, url: 'http://allowed.example/fallback' } },
      (response) => {
        responses.push(response);
      }
    );

    assert.equal(typeof (responsePromise as Promise<unknown>).then, 'function');
    assert.equal(await responsePromise, undefined);
    await waitForAsyncListeners();
    assert.deepEqual(responses, [undefined]);
    assert.deepEqual(harness.autoAllowCalls, []);
  });

  void test('ignores page subresource candidate kinds in Firefox Core', async () => {
    const harness = createListenerHarness();
    assert.ok(harness.runtimeMessage);

    const candidates = [
      ['image', 'http://image.example/pixel.png', 'image'],
      ['script', 'http://script.example/asset.js', 'script'],
      ['stylesheet', 'http://style.example/site.css', 'stylesheet'],
      ['font', 'http://fonts.example/font.woff2', 'font'],
      ['xmlhttprequest', 'http://xhr.example/data.json', 'xmlhttprequest'],
      ['unknown', 'http://other.example/resource', 'other'],
    ] as const;

    for (const [kind, resourceUrl] of candidates) {
      harness.runtimeMessage(
        {
          action: 'openpathPageResourceCandidate',
          kind,
          pageUrl: 'http://allowed.example/app',
          resourceUrl,
          tabId: 3,
        },
        {},
        () => undefined
      );
    }

    await waitForAsyncListeners();
    assert.deepEqual(harness.autoAllowCalls, []);
  });

  void test('does not process malformed page resource candidates in Firefox Core', async () => {
    const harness = createListenerHarness();
    assert.ok(harness.runtimeMessage);

    const responses: unknown[] = [];
    harness.runtimeMessage(
      {
        action: 'openpathPageResourceCandidate',
        pageUrl: 'http://allowed.example/app',
        tabId: 1,
      },
      { tab: { id: 1 } },
      (response) => {
        responses.push(response);
      }
    );

    await waitForAsyncListeners();
    assert.deepEqual(responses, [undefined]);
    assert.deepEqual(harness.autoAllowCalls, []);
  });

  void test('registers request interception for all page resource types', () => {
    const harness = createListenerHarness();

    assert.ok(harness.webRequestBefore);
    assert.deepEqual(harness.beforeRequestFilters, [
      {
        urls: ['<all_urls>', 'ws://*/*', 'wss://*/*'],
      },
    ]);
  });

  void test('records browser dependency request and navigation observations when diagnostics are injected', () => {
    const recorded: unknown[] = [];
    const harness = createListenerHarness({
      recordDependencyObservationEvent: (event) => {
        recorded.push(event);
      },
    });

    assert.ok(harness.webRequestBefore);
    assert.ok(harness.webRequestError);
    assert.ok(harness.webNavigationBefore);
    assert.ok(harness.webNavigationError);

    harness.webRequestBefore({
      requestId: 'req-1',
      tabId: 4,
      frameId: 0,
      type: 'script',
      url: 'https://cdn.example.test/app.js',
      documentUrl: 'https://origin.example.test/app',
      originUrl: 'https://origin.example.test',
    } as WebRequest.OnBeforeRequestDetailsType);
    harness.webRequestError({
      requestId: 'req-2',
      tabId: 4,
      frameId: 0,
      type: 'xmlhttprequest',
      url: 'https://api.example.test/data.json',
      documentUrl: 'https://origin.example.test/app',
      originUrl: 'https://origin.example.test',
    } as WebRequest.OnErrorOccurredDetailsType);
    harness.webNavigationBefore({
      tabId: 4,
      frameId: 0,
      url: 'https://origin.example.test/app',
    });
    harness.webNavigationError({
      tabId: 4,
      frameId: 0,
      url: 'https://blocked.example.test/',
      error: 'NS_ERROR_UNKNOWN_HOST',
    });

    assert.deepEqual(recorded, [
      {
        source: 'webRequest.onBeforeRequest',
        tabId: 4,
        frameId: 0,
        requestId: 'req-1',
        type: 'script',
        anchorHost: 'origin.example.test',
        dependencyHost: 'cdn.example.test',
      },
      {
        source: 'webRequest.onErrorOccurred',
        tabId: 4,
        frameId: 0,
        requestId: 'req-2',
        type: 'xmlhttprequest',
        anchorHost: 'origin.example.test',
        dependencyHost: 'api.example.test',
      },
      {
        source: 'webNavigation.onBeforeNavigate',
        tabId: 4,
        frameId: 0,
        anchorHost: 'origin.example.test',
      },
      {
        source: 'webNavigation.onErrorOccurred',
        tabId: 4,
        frameId: 0,
        anchorHost: 'blocked.example.test',
      },
    ]);
  });

  void test('reports eligible page resources to the local dependency overlay without remote auto-allow', async () => {
    const harness = createListenerHarness({
      currentTabUrl: 'https://allowed.example/app',
    });
    assert.ok(harness.webRequestBefore);

    const result = harness.webRequestBefore({
      type: 'xmlhttprequest',
      tabId: 3,
      url: 'https://cdn.example/data.json',
      originUrl: 'https://allowed.example/app',
    } as WebRequest.OnBeforeRequestDetailsType);

    assert.ok(result instanceof Promise);
    assert.deepEqual(await result, {});
    assert.deepEqual(harness.autoAllowCalls, []);
    assert.deepEqual(harness.localRuntimeDependencyCalls, [
      {
        anchorHost: 'allowed.example',
        dependencyHost: 'cdn.example',
        requestType: 'xmlhttprequest',
      },
    ]);
  });

  void test('reports captive portal runtime observations through sanitized local dependency overlay', async () => {
    const nativePayloads: unknown[] = [];
    const harness = createListenerHarness({
      allowLocalRuntimeDependency: (input) => {
        nativePayloads.push(input);
        return Promise.resolve({ success: true });
      },
    });
    assert.ok(harness.runtimeMessage);

    const response = harness.runtimeMessage(
      {
        action: 'openpathCaptivePortalRuntimeDependency',
        anchorHost: 'wlogin.wedu-lab.test',
        dependencyHost: 'assets.wedu-lab.test',
        requestType: 'stylesheet',
        pageUrl: 'http://wlogin.wedu-lab.test/login?token=secret',
        resourceUrl: 'http://assets.wedu-lab.test/app.css?student=demo',
        cookie: 'session=secret',
        headers: { authorization: 'Bearer secret' },
        dom: '<input name="password" value="secret">',
      },
      { tab: { id: 9, url: 'http://nce.wedu.comunidad.madrid/' } },
      () => undefined
    );

    assert.equal(typeof (response as Promise<unknown>).then, 'function');
    assert.deepEqual(await response, { success: true });
    assert.deepEqual(nativePayloads, [
      {
        anchorHost: 'wlogin.wedu-lab.test',
        dependencyHost: 'assets.wedu-lab.test',
        requestType: 'stylesheet',
      },
    ]);
  });

  void test('allows eligible page resources through the local native dependency overlay only', async () => {
    const nativePayloads: unknown[] = [];
    const harness = createListenerHarness({
      allowLocalRuntimeDependency: (input) => {
        nativePayloads.push(input);
        return Promise.resolve({ success: true, runtimeDependencyState: 'ready' });
      },
    });
    assert.ok(harness.webNavigationBefore);
    assert.ok(harness.webRequestBefore);

    harness.webNavigationBefore({
      frameId: 0,
      tabId: 44,
      url: 'https://allowed.example/lesson?token=secret',
    });

    const result = harness.webRequestBefore({
      documentUrl: 'https://allowed.example/lesson?token=secret',
      originUrl: 'https://allowed.example',
      tabId: 44,
      type: 'script',
      url: 'https://cdn.example.net/assets/app.js?user=student',
    } as WebRequest.OnBeforeRequestDetailsType);

    assert.ok(result instanceof Promise);
    assert.deepEqual(await result, {});
    assert.deepEqual(nativePayloads, [
      {
        anchorHost: 'allowed.example',
        dependencyHost: 'cdn.example.net',
        requestType: 'script',
      },
    ]);
  });

  void test('never holds requests sent by the extension blocked page as page dependencies', () => {
    const harness = createListenerHarness({
      allowLocalRuntimeDependency: () => Promise.resolve({ success: true, queued: true }),
      shouldCancelPendingRuntimeDependency: () => true,
      usesPersistentBudgets: () => true,
    });
    assert.ok(harness.webNavigationBefore);
    assert.ok(harness.webRequestBefore);

    // The student opens a blocked site; the tab is then shown the extension's
    // blocked page, whose "request unblock" form POSTs to the request API.
    harness.webNavigationBefore({
      frameId: 0,
      tabId: 61,
      url: 'https://blocked-site.example/lesson',
    });
    const blockedPageUrl =
      'moz-extension://unit-test/blocked/blocked.html?domain=blocked-site.example';
    harness.webNavigationBefore({ frameId: 0, tabId: 61, url: blockedPageUrl });

    const result = harness.webRequestBefore({
      documentUrl: blockedPageUrl,
      originUrl: blockedPageUrl,
      tabId: 61,
      type: 'xmlhttprequest',
      url: 'https://api.example:3101/api/requests/submit',
    } as WebRequest.OnBeforeRequestDetailsType);

    assert.equal(result, undefined);
    assert.deepEqual(harness.localRuntimeDependencyCalls, []);
    assert.deepEqual(harness.cancelledRuntimeDependencies, []);
  });

  void test('never holds requests sent by a blocked screen shown inside an allowed page iframe', () => {
    const harness = createListenerHarness({
      allowLocalRuntimeDependency: () => Promise.resolve({ success: true, queued: true }),
    });
    assert.ok(harness.webNavigationBefore);
    assert.ok(harness.webRequestBefore);

    // The top frame stays on an allowed site, so it remains the tab anchor.
    harness.webNavigationBefore({ frameId: 0, tabId: 63, url: 'https://allowed.example/lesson' });
    const framedBlockedPageUrl =
      'moz-extension://unit-test/blocked/blocked.html?domain=embedded.example';

    const result = harness.webRequestBefore({
      documentUrl: framedBlockedPageUrl,
      frameId: 4,
      originUrl: framedBlockedPageUrl,
      tabId: 63,
      type: 'xmlhttprequest',
      url: 'https://api.example:3101/api/requests/submit',
    } as WebRequest.OnBeforeRequestDetailsType);

    assert.equal(result, undefined);
    assert.deepEqual(harness.localRuntimeDependencyCalls, []);
  });

  void test('drops the previous site as tab anchor once the top frame leaves http(s)', () => {
    const harness = createListenerHarness({
      allowLocalRuntimeDependency: () => Promise.resolve({ success: true, queued: true }),
    });
    assert.ok(harness.webNavigationBefore);
    assert.ok(harness.webNavigationCommitted);
    assert.ok(harness.webRequestBefore);

    harness.webNavigationBefore({ frameId: 0, tabId: 62, url: 'https://allowed.example/lesson' });
    // A webRequest redirect to a non-http document only reports the final URL
    // through onCommitted.
    harness.webNavigationCommitted({ frameId: 0, tabId: 62, url: 'file:///C:/Users/a/page.html' });

    const result = harness.webRequestBefore({
      documentUrl: 'file:///C:/Users/a/page.html',
      tabId: 62,
      type: 'script',
      url: 'https://cdn.example.net/assets/app.js',
    } as WebRequest.OnBeforeRequestDetailsType);

    assert.equal(result, undefined);
    assert.deepEqual(harness.localRuntimeDependencyCalls, []);
  });

  void test('soft-times out xhr dependency requests while native work continues in background', async () => {
    const nativePayloads: unknown[] = [];
    let resolveNativeCall!: () => void;
    const nativeCallReleased = new Promise<void>((resolve) => {
      resolveNativeCall = resolve;
    });
    let nativeCallFinished = false;
    const harness = createListenerHarness({
      allowLocalRuntimeDependency: async (input) => {
        nativePayloads.push(input);
        await nativeCallReleased;
        nativeCallFinished = true;
        return { success: true, queued: true };
      },
      localRuntimeDependencyTimeoutMs: 400,
    });
    assert.ok(harness.webRequestBefore);

    const startedAt = Date.now();
    const result = harness.webRequestBefore({
      documentUrl: 'https://www.reddit.com/r/openpath',
      originUrl: 'https://www.reddit.com',
      tabId: 44,
      type: 'xmlhttprequest',
      url: 'https://www.redditstatic.com/data.json',
    } as WebRequest.OnBeforeRequestDetailsType);

    assert.ok(result instanceof Promise);
    assert.deepEqual(await result, {});
    const elapsedMs = Date.now() - startedAt;
    assert.ok(
      elapsedMs >= 350,
      `expected xhr soft wait to respect the configured budget, got ${String(elapsedMs)}`
    );
    assert.ok(
      elapsedMs < 1200,
      `expected xhr soft wait below the bounded stall budget, got ${String(elapsedMs)}`
    );
    assert.equal(nativeCallFinished, false);
    assert.deepEqual(nativePayloads, [
      {
        anchorHost: 'www.reddit.com',
        dependencyHost: 'www.redditstatic.com',
        requestType: 'xmlhttprequest',
      },
    ]);

    resolveNativeCall();
    await waitForAsyncListeners();
    assert.equal(nativeCallFinished, true);
  });

  void test('releases dependency requests as soon as the native result is ready', async () => {
    const harness = createListenerHarness({
      allowLocalRuntimeDependency: async () => {
        await waitForMs(20);
        return { success: true, runtimeDependencyState: 'ready' };
      },
      localRuntimeDependencyTimeoutMs: 3000,
    });
    assert.ok(harness.webRequestBefore);

    const startedAt = Date.now();
    const result = harness.webRequestBefore({
      documentUrl: 'https://www.reddit.com/r/openpath',
      tabId: 44,
      type: 'xmlhttprequest',
      url: 'https://www.redditstatic.com/data.json',
    } as WebRequest.OnBeforeRequestDetailsType);

    assert.ok(result instanceof Promise);
    assert.deepEqual(await result, {});
    const elapsedMs = Date.now() - startedAt;
    assert.ok(
      elapsedMs >= 10,
      `expected the ready result to be observed, got ${String(elapsedMs)}`
    );
    assert.ok(
      elapsedMs < 1500,
      `expected early release before the soft timeout, got ${String(elapsedMs)}`
    );
  });

  void test('keeps waiting on queued dependencies instead of releasing them immediately', async () => {
    const harness = createListenerHarness({
      allowLocalRuntimeDependency: async () => {
        await waitForMs(20);
        return { success: true, queued: true };
      },
      localRuntimeDependencyTimeoutMs: 300,
    });
    assert.ok(harness.webRequestBefore);

    const startedAt = Date.now();
    const result = harness.webRequestBefore({
      documentUrl: 'https://www.reddit.com/r/openpath',
      tabId: 44,
      type: 'xmlhttprequest',
      url: 'https://www.redditstatic.com/data.json',
    } as WebRequest.OnBeforeRequestDetailsType);

    assert.ok(result instanceof Promise);
    assert.deepEqual(await result, {});
    const elapsedMs = Date.now() - startedAt;
    assert.ok(
      elapsedMs >= 250,
      `expected queued dependency to wait for the soft timeout, got ${String(elapsedMs)}`
    );
    assert.ok(elapsedMs < 1500, `expected bounded soft wait, got ${String(elapsedMs)}`);
  });

  void test('reports a budget release (not a cancellation) while the port is connecting', async () => {
    const harness = createListenerHarness({
      allowLocalRuntimeDependency: async () => {
        await waitForMs(20);
        return { success: true, queued: true };
      },
      localRuntimeDependencyTimeoutMs: 200,
      usesPersistentBudgets: () => true,
      shouldCancelPendingRuntimeDependency: () => false,
    });
    assert.ok(harness.webRequestBefore);

    const result = harness.webRequestBefore({
      documentUrl: 'https://www.reddit.com/',
      tabId: 7,
      type: 'stylesheet',
      url: 'https://www.redditstatic.com/shreddit/styles.css',
    } as WebRequest.OnBeforeRequestDetailsType);

    assert.ok(result instanceof Promise);
    assert.deepEqual(await result, {});
    assert.deepEqual(harness.cancelledRuntimeDependencies, []);
    assert.equal(harness.releasedRuntimeDependencies.length, 1);
    const released = harness.releasedRuntimeDependencies[0];
    assert.ok(released);
    assert.equal(released.dependencyHost, 'www.redditstatic.com');
    assert.equal(released.documentUrl, 'https://www.reddit.com/');
  });

  void test('releases denied dependencies without waiting for the soft timeout', async () => {
    const harness = createListenerHarness({
      allowLocalRuntimeDependency: async () => {
        await waitForMs(20);
        return { success: false, error: 'Protected host' };
      },
      localRuntimeDependencyTimeoutMs: 3000,
    });
    assert.ok(harness.webRequestBefore);

    const startedAt = Date.now();
    const result = harness.webRequestBefore({
      documentUrl: 'https://www.reddit.com/r/openpath',
      tabId: 44,
      type: 'xmlhttprequest',
      url: 'https://www.redditstatic.com/data.json',
    } as WebRequest.OnBeforeRequestDetailsType);

    assert.ok(result instanceof Promise);
    assert.deepEqual(await result, {});
    const elapsedMs = Date.now() - startedAt;
    assert.ok(
      elapsedMs < 1500,
      `expected denied dependency to fail fast, got ${String(elapsedMs)}`
    );
  });

  void test('uses shorter soft waits for images than render-blocking dependencies', async () => {
    const nativePayloads: unknown[] = [];
    let resolveNativeCalls!: () => void;
    const nativeCallsReleased = new Promise<void>((resolve) => {
      resolveNativeCalls = resolve;
    });
    const harness = createListenerHarness({
      allowLocalRuntimeDependency: async (input) => {
        nativePayloads.push(input);
        await nativeCallsReleased;
        return { success: true };
      },
    });
    assert.ok(harness.webRequestBefore);

    const scriptResult = harness.webRequestBefore({
      documentUrl: 'https://www.reddit.com/r/openpath',
      tabId: 44,
      type: 'script',
      url: 'https://www.redditstatic.com/app.js',
    } as WebRequest.OnBeforeRequestDetailsType);
    const imageResult = harness.webRequestBefore({
      documentUrl: 'https://www.reddit.com/r/openpath',
      tabId: 44,
      type: 'image',
      url: 'https://emoji.redditmedia.com/icon.png',
    } as WebRequest.OnBeforeRequestDetailsType);

    assert.ok(scriptResult instanceof Promise);
    assert.ok(imageResult instanceof Promise);
    await waitForAsyncListeners();
    assert.deepEqual(nativePayloads, [
      {
        anchorHost: 'www.reddit.com',
        dependencyHost: 'www.redditstatic.com',
        requestType: 'script',
      },
      {
        anchorHost: 'www.reddit.com',
        dependencyHost: 'emoji.redditmedia.com',
        requestType: 'image',
      },
    ]);

    await waitForMs(5_200);
    assert.equal(await hasPromiseResolved(imageResult), true);
    assert.equal(await hasPromiseResolved(scriptResult), false);

    await waitForMs(1_000);
    assert.equal(await hasPromiseResolved(scriptResult), true);

    resolveNativeCalls();
    await waitForAsyncListeners();
  });

  void test('derives local dependency overlay anchor host from originUrl when tab and document context are absent', async () => {
    const nativePayloads: unknown[] = [];
    const harness = createListenerHarness({
      allowLocalRuntimeDependency: (input) => {
        nativePayloads.push(input);
        return Promise.resolve({ success: true, runtimeDependencyState: 'ready' });
      },
    });
    assert.ok(harness.webRequestBefore);

    const result = harness.webRequestBefore({
      originUrl: 'https://allowed.example/lesson',
      tabId: 45,
      type: 'xmlhttprequest',
      url: 'https://api.not-yet-approved.example/data.json',
    } as WebRequest.OnBeforeRequestDetailsType);

    assert.ok(result instanceof Promise);
    assert.deepEqual(await result, {});
    assert.deepEqual(nativePayloads, [
      {
        anchorHost: 'allowed.example',
        dependencyHost: 'api.not-yet-approved.example',
        requestType: 'xmlhttprequest',
      },
    ]);
  });

  void test('does not block main-frame navigations while probing auto-allow candidates', () => {
    const harness = createListenerHarness({
      currentTabUrl: 'https://allowed.example/app',
    });
    assert.ok(harness.webRequestBefore);

    const result = harness.webRequestBefore({
      type: 'main_frame',
      tabId: 3,
      url: 'https://allowed.example/app',
    } as WebRequest.OnBeforeRequestDetailsType);

    assert.equal(result, undefined);
    assert.deepEqual(harness.autoAllowCalls, []);
  });

  void test('does not auto-allow requests cancelled by blocked subdomain policy', () => {
    const harness = createListenerHarness({
      evaluateBlockedSubdomain: () => ({
        cancel: true,
        reason: 'BLOCKED_SUBDOMAIN_POLICY:ads.example.org',
      }),
    });
    assert.ok(harness.webRequestBefore);

    const result = harness.webRequestBefore({
      type: 'xmlhttprequest',
      tabId: 1,
      url: 'https://ads.example.org/pixel',
      originUrl: 'https://allowed.example/app',
    } as WebRequest.OnBeforeRequestDetailsType);

    assert.deepEqual(result, { cancel: true });
    assert.deepEqual(harness.autoAllowCalls, []);
    assert.deepEqual(harness.addedBlocks, [
      {
        tabId: 1,
        hostname: 'ads.example.org',
        error: 'BLOCKED_SUBDOMAIN_POLICY:ads.example.org',
        origin: 'https://allowed.example/app',
      },
    ]);
  });

  void test('redirects main-frame navigations to public IP literals before auto-allow', () => {
    const ip = `${String(11 + Math.floor(Math.random() * 89))}.${String(Math.floor(Math.random() * 256))}.0.1`;
    const harness = createListenerHarness({});
    assert.ok(harness.webRequestBefore);

    const result = harness.webRequestBefore({
      type: 'main_frame',
      tabId: 4,
      url: `http://${ip}/`,
    } as WebRequest.OnBeforeRequestDetailsType) as { redirectUrl?: string } | undefined;

    assert.match(
      result?.redirectUrl ?? '',
      /^moz-extension:\/\/unit-test\/+blocked\/blocked\.html/
    );
    assert.deepEqual(harness.autoAllowCalls, []);
    assert.equal(harness.addedBlocks[0]?.error, `PUBLIC_IP_LITERAL_POLICY:${ip}`);
  });

  void test('blocks loopback main frames with the blocked screen and cancels other request types', () => {
    const harness = createListenerHarness({
      getLoopbackPolicyVerdict: () => ({
        decision: 'blocked',
        reason: 'loopback-not-allowed',
        version: 'policy-v1',
      }),
    });
    assert.ok(harness.webRequestBefore);

    const mainResult = harness.webRequestBefore({
      type: 'main_frame',
      tabId: 4,
      url: 'http://127.0.0.1:8080/game',
      originUrl: 'https://origin.example/page',
      documentUrl: 'https://origin.example/page',
    } as WebRequest.OnBeforeRequestDetailsType) as { redirectUrl?: string } | undefined;
    assert.ok(mainResult?.redirectUrl);
    const redirect = new URL(mainResult.redirectUrl);
    assert.match(redirect.pathname, /^\/+blocked\/blocked\.html$/);
    assert.equal(redirect.searchParams.get('domain'), '127.0.0.1');
    assert.equal(redirect.searchParams.get('error'), 'LOOPBACK_NOT_ALLOWED:127.0.0.1');
    assert.equal(redirect.searchParams.get('origin'), 'origin.example');
    assert.equal(harness.addedBlocks[0]?.error, 'LOOPBACK_NOT_ALLOWED:127.0.0.1');

    for (const type of ['sub_frame', 'xmlhttprequest', 'websocket', 'image', 'script']) {
      const result = harness.webRequestBefore({
        type,
        tabId: 4,
        url: 'http://localhost:8080/asset',
      } as WebRequest.OnBeforeRequestDetailsType);
      assert.deepEqual(result, { cancel: true }, type);
    }
  });

  void test('does not leak file origins or UNC servers when blocking loopback requests', () => {
    const recorded: unknown[] = [];
    const harness = createListenerHarness({
      getLoopbackPolicyVerdict: () => ({
        decision: 'blocked',
        reason: 'loopback-not-allowed',
        version: 'policy-v1',
      }),
      recordDependencyObservationEvent: (event) => {
        recorded.push(event);
      },
    });
    assert.ok(harness.webRequestBefore);

    harness.webRequestBefore({
      type: 'main_frame',
      tabId: 4,
      url: 'http://localhost:8080/game',
      documentUrl: 'file:///C:/Users/alumno/juego.html',
    } as WebRequest.OnBeforeRequestDetailsType);
    harness.webRequestBefore({
      type: 'xmlhttprequest',
      tabId: 4,
      url: 'http://127.0.0.1:8080/api',
      documentUrl: 'file://servidor/recurso/juego.html',
    } as WebRequest.OnBeforeRequestDetailsType);

    assert.equal(harness.addedBlocks[0]?.origin, null);
    assert.equal(harness.addedBlocks[1]?.origin, null);
    const serialized = JSON.stringify(recorded);
    assert.equal(serialized.includes('juego.html'), false);
    assert.equal(serialized.includes('servidor'), false);
    assert.equal(serialized.includes('C:/Users'), false);
  });

  void test('loopback evaluation never blocks extension requests and respects verdicts', () => {
    const blockedHarness = createListenerHarness({
      getLoopbackPolicyVerdict: () => ({
        decision: 'blocked',
        reason: 'loopback-not-allowed',
        version: 'policy-v1',
      }),
    });
    assert.ok(blockedHarness.webRequestBefore);
    assert.equal(
      blockedHarness.webRequestBefore({
        type: 'xmlhttprequest',
        tabId: 4,
        url: 'http://localhost:8080/api',
        originUrl: 'moz-extension://abc/blocked/blocked.html',
      } as WebRequest.OnBeforeRequestDetailsType),
      undefined
    );
    assert.deepEqual(blockedHarness.addedBlocks, []);

    for (const verdict of [
      { decision: 'allowed' as const, reason: 'loopback', version: 'policy-v1' },
      null,
    ]) {
      const harness = createListenerHarness({
        getLoopbackPolicyVerdict: () => verdict,
      });
      assert.ok(harness.webRequestBefore);
      assert.equal(
        harness.webRequestBefore({
          type: 'main_frame',
          tabId: 4,
          url: 'http://localhost:8080/game',
        } as WebRequest.OnBeforeRequestDetailsType),
        undefined
      );
      assert.deepEqual(harness.addedBlocks, []);
    }
  });

  void test('leaves private IP literal navigations (captive portals, gateways) alone', () => {
    const harness = createListenerHarness({});
    assert.ok(harness.webRequestBefore);

    const result = harness.webRequestBefore({
      type: 'main_frame',
      tabId: 4,
      url: `http://192.168.${String(Math.floor(Math.random() * 256))}.1/login`,
    } as WebRequest.OnBeforeRequestDetailsType);

    assert.equal(result, undefined);
    assert.deepEqual(harness.addedBlocks, []);
  });

  void test('blocks local-network subresources from local documents when localhost is blocked', () => {
    const recorded: unknown[] = [];
    const harness = createListenerHarness({
      getLoopbackPolicyVerdict: () => ({
        decision: 'blocked',
        reason: 'loopback-not-allowed',
        version: 'policy-v1',
      }),
      recordDependencyObservationEvent: (event) => {
        recorded.push(event);
      },
    });
    assert.ok(harness.webRequestBefore);

    const result = harness.webRequestBefore({
      type: 'xmlhttprequest',
      tabId: 4,
      url: 'http://192.168.1.10:8080/api',
      documentUrl: 'file:///C:/Users/alumno/juego.html',
    } as WebRequest.OnBeforeRequestDetailsType);
    assert.deepEqual(result, { cancel: true });
    const firstBlock = harness.addedBlocks[0];
    assert.ok(firstBlock);
    assert.equal(firstBlock.error, 'LOOPBACK_NOT_ALLOWED:192.168.1.10');
    assert.equal(firstBlock.origin, null);

    const frameAncestorResult = harness.webRequestBefore({
      type: 'sub_frame',
      tabId: 4,
      url: 'http://nas.local:8080/frame',
      documentUrl: 'about:blank',
      frameAncestors: [{ url: 'about:srcdoc' }, { url: 'file:///C:/Users/alumno/aula.html' }],
    } as unknown as WebRequest.OnBeforeRequestDetailsType);
    assert.deepEqual(frameAncestorResult, { cancel: true });
    assert.equal(harness.addedBlocks[1]?.error, 'LOOPBACK_NOT_ALLOWED:nas.local');

    const dotlessResult = harness.webRequestBefore({
      type: 'image',
      tabId: 4,
      url: 'http://pc27:8080/logo.png',
      documentUrl: 'jar:file:///C:/juego.zip!/index.html',
    } as WebRequest.OnBeforeRequestDetailsType);
    assert.deepEqual(dotlessResult, { cancel: true });

    const ipv6Result = harness.webRequestBefore({
      type: 'websocket',
      tabId: 4,
      url: 'ws://[fe80::1]:8081/socket',
      documentUrl: 'data:text/html,<h1>x</h1>',
    } as WebRequest.OnBeforeRequestDetailsType);
    assert.deepEqual(ipv6Result, { cancel: true });
    assert.equal(harness.addedBlocks[3]?.error, 'LOOPBACK_NOT_ALLOWED:[fe80::1]');

    const serialized = JSON.stringify({ addedBlocks: harness.addedBlocks, recorded });
    assert.equal(serialized.includes('C:/Users'), false);
    assert.equal(serialized.includes('juego.html'), false);
    assert.equal(serialized.includes('aula.html'), false);
  });

  void test('local-network subresource policy keeps web pages, verdicts and main frames unchanged', async () => {
    for (const verdict of [
      { decision: 'allowed' as const, reason: 'loopback', version: 'policy-v1' },
      null,
    ]) {
      const harness = createListenerHarness({
        getLoopbackPolicyVerdict: () => verdict,
      });
      assert.ok(harness.webRequestBefore);
      assert.equal(
        harness.webRequestBefore({
          type: 'xmlhttprequest',
          tabId: 4,
          url: 'http://192.168.1.10:8080/api',
          documentUrl: 'file:///C:/Users/alumno/juego.html',
        } as WebRequest.OnBeforeRequestDetailsType),
        undefined
      );
      assert.deepEqual(harness.addedBlocks, []);
    }

    const blockedHarness = createListenerHarness({
      getLoopbackPolicyVerdict: () => ({
        decision: 'blocked',
        reason: 'loopback-not-allowed',
        version: 'policy-v1',
      }),
    });
    assert.ok(blockedHarness.webRequestBefore);

    const webPageResult = blockedHarness.webRequestBefore({
      type: 'xmlhttprequest',
      tabId: 4,
      url: 'http://192.168.1.10:8080/api',
      documentUrl: 'https://school.example/app',
    } as WebRequest.OnBeforeRequestDetailsType);
    if (webPageResult instanceof Promise) {
      await webPageResult;
    } else {
      assert.notDeepEqual(webPageResult, { cancel: true });
    }
    assert.deepEqual(blockedHarness.addedBlocks, []);
    assert.equal(
      blockedHarness.webRequestBefore({
        type: 'xmlhttprequest',
        tabId: 4,
        url: 'http://192.168.1.10:8080/api',
        originUrl: 'moz-extension://abc/blocked/blocked.html',
        documentUrl: 'file:///C:/Users/alumno/juego.html',
      } as WebRequest.OnBeforeRequestDetailsType),
      undefined
    );
    assert.equal(
      blockedHarness.webRequestBefore({
        type: 'main_frame',
        tabId: 4,
        url: 'http://192.168.1.10:8080/api',
        documentUrl: 'file:///C:/Users/alumno/juego.html',
      } as WebRequest.OnBeforeRequestDetailsType),
      undefined
    );
    assert.deepEqual(blockedHarness.addedBlocks, []);

    const publicHarness = createListenerHarness({
      getLoopbackPolicyVerdict: () => ({
        decision: 'blocked',
        reason: 'loopback-not-allowed',
        version: 'policy-v1',
      }),
    });
    assert.ok(publicHarness.webRequestBefore);
    const publicIp = `http://${String(11 + Math.floor(Math.random() * 89))}.1.2.3/literal`;
    const publicResult = publicHarness.webRequestBefore({
      type: 'xmlhttprequest',
      tabId: 4,
      url: publicIp,
      documentUrl: 'file:///C:/Users/alumno/juego.html',
    } as WebRequest.OnBeforeRequestDetailsType);
    assert.deepEqual(publicResult, { cancel: true });
    assert.match(publicHarness.addedBlocks[0]?.error ?? '', /^PUBLIC_IP_LITERAL_POLICY:/);
  });

  void test('redirects governed local documents on every navigation event and in subframes', async () => {
    const blockedVerdict = {
      decision: 'blocked' as const,
      reason: 'local-content-not-allowed',
      version: 'policy-v1',
    };
    const harness = createListenerHarness({
      getLocalContentPolicyVerdict: () => blockedVerdict,
    });
    assert.ok(harness.webNavigationBefore);
    assert.ok(harness.webNavigationCommitted);

    harness.webNavigationBefore({ frameId: 0, tabId: 7, url: 'file:///C:/Users/a/juego.html' });
    harness.webNavigationBefore({ frameId: 0, tabId: 7, url: 'file:///C:/Users/a/juego.html' });
    harness.webNavigationCommitted({ frameId: 0, tabId: 8, url: 'file:///C:/Users/a/juego.html' });
    harness.webNavigationBefore({ frameId: 3, tabId: 9, url: 'file://servidor/recurso/juego.svg' });
    harness.webNavigationCommitted({
      frameId: 4,
      tabId: 10,
      url: 'jar:file:///C:/x.zip!/index.html',
    });
    await waitForAsyncListeners();

    assert.deepEqual(
      harness.redirects.map((entry) => [entry.tabId, entry.hostname, entry.error, entry.origin]),
      [
        [7, 'juego.html', 'LOCAL_CONTENT_NOT_ALLOWED', null],
        [7, 'juego.html', 'LOCAL_CONTENT_NOT_ALLOWED', null],
        [8, 'juego.html', 'LOCAL_CONTENT_NOT_ALLOWED', null],
        [9, 'juego.svg', 'LOCAL_CONTENT_NOT_ALLOWED', null],
        [10, 'index.html', 'LOCAL_CONTENT_NOT_ALLOWED', null],
      ]
    );
  });

  void test('data: documents only redirect in the main frame and non-governed URLs pass', async () => {
    const blockedVerdict = {
      decision: 'blocked' as const,
      reason: 'local-content-not-allowed',
      version: 'policy-v1',
    };
    const harness = createListenerHarness({
      getLocalContentPolicyVerdict: () => blockedVerdict,
    });
    assert.ok(harness.webNavigationBefore);
    assert.ok(harness.webNavigationCommitted);

    const dataUrl = 'data:text/html,<script>1</script>';
    harness.webNavigationBefore({ frameId: 2, tabId: 11, url: dataUrl });
    harness.webNavigationCommitted({ frameId: 2, tabId: 11, url: dataUrl });
    await waitForAsyncListeners();
    assert.equal(harness.redirects.length, 0);

    harness.webNavigationBefore({ frameId: 0, tabId: 12, url: dataUrl });
    await waitForAsyncListeners();
    assert.deepEqual(
      harness.redirects.map((entry) => [entry.tabId, entry.hostname, entry.error]),
      [[12, 'data:', 'LOCAL_CONTENT_NOT_ALLOWED']]
    );
  });

  void test('local content blocking waits for a cold-start verdict and does nothing when allowed or unknown', async () => {
    let waited = 0;
    const coldHarness = createListenerHarness({
      getLocalContentPolicyVerdict: () => null,
      waitForLocalContentPolicyVerdict: () => {
        waited++;
        return Promise.resolve({
          decision: 'blocked' as const,
          reason: 'local-content-not-allowed',
          version: 'cold',
        });
      },
    });
    assert.ok(coldHarness.webNavigationBefore);
    coldHarness.webNavigationBefore({
      frameId: 0,
      tabId: 20,
      url: 'file:///C:/Users/a/archivo',
    });
    await waitForAsyncListeners();
    assert.equal(waited, 1);
    assert.equal(coldHarness.redirects[0]?.hostname, 'archivo');

    for (const verdict of [
      { decision: 'allowed' as const, reason: 'local-content', version: 'v1' },
      null,
    ]) {
      const harness = createListenerHarness({
        getLocalContentPolicyVerdict: () => verdict,
        waitForLocalContentPolicyVerdict: () => Promise.resolve(verdict),
      });
      assert.ok(harness.webNavigationBefore);
      harness.webNavigationBefore({ frameId: 0, tabId: 21, url: 'file:///C:/a/juego.html' });
      harness.webNavigationBefore({ frameId: 0, tabId: 22, url: 'file:///C:/a/nota.txt' });
      harness.webNavigationBefore({ frameId: 0, tabId: 23, url: 'https://example.org/juego.html' });
      await waitForAsyncListeners();
      assert.deepEqual(harness.redirects, []);
    }
  });

  void test('local content redirects and blocked state never leak local paths or UNC servers', async () => {
    const recorded: unknown[] = [];
    const harness = createListenerHarness({
      getLocalContentPolicyVerdict: () => ({
        decision: 'blocked',
        reason: 'local-content-not-allowed',
        version: 'policy-v1',
      }),
      recordDependencyObservationEvent: (event) => {
        recorded.push(event);
      },
    });
    assert.ok(harness.webNavigationBefore);

    harness.webNavigationBefore({
      frameId: 0,
      tabId: 24,
      url: 'file:///C:/Users/alumno/juego.html',
    });
    harness.webNavigationBefore({
      frameId: 0,
      tabId: 25,
      url: 'file://servidor/recurso/juego.html',
    });
    await waitForAsyncListeners();

    const serialized = JSON.stringify({
      redirects: harness.redirects,
      blocks: harness.addedBlocks,
      recorded,
      navigations: harness.mainFrameNavigations,
      requests: harness.mainFrameRequests,
    });
    assert.equal(serialized.includes('file:'), false);
    assert.equal(serialized.includes('C:/Users'), false);
    assert.equal(serialized.includes('alumno'), false);
    assert.equal(serialized.includes('servidor'), false);
    assert.equal(serialized.includes('recurso'), false);
  });

  void test('redirects a main-frame timeout when native policy confirms the hostname is blocked', async () => {
    const harness = createListenerHarness({
      confirmBlockedScreenNavigation: () => Promise.resolve(true),
    });
    assert.ok(harness.webRequestError);

    harness.webRequestError({
      error: 'NS_ERROR_NET_TIMEOUT',
      tabId: 7,
      type: 'main_frame',
      url: 'https://blocked.example/lesson',
    } as WebRequest.OnErrorOccurredDetailsType);

    await waitForAsyncListeners();

    assert.deepEqual(harness.confirmCalls, [
      {
        tabId: 7,
        hostname: 'blocked.example',
        error: 'NS_ERROR_NET_TIMEOUT',
        origin: null,
        url: 'https://blocked.example/lesson',
      },
    ]);
    assert.deepEqual(harness.redirects, [
      {
        tabId: 7,
        hostname: 'blocked.example',
        error: 'NS_ERROR_NET_TIMEOUT',
        origin: null,
      },
    ]);
  });

  void test('does not redirect a main-frame refused connection when native policy says it is allowed', async () => {
    const harness = createListenerHarness({
      confirmBlockedScreenNavigation: () => Promise.resolve(false),
    });
    assert.ok(harness.webRequestError);

    harness.webRequestError({
      error: 'NS_ERROR_CONNECTION_REFUSED',
      tabId: 8,
      type: 'main_frame',
      url: 'https://allowed.example/lesson',
    } as WebRequest.OnErrorOccurredDetailsType);

    await waitForAsyncListeners();

    assert.equal(harness.confirmCalls.length, 1);
    assert.deepEqual(harness.redirects, []);
  });

  void test('tries captive portal recovery for unconfirmed main-frame timeout before giving up', async () => {
    const recoveryCalls: ConfirmBlockedScreenContext[] = [];
    const harness = createListenerHarness({
      confirmBlockedScreenNavigation: () => Promise.resolve(false),
      recoverCaptivePortalNavigation: (context) => {
        recoveryCalls.push(context);
        return Promise.resolve(true);
      },
    });
    assert.ok(harness.webRequestError);

    harness.webRequestError({
      error: 'NS_ERROR_NET_TIMEOUT',
      tabId: 18,
      type: 'main_frame',
      url: 'https://nce.wedu.comunidad.madrid/login',
    } as WebRequest.OnErrorOccurredDetailsType);

    await waitForAsyncListeners();

    assert.deepEqual(harness.confirmCalls, [
      {
        tabId: 18,
        hostname: 'nce.wedu.comunidad.madrid',
        error: 'NS_ERROR_NET_TIMEOUT',
        origin: null,
        url: 'https://nce.wedu.comunidad.madrid/login',
      },
    ]);
    assert.deepEqual(recoveryCalls, [
      {
        tabId: 18,
        hostname: 'nce.wedu.comunidad.madrid',
        error: 'NS_ERROR_NET_TIMEOUT',
        origin: null,
        url: 'https://nce.wedu.comunidad.madrid/login',
      },
    ]);
    assert.deepEqual(harness.redirects, []);
  });

  void test('passes current observed portal hosts to captive recovery without stale URLs or query strings', async () => {
    const recoveryCalls: (ConfirmBlockedScreenContext & { portalRecoveryHosts?: string[] })[] = [];
    const harness = createListenerHarness({
      confirmBlockedScreenNavigation: () =>
        Promise.resolve({ blocked: true, portalRecoveryEligible: true }),
      currentTabUrl: 'https://login.wedu.example/login',
      recoverCaptivePortalNavigation: (context) => {
        recoveryCalls.push(
          context as ConfirmBlockedScreenContext & { portalRecoveryHosts?: string[] }
        );
        return Promise.resolve(true);
      },
    });
    assert.ok(harness.webNavigationBefore);
    assert.ok(harness.webRequestBefore);
    assert.ok(harness.webRequestError);

    harness.webRequestBefore({
      documentUrl: 'https://old.example/page',
      frameId: 0,
      method: 'GET',
      parentFrameId: -1,
      requestId: 'old-main',
      tabId: 31,
      type: 'main_frame',
      url: 'https://old.example/page',
    } as WebRequest.OnBeforeRequestDetailsType);
    harness.webRequestBefore({
      documentUrl: 'https://old.example/page',
      frameId: 0,
      method: 'GET',
      parentFrameId: -1,
      requestId: 'old-asset',
      tabId: 31,
      type: 'script',
      url: 'https://old-cdn.example/app.js',
    } as WebRequest.OnBeforeRequestDetailsType);
    harness.webNavigationBefore({
      frameId: 0,
      tabId: 31,
      url: 'http://nce.wedu.comunidad.madrid/',
    });
    harness.webNavigationBefore({
      frameId: 0,
      tabId: 31,
      url: 'https://login.wedu.example/login?token=secret',
    });
    harness.webRequestBefore({
      documentUrl: 'https://login.wedu.example/login?token=secret',
      frameId: 0,
      method: 'GET',
      parentFrameId: -1,
      requestId: 'asset-1',
      tabId: 31,
      type: 'script',
      url: 'https://assets.wedu.example/app.js?token=secret',
    } as WebRequest.OnBeforeRequestDetailsType);
    harness.webRequestError({
      error: 'NS_ERROR_NET_TIMEOUT',
      fromCache: false,
      frameId: 0,
      method: 'GET',
      parentFrameId: -1,
      requestId: 'login-1',
      tabId: 31,
      thirdParty: false,
      timeStamp: 1000,
      type: 'main_frame',
      url: 'https://login.wedu.example/login?token=secret',
    });

    await waitForAsyncListeners();

    assert.equal(recoveryCalls.length, 1);
    assert.deepEqual(recoveryCalls[0], {
      tabId: 31,
      hostname: 'login.wedu.example',
      error: 'OPENPATH_NATIVE_POLICY_BLOCKED',
      origin: null,
      portalRecoveryHosts: ['login.wedu.example', 'assets.wedu.example'],
      url: 'https://login.wedu.example/login?token=secret',
    });
    assert.deepEqual(harness.redirects, []);
    const sentRecoveryHosts = recoveryCalls.flatMap((call) => call.portalRecoveryHosts ?? []);
    assert.equal(
      sentRecoveryHosts.some((host) => host.includes('token=secret')),
      false
    );
    assert.equal(
      sentRecoveryHosts.some((host) => host.includes('old')),
      false
    );
  });

  void test('does not redirect unknown-host main-frame errors when native policy says it is allowed', async () => {
    const harness = createListenerHarness({
      confirmBlockedScreenNavigation: () => Promise.resolve(false),
    });
    assert.ok(harness.webRequestError);

    harness.webRequestError({
      error: 'NS_ERROR_UNKNOWN_HOST',
      tabId: 9,
      type: 'main_frame',
      url: 'https://missing.example/lesson',
    } as WebRequest.OnErrorOccurredDetailsType);

    await waitForAsyncListeners();

    assert.deepEqual(harness.confirmCalls, [
      {
        tabId: 9,
        hostname: 'missing.example',
        error: 'NS_ERROR_UNKNOWN_HOST',
        origin: null,
        url: 'https://missing.example/lesson',
      },
    ]);
    assert.deepEqual(harness.redirects, []);
    assert.deepEqual(harness.addedBlocks, []);
  });

  void test('passes unknown-host main-frame errors through captive portal recovery before redirect', async () => {
    const recoveryCalls: ConfirmBlockedScreenContext[] = [];
    const harness = createListenerHarness({
      confirmBlockedScreenNavigation: () => Promise.resolve(false),
      recoverCaptivePortalNavigation: (context) => {
        recoveryCalls.push(context);
        return Promise.resolve(true);
      },
    });
    assert.ok(harness.webRequestError);

    harness.webRequestError({
      error: 'NS_ERROR_UNKNOWN_HOST',
      tabId: 19,
      type: 'main_frame',
      url: 'https://nce.wedu.comunidad.madrid/login',
    } as WebRequest.OnErrorOccurredDetailsType);

    await waitForAsyncListeners();

    assert.deepEqual(harness.confirmCalls, [
      {
        tabId: 19,
        hostname: 'nce.wedu.comunidad.madrid',
        error: 'NS_ERROR_UNKNOWN_HOST',
        origin: null,
        url: 'https://nce.wedu.comunidad.madrid/login',
      },
    ]);
    assert.deepEqual(recoveryCalls, [
      {
        tabId: 19,
        hostname: 'nce.wedu.comunidad.madrid',
        error: 'NS_ERROR_UNKNOWN_HOST',
        origin: null,
        url: 'https://nce.wedu.comunidad.madrid/login',
      },
    ]);
    assert.deepEqual(harness.redirects, []);
  });

  void test('uses webNavigation top-frame errors as a fallback for native-confirmed blocks', async () => {
    const harness = createListenerHarness({
      confirmBlockedScreenNavigation: () => Promise.resolve(true),
    });
    assert.ok(harness.webNavigationError);

    harness.webNavigationError({
      error: 'NS_ERROR_NET_TIMEOUT',
      frameId: 0,
      tabId: 10,
      url: 'https://navigation-blocked.example/lesson',
    });

    await waitForAsyncListeners();

    assert.deepEqual(harness.redirects, [
      {
        tabId: 10,
        hostname: 'navigation-blocked.example',
        error: 'NS_ERROR_NET_TIMEOUT',
        origin: null,
      },
    ]);
  });

  void test('preflights top-frame navigations through native policy before Firefox reports status 0', async () => {
    const harness = createListenerHarness({
      confirmBlockedScreenNavigation: () => Promise.resolve(true),
    });
    assert.ok(harness.webNavigationBefore);

    harness.webNavigationBefore({
      frameId: 0,
      tabId: 14,
      url: 'https://preflight-blocked.example/lesson',
    });

    await waitForAsyncListeners();

    assert.deepEqual(harness.confirmCalls, [
      {
        tabId: 14,
        hostname: 'preflight-blocked.example',
        error: 'OPENPATH_NATIVE_POLICY_BLOCKED',
        origin: null,
        url: 'https://preflight-blocked.example/lesson',
      },
    ]);
    assert.deepEqual(harness.redirects, [
      {
        tabId: 14,
        hostname: 'preflight-blocked.example',
        error: 'OPENPATH_NATIVE_POLICY_BLOCKED',
        origin: null,
      },
    ]);
  });

  void test('ignores stale native preflight confirmations after a newer top-frame navigation starts', async () => {
    let resolveFirstConfirmation: (confirmed: boolean) => void = () => undefined;
    const firstConfirmation = new Promise<boolean>((resolve) => {
      resolveFirstConfirmation = resolve;
    });
    const harness = createListenerHarness({
      confirmBlockedScreenNavigation: (context) =>
        context.hostname === 'slow-blocked.example' ? firstConfirmation : Promise.resolve(false),
    });
    assert.ok(harness.webNavigationBefore);

    harness.webNavigationBefore({
      frameId: 0,
      tabId: 15,
      url: 'https://slow-blocked.example/lesson',
    });
    harness.webNavigationBefore({
      frameId: 0,
      tabId: 15,
      url: 'https://allowed-after.example/lesson',
    });

    await waitForAsyncListeners();
    resolveFirstConfirmation(true);
    await waitForAsyncListeners();

    assert.deepEqual(harness.redirects, []);
  });

  void test('deduplicates webRequest and webNavigation redirects for the same blocked navigation', async () => {
    let resolveConfirmation: (confirmed: boolean) => void = () => undefined;
    const confirmation = new Promise<boolean>((resolve) => {
      resolveConfirmation = resolve;
    });
    const harness = createListenerHarness({
      confirmBlockedScreenNavigation: () => confirmation,
    });
    assert.ok(harness.webRequestError);
    assert.ok(harness.webNavigationError);

    const blockedNavigation = {
      error: 'NS_ERROR_NET_TIMEOUT',
      tabId: 12,
      url: 'https://deduped-blocked.example/lesson',
    };

    harness.webRequestError({
      ...blockedNavigation,
      type: 'main_frame',
    } as WebRequest.OnErrorOccurredDetailsType);
    harness.webNavigationError({
      ...blockedNavigation,
      frameId: 0,
    });

    await waitForAsyncListeners();
    assert.equal(harness.confirmCalls.length, 1);
    assert.deepEqual(harness.redirects, []);

    resolveConfirmation(true);
    await waitForAsyncListeners();

    assert.deepEqual(harness.redirects, [
      {
        tabId: 12,
        hostname: 'deduped-blocked.example',
        error: 'NS_ERROR_NET_TIMEOUT',
        origin: null,
      },
    ]);
  });

  void test('does not reload the blocked screen for late duplicate errors after redirecting', async () => {
    const harness = createListenerHarness({
      confirmBlockedScreenNavigation: () => Promise.resolve(true),
    });
    assert.ok(harness.webNavigationBefore);
    assert.ok(harness.webRequestError);

    const blockedUrl = 'https://late-duplicate.example/lesson';
    harness.webNavigationBefore({
      frameId: 0,
      tabId: 16,
      url: blockedUrl,
    });

    await waitForAsyncListeners();
    assert.deepEqual(harness.redirects, [
      {
        tabId: 16,
        hostname: 'late-duplicate.example',
        error: 'OPENPATH_NATIVE_POLICY_BLOCKED',
        origin: null,
      },
    ]);

    harness.webRequestError({
      error: 'NS_ERROR_NET_TIMEOUT',
      tabId: 16,
      type: 'main_frame',
      url: blockedUrl,
    } as WebRequest.OnErrorOccurredDetailsType);

    await waitForAsyncListeners();
    assert.deepEqual(harness.redirects, [
      {
        tabId: 16,
        hostname: 'late-duplicate.example',
        error: 'OPENPATH_NATIVE_POLICY_BLOCKED',
        origin: null,
      },
    ]);
  });

  void test('does not redirect when the tab already shows the blocked screen for the same hostname', async () => {
    const harness = createListenerHarness({
      confirmBlockedScreenNavigation: () => Promise.resolve(true),
      currentTabUrl:
        'moz-extension://unit-test/blocked/blocked.html?domain=late-duplicate.example&error=OPENPATH_NATIVE_POLICY_BLOCKED',
    });
    assert.ok(harness.webRequestError);

    harness.webRequestError({
      error: 'NS_ERROR_NET_TIMEOUT',
      tabId: 17,
      type: 'main_frame',
      url: 'https://late-duplicate.example/favicon.ico',
    } as WebRequest.OnErrorOccurredDetailsType);

    await waitForAsyncListeners();

    assert.deepEqual(harness.redirects, []);
  });

  void test('does not redirect subresource blocking errors to the blocked screen', async () => {
    const harness = createListenerHarness({
      confirmBlockedScreenNavigation: () => Promise.resolve(true),
    });
    assert.ok(harness.webRequestError);

    harness.webRequestError({
      error: 'NS_ERROR_NET_TIMEOUT',
      tabId: 11,
      type: 'xmlhttprequest',
      url: 'https://api.blocked.example/data.json',
    } as WebRequest.OnErrorOccurredDetailsType);

    await waitForAsyncListeners();

    assert.deepEqual(harness.confirmCalls, []);
    assert.deepEqual(harness.redirects, []);
    assert.equal(harness.addedBlocks.length, 1);
  });

  void test('does not auto-allow ajax errors from an allowed origin', async () => {
    const harness = createListenerHarness({
      confirmBlockedScreenNavigation: () => Promise.resolve(true),
    });
    assert.ok(harness.webRequestError);

    harness.webRequestError({
      error: 'NS_ERROR_NET_TIMEOUT',
      originUrl: 'https://allowed.example/app',
      tabId: 13,
      type: 'xmlhttprequest',
      url: 'https://api.blocked.example/data.json',
    } as WebRequest.OnErrorOccurredDetailsType);

    await waitForAsyncListeners();

    assert.deepEqual(harness.confirmCalls, []);
    assert.deepEqual(harness.redirects, []);
    assert.deepEqual(harness.autoAllowCalls, []);
  });

  void test('reports page subresource requests to the local overlay without blocked-screen redirects', async () => {
    const resourceTypes: WebRequest.ResourceType[] = ['script', 'image', 'stylesheet', 'font'];

    for (const requestType of resourceTypes) {
      const harness = createListenerHarness({
        confirmBlockedScreenNavigation: () => Promise.resolve(true),
      });
      assert.ok(harness.webRequestBefore);

      const result = harness.webRequestBefore({
        originUrl: 'https://allowed.example/app',
        tabId: 35,
        type: requestType,
        url: `https://${requestType}.blocked.example/resource`,
      } as WebRequest.OnBeforeRequestDetailsType);

      assert.ok(result instanceof Promise);
      assert.deepEqual(await result, {});
      assert.deepEqual(harness.confirmCalls, []);
      assert.deepEqual(harness.redirects, []);
      assert.deepEqual(harness.autoAllowCalls, []);
      assert.deepEqual(harness.localRuntimeDependencyCalls, [
        {
          anchorHost: 'allowed.example',
          dependencyHost: `${requestType}.blocked.example`,
          requestType,
        },
      ]);
    }
  });

  void test('reports stylesheet-initiated font subresources to the local overlay only', async () => {
    const harness = createListenerHarness({
      confirmBlockedScreenNavigation: () => Promise.resolve(true),
      currentTabUrl: 'https://www.reddit.com/r/openpath',
    });
    assert.ok(harness.webRequestBefore);

    const result = harness.webRequestBefore({
      originUrl: 'https://fonts.googleapis.com/css2?family=Inter',
      tabId: 41,
      type: 'font',
      url: 'https://fonts.gstatic.com/s/inter/v12/font.woff2',
    } as WebRequest.OnBeforeRequestDetailsType);

    assert.ok(result instanceof Promise);
    assert.deepEqual(await result, {});
    assert.deepEqual(harness.confirmCalls, []);
    assert.deepEqual(harness.redirects, []);
    assert.deepEqual(harness.autoAllowCalls, []);
    assert.deepEqual(harness.localRuntimeDependencyCalls, [
      {
        anchorHost: 'fonts.googleapis.com',
        dependencyHost: 'fonts.gstatic.com',
        requestType: 'font',
      },
    ]);
  });

  void test('does not start auto-allow when Firefox omits a usable tab id for a page subresource', async () => {
    const harness = createListenerHarness({
      confirmBlockedScreenNavigation: () => Promise.resolve(true),
    });
    assert.ok(harness.webRequestBefore);

    const result = harness.webRequestBefore({
      documentUrl: 'https://allowed.example/app',
      tabId: -1,
      type: 'script',
      url: 'https://cdn.blocked.example/asset.js',
    } as WebRequest.OnBeforeRequestDetailsType);

    await waitForAsyncListeners();

    assert.equal(result, undefined);
    assert.deepEqual(harness.confirmCalls, []);
    assert.deepEqual(harness.redirects, []);
    assert.deepEqual(harness.autoAllowCalls, []);
  });

  void test('does not auto-allow missing Firefox request types with page context', async () => {
    const harness = createListenerHarness({
      confirmBlockedScreenNavigation: () => Promise.resolve(true),
    });
    assert.ok(harness.webRequestBefore);

    const result = harness.webRequestBefore({
      originUrl: 'https://allowed.example/app',
      tabId: 37,
      url: 'https://api.blocked.example/data.json',
    } as WebRequest.OnBeforeRequestDetailsType);

    await waitForAsyncListeners();

    assert.equal(result, undefined);
    assert.deepEqual(harness.confirmCalls, []);
    assert.deepEqual(harness.redirects, []);
    assert.deepEqual(harness.autoAllowCalls, []);
  });

  void test('does not auto-allow requests cancelled by blocked path policy', async () => {
    const harness = createListenerHarness({
      evaluateBlockedPath: () => ({ cancel: true, reason: 'BLOCKED_PATH_POLICY:test' }),
    });
    assert.ok(harness.webRequestBefore);

    const result = harness.webRequestBefore({
      originUrl: 'https://allowed.example/app',
      tabId: 36,
      type: 'script',
      url: 'https://cdn.blocked.example/private.js',
    } as WebRequest.OnBeforeRequestDetailsType);

    await waitForAsyncListeners();

    assert.deepEqual(result, { cancel: true });
    assert.deepEqual(harness.autoAllowCalls, []);
  });

  void test('does not auto-allow blocked page subresources from an allowed origin', async () => {
    const resourceTypes: WebRequest.ResourceType[] = [
      'script',
      'image',
      'stylesheet',
      'font',
      'media',
      'imageset',
      'beacon',
      'ping',
      'websocket',
      'web_manifest',
      'json',
      'other',
    ];

    for (const requestType of resourceTypes) {
      const harness = createListenerHarness({
        confirmBlockedScreenNavigation: () => Promise.resolve(true),
      });
      assert.ok(harness.webRequestError);

      harness.webRequestError({
        error: 'NS_ERROR_NET_TIMEOUT',
        originUrl: 'https://allowed.example/app',
        tabId: 31,
        type: requestType,
        url: `https://${requestType}.blocked.example/resource`,
      } as WebRequest.OnErrorOccurredDetailsType);

      await waitForAsyncListeners();

      assert.deepEqual(harness.confirmCalls, []);
      assert.deepEqual(harness.redirects, []);
      assert.deepEqual(harness.autoAllowCalls, []);
    }
  });

  void test('does not auto-allow blocked frame navigation errors', async () => {
    const harness = createListenerHarness({
      confirmBlockedScreenNavigation: () => Promise.resolve(true),
    });
    assert.ok(harness.webRequestError);

    harness.webRequestError({
      error: 'NS_ERROR_NET_TIMEOUT',
      originUrl: 'https://allowed.example/app',
      tabId: 32,
      type: 'sub_frame',
      url: 'https://embed.blocked.example/frame',
    } as WebRequest.OnErrorOccurredDetailsType);

    await waitForAsyncListeners();

    assert.deepEqual(harness.autoAllowCalls, []);
  });

  void test('does not auto-allow ajax errors when Firefox omits request origins', async () => {
    const harness = createListenerHarness({
      confirmBlockedScreenNavigation: () => Promise.resolve(true),
      currentTabUrl: 'https://allowed.example/app',
    });
    assert.ok(harness.webRequestError);

    harness.webRequestError({
      error: 'NS_ERROR_NET_TIMEOUT',
      tabId: 13,
      type: 'fetch',
      url: 'https://api.blocked.example/data.json',
    } as unknown as WebRequest.OnErrorOccurredDetailsType);

    await waitForAsyncListeners();

    assert.deepEqual(harness.confirmCalls, []);
    assert.deepEqual(harness.redirects, []);
    assert.deepEqual(harness.autoAllowCalls, []);
  });

  void test('does not auto-allow preview image requests when Firefox omits request context', async () => {
    const harness = createListenerHarness({
      confirmBlockedScreenNavigation: () => Promise.resolve(true),
      currentTabUrl: 'https://www.reddit.com/r/openpath/comments/demo',
    });
    assert.ok(harness.webRequestBefore);

    const result = harness.webRequestBefore({
      tabId: 52,
      url: 'https://preview.redd.it/my-paprika-had-no-seeds-v0-0q7k5y7403yg1.jpeg?width=1080&crop=smart',
    } as WebRequest.OnBeforeRequestDetailsType);

    await waitForAsyncListeners();

    assert.equal(result, undefined);
    assert.deepEqual(harness.confirmCalls, []);
    assert.deepEqual(harness.redirects, []);
    assert.deepEqual(harness.autoAllowCalls, []);
  });
});

void describe('background listeners runtime dependency cancellation', () => {
  interface ObservationEvent {
    dependencyHost?: string;
    kind?: string;
    type?: string;
  }

  void test('cancels a pending dependency at budget expiry when the persistent transport is active', async () => {
    const events: ObservationEvent[] = [];
    const harness = createListenerHarness({
      allowLocalRuntimeDependency: () => new Promise(() => undefined),
      localRuntimeDependencyTimeoutMs: 200,
      recordDependencyObservationEvent: (event) => {
        events.push(event as ObservationEvent);
      },
      shouldCancelPendingRuntimeDependency: () => true,
    });
    assert.ok(harness.webRequestBefore);

    const result = await harness.webRequestBefore({
      documentUrl: 'https://www.reddit.com/r/openpath',
      frameId: 0,
      method: 'GET',
      requestId: 'req-cancel-1',
      tabId: 44,
      type: 'stylesheet',
      url: 'https://www.redditstatic.com/styles.css',
    } as WebRequest.OnBeforeRequestDetailsType);

    assert.deepEqual(result, { cancel: true });
    assert.deepEqual(harness.cancelledRuntimeDependencies, [
      {
        anchorHost: 'www.reddit.com',
        dependencyHost: 'www.redditstatic.com',
        documentUrl: 'https://www.reddit.com/r/openpath',
        frameId: 0,
        requestId: 'req-cancel-1',
        requestType: 'stylesheet',
        tabId: 44,
      },
    ]);
    const cancelledEvent = events.find((event) => event.kind === 'cancelled-pending');
    assert.ok(cancelledEvent, 'expected a cancelled-pending diagnostic event');
    assert.equal(cancelledEvent.dependencyHost, 'www.redditstatic.com');
  });

  void test('releases instead of cancelling when the persistent transport is absent', async () => {
    const harness = createListenerHarness({
      allowLocalRuntimeDependency: () => new Promise(() => undefined),
      localRuntimeDependencyTimeoutMs: 200,
    });
    assert.ok(harness.webRequestBefore);

    const result = await harness.webRequestBefore({
      documentUrl: 'https://www.reddit.com/r/openpath',
      frameId: 0,
      method: 'GET',
      requestId: 'req-release-1',
      tabId: 44,
      type: 'script',
      url: 'https://www.redditstatic.com/app.js',
    } as WebRequest.OnBeforeRequestDetailsType);

    assert.deepEqual(result, {});
    assert.deepEqual(harness.cancelledRuntimeDependencies, []);
  });

  void test('releases a pending dependency that becomes ready within the budget', async () => {
    const harness = createListenerHarness({
      allowLocalRuntimeDependency: async () => {
        await waitForMs(20);
        return { success: true, runtimeDependencyState: 'ready' };
      },
      localRuntimeDependencyTimeoutMs: 400,
      shouldCancelPendingRuntimeDependency: () => true,
    });
    assert.ok(harness.webRequestBefore);

    const startedAt = Date.now();
    const result = await harness.webRequestBefore({
      documentUrl: 'https://www.reddit.com/r/openpath',
      frameId: 0,
      method: 'GET',
      requestId: 'req-ready-1',
      tabId: 44,
      type: 'script',
      url: 'https://www.redditstatic.com/app.js',
    } as WebRequest.OnBeforeRequestDetailsType);

    assert.deepEqual(result, {});
    assert.ok(Date.now() - startedAt < 300);
    assert.deepEqual(harness.cancelledRuntimeDependencies, []);
  });

  void test('consults the cancellation capability at expiry time, not at request time', async () => {
    let capability = false;
    const harness = createListenerHarness({
      allowLocalRuntimeDependency: () => new Promise(() => undefined),
      localRuntimeDependencyTimeoutMs: 250,
      shouldCancelPendingRuntimeDependency: () => capability,
    });
    assert.ok(harness.webRequestBefore);

    const resultPromise = harness.webRequestBefore({
      documentUrl: 'https://www.reddit.com/r/openpath',
      frameId: 0,
      method: 'GET',
      requestId: 'req-live-1',
      tabId: 44,
      type: 'image',
      url: 'https://i.redd.it/pic.png',
    } as WebRequest.OnBeforeRequestDetailsType);

    await waitForMs(50);
    capability = true;

    assert.deepEqual(await resultPromise, { cancel: true });
    assert.equal(harness.cancelledRuntimeDependencies.length, 1);
  });

  void test('suppresses blocked-domain handling for cancelled pending requests', async () => {
    const events: ObservationEvent[] = [];
    const harness = createListenerHarness({
      allowLocalRuntimeDependency: () => new Promise(() => undefined),
      localRuntimeDependencyTimeoutMs: 150,
      recordDependencyObservationEvent: (event) => {
        events.push(event as ObservationEvent);
      },
      shouldCancelPendingRuntimeDependency: () => true,
    });
    assert.ok(harness.webRequestBefore);
    assert.ok(harness.webRequestError);

    const result = await harness.webRequestBefore({
      documentUrl: 'https://www.reddit.com/r/openpath',
      frameId: 0,
      method: 'GET',
      requestId: 'req-cancel-9',
      tabId: 44,
      type: 'image',
      url: 'https://i.redd.it/pic.png',
    } as WebRequest.OnBeforeRequestDetailsType);
    assert.deepEqual(result, { cancel: true });

    // The cancel surfaces as a network error: it must not count as a blocked
    // domain nor trigger the blocked screen.
    harness.webRequestError({
      error: 'NS_ERROR_UNKNOWN_HOST',
      frameId: 0,
      requestId: 'req-cancel-9',
      tabId: 44,
      type: 'image',
      url: 'https://i.redd.it/pic.png',
    } as WebRequest.OnErrorOccurredDetailsType);
    await waitForAsyncListeners();

    assert.deepEqual(harness.addedBlocks, []);
    assert.deepEqual(harness.redirects, []);
    const suppressedEvent = events.find(
      (event) => event.kind === 'cancelled-pending' && event.type === 'image'
    );
    assert.ok(suppressedEvent, 'expected the error event to be attributed to the cancel');

    // A different failing dependency request still records a blocked domain.
    harness.webRequestError({
      error: 'NS_ERROR_UNKNOWN_HOST',
      frameId: 0,
      requestId: 'req-other-1',
      tabId: 44,
      type: 'image',
      url: 'https://i.redd.it/other.png',
    } as WebRequest.OnErrorOccurredDetailsType);
    await waitForAsyncListeners();

    assert.equal(harness.addedBlocks.length, 1);
  });

  void test('selects the persistent budget family while the transport decision is in flight', () => {
    // Legacy host: historical 5 s / 6 s budgets.
    assert.equal(resolveLocalRuntimeDependencySoftTimeoutMs('fetch', undefined, false), 5000);
    assert.equal(resolveLocalRuntimeDependencySoftTimeoutMs('script', undefined, false), 6000);
    // Persistent (or still connecting): widened budgets.
    assert.equal(resolveLocalRuntimeDependencySoftTimeoutMs('fetch', undefined, true), 8000);
    assert.equal(resolveLocalRuntimeDependencySoftTimeoutMs('stylesheet', undefined, true), 10000);
    // An explicit override (tests/tools) always wins.
    assert.equal(resolveLocalRuntimeDependencySoftTimeoutMs('stylesheet', 123, true), 123);
  });

  void test('pre-warms the persistent transport on main-frame navigation start', () => {
    const prewarmCalls: number[] = [];
    const harness = createListenerHarness({
      prewarmNativeTransport: () => {
        prewarmCalls.push(1);
      },
    });
    assert.ok(harness.webNavigationBefore);

    harness.webNavigationBefore({ frameId: 0, tabId: 5, url: 'https://www.reddit.com/' });
    harness.webNavigationBefore({ frameId: 2, tabId: 5, url: 'https://www.reddit.com/frame' });

    assert.equal(prewarmCalls.length, 1);
  });

  void test('feeds main-frame navigation, request and commit signals for the auto-reload', () => {
    const harness = createListenerHarness();
    assert.ok(harness.webRequestBefore);
    assert.ok(harness.webNavigationBefore);
    assert.ok(harness.webNavigationCommitted);

    harness.webNavigationBefore({ frameId: 0, tabId: 5, url: 'https://www.reddit.com/' });
    harness.webRequestBefore({
      documentUrl: 'https://www.reddit.com/',
      frameId: 0,
      method: 'GET',
      requestId: 'req-nav-1',
      tabId: 5,
      type: 'main_frame',
      url: 'https://www.reddit.com/',
    } as WebRequest.OnBeforeRequestDetailsType);
    harness.webNavigationCommitted({ frameId: 0, tabId: 5, url: 'https://www.reddit.com/' });

    assert.deepEqual(harness.mainFrameNavigations, [{ tabId: 5, url: 'https://www.reddit.com/' }]);
    assert.deepEqual(harness.mainFrameRequests, [
      { tabId: 5, url: 'https://www.reddit.com/', method: 'GET' },
    ]);
    assert.deepEqual(harness.navigationCommits, [{ tabId: 5, url: 'https://www.reddit.com/' }]);
  });
});

void describe('embedded-only navigation guard wiring', () => {
  const PAGE_URL = 'http://dep-4f1a.example/page';
  const BLOCKED_PREFIX = 'moz-extension://unit-test/blocked/blocked.html';

  function createGuardedHarness(
    options: {
      confirm?: () => Promise<boolean>;
      embeddedOnly?: boolean;
      redirectFailure?: Error;
    } = {}
  ): {
    harness: ReturnType<typeof createListenerHarness>;
    guard: EmbeddedOnlyNavigationGuard;
    guardBlocks: string[];
    guardTabRedirects: number[];
    request: (url?: string, extra?: Record<string, unknown>) => void;
    headers: (url?: string) => Promise<unknown>;
    navigate: (url?: string) => void;
  } {
    const navigationState = createNavigationState();
    const guardBlocks: string[] = [];
    const guardTabRedirects: number[] = [];
    const guard = createEmbeddedOnlyNavigationGuard({
      extensionOrigin: 'moz-extension://unit-test/',
      getNavigationPolicy: (hosts) =>
        Promise.resolve(
          new Map(hosts.map((host) => [host, { embeddedOnly: options.embeddedOnly ?? true }]))
        ),
      addBlockedDomain: (_tabId, hostname) => {
        guardBlocks.push(hostname);
      },
      saveBlockedPageContext: () => undefined,
      redirectToBlockedScreen: ({ tabId }) => {
        guardTabRedirects.push(tabId);
        return Promise.resolve();
      },
      getCurrentTabUrl: () => Promise.resolve(undefined),
      navigationState,
    });
    const harness = createListenerHarness({
      embeddedOnlyNavigationGuard: guard,
      navigationState,
      ...(options.confirm ? { confirmBlockedScreenNavigation: options.confirm } : {}),
      ...(options.redirectFailure ? { redirectFailure: options.redirectFailure } : {}),
    });

    return {
      harness,
      guard,
      guardBlocks,
      guardTabRedirects,
      request: (url = PAGE_URL, extra = {}): void => {
        harness.webRequestBefore?.({
          frameId: 0,
          method: 'GET',
          requestId: 'nav-1',
          tabId: 4,
          type: 'main_frame',
          url,
          ...extra,
        } as WebRequest.OnBeforeRequestDetailsType);
      },
      headers: (url = PAGE_URL) =>
        Promise.resolve(
          harness.webRequestHeaders?.({
            tabId: 4,
            frameId: 0,
            requestId: 'nav-1',
            type: 'main_frame',
            url,
            statusCode: 200,
            responseHeaders: [{ name: 'Content-Type', value: 'text/html' }],
          })
        ),
      navigate: (url = PAGE_URL): void => {
        harness.webNavigationBefore?.({ frameId: 0, tabId: 4, url });
      },
    };
  }

  void test('forgets the noted redirect when the preflight could not show it', async () => {
    const { guard, harness, navigate } = createGuardedHarness({
      confirm: () => Promise.resolve(true),
      redirectFailure: new Error('tab is busy'),
    });

    navigate();
    await waitForAsyncListeners();

    assert.equal(harness.redirects.length, 1);
    assert.equal(guard.isRedirecting(4), false);
  });

  void test('passes on that a commit comes from history', async () => {
    const { guard, harness, navigate, request } = createGuardedHarness({ embeddedOnly: false });
    const commit = (transitionQualifiers: string[]): void => {
      harness.webNavigationCommitted?.({
        frameId: 0,
        tabId: 4,
        url: PAGE_URL,
        transitionQualifiers,
      } as { frameId: number; tabId: number; url: string });
    };
    navigate();
    request();
    await harness.webRequestHeaders?.({
      tabId: 4,
      frameId: 0,
      requestId: 'nav-1',
      type: 'main_frame',
      url: PAGE_URL,
      statusCode: 200,
      responseHeaders: [{ name: 'Content-Type', value: 'image/png' }],
    });
    commit([]);

    // Loaded again, then left by "back" before the answer.
    navigate();
    request(PAGE_URL, { requestId: 'nav-2' });
    commit(['forward_back']);

    assert.equal(guard.getDocumentKind(4, PAGE_URL), 'document');
  });

  void test('registers a blocking main_frame header listener only with a guard', () => {
    const { harness } = createGuardedHarness();

    assert.deepEqual(harness.headersRegistration, [
      {
        filter: { urls: ['http://*/*', 'https://*/*'], types: ['main_frame'] },
        extraInfoSpec: ['blocking', 'responseHeaders'],
      },
    ]);
    assert.deepEqual(harness.completedFilters, [
      { urls: ['http://*/*', 'https://*/*'], types: ['main_frame'] },
    ]);
    assert.equal(createListenerHarness().webRequestHeaders, null);
  });

  void test('blocks the held response, whatever the method', async () => {
    for (const method of ['GET', 'POST']) {
      const { headers, navigate, request, guardBlocks } = createGuardedHarness();
      navigate();
      request(PAGE_URL, { method });

      const response = (await headers()) as { redirectUrl?: string };

      assert.ok(response.redirectUrl?.startsWith(BLOCKED_PREFIX));
      assert.match(response.redirectUrl ?? '', /error=EMBEDDED_ONLY_NAVIGATION/);
      assert.deepEqual(guardBlocks, ['dep-4f1a.example']);
    }
  });

  void test('keeps the block through the events Firefox emits after the redirect', async () => {
    const confirmed: string[] = [];
    const { harness, headers, navigate, request, guardTabRedirects } = createGuardedHarness({
      confirm: () => {
        confirmed.push('check');
        return Promise.resolve(false);
      },
    });
    navigate();
    request();
    await headers();
    const clearedBefore = harness.clearedTabs.length;

    harness.webRequestError?.({
      requestId: 'nav-1',
      tabId: 4,
      frameId: 0,
      type: 'main_frame',
      url: PAGE_URL,
      error: 'NS_BINDING_ABORTED',
    } as WebRequest.OnErrorOccurredDetailsType);
    harness.webNavigationError?.({
      tabId: 4,
      frameId: 0,
      url: PAGE_URL,
      error: 'NS_BINDING_ABORTED',
    });
    const extensionUrl = `${BLOCKED_PREFIX}?domain=dep-4f1a.example`;
    navigate(extensionUrl);
    harness.webNavigationCommitted?.({ frameId: 0, tabId: 4, url: extensionUrl });
    await waitForAsyncListeners();

    assert.equal(harness.clearedTabs.length, clearedBefore);
    assert.deepEqual(harness.redirects, []);
    assert.deepEqual(guardTabRedirects, []);
  });

  void test('a preflight that answers after the guard cannot redirect again', async () => {
    let finishPreflight: (blocked: boolean) => void = () => undefined;
    const { harness, headers, navigate, request } = createGuardedHarness({
      confirm: () =>
        new Promise<boolean>((resolve) => {
          finishPreflight = resolve;
        }),
    });
    navigate();
    await waitForAsyncListeners();
    request();
    await headers();

    finishPreflight(true);
    await waitForAsyncListeners();

    assert.deepEqual(harness.redirects, []);
    assert.deepEqual(harness.addedBlocks, []);
  });

  void test('adds nothing when the preflight redirected before the headers', async () => {
    const { harness, headers, navigate, request, guardBlocks, guardTabRedirects } =
      createGuardedHarness({ confirm: () => Promise.resolve(true) });
    navigate();
    request();
    await waitForAsyncListeners();
    assert.equal(harness.redirects.length, 1);

    assert.deepEqual(await headers(), {});
    assert.deepEqual(guardBlocks, []);
    assert.deepEqual(guardTabRedirects, []);
  });

  void test('forwards request end and tab removal so no state stays behind', async () => {
    const { harness, guard, headers, navigate, request } = createGuardedHarness({
      embeddedOnly: false,
    });
    navigate();
    request();
    await headers();
    harness.webRequestCompleted?.({ requestId: 'nav-1', tabId: 4, type: 'main_frame' });
    request(PAGE_URL, { requestId: 'nav-2' });
    harness.webRequestError?.({
      requestId: 'nav-2',
      tabId: 4,
      frameId: 0,
      type: 'main_frame',
      url: PAGE_URL,
      error: 'NS_BINDING_ABORTED',
    } as WebRequest.OnErrorOccurredDetailsType);
    harness.tabRemoved?.(4);

    assert.deepEqual(guard.getDebugState(), { pendingQueries: 0, tabs: 0 });
  });

  void test('never sends subresources to the guard', () => {
    const { guard, request } = createGuardedHarness();

    request('http://cdn-9c2b.example/pixel.png', { type: 'image', frameId: 0 });
    request('http://cdn-9c2b.example/frame', { type: 'sub_frame', frameId: 2 });

    assert.deepEqual(guard.getDebugState(), { pendingQueries: 0, tabs: 0 });
  });
});

void describe('view-source tabs are handled as the page they show', () => {
  void test('the preflight blocks a view-source load of a blocked host', async () => {
    const url = 'view-source:http://dep-77aa.example/page';
    const harness = createListenerHarness({
      confirmBlockedScreenNavigation: () => Promise.resolve(true),
      currentTabUrl: url,
    });

    harness.webNavigationBefore?.({ frameId: 0, tabId: 6, url });
    await waitForAsyncListeners();

    assert.deepEqual(
      harness.confirmCalls.map((call) => [call.hostname, call.url]),
      [['dep-77aa.example', url]]
    );
    assert.equal(harness.redirects.length, 1);
    assert.deepEqual(harness.mainFrameNavigations, [{ tabId: 6, url }]);
  });

  void test('a view-source tab anchors the requests made from it', async () => {
    const harness = createListenerHarness();

    harness.webNavigationBefore?.({
      frameId: 0,
      tabId: 6,
      url: 'view-source:http://dep-5c5c.example/page',
    });
    harness.webRequestBefore?.({
      frameId: 0,
      method: 'GET',
      requestId: 'sub-1',
      tabId: 6,
      type: 'script',
      url: 'http://cdn-5c5c.example/a.js',
    } as WebRequest.OnBeforeRequestDetailsType);
    await waitForAsyncListeners();

    assert.deepEqual(
      harness.localRuntimeDependencyCalls.map(
        (call) => (call as { anchorHost: string }).anchorHost
      ),
      ['dep-5c5c.example']
    );
  });

  void test('a blocked view-source load counts for the tab badge', async () => {
    const harness = createListenerHarness({
      confirmBlockedScreenNavigation: () => Promise.resolve(true),
    });

    harness.webNavigationBefore?.({
      frameId: 0,
      tabId: 6,
      url: 'view-source:http://dep-6c1c.example/page',
    });
    await waitForAsyncListeners();

    assert.deepEqual(
      harness.addedBlocks.map((block) => [block.tabId, block.hostname]),
      [[6, 'dep-6c1c.example']]
    );
  });

  void test('a view-source load starts the captive-portal recovery hosts of the tab', async () => {
    const recoveries: unknown[] = [];
    const harness = createListenerHarness({
      confirmBlockedScreenNavigation: () =>
        Promise.resolve({ blocked: true, portalRecoveryEligible: true }),
      recoverCaptivePortalNavigation: (context) => {
        recoveries.push((context as { portalRecoveryHosts?: string[] }).portalRecoveryHosts);
        return Promise.resolve(true);
      },
    });
    const url = 'http://dep-7c7c.example/page';

    harness.webNavigationBefore?.({ frameId: 0, tabId: 6, url: `view-source:${url}` });
    await waitForAsyncListeners();
    harness.webRequestBefore?.({
      frameId: 0,
      method: 'GET',
      requestId: 'sub-1',
      tabId: 6,
      type: 'script',
      url: 'http://cdn-7c7c.example/a.js',
    } as WebRequest.OnBeforeRequestDetailsType);
    harness.webNavigationError?.({
      tabId: 6,
      frameId: 0,
      url,
      error: 'NS_ERROR_UNKNOWN_HOST',
    });
    await waitForAsyncListeners();

    assert.deepEqual(recoveries.at(-1), ['dep-7c7c.example', 'cdn-7c7c.example']);
  });

  void test('a view-source load of loopback is skipped like the plain URL', async () => {
    const harness = createListenerHarness({
      confirmBlockedScreenNavigation: () => Promise.resolve(true),
    });

    harness.webNavigationBefore?.({
      frameId: 0,
      tabId: 6,
      url: 'view-source:http://localhost/page',
    });
    await waitForAsyncListeners();

    assert.deepEqual(harness.confirmCalls, []);
  });
});

void test('a history update reaches the embedded-only guard', () => {
  const updates: unknown[] = [];
  const harness = createListenerHarness({
    embeddedOnlyNavigationGuard: {
      handleHistoryStateUpdated: (details: unknown) => {
        updates.push(details);
      },
    } as unknown as EmbeddedOnlyNavigationGuard,
  });
  const details = { frameId: 0, tabId: 6, url: 'http://dep-8c8c.example/robots.txt' };

  harness.historyStateUpdated?.(details);

  assert.deepEqual(updates, [details]);
});

void describe('Reader View tabs are handled as the article they show', () => {
  const url = `about:reader?url=${encodeURIComponent('http://dep-9d9d.example/article')}`;

  void test('the preflight blocks the article of a blocked host', async () => {
    const harness = createListenerHarness({
      confirmBlockedScreenNavigation: () => Promise.resolve(true),
      currentTabUrl: url,
    });

    harness.webNavigationBefore?.({ frameId: 0, tabId: 6, url });
    await waitForAsyncListeners();

    assert.deepEqual(
      harness.confirmCalls.map((call) => [call.hostname, call.url]),
      [['dep-9d9d.example', url]]
    );
    assert.deepEqual(
      harness.redirects.map((redirect) => [redirect.tabId, redirect.hostname]),
      [[6, 'dep-9d9d.example']]
    );
  });

  void test('the article of an allowed host is left alone', async () => {
    const harness = createListenerHarness({
      confirmBlockedScreenNavigation: () => Promise.resolve(false),
      currentTabUrl: url,
    });

    harness.webNavigationBefore?.({ frameId: 0, tabId: 6, url });
    await waitForAsyncListeners();

    assert.equal(harness.confirmCalls.length, 1);
    assert.deepEqual(harness.redirects, []);
    assert.deepEqual(harness.addedBlocks, []);
  });
});
