import assert from 'node:assert/strict';
/* eslint-disable @typescript-eslint/no-floating-promises -- navigation callbacks are intentionally advanced with tick() */
import { describe, test } from 'node:test';
import type { WebRequest } from 'webextension-polyfill';

import { createBlockedScreenNavigationController } from '../src/lib/blocked-screen-navigation-controller.js';

interface BlockedScreenContext {
  tabId: number;
  hostname: string;
  error: string;
  origin: string | null;
}

interface ConfirmBlockedScreenContext extends BlockedScreenContext {
  url: string;
}

void describe('blocked screen navigation controller', () => {
  void test('native policy preflight records and redirects only after confirmation succeeds', async () => {
    const addedBlocks: BlockedScreenContext[] = [];
    const redirects: BlockedScreenContext[] = [];
    const controller = createBlockedScreenNavigationController({
      addBlockedDomain: (tabId, hostname, error, origin) => {
        addedBlocks.push({ tabId, hostname, error, origin: origin ?? null });
      },
      confirmBlockedScreenNavigation: () => Promise.resolve(true),
      getBlockedScreenUrl: () => 'moz-extension://unit-test/blocked/blocked.html',
      getCurrentTabUrl: () => Promise.resolve('https://blocked.example/lesson'),
      now: () => 1000,
      redirectToBlockedScreen: (context) => {
        redirects.push(context);
        return Promise.resolve();
      },
    });

    controller.handleNativePolicyNavigationPreflight({
      frameId: 0,
      tabId: 4,
      url: 'https://blocked.example/lesson',
    });
    await new Promise((resolve) => setTimeout(resolve, 0));

    assert.deepEqual(addedBlocks, [
      {
        tabId: 4,
        hostname: 'blocked.example',
        error: 'OPENPATH_NATIVE_POLICY_BLOCKED',
        origin: null,
      },
    ]);
    assert.deepEqual(redirects, [
      {
        tabId: 4,
        hostname: 'blocked.example',
        error: 'OPENPATH_NATIVE_POLICY_BLOCKED',
        origin: null,
      },
    ]);
  });

  void test('the error of a view-source load is matched to its preflight', async () => {
    const confirmed: string[] = [];
    const controller = createBlockedScreenNavigationController({
      addBlockedDomain: () => undefined,
      confirmBlockedScreenNavigation: (context) => {
        confirmed.push(context.error);
        return Promise.resolve(false);
      },
      getCurrentTabUrl: () => Promise.resolve(undefined),
      redirectToBlockedScreen: () => Promise.resolve(),
    });

    await controller.handleNativePolicyNavigationPreflight({
      frameId: 0,
      tabId: 4,
      url: 'view-source:https://dep-9c1c.example/lesson',
    });
    // Firefox reports the error with the plain URL.
    await controller.handleBlockedScreenNavigationError(
      {
        error: 'NS_ERROR_UNKNOWN_HOST',
        tabId: 4,
        type: 'main_frame',
        url: 'https://dep-9c1c.example/lesson',
      },
      { recordBlockedDomain: true }
    );

    assert.deepEqual(confirmed, ['OPENPATH_NATIVE_POLICY_BLOCKED', 'NS_ERROR_UNKNOWN_HOST']);
  });

  void test('duplicate redirect window suppresses late duplicate errors', async () => {
    const redirects: BlockedScreenContext[] = [];
    const controller = createBlockedScreenNavigationController({
      addBlockedDomain: () => undefined,
      confirmBlockedScreenNavigation: () => Promise.resolve(true),
      getBlockedScreenUrl: () => 'moz-extension://unit-test/blocked/blocked.html',
      getCurrentTabUrl: () => Promise.resolve('https://late.example/lesson'),
      now: () => 2000,
      redirectToBlockedScreen: (context) => {
        redirects.push(context);
        return Promise.resolve();
      },
    });

    controller.handleNativePolicyNavigationPreflight({
      frameId: 0,
      tabId: 8,
      url: 'https://late.example/lesson',
    });
    await new Promise((resolve) => setTimeout(resolve, 0));
    controller.handleBlockedScreenNavigationError(
      {
        error: 'NS_ERROR_NET_TIMEOUT',
        tabId: 8,
        type: 'main_frame',
        url: 'https://late.example/lesson',
      } as WebRequest.OnErrorOccurredDetailsType,
      { recordBlockedDomain: true, requestType: 'main_frame' }
    );
    await new Promise((resolve) => setTimeout(resolve, 0));

    assert.deepEqual(redirects, [
      {
        tabId: 8,
        hostname: 'late.example',
        error: 'OPENPATH_NATIVE_POLICY_BLOCKED',
        origin: null,
      },
    ]);
  });

  void test('already-on-blocked-screen tabs do not reload', async () => {
    const redirects: BlockedScreenContext[] = [];
    const controller = createBlockedScreenNavigationController({
      addBlockedDomain: () => undefined,
      confirmBlockedScreenNavigation: () => Promise.resolve(true),
      getBlockedScreenUrl: () => 'moz-extension://unit-test/blocked/blocked.html',
      getCurrentTabUrl: () =>
        Promise.resolve('moz-extension://unit-test/blocked/blocked.html?domain=blocked.example'),
      redirectToBlockedScreen: (context) => {
        redirects.push(context);
        return Promise.resolve();
      },
    });

    controller.handleBlockedScreenNavigationError(
      {
        error: 'NS_ERROR_NET_TIMEOUT',
        tabId: 9,
        type: 'main_frame',
        url: 'https://blocked.example/favicon.ico',
      } as WebRequest.OnErrorOccurredDetailsType,
      { recordBlockedDomain: true, requestType: 'main_frame' }
    );
    await new Promise((resolve) => setTimeout(resolve, 0));

    assert.deepEqual(redirects, []);
  });

  void test('captive portal recovery success suppresses unknown-host blocked page', async () => {
    const redirects: BlockedScreenContext[] = [];
    const recoveryCalls: unknown[] = [];
    const controller = createBlockedScreenNavigationController({
      addBlockedDomain: () => undefined,
      getBlockedScreenUrl: () => 'moz-extension://unit-test/blocked/blocked.html',
      getCurrentTabUrl: () => Promise.resolve('https://nce.wedu.comunidad.madrid/login'),
      recoverCaptivePortalNavigation: (context) => {
        recoveryCalls.push(context);
        return Promise.resolve(true);
      },
      redirectToBlockedScreen: (context) => {
        redirects.push(context);
        return Promise.resolve();
      },
    });

    controller.handleBlockedScreenNavigationError(
      {
        error: 'NS_ERROR_UNKNOWN_HOST',
        tabId: 11,
        type: 'main_frame',
        url: 'https://nce.wedu.comunidad.madrid/login',
      } as WebRequest.OnErrorOccurredDetailsType,
      { recordBlockedDomain: true, requestType: 'main_frame' }
    );
    await new Promise((resolve) => setTimeout(resolve, 0));

    assert.deepEqual(recoveryCalls, [
      {
        tabId: 11,
        hostname: 'nce.wedu.comunidad.madrid',
        error: 'NS_ERROR_UNKNOWN_HOST',
        origin: null,
        url: 'https://nce.wedu.comunidad.madrid/login',
      },
    ]);
    assert.deepEqual(redirects, []);
  });

  void test('unconfirmed unknown-host errors stay on the browser network page', async () => {
    const redirects: BlockedScreenContext[] = [];
    const recoveryCalls: unknown[] = [];
    const controller = createBlockedScreenNavigationController({
      addBlockedDomain: () => undefined,
      confirmBlockedScreenNavigation: () => Promise.resolve(false),
      getBlockedScreenUrl: () => 'moz-extension://unit-test/blocked/blocked.html',
      getCurrentTabUrl: () => Promise.resolve('https://missing.example/lesson'),
      recoverCaptivePortalNavigation: (context) => {
        recoveryCalls.push(context);
        return Promise.resolve(false);
      },
      redirectToBlockedScreen: (context) => {
        redirects.push(context);
        return Promise.resolve();
      },
    });

    controller.handleBlockedScreenNavigationError(
      {
        error: 'NS_ERROR_UNKNOWN_HOST',
        tabId: 12,
        type: 'main_frame',
        url: 'https://missing.example/lesson',
      } as WebRequest.OnErrorOccurredDetailsType,
      { recordBlockedDomain: true, requestType: 'main_frame' }
    );
    await new Promise((resolve) => setTimeout(resolve, 0));

    assert.deepEqual(recoveryCalls, [
      {
        tabId: 12,
        hostname: 'missing.example',
        error: 'NS_ERROR_UNKNOWN_HOST',
        origin: null,
        url: 'https://missing.example/lesson',
      },
    ]);
    assert.deepEqual(redirects, []);
  });

  void test('captive portal recovery can suppress timeout when native confirmation does not prove a block', async () => {
    const redirects: BlockedScreenContext[] = [];
    const recoveryCalls: unknown[] = [];
    const controller = createBlockedScreenNavigationController({
      addBlockedDomain: () => undefined,
      confirmBlockedScreenNavigation: () => Promise.resolve(false),
      getBlockedScreenUrl: () => 'moz-extension://unit-test/blocked/blocked.html',
      getCurrentTabUrl: () => Promise.resolve('https://nce.wedu.comunidad.madrid/login'),
      recoverCaptivePortalNavigation: (context) => {
        recoveryCalls.push(context);
        return Promise.resolve(true);
      },
      redirectToBlockedScreen: (context) => {
        redirects.push(context);
        return Promise.resolve();
      },
    });

    controller.handleBlockedScreenNavigationError(
      {
        error: 'NS_ERROR_NET_TIMEOUT',
        tabId: 13,
        type: 'main_frame',
        url: 'https://nce.wedu.comunidad.madrid/login',
      } as WebRequest.OnErrorOccurredDetailsType,
      { recordBlockedDomain: true, requestType: 'main_frame' }
    );
    await new Promise((resolve) => setTimeout(resolve, 0));

    assert.deepEqual(recoveryCalls, [
      {
        tabId: 13,
        hostname: 'nce.wedu.comunidad.madrid',
        error: 'NS_ERROR_NET_TIMEOUT',
        origin: null,
        url: 'https://nce.wedu.comunidad.madrid/login',
      },
    ]);
    assert.deepEqual(redirects, []);
  });

  void test('stale native-confirmation fallback only handles the latest tab URL', async () => {
    const redirects: BlockedScreenContext[] = [];
    const recoveryCalls: unknown[] = [];
    let confirmations = 0;
    let resolveFirstConfirmation: ((confirmed: boolean) => void) | undefined;
    const controller = createBlockedScreenNavigationController({
      addBlockedDomain: () => undefined,
      confirmBlockedScreenNavigation: () => {
        confirmations += 1;
        if (confirmations === 1) {
          return new Promise<boolean>((resolve) => {
            resolveFirstConfirmation = resolve;
          });
        }
        return Promise.resolve(true);
      },
      getBlockedScreenUrl: () => 'moz-extension://unit-test/blocked/blocked.html',
      getCurrentTabUrl: () => Promise.resolve('https://allowed.example/next'),
      recoverCaptivePortalNavigation: (context) => {
        recoveryCalls.push(context);
        return Promise.resolve(true);
      },
      redirectToBlockedScreen: (context) => {
        redirects.push(context);
        return Promise.resolve();
      },
    });

    controller.handleBlockedScreenNavigationError(
      {
        error: 'NS_ERROR_NET_TIMEOUT',
        type: 'main_frame',
        tabId: 16,
        url: 'https://portal.example/login',
      } as WebRequest.OnErrorOccurredDetailsType,
      { recordBlockedDomain: true, requestType: 'main_frame' }
    );
    await new Promise((resolve) => setTimeout(resolve, 0));

    controller.handleBlockedScreenNavigationError(
      {
        error: 'NS_ERROR_NET_TIMEOUT',
        type: 'main_frame',
        tabId: 16,
        url: 'https://allowed.example/next',
      } as WebRequest.OnErrorOccurredDetailsType,
      { recordBlockedDomain: true, requestType: 'main_frame' }
    );
    await new Promise((resolve) => setTimeout(resolve, 0));

    assert.ok(resolveFirstConfirmation);
    resolveFirstConfirmation(false);
    await new Promise((resolve) => setTimeout(resolve, 0));

    assert.deepEqual(recoveryCalls, []);
    assert.deepEqual(redirects, [
      {
        tabId: 16,
        hostname: 'allowed.example',
        error: 'NS_ERROR_NET_TIMEOUT',
        origin: null,
      },
    ]);
  });

  void test('stale proxy-refused blocked-screen navigation only handles the latest tab URL', async () => {
    const redirects: BlockedScreenContext[] = [];
    const recoveryCalls: unknown[] = [];
    const controller = createBlockedScreenNavigationController({
      addBlockedDomain: () => undefined,
      confirmBlockedScreenNavigation: () => Promise.resolve(true),
      getBlockedScreenUrl: () => 'moz-extension://unit-test/blocked/blocked.html',
      getCurrentTabUrl: () => Promise.resolve('https://allowed.example/next'),
      recoverCaptivePortalNavigation: (context) => {
        recoveryCalls.push(context);
        return Promise.resolve(false);
      },
      redirectToBlockedScreen: (context) => {
        redirects.push(context);
        return Promise.resolve();
      },
    });

    controller.handleBlockedScreenNavigationError(
      {
        error: 'NS_ERROR_PROXY_CONNECTION_REFUSED',
        type: 'main_frame',
        tabId: 17,
        url: 'https://portal.example/login',
      } as WebRequest.OnErrorOccurredDetailsType,
      { recordBlockedDomain: true, requestType: 'main_frame' }
    );
    controller.handleBlockedScreenNavigationError(
      {
        error: 'NS_ERROR_PROXY_CONNECTION_REFUSED',
        type: 'main_frame',
        tabId: 17,
        url: 'https://allowed.example/next',
      } as WebRequest.OnErrorOccurredDetailsType,
      { recordBlockedDomain: true, requestType: 'main_frame' }
    );
    await new Promise((resolve) => setTimeout(resolve, 0));

    assert.deepEqual(recoveryCalls, []);
    assert.deepEqual(redirects, [
      {
        tabId: 17,
        hostname: 'allowed.example',
        error: 'NS_ERROR_PROXY_CONNECTION_REFUSED',
        origin: null,
      },
    ]);
  });

  void test('unconfirmed proxy-refused errors do not show the blocked screen', async () => {
    const redirects: BlockedScreenContext[] = [];
    const controller = createBlockedScreenNavigationController({
      addBlockedDomain: () => undefined,
      confirmBlockedScreenNavigation: () => Promise.resolve(false),
      getBlockedScreenUrl: () => 'moz-extension://unit-test/blocked/blocked.html',
      getCurrentTabUrl: () => Promise.resolve('https://allowed.example/next'),
      redirectToBlockedScreen: (context) => {
        redirects.push(context);
        return Promise.resolve();
      },
    });

    controller.handleBlockedScreenNavigationError(
      {
        error: 'NS_ERROR_PROXY_CONNECTION_REFUSED',
        tabId: 18,
        type: 'main_frame',
        url: 'https://allowed.example/next',
      } as WebRequest.OnErrorOccurredDetailsType,
      { recordBlockedDomain: true, requestType: 'main_frame' }
    );
    await new Promise((resolve) => setTimeout(resolve, 0));

    assert.deepEqual(redirects, []);
  });

  void test('stale native preflight does not redirect', async () => {
    const redirects: BlockedScreenContext[] = [];
    let confirmations = 0;
    let resolveFirstConfirmation: ((confirmed: boolean) => void) | undefined;
    const controller = createBlockedScreenNavigationController({
      addBlockedDomain: () => undefined,
      confirmBlockedScreenNavigation: () => {
        confirmations += 1;
        if (confirmations === 1) {
          return new Promise<boolean>((resolve) => {
            resolveFirstConfirmation = resolve;
          });
        }
        return Promise.resolve(true);
      },
      getBlockedScreenUrl: () => 'moz-extension://unit-test/blocked/blocked.html',
      getCurrentTabUrl: () => Promise.resolve('https://allowed.example/next'),
      redirectToBlockedScreen: (context) => {
        redirects.push(context);
        return Promise.resolve();
      },
    });

    controller.handleNativePolicyNavigationPreflight({
      frameId: 0,
      tabId: 16,
      url: 'https://portal.example/login',
    });
    await new Promise((resolve) => setTimeout(resolve, 0));

    controller.handleNativePolicyNavigationPreflight({
      frameId: 0,
      tabId: 16,
      url: 'https://allowed.example/next',
    });
    await new Promise((resolve) => setTimeout(resolve, 0));

    assert.ok(resolveFirstConfirmation);
    resolveFirstConfirmation(false);
    await new Promise((resolve) => setTimeout(resolve, 0));

    assert.deepEqual(redirects, [
      {
        tabId: 16,
        hostname: 'allowed.example',
        error: 'OPENPATH_NATIVE_POLICY_BLOCKED',
        origin: null,
      },
    ]);
  });

  void test('captive portal recovery failure keeps unconfirmed refused connections off blocked screen', async () => {
    const redirects: BlockedScreenContext[] = [];
    const controller = createBlockedScreenNavigationController({
      addBlockedDomain: () => undefined,
      confirmBlockedScreenNavigation: () => Promise.resolve(false),
      getBlockedScreenUrl: () => 'moz-extension://unit-test/blocked/blocked.html',
      getCurrentTabUrl: () => Promise.resolve('https://portal.example/login'),
      recoverCaptivePortalNavigation: () => Promise.resolve(false),
      redirectToBlockedScreen: (context) => {
        redirects.push(context);
        return Promise.resolve();
      },
    });

    controller.handleBlockedScreenNavigationError(
      {
        error: 'NS_ERROR_CONNECTION_REFUSED',
        tabId: 14,
        type: 'main_frame',
        url: 'https://portal.example/login',
      } as WebRequest.OnErrorOccurredDetailsType,
      { recordBlockedDomain: true, requestType: 'main_frame' }
    );
    await new Promise((resolve) => setTimeout(resolve, 0));

    assert.deepEqual(redirects, []);
  });

  void test('native-confirmed timeout blocks without captive portal recovery', async () => {
    const redirects: BlockedScreenContext[] = [];
    const recoveryCalls: unknown[] = [];
    const controller = createBlockedScreenNavigationController({
      addBlockedDomain: () => undefined,
      confirmBlockedScreenNavigation: () => Promise.resolve(true),
      getBlockedScreenUrl: () => 'moz-extension://unit-test/blocked/blocked.html',
      getCurrentTabUrl: () => Promise.resolve('https://blocked.example/lesson'),
      recoverCaptivePortalNavigation: (context) => {
        recoveryCalls.push(context);
        return Promise.resolve(true);
      },
      redirectToBlockedScreen: (context) => {
        redirects.push(context);
        return Promise.resolve();
      },
    });

    controller.handleBlockedScreenNavigationError(
      {
        error: 'NS_ERROR_NET_TIMEOUT',
        tabId: 15,
        type: 'main_frame',
        url: 'https://blocked.example/lesson',
      } as WebRequest.OnErrorOccurredDetailsType,
      { recordBlockedDomain: true, requestType: 'main_frame' }
    );
    await new Promise((resolve) => setTimeout(resolve, 0));

    assert.deepEqual(recoveryCalls, []);
    assert.deepEqual(redirects, [
      {
        tabId: 15,
        hostname: 'blocked.example',
        error: 'NS_ERROR_NET_TIMEOUT',
        origin: null,
      },
    ]);
  });

  void test('native-confirmed portal eligible timeout tries captive portal recovery before redirect', async () => {
    const redirects: BlockedScreenContext[] = [];
    const recoveryCalls: unknown[] = [];
    const controller = createBlockedScreenNavigationController({
      addBlockedDomain: () => undefined,
      confirmBlockedScreenNavigation: () =>
        Promise.resolve({ blocked: true, portalRecoveryEligible: true }),
      getBlockedScreenUrl: () => 'moz-extension://unit-test/blocked/blocked.html',
      getCurrentTabUrl: () => Promise.resolve('https://portal.example/login'),
      recoverCaptivePortalNavigation: (context) => {
        recoveryCalls.push(context);
        return Promise.resolve(true);
      },
      redirectToBlockedScreen: (context) => {
        redirects.push(context);
        return Promise.resolve();
      },
    });

    controller.handleBlockedScreenNavigationError(
      {
        error: 'NS_ERROR_NET_TIMEOUT',
        tabId: 21,
        type: 'main_frame',
        url: 'https://portal.example/login',
      } as WebRequest.OnErrorOccurredDetailsType,
      { recordBlockedDomain: true, requestType: 'main_frame' }
    );
    await new Promise((resolve) => setTimeout(resolve, 0));

    assert.deepEqual(recoveryCalls, [
      {
        tabId: 21,
        hostname: 'portal.example',
        error: 'NS_ERROR_NET_TIMEOUT',
        origin: null,
        url: 'https://portal.example/login',
      },
    ]);
    assert.deepEqual(redirects, []);
  });

  void test('native preflight portal eligible block tries captive portal recovery before redirect', async () => {
    const redirects: BlockedScreenContext[] = [];
    const recoveryCalls: unknown[] = [];
    const controller = createBlockedScreenNavigationController({
      addBlockedDomain: () => undefined,
      confirmBlockedScreenNavigation: () =>
        Promise.resolve({ blocked: true, portalRecoveryEligible: true }),
      getBlockedScreenUrl: () => 'moz-extension://unit-test/blocked/blocked.html',
      getCurrentTabUrl: () => Promise.resolve('https://login.wedu.example/login'),
      recoverCaptivePortalNavigation: (context) => {
        recoveryCalls.push(context);
        return Promise.resolve(true);
      },
      redirectToBlockedScreen: (context) => {
        redirects.push(context);
        return Promise.resolve();
      },
    });

    controller.handleNativePolicyNavigationPreflight({
      frameId: 0,
      tabId: 24,
      url: 'https://login.wedu.example/login',
    });
    await new Promise((resolve) => setTimeout(resolve, 0));

    assert.deepEqual(recoveryCalls, [
      {
        tabId: 24,
        hostname: 'login.wedu.example',
        error: 'OPENPATH_NATIVE_POLICY_BLOCKED',
        origin: null,
        url: 'https://login.wedu.example/login',
      },
    ]);
    assert.deepEqual(redirects, []);
  });

  void test('blocked-screen navigation delegates recovery without owning portal state', async () => {
    const recoveryCalls: {
      context: ConfirmBlockedScreenContext;
      hasPortalState: boolean;
    }[] = [];
    const controller = createBlockedScreenNavigationController({
      addBlockedDomain: () => undefined,
      confirmBlockedScreenNavigation: () =>
        Promise.resolve({ blocked: true, portalRecoveryEligible: true }),
      getBlockedScreenUrl: () => 'moz-extension://unit-test/blocked/blocked.html',
      getCurrentTabUrl: () => Promise.resolve('https://portal.example/login'),
      recoverCaptivePortalNavigation: (context) => {
        recoveryCalls.push({
          context,
          hasPortalState: 'portalState' in (context as unknown as Record<string, unknown>),
        });
        return Promise.resolve(true);
      },
      redirectToBlockedScreen: () => Promise.resolve(),
    });

    controller.handleBlockedScreenNavigationError(
      {
        error: 'NS_ERROR_NET_TIMEOUT',
        tabId: 23,
        type: 'main_frame',
        url: 'https://portal.example/login',
      } as WebRequest.OnErrorOccurredDetailsType,
      { recordBlockedDomain: true, requestType: 'main_frame' }
    );
    await new Promise((resolve) => setTimeout(resolve, 0));

    assert.deepEqual(recoveryCalls, [
      {
        context: {
          tabId: 23,
          hostname: 'portal.example',
          error: 'NS_ERROR_NET_TIMEOUT',
          origin: null,
          url: 'https://portal.example/login',
        },
        hasPortalState: false,
      },
    ]);
  });

  void test('ordinary native-confirmed timeout redirects when not portal eligible', async () => {
    const redirects: BlockedScreenContext[] = [];
    const recoveryCalls: ConfirmBlockedScreenContext[] = [];
    const controller = createBlockedScreenNavigationController({
      addBlockedDomain: () => undefined,
      confirmBlockedScreenNavigation: () =>
        Promise.resolve({ blocked: true, portalRecoveryEligible: false }),
      getBlockedScreenUrl: () => 'moz-extension://unit-test/blocked/blocked.html',
      getCurrentTabUrl: () => Promise.resolve('https://blocked.example/lesson'),
      recoverCaptivePortalNavigation: (context) => {
        recoveryCalls.push(context);
        return Promise.resolve(true);
      },
      redirectToBlockedScreen: (context) => {
        redirects.push(context);
        return Promise.resolve();
      },
    });

    controller.handleBlockedScreenNavigationError(
      {
        error: 'NS_ERROR_NET_TIMEOUT',
        tabId: 22,
        type: 'main_frame',
        url: 'https://blocked.example/lesson',
      } as WebRequest.OnErrorOccurredDetailsType,
      { recordBlockedDomain: true, requestType: 'main_frame' }
    );
    await new Promise((resolve) => setTimeout(resolve, 0));

    assert.deepEqual(recoveryCalls, []);
    assert.deepEqual(redirects, [
      {
        tabId: 22,
        hostname: 'blocked.example',
        error: 'NS_ERROR_NET_TIMEOUT',
        origin: null,
      },
    ]);
  });

  void test('subresource errors never trigger blocked-screen redirects', async () => {
    const redirects: BlockedScreenContext[] = [];
    const recoveryCalls: unknown[] = [];
    const controller = createBlockedScreenNavigationController({
      addBlockedDomain: () => undefined,
      confirmBlockedScreenNavigation: () => Promise.resolve(true),
      getBlockedScreenUrl: () => 'moz-extension://unit-test/blocked/blocked.html',
      getCurrentTabUrl: () => Promise.resolve('https://allowed.example/app'),
      recoverCaptivePortalNavigation: (context) => {
        recoveryCalls.push(context);
        return Promise.resolve(true);
      },
      redirectToBlockedScreen: (context) => {
        redirects.push(context);
        return Promise.resolve();
      },
    });

    controller.handleBlockedScreenNavigationError(
      {
        error: 'NS_ERROR_NET_TIMEOUT',
        originUrl: 'https://allowed.example/app',
        tabId: 3,
        type: 'xmlhttprequest',
        url: 'https://api.blocked.example/data.json',
      } as WebRequest.OnErrorOccurredDetailsType,
      { recordBlockedDomain: true, requestType: 'xmlhttprequest' }
    );
    await new Promise((resolve) => setTimeout(resolve, 0));

    assert.deepEqual(redirects, []);
    assert.deepEqual(recoveryCalls, []);
  });
});

interface PendingCheck {
  resolve: (blocked: boolean) => void;
  reject: (error: Error) => void;
  url: string;
}

/** Every native check stays pending until the test answers it. */
function createPendingPreflightFixture(recoverPortal = false): {
  checks: PendingCheck[];
  controller: ReturnType<typeof createBlockedScreenNavigationController>;
  error: (url: string) => Promise<void>;
  preflight: (url: string) => Promise<void>;
  recoveries: string[];
  redirects: string[];
} {
  const checks: PendingCheck[] = [];
  const recoveries: string[] = [];
  const redirects: string[] = [];
  const controller = createBlockedScreenNavigationController({
    addBlockedDomain: () => undefined,
    confirmBlockedScreenNavigation: ({ url }) =>
      new Promise<boolean>((resolve, reject) => {
        checks.push({ resolve, reject, url });
      }),
    getCurrentTabUrl: () => Promise.resolve('about:blank'),
    recoverCaptivePortalNavigation: ({ error }) => {
      recoveries.push(error);
      return Promise.resolve(recoverPortal);
    },
    redirectToBlockedScreen: ({ hostname }) => {
      redirects.push(hostname);
      return Promise.resolve();
    },
  });
  return {
    checks,
    controller,
    error: (url) =>
      controller.handleBlockedScreenNavigationError(
        { error: 'NS_ERROR_CONNECTION_REFUSED', tabId: 4, type: 'main_frame', url },
        { recordBlockedDomain: true, requestType: 'main_frame' }
      ),
    preflight: (url) =>
      controller
        .handleNativePolicyNavigationPreflight({ frameId: 0, tabId: 4, url })
        .catch(() => undefined),
    recoveries,
    redirects,
  };
}

const settle = (): Promise<void> => new Promise((resolve) => setTimeout(resolve, 0));
const BLOCKED_PAGE = 'http://blocked.example/lesson';

void describe('navigation error during a pending preflight', () => {
  for (const [name, answer] of [
    ['answers "not blocked"', (check?: PendingCheck): void => check?.resolve(false)],
    ['fails', (check?: PendingCheck): void => check?.reject(new Error('native host gone'))],
  ] as const) {
    void test(`is checked again when the preflight ${name}`, async () => {
      const { checks, error, preflight, redirects } = createPendingPreflightFixture();
      preflight(BLOCKED_PAGE);
      await settle();
      error(BLOCKED_PAGE);
      await settle();
      assert.equal(checks.length, 1);

      answer(checks[0]);
      await settle();
      assert.equal(checks.length, 2);
      checks[1]?.resolve(true);
      await settle();

      assert.deepEqual(redirects, ['blocked.example']);
    });
  }

  void test('does not check or redirect twice when the preflight blocks', async () => {
    const { checks, error, preflight, redirects } = createPendingPreflightFixture();
    preflight(BLOCKED_PAGE);
    await settle();
    error(BLOCKED_PAGE);
    checks[0]?.resolve(true);
    await settle();

    assert.equal(checks.length, 1);
    assert.deepEqual(redirects, ['blocked.example']);
  });

  // Firefox announces some loads twice; the checks can end in any order.
  for (const order of [
    [0, 1],
    [1, 0],
  ] as const) {
    void test(`survives a second preflight, checks ending ${order.join(' then ')}`, async () => {
      const { checks, error, preflight, redirects } = createPendingPreflightFixture();
      preflight(BLOCKED_PAGE);
      await settle();
      error(BLOCKED_PAGE);
      await settle();
      preflight(BLOCKED_PAGE);
      await settle();
      for (const index of order) {
        checks[index]?.resolve(false);
        await settle();
      }
      assert.equal(checks.length, 3);
      checks[2]?.resolve(true);
      await settle();

      assert.deepEqual(redirects, ['blocked.example']);
    });
  }

  for (const [name, leave] of [
    ['another page', 'http://allowed.example/'],
    ['a page of the extension', 'moz-extension://unit-test/popup.html'],
  ] as const) {
    void test(`is dropped when the tab went to ${name} meanwhile`, async () => {
      const { checks, error, preflight, redirects } = createPendingPreflightFixture();
      preflight(BLOCKED_PAGE);
      await settle();
      error(BLOCKED_PAGE);
      await settle();
      preflight(leave);
      await settle();
      checks[0]?.reject(new Error('native host gone'));
      checks[1]?.resolve(false);
      await settle();

      assert.deepEqual(
        checks.filter(({ url }) => url === BLOCKED_PAGE).length,
        1,
        'the page left behind was checked again'
      );
      assert.deepEqual(redirects, []);
    });
  }

  void test('is dropped when the tab was closed meanwhile', async () => {
    const { checks, controller, error, preflight, redirects } = createPendingPreflightFixture();
    preflight(BLOCKED_PAGE);
    await settle();
    error(BLOCKED_PAGE);
    await settle();
    controller.disposeTab(4);
    checks[0]?.reject(new Error('native host gone'));
    await settle();

    assert.equal(checks.length, 1);
    assert.deepEqual(redirects, []);
  });

  void test('does not repeat a captive portal recovery the preflight completed', async () => {
    const { checks, error, preflight, recoveries, redirects } = createPendingPreflightFixture(true);
    preflight(BLOCKED_PAGE);
    await settle();
    error(BLOCKED_PAGE);
    checks[0]?.resolve(false);
    await settle();

    assert.equal(checks.length, 1);
    assert.deepEqual(recoveries, ['OPENPATH_NATIVE_POLICY_BLOCKED']);
    assert.deepEqual(redirects, []);
  });
});
