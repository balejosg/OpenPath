import assert from 'node:assert/strict';
import { mock, test } from 'node:test';
import type { Browser } from 'webextension-polyfill';

import { createBackgroundRuntime } from '../src/lib/background-runtime.js';
import { createCaptivePortalRecoveryController } from '../src/lib/captive-portal-recovery-controller.js';

type RuntimeMessageListener = (
  message: unknown,
  sender: unknown,
  sendResponse: (response: unknown) => void
) => unknown;

function waitForAsyncRuntime(): Promise<void> {
  return new Promise((resolve) => {
    setTimeout(resolve, 0);
  });
}

function waitForCaptivePortalRecoveryRetry(): Promise<void> {
  return new Promise((resolve) => {
    setTimeout(resolve, 800);
  });
}

function createRuntimeHarness(): {
  browser: Browser;
  fetchBodies: unknown[];
  nativeMessages: unknown[];
  pathRuleRefreshes: number;
  subdomainRuleRefreshes: number;
  responses: unknown[];
  restoreGlobals: () => void;
  runtimeMessage: RuntimeMessageListener | null;
  tabRemovedListener: ((tabId: number) => void) | null;
  captivePortalConnectivityListener: (() => void) | null;
  captivePortalStateChangedListener: ((details: { state: string }) => void) | null;
  webRequestBeforeRequestListener: ((details: unknown) => unknown) | null;
  webRequestErrorListener: ((details: unknown) => unknown) | null;
} {
  return createRuntimeHarnessWithOptions({});
}

function createRuntimeHarnessWithOptions(options: {
  blockedPaths?: string[];
  captivePortalCanonicalUrl?: string;
  captivePortalState?: string;
  managedStorage?: unknown;
  nativeMessageResponder?: (message: unknown) => unknown;
  /**
   * Enables the persistent port. Messages it returns undefined for get the same
   * answer as the one-shot host; without it the port stays silent.
   */
  portResponder?: (
    message: Record<string, unknown>
  ) => Record<string, unknown> | Promise<Record<string, unknown>> | undefined;
  openTabs?: { id: number; url: string }[];
}): {
  browser: Browser;
  createdTabs: { url: string }[];
  fetchBodies: unknown[];
  nativeMessages: unknown[];
  pathRuleRefreshes: number;
  subdomainRuleRefreshes: number;
  tabUpdates: { tabId: number; update: { url?: string } }[];
  responses: unknown[];
  restoreGlobals: () => void;
  runtimeMessage: RuntimeMessageListener | null;
  tabRemovedListener: ((tabId: number) => void) | null;
  captivePortalConnectivityListener: (() => void) | null;
  captivePortalStateChangedListener: ((details: { state: string }) => void) | null;
  webRequestBeforeRequestListener: ((details: unknown) => unknown) | null;
  webRequestErrorListener: ((details: unknown) => unknown) | null;
  webRequestHeadersListener: ((details: unknown) => unknown) | null;
  webNavigationBeforeListener: ((details: unknown) => unknown) | null;
  webNavigationCommittedListener: ((details: unknown) => unknown) | null;
  webRequestFailureListener: ((details: unknown) => unknown) | null;
  webRequestRedirectListener: ((details: unknown) => unknown) | null;
  tabUrls: Map<number, string>;
} {
  let webNavigationCommittedListener: ((details: unknown) => unknown) | null = null;
  let webRequestHeadersListener: ((details: unknown) => unknown) | null = null;
  let webNavigationBeforeListener: ((details: unknown) => unknown) | null = null;
  let webRequestFailureListener: ((details: unknown) => unknown) | null = null;
  let webRequestRedirectListener: ((details: unknown) => unknown) | null = null;
  const nativeMessages: unknown[] = [];
  const fetchBodies: unknown[] = [];
  const responses: unknown[] = [];
  const createdTabs: { url: string }[] = [];
  const tabUpdates: { tabId: number; update: { url?: string } }[] = [];
  const tabUrls = new Map<number, string>(
    (options.openTabs ?? []).map((tab) => [tab.id, tab.url] as const)
  );
  let runtimeMessage: RuntimeMessageListener | null = null;
  let tabRemovedListener: ((tabId: number) => void) | null = null;
  let webRequestBeforeRequestListener: ((details: unknown) => unknown) | null = null;
  let webRequestErrorListener: ((details: unknown) => unknown) | null = null;
  let captivePortalConnectivityListener: (() => void) | null = null;
  let captivePortalStateChangedListener: ((details: { state: string }) => void) | null = null;
  let pathRuleRefreshes = 0;
  let subdomainRuleRefreshes = 0;
  const originalBrowser = (globalThis as { browser?: Browser }).browser;
  const originalFetch = globalThis.fetch;
  const originalSetInterval = globalThis.setInterval;
  const browser = {
    action: {
      setBadgeBackgroundColor: () => Promise.resolve(),
      setBadgeText: () => Promise.resolve(),
    },
    captivePortal: {
      canonicalURL: {
        get: () =>
          Promise.resolve({
            value:
              options.captivePortalCanonicalUrl ??
              'http://firefox-portal-detection.com/generate_204',
          }),
      },
      getState: () => Promise.resolve(options.captivePortalState ?? 'locked_portal'),
      onConnectivityAvailable: {
        addListener: (listener: () => void) => {
          captivePortalConnectivityListener = listener;
        },
      },
      onStateChanged: {
        addListener: (listener: (details: { state: string }) => void) => {
          captivePortalStateChangedListener = listener;
        },
      },
    },
    runtime: {
      connectNative: () => {
        const messageListeners: ((message: unknown) => void)[] = [];
        return {
          onDisconnect: {
            addListener: () => undefined,
          },
          ...(options.portResponder
            ? {
                onMessage: {
                  addListener: (listener: (message: unknown) => void): void => {
                    messageListeners.push(listener);
                  },
                },
                postMessage: (message: Record<string, unknown>): void => {
                  void Promise.resolve(
                    options.portResponder?.(message) ??
                      browser.runtime.sendNativeMessage('test-host', message)
                  ).then((response: unknown) => {
                    for (const listener of messageListeners) {
                      listener({ ...(response as object), id: message.id });
                    }
                  });
                },
                disconnect: (): void => undefined,
              }
            : {}),
        } as never;
      },
      getManifest: () => ({ version: '2.0.0-test' }),
      getURL: (path: string) => `moz-extension://unit-test/${path.replace(/^\/+/, '')}`,
      lastError: undefined,
      onMessage: {
        addListener: (listener: RuntimeMessageListener) => {
          runtimeMessage = listener;
        },
      },
      sendNativeMessage: (_hostName: string, message: unknown) => {
        nativeMessages.push(message);
        const customResponse = options.nativeMessageResponder?.(message);
        if (customResponse !== undefined) {
          return Promise.resolve(customResponse);
        }
        const action = (message as { action?: string }).action;
        if (action === 'get-config') {
          return Promise.resolve({
            success: true,
            requestApiUrl: 'https://api.example',
            fallbackApiUrls: [],
          });
        }
        if (action === 'get-blocked-paths') {
          pathRuleRefreshes += 1;
          return Promise.resolve({
            success: true,
            paths: options.blockedPaths ?? [],
            count: 0,
            hash: '',
            mtime: pathRuleRefreshes,
          });
        }
        if (action === 'get-blocked-subdomains') {
          subdomainRuleRefreshes += 1;
          return Promise.resolve({
            success: true,
            subdomains: [],
            count: 0,
            hash: '',
            mtime: subdomainRuleRefreshes,
          });
        }
        if (action === 'get-hostname') {
          return Promise.resolve({ success: true, hostname: 'lab-pc-01' });
        }
        if (action === 'get-machine-token') {
          return Promise.resolve({ success: true, token: 'machine-token' });
        }
        if (action === 'update-whitelist') {
          return Promise.resolve({ success: true, action: 'update-whitelist' });
        }
        if (action === 'ping') {
          return Promise.resolve({ success: true });
        }
        if (action === 'check') {
          return Promise.resolve({
            success: true,
            results: ((message as { domains?: string[] }).domains ?? []).map((domain) => ({
              domain,
              in_whitelist: false,
              policy_active: true,
              resolves: true,
            })),
          });
        }
        if (action === 'get-policy-version') {
          return Promise.resolve({ success: true, version: 'policy-v1' });
        }

        return Promise.resolve({ success: true });
      },
    },
    storage: {
      local: {
        get: () => Promise.resolve({}),
        set: () => Promise.resolve(),
      },
      managed: {
        get: () => Promise.resolve(options.managedStorage),
      },
      sync: {
        get: () => Promise.resolve({}),
      },
    },
    tabs: {
      create: (createProperties: { url?: string }) => {
        const url = createProperties.url ?? '';
        createdTabs.push({ url });
        return Promise.resolve({ id: 1000 + createdTabs.length, url });
      },
      get: (tabId: number) =>
        Promise.resolve({ id: tabId, url: tabUrls.get(tabId) ?? 'http://portal.example/app' }),
      query: () => Promise.resolve(options.openTabs ?? []),
      onRemoved: {
        addListener: (listener: (tabId: number) => void) => {
          tabRemovedListener = listener;
        },
      },
      update: (tabId: number, update: { url?: string }) => {
        tabUpdates.push({ tabId, update });
        if (update.url) tabUrls.set(tabId, update.url);
        return Promise.resolve({});
      },
    },
    webNavigation: {
      onBeforeNavigate: {
        addListener: (listener: (details: unknown) => unknown) => {
          webNavigationBeforeListener = listener;
        },
      },
      onCommitted: {
        addListener: (listener: (details: unknown) => unknown) => {
          webNavigationCommittedListener = listener;
        },
      },
      onErrorOccurred: {
        addListener: (listener: (details: unknown) => unknown) => {
          webRequestErrorListener = listener;
        },
      },
      onHistoryStateUpdated: {
        addListener: () => undefined,
      },
    },
    webRequest: {
      onBeforeRequest: {
        addListener: (listener: (details: unknown) => unknown) => {
          webRequestBeforeRequestListener = listener;
        },
      },
      onBeforeRedirect: {
        addListener: (listener: (details: unknown) => unknown) => {
          webRequestRedirectListener = listener;
        },
      },
      onErrorOccurred: {
        addListener: (listener: (details: unknown) => unknown) => {
          webRequestFailureListener = listener;
        },
      },
      onHeadersReceived: {
        addListener: (listener: (details: unknown) => unknown) => {
          webRequestHeadersListener = listener;
        },
      },
      onCompleted: {
        addListener: () => undefined,
      },
    },
  } as unknown as Browser;

  Object.assign(globalThis, {
    browser,
    fetch: (_url: string, init?: RequestInit) => {
      const body: unknown = typeof init?.body === 'string' ? JSON.parse(init.body) : {};
      fetchBodies.push(body);
      return Promise.resolve(
        new Response(JSON.stringify({ success: true, status: 'approved' }), {
          status: 200,
          headers: { 'Content-Type': 'application/json' },
        })
      );
    },
    setInterval: (() => 0) as unknown as typeof setInterval,
  });

  return {
    browser,
    createdTabs,
    fetchBodies,
    nativeMessages,
    get pathRuleRefreshes(): number {
      return pathRuleRefreshes;
    },
    get subdomainRuleRefreshes(): number {
      return subdomainRuleRefreshes;
    },
    tabUpdates,
    responses,
    restoreGlobals: (): void => {
      Object.assign(globalThis, {
        browser: originalBrowser,
        fetch: originalFetch,
        setInterval: originalSetInterval,
      });
    },
    get runtimeMessage(): RuntimeMessageListener | null {
      return runtimeMessage;
    },
    get tabRemovedListener(): ((tabId: number) => void) | null {
      return tabRemovedListener;
    },
    get webRequestBeforeRequestListener(): ((details: unknown) => unknown) | null {
      return webRequestBeforeRequestListener;
    },
    get webRequestErrorListener(): ((details: unknown) => unknown) | null {
      return webRequestErrorListener;
    },
    get webRequestHeadersListener(): ((details: unknown) => unknown) | null {
      return webRequestHeadersListener;
    },
    get webNavigationCommittedListener(): ((details: unknown) => unknown) | null {
      return webNavigationCommittedListener;
    },
    get webRequestFailureListener(): ((details: unknown) => unknown) | null {
      return webRequestFailureListener;
    },
    get webRequestRedirectListener(): ((details: unknown) => unknown) | null {
      return webRequestRedirectListener;
    },
    tabUrls,
    get webNavigationBeforeListener(): ((details: unknown) => unknown) | null {
      return webNavigationBeforeListener;
    },
    get captivePortalConnectivityListener(): (() => void) | null {
      return captivePortalConnectivityListener;
    },
    get captivePortalStateChangedListener(): ((details: { state: string }) => void) | null {
      return captivePortalStateChangedListener;
    },
  };
}

void test('background runtime skips captive portal retry when recovery resolves after a newer navigation error', async () => {
  let resolveOldRecovery!: (value: unknown) => void;
  const oldRecovery = new Promise<unknown>((resolve) => {
    resolveOldRecovery = resolve;
  });
  const harness = createRuntimeHarnessWithOptions({
    nativeMessageResponder: (message) => {
      const action = (message as { action?: string }).action;
      if (action === 'check') {
        return {
          success: true,
          results: ((message as { domains?: string[] }).domains ?? []).map((domain) => ({
            domain,
            in_whitelist: false,
            policy_active: true,
            policy_decision: 'blocked',
            policy_reason: 'default-deny',
            policy_version: 'policy-v1',
            portal_recovery_eligible: true,
            resolves: false,
          })),
        };
      }
      if (action !== 'recover-captive-portal-navigation') {
        return undefined;
      }
      return (message as { triggerHost?: string }).triggerHost === 'old.example'
        ? oldRecovery
        : { success: false };
    },
  });
  try {
    const runtime = createBackgroundRuntime(harness.browser);
    await runtime.init();
    assert.ok(harness.webRequestErrorListener);

    harness.webRequestErrorListener({
      error: 'NS_ERROR_UNKNOWN_HOST',
      frameId: 0,
      requestId: 'old-request',
      tabId: 5,
      type: 'main_frame',
      url: 'https://old.example/login',
    });
    await waitForAsyncRuntime();
    harness.webRequestErrorListener({
      error: 'NS_ERROR_UNKNOWN_HOST',
      frameId: 0,
      requestId: 'new-request',
      tabId: 5,
      type: 'main_frame',
      url: 'https://new.example/login',
    });
    await waitForAsyncRuntime();

    resolveOldRecovery({ success: true });
    await waitForAsyncRuntime();

    assert.equal(
      harness.tabUpdates.some((update) => update.update.url === 'https://old.example/login'),
      false
    );
    assert.deepEqual(harness.tabUpdates, [
      {
        tabId: 5,
        update: {
          url: 'moz-extension://unit-test/blocked/blocked.html?domain=new.example&error=NS_ERROR_UNKNOWN_HOST',
        },
      },
    ]);
  } finally {
    harness.restoreGlobals();
  }
});

void test('captive portal recovery controller gates native open on locked portal and resets limiter on state changes', async () => {
  let now = 10_000;
  let portalState = 'locked_portal';
  const recoveries: unknown[] = [];
  const reconciles: unknown[] = [];
  const tabUpdates: unknown[] = [];
  const controller = createCaptivePortalRecoveryController({
    getPortalState: () => Promise.resolve(portalState),
    logger: { info: () => undefined },
    now: () => now,
    recoverCaptivePortalNavigation: (input) => {
      if (input.operation === 'reconcile') {
        reconciles.push(input);
      } else {
        recoveries.push(input);
      }
      return Promise.resolve({ success: true });
    },
    retryNavigation: (tabId, url) => {
      tabUpdates.push({ tabId, url });
      return Promise.resolve();
    },
    sleep: () => Promise.resolve(),
  });

  assert.equal(
    await controller.recoverNavigation({
      tabId: 5,
      hostname: 'portal.example',
      url: 'https://portal.example/login',
    }),
    true
  );
  assert.equal(
    await controller.recoverNavigation({
      tabId: 5,
      hostname: 'portal.example',
      url: 'https://portal.example/login',
    }),
    false
  );

  portalState = 'not_captive';
  await controller.handlePortalStateChanged('not_captive');
  now += 1;
  portalState = 'locked_portal';

  assert.equal(
    await controller.recoverNavigation({
      tabId: 5,
      hostname: 'portal.example',
      url: 'https://portal.example/login',
    }),
    true
  );

  assert.deepEqual(recoveries, [
    { portalState: 'locked_portal', triggerHost: 'portal.example', tabId: 5 },
    { portalState: 'locked_portal', triggerHost: 'portal.example', tabId: 5 },
  ]);
  assert.deepEqual(reconciles, [
    {
      operation: 'reconcile',
      portalState: 'not_captive',
      source: 'firefox-captivePortal:state-changed',
    },
  ]);
  assert.deepEqual(tabUpdates, [
    { tabId: 5, url: 'https://portal.example/login' },
    { tabId: 5, url: 'https://portal.example/login' },
  ]);
});

void test('background runtime opens the captive portal tab once per locked-portal episode', async () => {
  const harness = createRuntimeHarnessWithOptions({
    captivePortalCanonicalUrl: 'http://firefox-portal-detection.com/generate_204',
    captivePortalState: 'locked_portal',
  });
  try {
    const runtime = createBackgroundRuntime(harness.browser);
    await runtime.init();
    assert.ok(harness.captivePortalStateChangedListener);

    harness.captivePortalStateChangedListener({ state: 'locked_portal' });
    await waitForAsyncRuntime();
    assert.deepEqual(harness.createdTabs, [
      { url: 'http://firefox-portal-detection.com/generate_204' },
    ]);

    harness.captivePortalStateChangedListener({ state: 'locked_portal' });
    await waitForAsyncRuntime();
    assert.equal(harness.createdTabs.length, 1);

    harness.captivePortalStateChangedListener({ state: 'unlocked_portal' });
    await waitForAsyncRuntime();
    harness.captivePortalStateChangedListener({ state: 'locked_portal' });
    await waitForAsyncRuntime();
    assert.equal(harness.createdTabs.length, 2);
  } finally {
    harness.restoreGlobals();
  }
});

void test('background runtime reads the canonical portal URL from the Firefox setting', async () => {
  const harness = createRuntimeHarnessWithOptions({
    captivePortalState: 'not_captive',
  });
  (
    harness.browser as unknown as {
      captivePortal: { canonicalURL: { get: () => Promise<{ value: string }> } };
    }
  ).captivePortal.canonicalURL = {
    get: (): Promise<{ value: string }> =>
      Promise.resolve({ value: 'http://portal.example/login' }),
  };
  try {
    const runtime = createBackgroundRuntime(harness.browser);
    await runtime.init();
    assert.ok(harness.captivePortalStateChangedListener);

    harness.captivePortalStateChangedListener({ state: 'locked_portal' });
    await waitForAsyncRuntime();

    assert.deepEqual(harness.createdTabs, [{ url: 'http://portal.example/login' }]);
  } finally {
    harness.restoreGlobals();
  }
});

void test('background runtime logs a canonical portal URL read failure and retries on a later locked portal', async () => {
  const harness = createRuntimeHarnessWithOptions({
    captivePortalState: 'not_captive',
  });
  let rejectCanonicalUrl = true;
  (
    harness.browser as unknown as {
      captivePortal: { canonicalURL: { get: () => Promise<{ value?: unknown }> } };
    }
  ).captivePortal.canonicalURL = {
    get: (): Promise<{ value?: unknown }> =>
      rejectCanonicalUrl
        ? Promise.reject(new Error('canonical URL unavailable'))
        : Promise.resolve({ value: 'http://portal.example/login' }),
  };
  const logged: string[] = [];
  const originalConsoleInfo = console.info;
  console.info = (message?: unknown, ...args: unknown[]): void => {
    logged.push([message, ...args].map(String).join(' '));
  };
  try {
    const runtime = createBackgroundRuntime(harness.browser);
    await runtime.init();
    assert.ok(harness.captivePortalStateChangedListener);

    harness.captivePortalStateChangedListener({ state: 'locked_portal' });
    await waitForAsyncRuntime();

    assert.deepEqual(harness.createdTabs, []);
    assert.ok(logged.some((entry) => entry.includes('canonical URL unavailable')));

    rejectCanonicalUrl = false;
    harness.captivePortalStateChangedListener({ state: 'locked_portal' });
    await waitForAsyncRuntime();

    assert.deepEqual(harness.createdTabs, [{ url: 'http://portal.example/login' }]);
  } finally {
    console.info = originalConsoleInfo;
    harness.restoreGlobals();
  }
});

void test('background runtime opens the portal tab when Firefox starts already locked', async () => {
  const harness = createRuntimeHarnessWithOptions({
    captivePortalCanonicalUrl: 'http://portal.example/login',
    captivePortalState: 'locked_portal',
  });
  try {
    const runtime = createBackgroundRuntime(harness.browser);
    await runtime.init();

    assert.deepEqual(harness.createdTabs, [{ url: 'http://portal.example/login' }]);
  } finally {
    harness.restoreGlobals();
  }
});

void test('background runtime does not open a portal tab when Firefox starts not captive', async () => {
  const harness = createRuntimeHarnessWithOptions({
    captivePortalCanonicalUrl: 'http://portal.example/login',
    captivePortalState: 'not_captive',
  });
  try {
    const runtime = createBackgroundRuntime(harness.browser);
    await runtime.init();

    assert.deepEqual(harness.createdTabs, []);
  } finally {
    harness.restoreGlobals();
  }
});

void test('background runtime leaves allowed unknown-host navigations on the browser network page', async () => {
  const harness = createRuntimeHarnessWithOptions({
    captivePortalState: 'not_captive_portal',
    nativeMessageResponder: (message) => {
      if ((message as { action?: string }).action !== 'check') {
        return undefined;
      }
      return {
        success: true,
        results: ((message as { domains?: string[] }).domains ?? []).map((domain) => ({
          domain,
          in_whitelist: true,
          policy_active: true,
          portal_recovery_eligible: false,
          resolves: false,
        })),
      };
    },
  });
  try {
    const runtime = createBackgroundRuntime(harness.browser);
    await runtime.init();
    assert.ok(harness.webRequestErrorListener);

    harness.webRequestErrorListener({
      error: 'NS_ERROR_UNKNOWN_HOST',
      frameId: 0,
      requestId: 'allowed-request',
      tabId: 5,
      type: 'main_frame',
      url: 'https://allowed.example/lesson',
    });
    await waitForAsyncRuntime();

    assert.deepEqual(harness.tabUpdates, []);
    assert.ok(
      harness.nativeMessages.some(
        (message) =>
          (message as { action?: string; domains?: string[] }).action === 'check' &&
          (message as { domains?: string[] }).domains?.includes('allowed.example') === true
      )
    );
  } finally {
    harness.restoreGlobals();
  }
});

void test('background runtime gates portal-eligible recovery on locked portal state', async () => {
  const harness = createRuntimeHarnessWithOptions({
    captivePortalState: 'not_captive',
    nativeMessageResponder: (message) => {
      if ((message as { action?: string }).action === 'check') {
        return {
          success: true,
          results: [
            {
              domain: 'portal.example',
              in_whitelist: false,
              policy_active: true,
              policy_decision: 'blocked',
              policy_reason: 'default-deny',
              policy_version: 'policy-v1',
              portal_recovery_eligible: true,
              resolves: false,
            },
          ],
        };
      }
      return undefined;
    },
  });
  try {
    const runtime = createBackgroundRuntime(harness.browser);
    await runtime.init();
    assert.ok(harness.webRequestErrorListener);

    harness.webRequestErrorListener({
      error: 'NS_ERROR_NET_TIMEOUT',
      frameId: 0,
      requestId: 'portal-request',
      tabId: 5,
      type: 'main_frame',
      url: 'https://portal.example/login',
    });
    await waitForAsyncRuntime();

    assert.equal(
      harness.nativeMessages.some(
        (message) => (message as { action?: string }).action === 'recover-captive-portal-navigation'
      ),
      false
    );
    assert.deepEqual(harness.tabUpdates, [
      {
        tabId: 5,
        update: {
          url: 'moz-extension://unit-test/blocked/blocked.html?domain=portal.example&error=NS_ERROR_NET_TIMEOUT',
        },
      },
    ]);
  } finally {
    harness.restoreGlobals();
  }
});

void test('background runtime recovers portal-eligible native-confirmed blocks before redirect', async () => {
  const harness = createRuntimeHarnessWithOptions({
    captivePortalState: 'locked_portal',
    nativeMessageResponder: (message) => {
      if ((message as { action?: string }).action === 'check') {
        return {
          success: true,
          results: [
            {
              domain: 'portal.example',
              in_whitelist: false,
              policy_active: true,
              portal_recovery_eligible: true,
              resolves: false,
            },
          ],
        };
      }
      return undefined;
    },
  });
  try {
    const runtime = createBackgroundRuntime(harness.browser);
    await runtime.init();
    assert.ok(harness.webRequestErrorListener);

    harness.webRequestErrorListener({
      error: 'NS_ERROR_NET_TIMEOUT',
      frameId: 0,
      requestId: 'portal-request',
      tabId: 5,
      type: 'main_frame',
      url: 'https://portal.example/login',
    });
    await waitForAsyncRuntime();
    await waitForCaptivePortalRecoveryRetry();

    assert.ok(
      harness.nativeMessages.some(
        (message) =>
          (message as { action?: string; triggerHost?: string }).action ===
            'recover-captive-portal-navigation' &&
          (message as { triggerHost?: string }).triggerHost === 'portal.example'
      )
    );
    assert.deepEqual(harness.tabUpdates, [
      {
        tabId: 5,
        update: { url: 'https://portal.example/login' },
      },
    ]);
  } finally {
    harness.restoreGlobals();
  }
});

void test('background runtime reconciles native recovery on captive portal connectivity events', async () => {
  const harness = createRuntimeHarnessWithOptions({});
  try {
    const runtime = createBackgroundRuntime(harness.browser);
    await runtime.init();
    assert.ok(harness.captivePortalConnectivityListener);
    assert.ok(harness.captivePortalStateChangedListener);

    harness.captivePortalConnectivityListener();
    harness.captivePortalStateChangedListener({ state: 'not_captive' });
    await waitForAsyncRuntime();

    assert.deepEqual(
      harness.nativeMessages.filter(
        (message) => (message as { operation?: string }).operation === 'reconcile'
      ),
      [
        {
          action: 'recover-captive-portal-navigation',
          operation: 'reconcile',
          portalState: 'Unknown',
          source: 'firefox-captivePortal:connectivity-available',
        },
        {
          action: 'recover-captive-portal-navigation',
          operation: 'reconcile',
          portalState: 'not_captive',
          source: 'firefox-captivePortal:state-changed',
        },
      ]
    );
  } finally {
    harness.restoreGlobals();
  }
});

void test('background runtime resets captive portal retry limiter on portal state changes', async () => {
  let captivePortalState = 'locked_portal';
  const harness = createRuntimeHarnessWithOptions({
    nativeMessageResponder: (message) => {
      if ((message as { action?: string }).action === 'check') {
        return {
          success: true,
          results: [
            {
              domain: 'portal.example',
              in_whitelist: false,
              policy_active: true,
              portal_recovery_eligible: true,
              resolves: false,
            },
          ],
        };
      }
      return undefined;
    },
  });
  (
    harness.browser as unknown as { captivePortal: { getState: () => Promise<string> } }
  ).captivePortal.getState = (): Promise<string> => Promise.resolve(captivePortalState);
  try {
    const runtime = createBackgroundRuntime(harness.browser);
    await runtime.init();
    assert.ok(harness.webRequestErrorListener);
    assert.ok(harness.captivePortalStateChangedListener);

    harness.webRequestErrorListener({
      error: 'NS_ERROR_NET_TIMEOUT',
      frameId: 0,
      requestId: 'first',
      tabId: 5,
      type: 'main_frame',
      url: 'https://portal.example/login',
    });
    await waitForAsyncRuntime();
    captivePortalState = 'unknown';
    harness.captivePortalStateChangedListener({ state: 'unknown' });
    captivePortalState = 'locked_portal';
    harness.webRequestErrorListener({
      error: 'NS_ERROR_NET_TIMEOUT',
      frameId: 0,
      requestId: 'third',
      tabId: 5,
      type: 'main_frame',
      url: 'https://portal.example/login',
    });
    await waitForAsyncRuntime();

    assert.equal(
      harness.nativeMessages.filter(
        (message) =>
          (message as { action?: string; operation?: string }).action ===
            'recover-captive-portal-navigation' &&
          (message as { operation?: string }).operation === 'open'
      ).length,
      2
    );
  } finally {
    harness.restoreGlobals();
  }
});

void test('background runtime keeps manual local update retry through native whitelist updates', async () => {
  const harness = createRuntimeHarness();
  try {
    const runtime = createBackgroundRuntime(harness.browser);
    await runtime.init();
    assert.ok(harness.runtimeMessage);

    harness.runtimeMessage(
      {
        action: 'retryLocalUpdate',
        hostname: 'api.portal-cdn.example',
        tabId: 5,
      },
      { tab: { id: 5, url: 'http://portal.example/fallback' } },
      (response) => {
        harness.responses.push(response);
      }
    );
    await waitForAsyncRuntime();

    assert.deepEqual(harness.responses, [{ success: true }]);
    assert.equal(harness.fetchBodies.length, 0);
    assert.ok(
      harness.nativeMessages.some(
        (message) =>
          (message as { action?: string }).action === 'update-whitelist' &&
          ((message as { domains?: string[] }).domains ?? []).includes('api.portal-cdn.example')
      )
    );
    assert.equal(harness.pathRuleRefreshes >= 2, true);
    assert.equal(harness.subdomainRuleRefreshes >= 2, true);
  } finally {
    harness.restoreGlobals();
  }
});

void test('background runtime exposes native diagnostics through runtime messages', async () => {
  const harness = createRuntimeHarness();
  try {
    const runtime = createBackgroundRuntime(harness.browser);
    await runtime.init();
    assert.ok(harness.runtimeMessage);

    harness.runtimeMessage(
      {
        action: 'getOpenPathDiagnostics',
        domains: [' Example.COM ', ''],
      },
      { tab: { id: 5 } },
      (response) => {
        harness.responses.push(response);
      }
    );
    await waitForAsyncRuntime();

    const diagnostics = harness.responses[0] as {
      extensionOrigin?: string;
      manifestVersion?: string;
      nativeAvailable?: boolean;
      nativeBlockedPaths?: { success?: boolean };
      nativeBlockedSubdomains?: { success?: boolean };
      nativeCheck?: { results?: { domain?: string; resolves?: boolean }[] };
      nativeRequestConfig?: {
        enabled?: boolean;
        endpointCount?: number;
        nativeEndpointCount?: number;
        valid?: boolean;
      };
      pathRules?: { count?: number; success?: boolean };
      subdomainRules?: { count?: number; success?: boolean };
      success?: boolean;
    };
    assert.equal(diagnostics.success, true);
    assert.equal(diagnostics.extensionOrigin, 'moz-extension://unit-test/');
    assert.equal(diagnostics.manifestVersion, '2.0.0-test');
    assert.equal(diagnostics.nativeAvailable, true);
    assert.deepEqual(diagnostics.nativeCheck?.results, [
      {
        domain: 'example.com',
        inWhitelist: false,
        policyActive: true,
        resolves: true,
      },
    ]);
    assert.equal(diagnostics.nativeBlockedPaths?.success, true);
    assert.equal(diagnostics.nativeBlockedSubdomains?.success, true);
    assert.deepEqual(diagnostics.nativeRequestConfig, {
      nativeEndpointCount: 1,
      endpointCount: 1,
      enabled: true,
      valid: true,
    });
    assert.equal(diagnostics.pathRules?.success, true);
    assert.equal(diagnostics.pathRules.count, 0);
    assert.equal(diagnostics.subdomainRules?.success, true);
    assert.equal(diagnostics.subdomainRules.count, 0);
  } finally {
    harness.restoreGlobals();
  }
});

void test('background runtime refreshes path rules after manual native whitelist updates', async () => {
  const harness = createRuntimeHarness();
  try {
    const runtime = createBackgroundRuntime(harness.browser);
    await runtime.init();
    assert.ok(harness.runtimeMessage);

    harness.runtimeMessage(
      { action: 'triggerWhitelistUpdate', domains: ['wikipedia.org'] },
      { tab: { id: 5 } },
      (response) => {
        harness.responses.push(response);
      }
    );
    await waitForAsyncRuntime();

    assert.deepEqual(harness.responses, [{ success: true, action: 'update-whitelist' }]);
    assert.ok(
      harness.nativeMessages.some(
        (message) =>
          (message as { action?: string; domains?: string[] }).action === 'update-whitelist' &&
          (message as { domains?: string[] }).domains?.[0] === 'wikipedia.org'
      )
    );
    assert.equal(harness.pathRuleRefreshes >= 2, true);
    assert.equal(harness.subdomainRuleRefreshes >= 2, true);
  } finally {
    harness.restoreGlobals();
  }
});

void test('background runtime submits blocked-domain requests through native config', async () => {
  const harness = createRuntimeHarness();
  try {
    const runtime = createBackgroundRuntime(harness.browser);
    await runtime.init();
    assert.ok(harness.runtimeMessage);

    harness.runtimeMessage(
      {
        action: 'submitBlockedDomainRequest',
        domain: 'blocked.example',
        reason: 'Teacher approved lesson resource',
        origin: 'https://classroom.example/activity',
        error: 'BLOCKED_PATH_POLICY:blocked.example/private',
      },
      { tab: { id: 5 } },
      (response) => {
        harness.responses.push(response);
      }
    );
    await waitForAsyncRuntime();

    assert.deepEqual(harness.responses, [{ success: true, status: 'approved' }]);
    assert.equal(harness.fetchBodies.length, 1);
    assert.deepEqual(harness.fetchBodies[0], {
      client_version: '2.0.0-test',
      domain: 'blocked.example',
      error_type: 'BLOCKED_PATH_POLICY:blocked.example/private',
      hostname: 'lab-pc-01',
      origin_host: 'https://classroom.example/activity',
      reason: 'Teacher approved lesson resource',
      token: 'machine-token',
    });
  } finally {
    harness.restoreGlobals();
  }
});

void test('background runtime preserves blocked original URLs in background state', async () => {
  const harness = createRuntimeHarnessWithOptions({
    blockedPaths: ['blocked.example/private'],
  });
  try {
    const runtime = createBackgroundRuntime(harness.browser);
    await runtime.init();
    assert.ok(harness.runtimeMessage);
    assert.ok(harness.webRequestBeforeRequestListener);

    const outcome = harness.webRequestBeforeRequestListener({
      documentUrl: 'https://classroom.example/activity',
      frameId: 0,
      originUrl: 'https://classroom.example/activity',
      requestId: 'request-1',
      tabId: 5,
      type: 'main_frame',
      url: 'https://blocked.example/private/page?student=1',
    });
    assert.ok(outcome && typeof outcome === 'object' && 'redirectUrl' in outcome);
    const redirectUrl = new URL((outcome as { redirectUrl: string }).redirectUrl);
    assert.equal(redirectUrl.searchParams.get('domain'), 'blocked.example');
    assert.equal(redirectUrl.searchParams.has('url'), false);

    harness.runtimeMessage(
      { action: 'getBlockedPageContext', domain: 'blocked.example' },
      { tab: { id: 5 } },
      (response) => {
        harness.responses.push(response);
      }
    );
    await waitForAsyncRuntime();
    assert.deepEqual(harness.responses[0], {
      success: true,
      context: {
        domain: 'blocked.example',
        originalUrl: 'https://blocked.example/private/page?student=1',
      },
    });

    assert.ok(harness.tabRemovedListener);
    harness.tabRemovedListener(5);
  } finally {
    harness.restoreGlobals();
  }
});

// A native responder that confirms `blocked.example` (and any checked domain) as a policy block:
// not whitelisted, policy active, does not resolve to a real IP.
function respondWithConfirmedBlock(message: unknown): unknown {
  if ((message as { action?: string }).action !== 'check') {
    return undefined;
  }
  return {
    success: true,
    results: ((message as { domains?: string[] }).domains ?? []).map((domain) => ({
      domain,
      in_whitelist: false,
      policy_active: true,
      policy_decision: 'blocked',
      policy_reason: 'default-deny',
      policy_version: 'policy-v1',
      resolves: false,
    })),
  };
}

function countNativeChecks(nativeMessages: unknown[], domain: string): number {
  return nativeMessages.filter(
    (message) =>
      (message as { action?: string }).action === 'check' &&
      ((message as { domains?: string[] }).domains ?? []).includes(domain)
  ).length;
}

void test('background runtime serves a repeat blocked navigation from the decision cache without a second native check', async () => {
  const harness = createRuntimeHarnessWithOptions({
    captivePortalState: 'not_captive_portal',
    nativeMessageResponder: respondWithConfirmedBlock,
  });
  try {
    const runtime = createBackgroundRuntime(harness.browser);
    await runtime.init();
    assert.ok(harness.webRequestErrorListener);

    harness.webRequestErrorListener({
      error: 'NS_ERROR_NET_TIMEOUT',
      frameId: 0,
      requestId: 'first',
      tabId: 5,
      type: 'main_frame',
      url: 'https://blocked.example/a',
    });
    await waitForAsyncRuntime();

    assert.equal(countNativeChecks(harness.nativeMessages, 'blocked.example'), 1);
    assert.equal(harness.tabUpdates.length, 1);

    // Different tab and URL (so the per-tab redirect dedup does not apply), same host.
    harness.webRequestErrorListener({
      error: 'NS_ERROR_NET_TIMEOUT',
      frameId: 0,
      requestId: 'second',
      tabId: 6,
      type: 'main_frame',
      url: 'https://blocked.example/b',
    });
    await waitForAsyncRuntime();

    // Still redirects to the blocked screen, but reuses the cached decision — no extra native check.
    assert.equal(countNativeChecks(harness.nativeMessages, 'blocked.example'), 1);
    assert.equal(harness.tabUpdates.length, 2);
  } finally {
    harness.restoreGlobals();
  }
});

void test('background runtime re-checks a blocked host after the decision cache TTL expires', async () => {
  let currentNow = 1000;
  const harness = createRuntimeHarnessWithOptions({
    captivePortalState: 'not_captive_portal',
    nativeMessageResponder: respondWithConfirmedBlock,
  });
  try {
    const runtime = createBackgroundRuntime(harness.browser, { now: () => currentNow });
    await runtime.init();
    assert.ok(harness.webRequestErrorListener);

    harness.webRequestErrorListener({
      error: 'NS_ERROR_NET_TIMEOUT',
      frameId: 0,
      requestId: 'first',
      tabId: 5,
      type: 'main_frame',
      url: 'https://blocked.example/a',
    });
    await waitForAsyncRuntime();
    assert.equal(countNativeChecks(harness.nativeMessages, 'blocked.example'), 1);

    // Advance past the 5s decision TTL.
    currentNow = 1000 + 6000;

    harness.webRequestErrorListener({
      error: 'NS_ERROR_NET_TIMEOUT',
      frameId: 0,
      requestId: 'second',
      tabId: 6,
      type: 'main_frame',
      url: 'https://blocked.example/b',
    });
    await waitForAsyncRuntime();
    assert.equal(countNativeChecks(harness.nativeMessages, 'blocked.example'), 2);
  } finally {
    harness.restoreGlobals();
  }
});

void test('background runtime drops cached block decisions after a whitelist update', async () => {
  const harness = createRuntimeHarnessWithOptions({
    captivePortalState: 'not_captive_portal',
    nativeMessageResponder: respondWithConfirmedBlock,
  });
  try {
    const runtime = createBackgroundRuntime(harness.browser);
    await runtime.init();
    assert.ok(harness.webRequestErrorListener);
    assert.ok(harness.runtimeMessage);

    harness.webRequestErrorListener({
      error: 'NS_ERROR_NET_TIMEOUT',
      frameId: 0,
      requestId: 'first',
      tabId: 5,
      type: 'main_frame',
      url: 'https://blocked.example/a',
    });
    await waitForAsyncRuntime();
    assert.equal(countNativeChecks(harness.nativeMessages, 'blocked.example'), 1);

    harness.runtimeMessage(
      { action: 'triggerWhitelistUpdate', domains: ['blocked.example'] },
      { tab: { id: 5 } },
      (response) => {
        harness.responses.push(response);
      }
    );
    await waitForAsyncRuntime();

    // The cache was invalidated by the whitelist update, so the host is confirmed again.
    harness.webRequestErrorListener({
      error: 'NS_ERROR_NET_TIMEOUT',
      frameId: 0,
      requestId: 'second',
      tabId: 6,
      type: 'main_frame',
      url: 'https://blocked.example/b',
    });
    await waitForAsyncRuntime();
    assert.equal(countNativeChecks(harness.nativeMessages, 'blocked.example'), 2);
  } finally {
    harness.restoreGlobals();
  }
});

void test('background runtime redirects already-open tabs when policy removes their host', async () => {
  const harness = createRuntimeHarnessWithOptions({
    openTabs: [{ id: 7, url: 'http://blocked.example/page' }],
    nativeMessageResponder: (message) => {
      if ((message as { action?: string }).action !== 'check') return undefined;
      return {
        success: true,
        results: [
          {
            domain: 'blocked.example',
            in_whitelist: false,
            policy_active: true,
            policy_decision: 'blocked',
            policy_reason: 'default-deny',
            policy_version: 'policy-v1',
          },
        ],
      };
    },
  });
  try {
    const runtime = createBackgroundRuntime(harness.browser);
    await runtime.init();
    await waitForAsyncRuntime();

    assert.deepEqual(
      harness.tabUpdates.filter((update) => update.tabId === 7),
      [
        {
          tabId: 7,
          update: {
            url: 'moz-extension://unit-test/blocked/blocked.html?domain=blocked.example&error=POLICY_BLOCKED',
          },
        },
      ]
    );
  } finally {
    harness.restoreGlobals();
  }
});

void test('background runtime re-reads the local-content policy to verify access', async () => {
  let decision = 'blocked';
  const harness = createRuntimeHarnessWithOptions({
    captivePortalState: 'not_captive_portal',
    nativeMessageResponder: (message) => {
      if ((message as { action?: string }).action !== 'get-local-content-policy') {
        return undefined;
      }
      return {
        success: true,
        action: 'get-local-content-policy',
        policy_decision: decision,
        policy_reason: decision === 'allowed' ? 'local-content' : 'local-content-not-allowed',
        policy_version: `policy-${decision}`,
      };
    },
  });
  const verify = async (): Promise<unknown> => {
    assert.ok(harness.runtimeMessage);
    harness.runtimeMessage(
      { action: 'verifyLocalContentAccess' },
      { tab: { id: 5 } },
      (response) => {
        harness.responses.push(response);
      }
    );
    await waitForAsyncRuntime();
    return harness.responses.at(-1);
  };
  try {
    const runtime = createBackgroundRuntime(harness.browser);
    await runtime.init();
    assert.deepEqual(await verify(), { success: true, allowed: false });
    decision = 'allowed';
    assert.deepEqual(await verify(), { success: true, allowed: true });
  } finally {
    harness.restoreGlobals();
  }
});

void test('background runtime refreshes the local-content verdict at startup and after update flows', async () => {
  const harness = createRuntimeHarnessWithOptions({
    captivePortalState: 'not_captive_portal',
    nativeMessageResponder: (message) => {
      if ((message as { action?: string }).action !== 'get-local-content-policy') {
        return undefined;
      }
      return {
        success: true,
        action: 'get-local-content-policy',
        policy_decision: 'blocked',
        policy_reason: 'local-content-not-allowed',
        policy_version: 'policy-v1',
      };
    },
  });
  const countLocalContentChecks = (): number =>
    harness.nativeMessages.filter(
      (message) => (message as { action?: string }).action === 'get-local-content-policy'
    ).length;
  try {
    const runtime = createBackgroundRuntime(harness.browser);
    await runtime.init();
    assert.equal(countLocalContentChecks(), 1);

    assert.ok(harness.runtimeMessage);
    harness.runtimeMessage(
      { action: 'triggerWhitelistUpdate', domains: ['localhost'] },
      { tab: { id: 5 } },
      (response) => {
        harness.responses.push(response);
      }
    );
    await waitForAsyncRuntime();
    assert.equal(countLocalContentChecks(), 2);

    harness.runtimeMessage(
      { action: 'retryLocalUpdate', hostname: 'example.com', tabId: 5 },
      { tab: { id: 5 } },
      (response) => {
        harness.responses.push(response);
      }
    );
    await waitForAsyncRuntime();
    assert.equal(countLocalContentChecks(), 3);
  } finally {
    harness.restoreGlobals();
  }
});

void test('background runtime refreshes the loopback verdict at startup and after update flows', async () => {
  const harness = createRuntimeHarnessWithOptions({
    captivePortalState: 'not_captive_portal',
    nativeMessageResponder: (message) => {
      if ((message as { action?: string }).action !== 'check') {
        return undefined;
      }
      return {
        success: true,
        results: ((message as { domains?: string[] }).domains ?? []).map((domain) => ({
          domain,
          in_whitelist: domain === 'localhost',
          policy_active: true,
          policy_decision: domain === 'localhost' ? 'allowed' : 'blocked',
          policy_reason: domain === 'localhost' ? 'loopback' : 'default-deny',
          policy_version: 'policy-v1',
          resolves: false,
        })),
      };
    },
  });
  try {
    const runtime = createBackgroundRuntime(harness.browser);
    await runtime.init();
    assert.equal(countNativeChecks(harness.nativeMessages, 'localhost'), 1);

    assert.ok(harness.runtimeMessage);
    harness.runtimeMessage(
      { action: 'triggerWhitelistUpdate', domains: ['localhost'] },
      { tab: { id: 5 } },
      (response) => {
        harness.responses.push(response);
      }
    );
    await waitForAsyncRuntime();
    assert.equal(countNativeChecks(harness.nativeMessages, 'localhost'), 2);

    harness.runtimeMessage(
      { action: 'retryLocalUpdate', hostname: 'example.com', tabId: 5 },
      { tab: { id: 5 } },
      (response) => {
        harness.responses.push(response);
      }
    );
    await waitForAsyncRuntime();
    assert.equal(countNativeChecks(harness.nativeMessages, 'localhost'), 3);
  } finally {
    harness.restoreGlobals();
  }
});

void test('background runtime in managed mode routes refreshes through get-signed-policy only', async () => {
  const keyPair = await globalThis.crypto.subtle.generateKey(
    { name: 'ECDSA', namedCurve: 'P-256' },
    true,
    ['sign', 'verify']
  );
  const rawPub = new Uint8Array(await globalThis.crypto.subtle.exportKey('raw', keyPair.publicKey));
  const digest = new Uint8Array(await globalThis.crypto.subtle.digest('SHA-256', rawPub));
  const keyId = Array.from(digest.slice(0, 8))
    .map((b) => b.toString(16).padStart(2, '0'))
    .join('');
  const b64u = (bytes: Uint8Array): string =>
    Buffer.from(bytes)
      .toString('base64')
      .replace(/\+/g, '-')
      .replace(/\//g, '_')
      .replace(/=+$/, '');
  const nowMs = Date.now();
  const payload = {
    schemaVersion: 1,
    seq: 1,
    issuedAt: new Date(nowMs - 5_000).toISOString(),
    expiresAt: new Date(nowMs + 600_000).toISOString(),
    policyVersion: 'signed-v1',
    policyActive: true,
    disabled: false,
    failOpen: false,
    captivePortalActive: false,
    embeddedOnlyGuardDisabled: false,
    blockedPaths: [],
    allowedPaths: [],
    blockedSubdomains: [],
    loopbackDecision: 'blocked' as const,
    localContentDecision: 'blocked' as const,
    embeddedOnlyDomains: [],
    captivePortalDomains: [],
  };
  const payloadB64Url = b64u(new TextEncoder().encode(JSON.stringify(payload)));
  const sig = new Uint8Array(
    await globalThis.crypto.subtle.sign(
      { name: 'ECDSA', hash: 'SHA-256' },
      keyPair.privateKey,
      new TextEncoder().encode(payloadB64Url)
    )
  );
  const envelope = {
    schemaVersion: 1,
    alg: 'ES256',
    keyId,
    payloadB64Url,
    signatureB64Url: b64u(sig),
  };
  const managedStorage = {
    schemaVersion: 1,
    managed: true,
    killSwitch: false,
    keyId,
    publicKey: b64u(rawPub),
    nativeHostExpected: true,
    startupPolicy: {
      policyVersion: 'startup-v0',
      policyActive: true,
      disabled: false,
      failOpen: false,
      captivePortalActive: false,
      embeddedOnlyGuardDisabled: false,
      blockedPaths: [],
      allowedPaths: [],
      blockedSubdomains: [],
      loopbackDecision: 'blocked',
      localContentDecision: 'blocked',
      embeddedOnlyDomains: [],
      captivePortalDomains: [],
    },
  };
  const harness = createRuntimeHarnessWithOptions({
    captivePortalState: 'not_captive_portal',
    managedStorage,
    nativeMessageResponder: (message) => {
      if ((message as { action?: string }).action === 'get-signed-policy') {
        return { success: true, action: 'get-signed-policy', envelope };
      }
      return undefined;
    },
  });
  try {
    const runtime = createBackgroundRuntime(harness.browser);
    await runtime.init();
    assert.ok(harness.runtimeMessage);
    harness.runtimeMessage(
      { action: 'triggerWhitelistUpdate', domains: ['example.edu'] },
      { tab: { id: 5 } },
      (response) => {
        harness.responses.push(response);
      }
    );
    await waitForAsyncRuntime();
    harness.runtimeMessage(
      { action: 'verifyLocalContentAccess' },
      { tab: { id: 5 } },
      (response) => {
        harness.responses.push(response);
      }
    );
    await waitForAsyncRuntime();
    const actions = harness.nativeMessages.map((m) => (m as { action?: string }).action);
    assert.ok(actions.filter((a) => a === 'get-signed-policy').length >= 3);
    assert.equal(actions.includes('get-blocked-paths'), false);
    assert.equal(actions.includes('get-blocked-subdomains'), false);
    assert.equal(actions.includes('get-allowed-paths'), false);
    assert.equal(actions.includes('get-local-content-policy'), false);
  } finally {
    harness.restoreGlobals();
  }
});

void test('background runtime blocks an embedded-only page answered over the persistent port', async () => {
  const harness = createRuntimeHarnessWithOptions({
    portResponder: (message) => {
      if (message.action === 'ping') {
        return { success: true, protocolVersion: 2, capabilities: ['navigation-policy'] };
      }
      if (message.action === 'get-navigation-policy') {
        return {
          success: true,
          action: 'get-navigation-policy',
          results: (message.domains as string[]).map((domain) => ({
            domain,
            embedded_only: true,
            policy_version: 'policy-v1',
          })),
        };
      }
      return undefined;
    },
  });
  try {
    const runtime = createBackgroundRuntime(harness.browser);
    await runtime.init();
    const request = {
      frameId: 0,
      method: 'GET',
      requestId: 'nav-1',
      tabId: 5,
      type: 'main_frame',
      url: 'https://dep-7d3e.example/page',
    };
    assert.ok(harness.webRequestBeforeRequestListener);
    assert.ok(harness.webRequestHeadersListener);
    harness.webRequestBeforeRequestListener(request);

    const response = (await harness.webRequestHeadersListener({
      ...request,
      statusCode: 200,
      responseHeaders: [{ name: 'Content-Type', value: 'text/html' }],
    })) as { redirectUrl?: string };

    assert.equal(
      response.redirectUrl,
      'moz-extension://unit-test/blocked/blocked.html?domain=dep-7d3e.example&error=EMBEDDED_ONLY_NAVIGATION'
    );
  } finally {
    harness.restoreGlobals();
  }
});

void test('background runtime blocks late when the policy answer takes 8 s', async () => {
  const harness = createRuntimeHarnessWithOptions({
    portResponder: (message) => {
      if (message.action === 'ping') {
        return { success: true, protocolVersion: 2, capabilities: ['navigation-policy'] };
      }
      if (message.action === 'get-navigation-policy') {
        return new Promise((resolve) => {
          setTimeout(() => {
            resolve({
              success: true,
              action: 'get-navigation-policy',
              results: (message.domains as string[]).map((domain) => ({
                domain,
                embedded_only: true,
                policy_version: 'policy-v1',
              })),
            });
          }, 8_000);
        });
      }
      return undefined;
    },
  });
  const flush = async (): Promise<void> => {
    for (let i = 0; i < 50; i += 1) {
      await Promise.resolve();
    }
  };
  try {
    const runtime = createBackgroundRuntime(harness.browser);
    await runtime.init();
    await waitForAsyncRuntime();
    mock.timers.enable({ apis: ['setTimeout'] });
    const request = {
      frameId: 0,
      method: 'GET',
      requestId: 'nav-1',
      tabId: 5,
      type: 'main_frame',
      url: 'https://dep-2a9c.example/page',
    };
    assert.ok(harness.webRequestBeforeRequestListener);
    assert.ok(harness.webRequestHeadersListener);
    harness.webRequestBeforeRequestListener(request);
    const held = harness.webRequestHeadersListener({
      ...request,
      statusCode: 200,
      responseHeaders: [{ name: 'Content-Type', value: 'text/html' }],
    });
    await flush();

    mock.timers.tick(4_000);
    assert.deepEqual(await held, {}, 'the hold expires first');
    assert.equal(harness.tabUpdates.length, 0);

    mock.timers.tick(4_000);
    await flush();

    assert.deepEqual(
      harness.tabUpdates.map(({ tabId, update }) => [tabId, update.url]),
      [
        [
          5,
          'moz-extension://unit-test/blocked/blocked.html?domain=dep-2a9c.example&error=EMBEDDED_ONLY_NAVIGATION',
        ],
      ]
    );
  } finally {
    mock.timers.reset();
    harness.restoreGlobals();
  }
});

void test('background runtime re-examines open tabs when the port comes back', async () => {
  mock.timers.enable({ apis: ['Date'], now: Date.now() });
  let probes = 0;
  const harness = createRuntimeHarnessWithOptions({
    openTabs: [{ id: 1, url: 'http://open-5b8c.example/' }],
    portResponder: (message) => {
      if (message.action !== 'ping') {
        return undefined;
      }
      probes += 1;
      return probes === 1
        ? { success: false }
        : { success: true, protocolVersion: 2, capabilities: ['navigation-policy'] };
    },
  });
  const openTabChecks = (): number =>
    harness.nativeMessages.filter((message) => {
      const { action, domains } = message as { action?: string; domains?: string[] };
      return action === 'check' && domains?.includes('open-5b8c.example') === true;
    }).length;
  try {
    const runtime = createBackgroundRuntime(harness.browser);
    await runtime.init();
    const before = openTabChecks();

    mock.timers.tick(10 * 60_000);
    assert.ok(harness.webNavigationBeforeListener);
    harness.webNavigationBeforeListener({ frameId: 0, tabId: 9, url: 'http://other.example/' });
    await waitForAsyncRuntime();

    assert.equal(probes, 2);
    assert.equal(openTabChecks(), before + 1);
  } finally {
    mock.timers.reset();
    harness.restoreGlobals();
  }
});

/** A host that answers every navigation-policy question with `embedded_only`. */
function embeddedOnlyPort(message: Record<string, unknown>): Record<string, unknown> | undefined {
  if (message.action === 'ping') {
    return { success: true, protocolVersion: 2, capabilities: ['navigation-policy'] };
  }
  if (message.action === 'get-navigation-policy') {
    return {
      success: true,
      action: 'get-navigation-policy',
      results: (message.domains as string[]).map((domain) => ({
        domain,
        embedded_only: true,
        policy_version: 'policy-v1',
      })),
    };
  }
  return undefined;
}

void test('background runtime replaces an open embedded-only tab once, not in history', async () => {
  const harness = createRuntimeHarnessWithOptions({
    openTabs: [{ id: 3, url: 'view-source:https://dep-4a4a.example/page' }],
    portResponder: embeddedOnlyPort,
  });
  try {
    const runtime = createBackgroundRuntime(harness.browser);
    await runtime.init();
    await waitForAsyncRuntime();
    await waitForAsyncRuntime();

    assert.deepEqual(harness.tabUpdates, [
      {
        tabId: 3,
        update: {
          url: 'moz-extension://unit-test/blocked/blocked.html?domain=dep-4a4a.example&error=EMBEDDED_ONLY_NAVIGATION',
          loadReplace: true,
        },
      },
    ]);
  } finally {
    harness.restoreGlobals();
  }
});

void test('background runtime examines a page committed without response headers', async () => {
  const harness = createRuntimeHarnessWithOptions({ portResponder: embeddedOnlyPort });
  try {
    const runtime = createBackgroundRuntime(harness.browser);
    await runtime.init();
    await waitForAsyncRuntime();
    const details = { frameId: 0, tabId: 9, url: 'https://dep-5e5e.example/app' };
    harness.tabUrls.set(9, details.url);

    assert.ok(harness.webNavigationBeforeListener);
    assert.ok(harness.webNavigationCommittedListener);
    harness.webNavigationBeforeListener(details);
    harness.webNavigationCommittedListener(details);
    await waitForAsyncRuntime();

    assert.deepEqual(
      harness.tabUpdates.map(({ tabId, update }) => [tabId, update.url]),
      [
        [
          9,
          'moz-extension://unit-test/blocked/blocked.html?domain=dep-5e5e.example&error=EMBEDDED_ONLY_NAVIGATION',
        ],
      ]
    );
  } finally {
    harness.restoreGlobals();
  }
});

void test('background runtime marks embedded-only verify results and saves the page URL', async () => {
  const harness = createRuntimeHarnessWithOptions({
    openTabs: [{ id: 3, url: 'view-source:https://dep-6f6f.example/page' }],
    portResponder: embeddedOnlyPort,
    nativeMessageResponder: (message) => {
      const { action, domains } = message as { action?: string; domains?: string[] };
      return action === 'check'
        ? { success: true, results: domains?.map((domain) => ({ domain, in_whitelist: true })) }
        : undefined;
    },
  });
  try {
    const runtime = createBackgroundRuntime(harness.browser);
    await runtime.init();
    await waitForAsyncRuntime();
    await waitForAsyncRuntime();
    assert.ok(harness.runtimeMessage);

    const send = async (message: unknown, sender: unknown): Promise<unknown> => {
      let response: unknown;
      harness.runtimeMessage?.(message, sender, (value) => {
        response = value;
      });
      await waitForAsyncRuntime();
      return response;
    };

    assert.deepEqual(await send({ action: 'verifyDomains', domains: ['dep-6f6f.example'] }, {}), {
      success: true,
      results: [{ domain: 'dep-6f6f.example', inWhitelist: true, embeddedOnly: true }],
    });
    assert.deepEqual(
      await send(
        { action: 'getBlockedPageContext', domain: 'dep-6f6f.example' },
        { tab: { id: 3 } }
      ),
      {
        success: true,
        context: { domain: 'dep-6f6f.example', originalUrl: 'https://dep-6f6f.example/page' },
      }
    );
  } finally {
    harness.restoreGlobals();
  }
});

void test('background runtime saves the article of an embedded-only Reader View tab', async () => {
  const harness = createRuntimeHarnessWithOptions({
    openTabs: [{ id: 3, url: 'about:reader?url=https%3A%2F%2Fdep-6f6f.example%2Fpage' }],
    portResponder: embeddedOnlyPort,
    nativeMessageResponder: (message) => {
      const { action, domains } = message as { action?: string; domains?: string[] };
      return action === 'check'
        ? { success: true, results: domains?.map((domain) => ({ domain, in_whitelist: true })) }
        : undefined;
    },
  });
  try {
    const runtime = createBackgroundRuntime(harness.browser);
    await runtime.init();
    await waitForAsyncRuntime();
    await waitForAsyncRuntime();
    assert.ok(harness.runtimeMessage);

    const send = async (message: unknown, sender: unknown): Promise<unknown> => {
      let response: unknown;
      harness.runtimeMessage?.(message, sender, (value) => {
        response = value;
      });
      await waitForAsyncRuntime();
      return response;
    };

    assert.deepEqual(await send({ action: 'verifyDomains', domains: ['dep-6f6f.example'] }, {}), {
      success: true,
      results: [{ domain: 'dep-6f6f.example', inWhitelist: true, embeddedOnly: true }],
    });
    assert.deepEqual(
      await send(
        { action: 'getBlockedPageContext', domain: 'dep-6f6f.example' },
        { tab: { id: 3 } }
      ),
      {
        success: true,
        context: { domain: 'dep-6f6f.example', originalUrl: 'https://dep-6f6f.example/page' },
      }
    );
  } finally {
    harness.restoreGlobals();
  }
});

void test('background runtime suppresses navigation policy when native host is tampered', async () => {
  const keyPair = await globalThis.crypto.subtle.generateKey(
    { name: 'ECDSA', namedCurve: 'P-256' },
    true,
    ['sign', 'verify']
  );
  const rawPub = new Uint8Array(await globalThis.crypto.subtle.exportKey('raw', keyPair.publicKey));
  const digest = new Uint8Array(await globalThis.crypto.subtle.digest('SHA-256', rawPub));
  const keyId = Array.from(digest.slice(0, 8))
    .map((b) => b.toString(16).padStart(2, '0'))
    .join('');
  const b64u = (bytes: Uint8Array): string =>
    Buffer.from(bytes)
      .toString('base64')
      .replace(/\+/g, '-')
      .replace(/\//g, '_')
      .replace(/=+$/, '');
  let navPolicyCalls = 0;
  let signedPolicyCalls = 0;
  const managedStorage = {
    schemaVersion: 1,
    managed: true,
    killSwitch: false,
    keyId,
    publicKey: b64u(rawPub),
    nativeHostExpected: true,
    startupPolicy: {
      policyVersion: 'startup-v0',
      policyActive: true,
      disabled: false,
      failOpen: false,
      captivePortalActive: false,
      embeddedOnlyGuardDisabled: false,
      blockedPaths: [],
      allowedPaths: [],
      blockedSubdomains: [],
      loopbackDecision: 'blocked',
      localContentDecision: 'blocked',
      embeddedOnlyDomains: [],
      captivePortalDomains: [],
    },
  };
  const harness = createRuntimeHarnessWithOptions({
    captivePortalState: 'not_captive_portal',
    managedStorage,
    portResponder: (message) => {
      if (message.action === 'ping') {
        return {
          success: true,
          protocolVersion: 2,
          capabilities: ['signed-policy', 'navigation-policy'],
        };
      }
      if (message.action === 'get-signed-policy') {
        signedPolicyCalls += 1;
        return {
          success: true,
          action: 'get-signed-policy',
          envelope: {
            schemaVersion: 1,
            alg: 'ES256',
            keyId,
            payloadB64Url: 'bad',
            signatureB64Url: 'bad',
          },
        };
      }
      if (message.action === 'get-navigation-policy') {
        navPolicyCalls += 1;
        return {
          success: true,
          action: 'get-navigation-policy',
          results: [],
        };
      }
      return undefined;
    },
  });
  try {
    const runtime = createBackgroundRuntime(harness.browser);
    await runtime.init();
    await waitForAsyncRuntime();
    assert.ok(signedPolicyCalls >= 1);
    assert.ok(harness.webRequestBeforeRequestListener);
    assert.ok(harness.webRequestHeadersListener);
    const request = {
      frameId: 0,
      method: 'GET',
      requestId: 'tamper-1',
      tabId: 9,
      type: 'main_frame',
      url: 'https://dep-tamper.example/page',
    };
    const beforeResult = harness.webRequestBeforeRequestListener(request) as {
      redirectUrl?: string;
    };
    assert.match(beforeResult.redirectUrl ?? '', /NATIVE_HOST_TAMPERED/);
    await harness.webRequestHeadersListener({
      ...request,
      statusCode: 200,
      responseHeaders: [{ name: 'content-type', value: 'text/html' }],
    });
    assert.equal(navPolicyCalls, 0);

    let versionAnswer: unknown;
    assert.ok(harness.runtimeMessage);
    harness.runtimeMessage({ action: 'getLocalPolicyVersion' }, { tab: { id: 9 } }, (response) => {
      versionAnswer = response;
    });
    await waitForAsyncRuntime();
    assert.deepEqual(versionAnswer, { success: false });
  } finally {
    harness.restoreGlobals();
  }
});

void test('background runtime refreshes signed policy when the persistent port reconnects in managed mode', async () => {
  const keyPair = await globalThis.crypto.subtle.generateKey(
    { name: 'ECDSA', namedCurve: 'P-256' },
    true,
    ['sign', 'verify']
  );
  const rawPub = new Uint8Array(await globalThis.crypto.subtle.exportKey('raw', keyPair.publicKey));
  const digest = new Uint8Array(await globalThis.crypto.subtle.digest('SHA-256', rawPub));
  const keyId = Array.from(digest.slice(0, 8))
    .map((b) => b.toString(16).padStart(2, '0'))
    .join('');
  const b64u = (bytes: Uint8Array): string =>
    Buffer.from(bytes)
      .toString('base64')
      .replace(/\+/g, '-')
      .replace(/\//g, '_')
      .replace(/=+$/, '');
  const nowMs = Date.now();
  const payload = {
    schemaVersion: 1,
    seq: 1,
    issuedAt: new Date(nowMs - 5_000).toISOString(),
    expiresAt: new Date(nowMs + 600_000).toISOString(),
    policyVersion: 'signed-v1',
    policyActive: true,
    disabled: false,
    failOpen: false,
    captivePortalActive: false,
    embeddedOnlyGuardDisabled: false,
    blockedPaths: [],
    allowedPaths: [],
    blockedSubdomains: [],
    loopbackDecision: 'blocked' as const,
    localContentDecision: 'blocked' as const,
    embeddedOnlyDomains: [],
    captivePortalDomains: [],
  };
  const payloadB64Url = b64u(new TextEncoder().encode(JSON.stringify(payload)));
  const sig = new Uint8Array(
    await globalThis.crypto.subtle.sign(
      { name: 'ECDSA', hash: 'SHA-256' },
      keyPair.privateKey,
      new TextEncoder().encode(payloadB64Url)
    )
  );
  const envelope = {
    schemaVersion: 1,
    alg: 'ES256',
    keyId,
    payloadB64Url,
    signatureB64Url: b64u(sig),
  };
  const managedStorage = {
    schemaVersion: 1,
    managed: true,
    killSwitch: false,
    keyId,
    publicKey: b64u(rawPub),
    nativeHostExpected: true,
    startupPolicy: {
      policyVersion: 'startup-v0',
      policyActive: true,
      disabled: false,
      failOpen: false,
      captivePortalActive: false,
      embeddedOnlyGuardDisabled: false,
      blockedPaths: [],
      allowedPaths: [],
      blockedSubdomains: [],
      loopbackDecision: 'blocked',
      localContentDecision: 'blocked',
      embeddedOnlyDomains: [],
      captivePortalDomains: [],
    },
  };
  let signedPolicyCalls = 0;
  let policyVersionCalls = 0;
  const harness = createRuntimeHarnessWithOptions({
    captivePortalState: 'not_captive_portal',
    managedStorage,
    portResponder: (message) => {
      if (message.action === 'ping') {
        return {
          success: true,
          protocolVersion: 2,
          capabilities: ['signed-policy', 'navigation-policy'],
        };
      }
      if (message.action === 'get-signed-policy') {
        signedPolicyCalls += 1;
        return { success: true, action: 'get-signed-policy', envelope };
      }
      if (message.action === 'get-policy-version') {
        policyVersionCalls += 1;
        return { success: true, version: 'signed-v1' };
      }
      return undefined;
    },
  });
  try {
    const runtime = createBackgroundRuntime(harness.browser);
    await runtime.init();
    await waitForAsyncRuntime();
    assert.ok(signedPolicyCalls >= 1);
    assert.ok(policyVersionCalls >= 1);
  } finally {
    harness.restoreGlobals();
  }
});

void test('background runtime fetches local hosts on port ready in managed mode and blocks own LAN IP and hostname', async () => {
  const keyPair = await globalThis.crypto.subtle.generateKey(
    { name: 'ECDSA', namedCurve: 'P-256' },
    true,
    ['sign', 'verify']
  );
  const rawPub = new Uint8Array(await globalThis.crypto.subtle.exportKey('raw', keyPair.publicKey));
  const digest = new Uint8Array(await globalThis.crypto.subtle.digest('SHA-256', rawPub));
  const keyId = Array.from(digest.slice(0, 8))
    .map((b) => b.toString(16).padStart(2, '0'))
    .join('');
  const b64u = (bytes: Uint8Array): string =>
    Buffer.from(bytes)
      .toString('base64')
      .replace(/\+/g, '-')
      .replace(/\//g, '_')
      .replace(/=+$/, '');
  const nowMs = Date.now();
  const payload = {
    schemaVersion: 1,
    seq: 1,
    issuedAt: new Date(nowMs - 5_000).toISOString(),
    expiresAt: new Date(nowMs + 600_000).toISOString(),
    policyVersion: 'signed-v1',
    policyActive: true,
    disabled: false,
    failOpen: false,
    captivePortalActive: false,
    embeddedOnlyGuardDisabled: false,
    blockedPaths: [],
    allowedPaths: [],
    blockedSubdomains: [],
    loopbackDecision: 'blocked' as const,
    localContentDecision: 'blocked' as const,
    embeddedOnlyDomains: [],
    captivePortalDomains: [],
  };
  const payloadB64Url = b64u(new TextEncoder().encode(JSON.stringify(payload)));
  const sig = new Uint8Array(
    await globalThis.crypto.subtle.sign(
      { name: 'ECDSA', hash: 'SHA-256' },
      keyPair.privateKey,
      new TextEncoder().encode(payloadB64Url)
    )
  );
  const envelope = {
    schemaVersion: 1,
    alg: 'ES256',
    keyId,
    payloadB64Url,
    signatureB64Url: b64u(sig),
  };
  const managedStorage = {
    schemaVersion: 1,
    managed: true,
    killSwitch: false,
    keyId,
    publicKey: b64u(rawPub),
    nativeHostExpected: true,
    startupPolicy: {
      policyVersion: 'startup-v0',
      policyActive: true,
      disabled: false,
      failOpen: false,
      captivePortalActive: false,
      embeddedOnlyGuardDisabled: false,
      blockedPaths: [],
      allowedPaths: [],
      blockedSubdomains: [],
      loopbackDecision: 'blocked',
      localContentDecision: 'blocked',
      embeddedOnlyDomains: [],
      captivePortalDomains: [],
    },
  };
  let localHostsCalls = 0;
  const harness = createRuntimeHarnessWithOptions({
    captivePortalState: 'not_captive_portal',
    managedStorage,
    portResponder: (message) => {
      if (message.action === 'ping') {
        return {
          success: true,
          protocolVersion: 2,
          capabilities: ['signed-policy', 'navigation-policy', 'local-hosts'],
        };
      }
      if (message.action === 'get-signed-policy') {
        return { success: true, action: 'get-signed-policy', envelope };
      }
      if (message.action === 'get-policy-version') {
        return { success: true, version: 'signed-v1' };
      }
      if (message.action === 'get-local-hosts') {
        localHostsCalls += 1;
        return {
          success: true,
          action: 'get-local-hosts',
          ips: ['172.23.1.50'],
          hostnames: ['aula-pc09', 'aula-pc09.local'],
        };
      }
      return undefined;
    },
  });
  try {
    const runtime = createBackgroundRuntime(harness.browser);
    await runtime.init();
    await waitForAsyncRuntime();
    assert.ok(localHostsCalls >= 1);
    assert.ok(harness.webRequestBeforeRequestListener);

    const ownIp = harness.webRequestBeforeRequestListener({
      frameId: 0,
      method: 'GET',
      requestId: 'lh-1',
      tabId: 1,
      type: 'main_frame',
      url: 'http://172.23.1.50:8080/proxy',
    }) as { redirectUrl?: string };
    assert.match(ownIp.redirectUrl ?? '', /LOOPBACK_NOT_ALLOWED/);

    const ownName = harness.webRequestBeforeRequestListener({
      frameId: 0,
      method: 'GET',
      requestId: 'lh-2',
      tabId: 1,
      type: 'main_frame',
      url: 'http://aula-pc09:8080/proxy',
    }) as { redirectUrl?: string };
    assert.match(ownName.redirectUrl ?? '', /LOOPBACK_NOT_ALLOWED/);

    const gateway = harness.webRequestBeforeRequestListener({
      frameId: 0,
      method: 'GET',
      requestId: 'lh-3',
      tabId: 1,
      type: 'main_frame',
      url: 'http://172.23.0.1/',
    });
    assert.equal(gateway, undefined);
  } finally {
    harness.restoreGlobals();
  }
});

void test('background runtime suppresses get-local-hosts when native host is tampered', async () => {
  const keyPair = await globalThis.crypto.subtle.generateKey(
    { name: 'ECDSA', namedCurve: 'P-256' },
    true,
    ['sign', 'verify']
  );
  const rawPub = new Uint8Array(await globalThis.crypto.subtle.exportKey('raw', keyPair.publicKey));
  const digest = new Uint8Array(await globalThis.crypto.subtle.digest('SHA-256', rawPub));
  const keyId = Array.from(digest.slice(0, 8))
    .map((b) => b.toString(16).padStart(2, '0'))
    .join('');
  const b64u = (bytes: Uint8Array): string =>
    Buffer.from(bytes)
      .toString('base64')
      .replace(/\+/g, '-')
      .replace(/\//g, '_')
      .replace(/=+$/, '');
  const managedStorage = {
    schemaVersion: 1,
    managed: true,
    killSwitch: false,
    keyId,
    publicKey: b64u(rawPub),
    nativeHostExpected: true,
    startupPolicy: {
      policyVersion: 'startup-v0',
      policyActive: true,
      disabled: false,
      failOpen: false,
      captivePortalActive: false,
      embeddedOnlyGuardDisabled: false,
      blockedPaths: [],
      allowedPaths: [],
      blockedSubdomains: [],
      loopbackDecision: 'blocked',
      localContentDecision: 'blocked',
      embeddedOnlyDomains: [],
      captivePortalDomains: [],
    },
  };
  let localHostsCallsAfterTamper = 0;
  let tampered = false;
  const harness = createRuntimeHarnessWithOptions({
    captivePortalState: 'not_captive_portal',
    managedStorage,
    portResponder: (message) => {
      if (message.action === 'ping') {
        return {
          success: true,
          protocolVersion: 2,
          capabilities: ['signed-policy', 'navigation-policy', 'local-hosts'],
        };
      }
      if (message.action === 'get-signed-policy') {
        tampered = true;
        return {
          success: true,
          action: 'get-signed-policy',
          envelope: {
            schemaVersion: 1,
            alg: 'ES256',
            keyId,
            payloadB64Url: 'bad',
            signatureB64Url: 'bad',
          },
        };
      }
      if (message.action === 'get-policy-version') {
        return { success: true, version: 'v-tamper' };
      }
      if (message.action === 'get-local-hosts') {
        if (tampered) {
          localHostsCallsAfterTamper += 1;
        }
        return { success: true, action: 'get-local-hosts', ips: ['172.23.1.50'], hostnames: [] };
      }
      return undefined;
    },
  });
  try {
    const runtime = createBackgroundRuntime(harness.browser);
    await runtime.init();
    await waitForAsyncRuntime();
    assert.equal(tampered, true);
    const before = localHostsCallsAfterTamper;
    assert.ok(harness.runtimeMessage);
    harness.runtimeMessage(
      { action: 'triggerWhitelistUpdate', domains: ['example.edu'] },
      { tab: { id: 5 } },
      (response) => {
        harness.responses.push(response);
      }
    );
    await waitForAsyncRuntime();
    assert.equal(localHostsCallsAfterTamper, before);
  } finally {
    harness.restoreGlobals();
  }
});

void test('background runtime catches up after stale signed-policy race and reconciles open self-host tab', async () => {
  const keyPair = await globalThis.crypto.subtle.generateKey(
    { name: 'ECDSA', namedCurve: 'P-256' },
    true,
    ['sign', 'verify']
  );
  const rawPub = new Uint8Array(await globalThis.crypto.subtle.exportKey('raw', keyPair.publicKey));
  const digest = new Uint8Array(await globalThis.crypto.subtle.digest('SHA-256', rawPub));
  const keyId = Array.from(digest.slice(0, 8))
    .map((b) => b.toString(16).padStart(2, '0'))
    .join('');
  const b64u = (bytes: Uint8Array): string =>
    Buffer.from(bytes)
      .toString('base64')
      .replace(/\+/g, '-')
      .replace(/\//g, '_')
      .replace(/=+$/, '');
  const signEnvelope = async (
    seq: number,
    policyVersion: string,
    loopbackDecision: 'allowed' | 'blocked'
  ): Promise<Record<string, unknown>> => {
    const nowMs = Date.now();
    const payload = {
      schemaVersion: 1,
      seq,
      issuedAt: new Date(nowMs - 5_000).toISOString(),
      expiresAt: new Date(nowMs + 600_000).toISOString(),
      policyVersion,
      policyActive: true,
      disabled: false,
      failOpen: false,
      captivePortalActive: false,
      embeddedOnlyGuardDisabled: false,
      blockedPaths: [],
      allowedPaths: [],
      blockedSubdomains: [],
      loopbackDecision,
      localContentDecision: 'blocked' as const,
      embeddedOnlyDomains: [],
      captivePortalDomains: [],
    };
    const payloadB64Url = b64u(new TextEncoder().encode(JSON.stringify(payload)));
    const sig = new Uint8Array(
      await globalThis.crypto.subtle.sign(
        { name: 'ECDSA', hash: 'SHA-256' },
        keyPair.privateKey,
        new TextEncoder().encode(payloadB64Url)
      )
    );
    return {
      schemaVersion: 1,
      alg: 'ES256',
      keyId,
      payloadB64Url,
      signatureB64Url: b64u(sig),
    };
  };

  const envAllow = await signEnvelope(1, 'signed-v1', 'allowed');
  const envBlock = await signEnvelope(2, 'signed-v2', 'blocked');
  const managedStorage = {
    schemaVersion: 1,
    managed: true,
    killSwitch: false,
    keyId,
    publicKey: b64u(rawPub),
    nativeHostExpected: true,
    startupPolicy: {
      policyVersion: 'startup-v0',
      policyActive: true,
      disabled: false,
      failOpen: false,
      captivePortalActive: false,
      embeddedOnlyGuardDisabled: false,
      blockedPaths: [],
      allowedPaths: [],
      blockedSubdomains: [],
      loopbackDecision: 'allowed',
      localContentDecision: 'blocked',
      embeddedOnlyDomains: [],
      captivePortalDomains: [],
    },
  };

  let policyVersion = 'signed-v1';
  let currentEnvelope: Record<string, unknown> = envAllow;
  const openTabs = [{ id: 12, url: 'http://192.168.1.35:18080/s4c-allow' }];
  const harness = createRuntimeHarnessWithOptions({
    captivePortalState: 'not_captive_portal',
    managedStorage,
    openTabs,
    portResponder: (message) => {
      if (message.action === 'ping') {
        return {
          success: true,
          protocolVersion: 2,
          capabilities: ['signed-policy', 'navigation-policy', 'local-hosts'],
        };
      }
      if (message.action === 'get-signed-policy') {
        return { success: true, action: 'get-signed-policy', envelope: currentEnvelope };
      }
      if (message.action === 'get-policy-version') {
        return { success: true, version: policyVersion };
      }
      if (message.action === 'get-local-hosts') {
        return {
          success: true,
          action: 'get-local-hosts',
          ips: ['192.168.1.35'],
          hostnames: ['op-w11-pro', 'op-w11-pro.local'],
        };
      }
      if (message.action === 'check') {
        return {
          success: true,
          results: ((message.domains as string[] | undefined) ?? []).map((domain) => ({
            domain,
            in_whitelist: true,
            policy_active: true,
            policy_decision: 'allowed',
            policy_reason: 'allowlist',
            policy_version: policyVersion,
          })),
        };
      }
      return undefined;
    },
  });

  const intervalCallbacks: { ms: number; fn: () => void }[] = [];
  try {
    globalThis.setInterval = ((fn: () => void, ms: number) => {
      intervalCallbacks.push({ ms, fn });
      return 1 as unknown as ReturnType<typeof setInterval>;
    }) as typeof setInterval;
    const runtime = createBackgroundRuntime(harness.browser, {
      signedPolicyCatchupDelayMs: 40,
    });
    await runtime.init();
    await waitForAsyncRuntime();
    assert.equal(harness.tabUpdates.length, 0);

    // Simulate the S4c race: whitelist.txt advances to signed-v2 while signed-policy.json is still seq=1 (allowed).
    policyVersion = 'signed-v2';
    const reconcileTick = intervalCallbacks.find((entry) => entry.ms === 5_000);
    assert.ok(reconcileTick, 'expected 5s tab reconciliation interval');
    reconcileTick.fn();
    await waitForAsyncRuntime();
    assert.equal(harness.tabUpdates.length, 0);

    // Now signed-policy.json finishes updating to seq=2 (blocked). The catch-up refresh must apply it
    // and reconcile the already-open self-host tab automatically.
    currentEnvelope = envBlock;
    await new Promise<void>((resolve) => {
      setTimeout(resolve, 120);
    });
    await waitForAsyncRuntime();

    const redirected = harness.tabUpdates.filter((update) => update.tabId === 12);
    assert.equal(redirected.length, 1);
    assert.match(redirected[0]?.update.url ?? '', /LOOPBACK_NOT_ALLOWED%3A192\.168\.1\.35/);
  } finally {
    harness.restoreGlobals();
  }
});

void test('background runtime reconciles already-open tab when selfHostsController discovers a new local IP', async () => {
  const keyPair = await globalThis.crypto.subtle.generateKey(
    { name: 'ECDSA', namedCurve: 'P-256' },
    true,
    ['sign', 'verify']
  );
  const rawPub = new Uint8Array(await globalThis.crypto.subtle.exportKey('raw', keyPair.publicKey));
  const digest = new Uint8Array(await globalThis.crypto.subtle.digest('SHA-256', rawPub));
  const keyId = Array.from(digest.slice(0, 8))
    .map((b) => b.toString(16).padStart(2, '0'))
    .join('');
  const b64u = (bytes: Uint8Array): string =>
    Buffer.from(bytes)
      .toString('base64')
      .replace(/\+/g, '-')
      .replace(/\//g, '_')
      .replace(/=+$/, '');
  const nowMs = Date.now();
  const payload = {
    schemaVersion: 1,
    seq: 1,
    issuedAt: new Date(nowMs - 5_000).toISOString(),
    expiresAt: new Date(nowMs + 600_000).toISOString(),
    policyVersion: 'signed-v1',
    policyActive: true,
    disabled: false,
    failOpen: false,
    captivePortalActive: false,
    embeddedOnlyGuardDisabled: false,
    blockedPaths: [],
    allowedPaths: [],
    blockedSubdomains: [],
    loopbackDecision: 'blocked' as const,
    localContentDecision: 'blocked' as const,
    embeddedOnlyDomains: [],
    captivePortalDomains: [],
  };
  const payloadB64Url = b64u(new TextEncoder().encode(JSON.stringify(payload)));
  const sig = new Uint8Array(
    await globalThis.crypto.subtle.sign(
      { name: 'ECDSA', hash: 'SHA-256' },
      keyPair.privateKey,
      new TextEncoder().encode(payloadB64Url)
    )
  );
  const envelope = {
    schemaVersion: 1,
    alg: 'ES256',
    keyId,
    payloadB64Url,
    signatureB64Url: b64u(sig),
  };
  const managedStorage = {
    schemaVersion: 1,
    managed: true,
    killSwitch: false,
    keyId,
    publicKey: b64u(rawPub),
    nativeHostExpected: true,
    startupPolicy: {
      policyVersion: 'startup-v0',
      policyActive: true,
      disabled: false,
      failOpen: false,
      captivePortalActive: false,
      embeddedOnlyGuardDisabled: false,
      blockedPaths: [],
      allowedPaths: [],
      blockedSubdomains: [],
      loopbackDecision: 'blocked',
      localContentDecision: 'blocked',
      embeddedOnlyDomains: [],
      captivePortalDomains: [],
    },
  };

  let localIps = ['192.168.1.35'];
  const onlineListeners: (() => void)[] = [];
  const origAddEventListener = globalThis.addEventListener;
  globalThis.addEventListener = ((type: string, listener: EventListenerOrEventListenerObject) => {
    if (type === 'online' && typeof listener === 'function') {
      onlineListeners.push(listener as () => void);
    }
  }) as typeof globalThis.addEventListener;

  const harness = createRuntimeHarnessWithOptions({
    captivePortalState: 'not_captive_portal',
    managedStorage,
    openTabs: [{ id: 15, url: 'http://192.168.56.20:18080/' }],
    portResponder: (message) => {
      if (message.action === 'ping') {
        return {
          success: true,
          protocolVersion: 2,
          capabilities: ['signed-policy', 'navigation-policy', 'local-hosts'],
        };
      }
      if (message.action === 'get-signed-policy') {
        return { success: true, action: 'get-signed-policy', envelope };
      }
      if (message.action === 'get-policy-version') {
        return { success: true, version: 'signed-v1' };
      }
      if (message.action === 'get-local-hosts') {
        return {
          success: true,
          action: 'get-local-hosts',
          ips: localIps,
          hostnames: ['op-w11-pro', 'op-w11-pro.local'],
        };
      }
      if (message.action === 'check') {
        return {
          success: true,
          results: ((message.domains as string[] | undefined) ?? []).map((domain) => ({
            domain,
            in_whitelist: true,
            policy_active: true,
            policy_decision: 'allowed',
            policy_reason: 'allowlist',
            policy_version: 'signed-v1',
          })),
        };
      }
      return undefined;
    },
  });

  try {
    const runtime = createBackgroundRuntime(harness.browser);
    await runtime.init();
    await waitForAsyncRuntime();
    assert.equal(harness.tabUpdates.length, 0);

    // A network event discovers the new local IP while the tab is already open.
    localIps = ['192.168.1.35', '192.168.56.20'];
    for (const listener of onlineListeners) {
      listener();
    }
    await waitForAsyncRuntime();

    const redirected = harness.tabUpdates.filter((update) => update.tabId === 15);
    assert.equal(redirected.length, 1);
    assert.match(redirected[0]?.update.url ?? '', /LOOPBACK_NOT_ALLOWED%3A192\.168\.56\.20/);
  } finally {
    globalThis.addEventListener = origAddEventListener;
    harness.restoreGlobals();
  }
});

/** Plays the listener events Firefox emits for main-frame navigations of one runtime. */
async function createNavigationDriver(): Promise<{
  harness: ReturnType<typeof createRuntimeHarnessWithOptions>;
  request: (tabId: number, requestId: string, url: string) => void;
  upgrade: (tabId: number, requestId: string, url: string, statusCode?: number) => void;
  /** The load fails: webNavigation reports it before the error page is committed. */
  fail: (tabId: number, url: string) => void;
  /** webRequest reports the same failure, at times only after that commit. */
  lateNetworkError: (tabId: number, requestId: string, url: string) => void;
  commit: (tabId: number, url: string) => void;
  preflight: (tabId: number, url: string) => Promise<void>;
  savedUrl: (tabId: number, domain: string) => Promise<string | null>;
  blockedScreenReplaces: () => boolean[];
}> {
  const harness = createRuntimeHarnessWithOptions({
    nativeMessageResponder: (message) => {
      const { action, domains } = message as { action?: string; domains?: string[] };
      return action === 'check'
        ? {
            success: true,
            results: domains?.map((domain) => ({
              domain,
              in_whitelist: false,
              policy_active: true,
              policy_decision: 'blocked',
              policy_reason: 'not-in-allowlist',
              policy_version: 'policy-v1',
            })),
          }
        : undefined;
    },
  });
  const runtime = createBackgroundRuntime(harness.browser);
  await runtime.init();
  await waitForAsyncRuntime();
  const request = (tabId: number, requestId: string, url: string): void => {
    harness.tabUrls.set(tabId, 'about:blank');
    harness.webRequestBeforeRequestListener?.({
      frameId: 0,
      method: 'GET',
      requestId,
      tabId,
      type: 'main_frame',
      url,
    });
  };
  return {
    harness,
    request,
    upgrade: (tabId, requestId, url, statusCode = 0): void => {
      const redirectUrl = url.replace(/^http:/, 'https:');
      harness.webRequestRedirectListener?.({
        frameId: 0,
        redirectUrl,
        requestId,
        statusCode,
        tabId,
        type: 'main_frame',
        url,
      });
      request(tabId, requestId, redirectUrl);
    },
    fail: (tabId, url): void => {
      // Firefox words these as codes; this one is NS_ERROR_UNKNOWN_HOST.
      // The harness keeps this webNavigation listener under its older name.
      harness.webRequestErrorListener?.({
        error: 'Error code 2152398878',
        frameId: 0,
        tabId,
        url,
      });
    },
    lateNetworkError: (tabId, requestId, url): void => {
      harness.webRequestFailureListener?.({
        error: 'NS_ERROR_UNKNOWN_HOST',
        frameId: 0,
        requestId,
        tabId,
        type: 'main_frame',
        url,
      });
    },
    commit: (tabId, url): void => {
      harness.tabUrls.set(tabId, url);
      harness.webNavigationCommittedListener?.({ frameId: 0, tabId, url });
    },
    preflight: async (tabId, url): Promise<void> => {
      harness.webNavigationBeforeListener?.({ frameId: 0, tabId, url });
      await waitForAsyncRuntime();
      await waitForAsyncRuntime();
    },
    savedUrl: async (tabId, domain): Promise<string | null> => {
      let response: unknown;
      harness.runtimeMessage?.(
        { action: 'getBlockedPageContext', domain },
        { tab: { id: tabId } },
        (value) => {
          response = value;
        }
      );
      await waitForAsyncRuntime();
      return (
        (response as { context?: { originalUrl?: string } | null }).context?.originalUrl ?? null
      );
    },
    blockedScreenReplaces: (): boolean[] =>
      harness.tabUpdates
        .filter(({ update }) => update.url?.includes('blocked/blocked.html'))
        .map(({ update }) => (update as { loadReplace?: boolean }).loadReplace === true),
  };
}

void test('background runtime saves the http address the browser upgraded to https', async () => {
  const nav = await createNavigationDriver();
  try {
    nav.request(5, '1', 'http://blocked.example/page?q=1');
    nav.upgrade(5, '1', 'http://blocked.example/page?q=1');
    await nav.preflight(5, 'https://blocked.example/page?q=1');

    assert.equal(await nav.savedUrl(5, 'blocked.example'), 'http://blocked.example/page?q=1');
  } finally {
    nav.harness.restoreGlobals();
  }
});

void test('background runtime never downgrades an address that was https from the start', async () => {
  const nav = await createNavigationDriver();
  try {
    nav.request(5, '1', 'https://blocked.example/page');
    await nav.preflight(5, 'https://blocked.example/page');

    assert.equal(await nav.savedUrl(5, 'blocked.example'), 'https://blocked.example/page');

    // The same tab asked for http before; a later https navigation is its own request.
    nav.request(5, '2', 'http://blocked.example/page');
    nav.upgrade(5, '2', 'http://blocked.example/page');
    nav.request(5, '3', 'https://blocked.example/page');
    await nav.preflight(5, 'https://blocked.example/page');

    assert.equal(await nav.savedUrl(5, 'blocked.example'), 'https://blocked.example/page');
  } finally {
    nav.harness.restoreGlobals();
  }
});

void test('background runtime keeps https after a server redirect or for another address', async () => {
  const nav = await createNavigationDriver();
  try {
    nav.request(5, '1', 'http://blocked.example/');
    nav.upgrade(5, '1', 'http://blocked.example/', 301);
    await nav.preflight(5, 'https://blocked.example/');
    assert.equal(await nav.savedUrl(5, 'blocked.example'), 'https://blocked.example/');

    nav.request(6, '2', 'http://blocked.example/');
    nav.upgrade(6, '2', 'http://blocked.example/');
    await nav.preflight(6, 'https://blocked.example/other');
    assert.equal(await nav.savedUrl(6, 'blocked.example'), 'https://blocked.example/other');

    nav.request(7, '3', 'http://blocked.example/');
    nav.upgrade(7, '3', 'http://blocked.example/');
    await nav.preflight(7, 'https://other.example/');
    assert.equal(await nav.savedUrl(7, 'other.example'), 'https://other.example/');
  } finally {
    nav.harness.restoreGlobals();
  }
});

void test('background runtime forgets an upgrade with its tab and never shares it', async () => {
  const nav = await createNavigationDriver();
  try {
    nav.request(5, '1', 'http://blocked.example/');
    nav.upgrade(5, '1', 'http://blocked.example/');

    await nav.preflight(6, 'https://blocked.example/');
    assert.equal(await nav.savedUrl(6, 'blocked.example'), 'https://blocked.example/');

    nav.harness.tabRemovedListener?.(5);
    await nav.preflight(5, 'https://blocked.example/');
    assert.equal(await nav.savedUrl(5, 'blocked.example'), 'https://blocked.example/');
  } finally {
    nav.harness.restoreGlobals();
  }
});

void test('background runtime replaces the failed attempt with the blocked screen', async () => {
  const nav = await createNavigationDriver();
  try {
    nav.request(5, '1', 'http://blocked.example/');
    nav.upgrade(5, '1', 'http://blocked.example/');
    nav.fail(5, 'https://blocked.example/');
    nav.commit(5, 'https://blocked.example/');
    nav.lateNetworkError(5, '1', 'https://blocked.example/');
    await waitForAsyncRuntime();
    await waitForAsyncRuntime();

    assert.deepEqual(nav.blockedScreenReplaces(), [true]);
  } finally {
    nav.harness.restoreGlobals();
  }
});

void test('background runtime keeps the open page while the blocked load has no error page', async () => {
  const nav = await createNavigationDriver();
  try {
    // Still loading: the history entry on screen is the page the student had open.
    nav.request(5, '1', 'http://blocked.example/');
    await nav.preflight(5, 'http://blocked.example/');

    assert.deepEqual(nav.blockedScreenReplaces(), [false]);
  } finally {
    nav.harness.restoreGlobals();
  }
});

void test('background runtime covers a failed load once its error page is committed', async () => {
  const nav = await createNavigationDriver();
  try {
    nav.request(6, '2', 'https://blocked.example/');
    nav.fail(6, 'https://blocked.example/');
    await nav.preflight(6, 'https://blocked.example/');
    // Covering it now would race the error page, which would stay in the history.
    assert.deepEqual(nav.blockedScreenReplaces(), []);

    nav.commit(6, 'https://blocked.example/');
    await waitForAsyncRuntime();
    await waitForAsyncRuntime();

    assert.deepEqual(nav.blockedScreenReplaces(), [true]);
  } finally {
    nav.harness.restoreGlobals();
  }
});

void test('background runtime does not replace a page loaded after a failed attempt', async () => {
  const nav = await createNavigationDriver();
  try {
    nav.request(5, '1', 'https://allowed.example/');
    nav.commit(5, 'https://allowed.example/');
    await nav.preflight(5, 'https://blocked.example/');

    // An error page that the student already left must not count either.
    nav.request(6, '2', 'https://offline.example/');
    nav.fail(6, 'https://offline.example/');
    nav.commit(6, 'https://offline.example/');
    await waitForAsyncRuntime();
    await waitForAsyncRuntime();
    nav.harness.tabUpdates.length = 0;
    nav.request(6, '3', 'https://allowed.example/');
    nav.commit(6, 'https://allowed.example/');
    await nav.preflight(6, 'https://offline.example/');

    assert.deepEqual(nav.blockedScreenReplaces(), [false]);
  } finally {
    nav.harness.restoreGlobals();
  }
});
