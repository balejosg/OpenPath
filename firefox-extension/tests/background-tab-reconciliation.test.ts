import { mock, test } from 'node:test';
import assert from 'node:assert/strict';
import type { Tabs } from 'webextension-polyfill';

import {
  createBackgroundTabReconciliationController,
  WHITELIST_POLICY_REMOVED_REASON,
} from '../src/lib/background-tab-reconciliation.js';
import {
  createEmbeddedOnlyNavigationGuard,
  EMBEDDED_ONLY_HOLD_TIMEOUT_MS,
  EMBEDDED_ONLY_NAVIGATION_ERROR,
  type EmbeddedOnlyNavigationGuard,
  type MainFrameHeadersDetails,
  type NavigationGuardDiagnostic,
} from '../src/lib/embedded-only-navigation-guard.js';
import { createNavigationState } from '../src/lib/navigation-state.js';

function tab(id: number, url: string): Tabs.Tab {
  return { id, url } as unknown as Tabs.Tab;
}

function verify(results: { domain: string; inWhitelist: boolean }[]): Promise<{
  success: true;
  results: {
    domain: string;
    inWhitelist: boolean;
    policyActive: true;
    policyDecision: 'allowed' | 'blocked';
    policyReason: string;
    policyVersion: string;
  }[];
}> {
  return Promise.resolve({
    success: true as const,
    results: results.map((result) => ({
      ...result,
      policyActive: true as const,
      policyDecision: result.inWhitelist ? ('allowed' as const) : ('blocked' as const),
      policyReason: result.inWhitelist ? 'whitelist-domain' : 'default-deny',
      policyVersion: 'v1',
    })),
  });
}

void test('does not reconcile when policy version is unchanged', async () => {
  let queries = 0;
  const redirects: unknown[] = [];
  const controller = createBackgroundTabReconciliationController({
    getPolicyVersion: () => Promise.resolve({ success: true, version: 'v1' }),
    checkDomains: (domains) => verify(domains.map((d) => ({ domain: d, inWhitelist: false }))),
    queryTabs: () => {
      queries += 1;
      return Promise.resolve([tab(1, 'http://a.test/')]);
    },
    redirectToBlockedScreen: (r) => {
      redirects.push(r);
      return Promise.resolve();
    },
  });

  assert.strictEqual(await controller.refresh(true), true);
  const queriesAfterFirst = queries;
  assert.strictEqual(await controller.refresh(false), true);
  assert.strictEqual(queries, queriesAfterFirst);
});

void test('redirects open tabs whose host is no longer whitelisted', async () => {
  const redirects: unknown[] = [];
  const controller = createBackgroundTabReconciliationController({
    getPolicyVersion: () => Promise.resolve({ success: true, version: 'v1' }),
    checkDomains: (domains) =>
      verify(domains.map((d) => ({ domain: d, inWhitelist: d !== 'blocked.test' }))),
    queryTabs: () =>
      Promise.resolve([tab(11, 'https://blocked.test/page'), tab(12, 'https://allowed.test/ok')]),
    redirectToBlockedScreen: (r) => {
      redirects.push(r);
      return Promise.resolve();
    },
  });

  assert.strictEqual(await controller.refresh(true), true);
  assert.deepStrictEqual(redirects, [
    { tabId: 11, hostname: 'blocked.test', error: WHITELIST_POLICY_REMOVED_REASON },
  ]);
});

void test('does not redirect when all open hosts remain whitelisted', async () => {
  const redirects: unknown[] = [];
  const controller = createBackgroundTabReconciliationController({
    getPolicyVersion: () => Promise.resolve({ success: true, version: 'v1' }),
    checkDomains: (domains) => verify(domains.map((d) => ({ domain: d, inWhitelist: true }))),
    queryTabs: () => Promise.resolve([tab(21, 'https://allowed.test/')]),
    redirectToBlockedScreen: (r) => {
      redirects.push(r);
      return Promise.resolve();
    },
  });

  assert.strictEqual(await controller.refresh(true), true);
  assert.deepStrictEqual(redirects, []);
});

void test('skips reconciliation when policy version cannot be read', async () => {
  let checks = 0;
  const redirects: unknown[] = [];
  const controller = createBackgroundTabReconciliationController({
    getPolicyVersion: () => Promise.resolve({ success: false, error: 'native unavailable' }),
    checkDomains: () => {
      checks += 1;
      return verify([]);
    },
    queryTabs: () => Promise.resolve([tab(31, 'https://x.test/')]),
    redirectToBlockedScreen: (r) => {
      redirects.push(r);
      return Promise.resolve();
    },
  });

  assert.strictEqual(await controller.refresh(true), false);
  assert.strictEqual(checks, 0);
  assert.deepStrictEqual(redirects, []);
});

void test('does not advance version when host check fails', async () => {
  let checks = 0;
  const redirects: unknown[] = [];
  const controller = createBackgroundTabReconciliationController({
    getPolicyVersion: () => Promise.resolve({ success: true, version: 'v1' }),
    checkDomains: () => {
      checks += 1;
      return Promise.resolve({ success: false, results: [], error: 'native down' });
    },
    queryTabs: () => Promise.resolve([tab(41, 'https://y.test/')]),
    redirectToBlockedScreen: (r) => {
      redirects.push(r);
      return Promise.resolve();
    },
  });

  assert.strictEqual(await controller.refresh(false), false);
  assert.deepStrictEqual(redirects, []);
  assert.strictEqual(await controller.refresh(false), false);
  assert.strictEqual(checks, 2);
});

void test('ignores extension and non-http tabs', async () => {
  let checkedDomains: string[] | null = null;
  const redirects: unknown[] = [];
  const controller = createBackgroundTabReconciliationController({
    getPolicyVersion: () => Promise.resolve({ success: true, version: 'v1' }),
    checkDomains: (domains) => {
      checkedDomains = domains;
      return verify(domains.map((d) => ({ domain: d, inWhitelist: false })));
    },
    queryTabs: () =>
      Promise.resolve([
        tab(51, 'moz-extension://abc/blocked/blocked.html?domain=z.test'),
        tab(52, 'about:blank'),
        tab(53, 'https://real.test/page'),
      ]),
    redirectToBlockedScreen: (r) => {
      redirects.push(r);
      return Promise.resolve();
    },
  });

  assert.strictEqual(await controller.refresh(true), true);
  assert.deepStrictEqual(checkedDomains, ['real.test']);
  assert.deepStrictEqual(redirects, [
    { tabId: 53, hostname: 'real.test', error: WHITELIST_POLICY_REMOVED_REASON },
  ]);
});

void test('does not revive reconciliation after a same-URL navigation gets a new generation', async () => {
  const navigationState = createNavigationState();
  let resolveCheck!: (value: Awaited<ReturnType<typeof verify>>) => void;
  const pendingCheck = new Promise<Awaited<ReturnType<typeof verify>>>((resolve) => {
    resolveCheck = resolve;
  });
  const redirects: unknown[] = [];
  const url = 'https://blocked.test/repeated';
  const controller = createBackgroundTabReconciliationController({
    getPolicyVersion: () => Promise.resolve({ success: true, version: 'v1' }),
    checkDomains: () => pendingCheck,
    navigationState,
    queryTabs: () => Promise.resolve([tab(61, url)]),
    redirectToBlockedScreen: (redirect) => {
      redirects.push(redirect);
      return Promise.resolve();
    },
  });

  const refresh = controller.refresh(true);
  await new Promise<void>((resolve) => setImmediate(resolve));
  navigationState.begin(61, url, 'preflight');
  resolveCheck(await verify([{ domain: 'blocked.test', inWhitelist: false }]));

  assert.strictEqual(await refresh, true);
  assert.deepStrictEqual(redirects, []);
});

void test('reconciles governed local documents with the local-content verdict', async () => {
  const redirects: unknown[] = [];
  let decision: 'allowed' | 'blocked' = 'allowed';
  const controller = createBackgroundTabReconciliationController({
    getPolicyVersion: () => Promise.resolve({ success: true, version: 'v1' }),
    checkDomains: () => verify([]),
    getLocalContentPolicyVerdict: () => ({
      decision,
      reason: decision === 'blocked' ? 'local-content-not-allowed' : 'local-content',
      version: 'v1',
    }),
    queryTabs: () =>
      Promise.resolve([
        tab(71, 'file:///C:/Users/alumno/juego.html'),
        tab(72, 'file:///C:/Users/alumno/nota.txt'),
        tab(73, 'https://allowed.test/'),
      ]),
    redirectToBlockedScreen: (r) => {
      redirects.push(r);
      return Promise.resolve();
    },
  });

  assert.strictEqual(await controller.refresh(true), true);
  assert.deepStrictEqual(redirects, []);

  decision = 'blocked';
  assert.strictEqual(await controller.refresh(true), true);
  assert.deepStrictEqual(redirects, [
    {
      tabId: 71,
      hostname: 'juego.html',
      error: 'LOCAL_CONTENT_NOT_ALLOWED',
    },
  ]);
});

void test('shares redirect reservation with the active navigation coordinator', async () => {
  const navigationState = createNavigationState();
  const url = 'https://blocked.test/page';
  const identity = navigationState.begin(62, url, 'preflight');
  assert.strictEqual(navigationState.reserveRedirect(identity), true);
  const redirects: unknown[] = [];
  const controller = createBackgroundTabReconciliationController({
    getPolicyVersion: () => Promise.resolve({ success: true, version: 'v1' }),
    checkDomains: () => verify([{ domain: 'blocked.test', inWhitelist: false }]),
    navigationState,
    queryTabs: () => Promise.resolve([tab(62, url)]),
    redirectToBlockedScreen: (redirect) => {
      redirects.push(redirect);
      return Promise.resolve();
    },
  });

  assert.strictEqual(await controller.refresh(true), true);
  assert.deepStrictEqual(redirects, []);
});

void test('a view-source tab of a host that is no longer whitelisted is redirected', async () => {
  const redirects: unknown[] = [];
  const url = 'view-source:https://blocked.test/page';
  const controller = createBackgroundTabReconciliationController({
    getPolicyVersion: () => Promise.resolve({ success: true, version: 'v1' }),
    checkDomains: () => verify([{ domain: 'blocked.test', inWhitelist: false }]),
    getCurrentTabUrl: () => Promise.resolve(url),
    queryTabs: () => Promise.resolve([tab(81, url)]),
    redirectToBlockedScreen: (redirect) => {
      redirects.push(redirect);
      return Promise.resolve();
    },
  });

  assert.strictEqual(await controller.refresh(true), true);
  assert.deepStrictEqual(redirects, [
    { tabId: 81, hostname: 'blocked.test', error: WHITELIST_POLICY_REMOVED_REASON },
  ]);
});

interface EmbeddedHarnessOptions {
  /** Open tabs by id. */
  open: Record<number, string>;
  /** Hosts answered `embedded_only`. */
  embedded?: string[];
  /** Hosts the `check` verdict blocks. */
  blocked?: string[];
}

type Redirect = Parameters<
  Parameters<typeof createBackgroundTabReconciliationController>[0]['redirectToBlockedScreen']
>[0];

interface EmbeddedHarness {
  controller: ReturnType<typeof createBackgroundTabReconciliationController>;
  checks: string[][];
  diagnostics: NavigationGuardDiagnostic[];
  embedded: Set<string>;
  guard: EmbeddedOnlyNavigationGuard;
  navigationState: ReturnType<typeof createNavigationState>;
  policyQueries: string[][];
  redirects: Redirect[];
  /** Answers the held queries, or fails them when `error` is given. */
  releaseAnswers: (error?: Error) => void;
  saved: unknown[][];
  state: {
    version: string;
    policy: 'available' | 'unavailable' | 'failing';
    redirectFailures: number;
    /** Queries naming this host stay open until `releaseAnswers()`. */
    heldHost: string;
    checkFails: boolean;
    checkThrows: boolean;
    /** Runs while the controller waits for `check`, after it listed the tabs. */
    duringCheck?: () => Promise<void>;
  };
  tabUrls: Map<number, string>;
}

function settle(): Promise<void> {
  return new Promise((resolve) => setImmediate(resolve));
}

/** The controller over a real guard and navigation state, wired as in the runtime. */
function createEmbeddedHarness(options: EmbeddedHarnessOptions): EmbeddedHarness {
  const embedded = new Set(options.embedded ?? []);
  const blocked = new Set(options.blocked ?? []);
  const tabUrls = new Map(Object.entries(options.open).map(([id, url]) => [Number(id), url]));
  const state: EmbeddedHarness['state'] = {
    version: 'v1',
    policy: 'available',
    redirectFailures: 0,
    heldHost: '',
    checkFails: false,
    checkThrows: false,
  };
  const answers: ((error?: Error) => void)[] = [];
  const releaseAnswers = (error?: Error): void => {
    for (const answer of answers.splice(0)) answer(error);
  };
  const policyQueries: string[][] = [];
  const checks: string[][] = [];
  const redirects: Redirect[] = [];
  const saved: unknown[][] = [];
  const diagnostics: NavigationGuardDiagnostic[] = [];
  const navigationState = createNavigationState();
  const redirect = (context: Redirect): Promise<void> => {
    if (state.redirectFailures > 0) {
      state.redirectFailures -= 1;
      return Promise.reject(new Error('tab is busy'));
    }
    redirects.push({ tabId: context.tabId, hostname: context.hostname, error: context.error });
    return Promise.resolve();
  };
  const getNavigationPolicy = (
    hosts: string[]
  ): Promise<Map<string, { embeddedOnly: boolean }> | null> => {
    policyQueries.push(hosts);
    if (state.policy === 'failing') return Promise.reject(new Error('port closed'));
    if (state.policy === 'unavailable') return Promise.resolve(null);
    const results = new Map(hosts.map((host) => [host, { embeddedOnly: embedded.has(host) }]));
    if (hosts.includes(state.heldHost)) {
      return new Promise((resolve, reject) => {
        answers.push((error) => {
          if (error) reject(error);
          else resolve(results);
        });
      });
    }
    return Promise.resolve(results);
  };
  const getCurrentTabUrl = (tabId: number): Promise<string | undefined> =>
    Promise.resolve(tabUrls.get(tabId));
  const guard = createEmbeddedOnlyNavigationGuard({
    extensionOrigin: 'moz-extension://unit-test/',
    getNavigationPolicy,
    getCurrentTabUrl,
    addBlockedDomain: () => undefined,
    saveBlockedPageContext: (...args) => {
      saved.push(args);
    },
    redirectToBlockedScreen: redirect,
    navigationState,
    recordDiagnostic: (event) => {
      diagnostics.push(event);
    },
  });
  const controller = createBackgroundTabReconciliationController({
    getPolicyVersion: () => Promise.resolve({ success: true, version: state.version }),
    checkDomains: async (domains) => {
      checks.push(domains);
      await state.duringCheck?.();
      if (state.checkThrows) return Promise.reject(new Error('port closed'));
      if (state.checkFails) {
        return Promise.resolve({ success: false, error: 'host busy', results: [] });
      }
      return verify(domains.map((domain) => ({ domain, inWhitelist: !blocked.has(domain) })));
    },
    getCurrentTabUrl,
    navigationState,
    queryTabs: () => Promise.resolve([...tabUrls].map(([id, url]) => tab(id, url))),
    redirectToBlockedScreen: redirect,
    embeddedOnly: { getNavigationPolicy, guard },
  });
  return {
    controller: {
      ...controller,
      // The embedded-only pass runs behind the refresh: let it finish.
      refresh: async (force): Promise<boolean> => {
        const reconciled = await controller.refresh(force);
        await settle();
        return reconciled;
      },
    },
    checks,
    diagnostics,
    embedded,
    guard,
    navigationState,
    policyQueries,
    redirects,
    releaseAnswers,
    saved,
    state,
    tabUrls,
  };
}

function embeddedRedirect(tabId: number, hostname: string): Redirect {
  return { tabId, hostname, error: EMBEDDED_ONLY_NAVIGATION_ERROR };
}

function mainFrame(url: string, contentType: string): MainFrameHeadersDetails {
  return {
    tabId: 1,
    requestId: 'r1',
    url,
    statusCode: 200,
    responseHeaders: [{ name: 'Content-Type', value: contentType }],
  };
}

void test('redirects open tabs on hosts that are only embedded dependencies', async () => {
  const harness = createEmbeddedHarness({
    open: {
      1: 'https://dep-4f1a.example/page?q=1#part',
      2: 'view-source:http://dep-9b2c.example/code',
      3: 'https://lesson.example/',
      4: 'about:newtab',
    },
    embedded: ['dep-4f1a.example', 'dep-9b2c.example'],
  });

  assert.strictEqual(await harness.controller.refresh(true), true);

  assert.deepStrictEqual(harness.redirects, [
    embeddedRedirect(1, 'dep-4f1a.example'),
    embeddedRedirect(2, 'dep-9b2c.example'),
  ]);
  assert.deepStrictEqual(harness.saved, [
    [1, 'dep-4f1a.example', 'https://dep-4f1a.example/page?q=1#part'],
    [2, 'dep-9b2c.example', 'view-source:http://dep-9b2c.example/code'],
  ]);
  assert.deepStrictEqual(
    harness.diagnostics.map((event) => event.outcome),
    ['open-tab-blocked', 'open-tab-blocked']
  );
});

void test('the check verdict wins over the embedded-only one', async () => {
  const harness = createEmbeddedHarness({
    open: { 1: 'https://dep-1c3e.example/' },
    embedded: ['dep-1c3e.example'],
    blocked: ['dep-1c3e.example'],
  });

  await harness.controller.refresh(true);

  assert.deepStrictEqual(harness.redirects, [
    { tabId: 1, hostname: 'dep-1c3e.example', error: WHITELIST_POLICY_REMOVED_REASON },
  ]);
  assert.deepStrictEqual(harness.policyQueries, []);
});

void test('leaves documents open and treats unknown kinds as pages', async () => {
  const url = 'https://dep-7a7a.example/file';
  const harness = createEmbeddedHarness({ open: { 1: url }, embedded: ['dep-7a7a.example'] });
  await harness.guard.handleHeadersReceived(mainFrame(url, 'application/pdf'));

  await harness.controller.refresh(true);
  assert.deepStrictEqual(harness.redirects, []);

  harness.tabUrls.set(1, `${url}-other`);
  await harness.controller.refresh(true);
  assert.deepStrictEqual(harness.redirects, [embeddedRedirect(1, 'dep-7a7a.example')]);
});

void test('the check does not depend on the navigation policy answering', async () => {
  for (const policy of ['unavailable', 'failing'] as const) {
    const harness = createEmbeddedHarness({
      open: { 1: 'https://dep-2e2e.example/', 2: 'https://gone.example/' },
      embedded: ['dep-2e2e.example'],
      blocked: ['gone.example'],
    });
    harness.state.policy = policy;

    assert.strictEqual(await harness.controller.refresh(true), true, policy);
    assert.deepStrictEqual(harness.redirects, [
      { tabId: 2, hostname: 'gone.example', error: WHITELIST_POLICY_REMOVED_REASON },
    ]);
    assert.strictEqual(await harness.controller.refresh(false), true, policy);
    assert.strictEqual(harness.checks.length, 1, `${policy}: the version is reconciled`);
  }
});

void test('a policy version change acts on open tabs (kill switch off and on again)', async () => {
  const harness = createEmbeddedHarness({ open: { 1: 'https://dep-6d6d.example/' } });
  await harness.controller.refresh(true);
  assert.deepStrictEqual(harness.redirects, []);

  harness.embedded.add('dep-6d6d.example');
  await harness.controller.refresh(false);
  assert.deepStrictEqual(harness.redirects, [], 'same version');

  harness.state.version = 'v2';
  await harness.controller.refresh(false);
  assert.deepStrictEqual(harness.redirects, [embeddedRedirect(1, 'dep-6d6d.example')]);
});

void test('skips a tab that left the page while the policy was asked', async () => {
  const harness = createEmbeddedHarness({
    open: { 1: 'https://dep-8c8c.example/' },
    embedded: ['dep-8c8c.example'],
  });
  const reported = harness.tabUrls.get(1) ?? '';
  const controller = createBackgroundTabReconciliationController({
    getPolicyVersion: () => Promise.resolve({ success: true, version: 'v1' }),
    checkDomains: (domains) => verify(domains.map((domain) => ({ domain, inWhitelist: true }))),
    getCurrentTabUrl: () => Promise.resolve('https://lesson.example/'),
    queryTabs: () => Promise.resolve([tab(1, reported)]),
    redirectToBlockedScreen: () => Promise.reject(new Error('must not be used')),
    embeddedOnly: {
      getNavigationPolicy: (hosts) =>
        Promise.resolve(new Map(hosts.map((host) => [host, { embeddedOnly: true }]))),
      guard: harness.guard,
    },
  });

  assert.strictEqual(await controller.refresh(true), true);
  await settle();
  assert.deepStrictEqual(harness.redirects, []);
});

void test('does not supersede a preflight in flight for another URL', async () => {
  const harness = createEmbeddedHarness({
    open: { 1: 'https://gone.example/', 2: 'https://dep-3b3b.example/' },
    embedded: ['dep-3b3b.example'],
    blocked: ['gone.example'],
  });
  const preflights = [1, 2].map((tabId) => {
    const identity = harness.navigationState.begin(tabId, 'https://next.example/');
    assert.ok(harness.navigationState.reserveRedirect(identity));
    return identity;
  });

  await harness.controller.refresh(true);

  assert.deepStrictEqual(harness.redirects, []);
  for (const identity of preflights) {
    assert.strictEqual(harness.navigationState.isCurrent(identity), true);
  }

  // A preflight that already let its navigation through does not protect the tab.
  const [first] = preflights;
  assert.ok(first);
  harness.navigationState.releaseRedirect(first);
  await harness.controller.refresh(true);
  assert.deepStrictEqual(harness.redirects, [
    { tabId: 1, hostname: 'gone.example', error: WHITELIST_POLICY_REMOVED_REASON },
  ]);
});

void test('two refreshes at once redirect each tab once', async () => {
  const harness = createEmbeddedHarness({
    open: { 1: 'https://dep-5f5f.example/', 2: 'https://gone.example/' },
    embedded: ['dep-5f5f.example'],
    blocked: ['gone.example'],
  });

  assert.deepStrictEqual(
    await Promise.all([harness.controller.refresh(true), harness.controller.refresh(true)]),
    [true, true]
  );
  // And once more while the blocked screen has not committed yet.
  await harness.controller.refresh(true);

  assert.deepStrictEqual(harness.redirects.map((redirect) => redirect.tabId).sort(), [1, 2]);
});

void test('two refreshes at once redirect a local content tab once', async () => {
  const redirects: number[] = [];
  const controller = createBackgroundTabReconciliationController({
    getPolicyVersion: () => Promise.resolve({ success: true, version: 'v1' }),
    checkDomains: () => verify([]),
    getLocalContentPolicyVerdict: () => ({ decision: 'blocked' }) as never,
    queryTabs: () => Promise.resolve([tab(1, 'file:///home/student/a.html')]),
    redirectToBlockedScreen: (redirect) => {
      redirects.push(redirect.tabId);
      return Promise.resolve();
    },
  });

  await Promise.all([controller.refresh(true), controller.refresh(true)]);

  assert.deepStrictEqual(redirects, [1]);
});

void test('a failed redirect is retried by the next forced refresh', async () => {
  for (const blocked of [[], ['dep-0a0a.example']]) {
    const harness = createEmbeddedHarness({
      open: { 1: 'https://dep-0a0a.example/' },
      embedded: ['dep-0a0a.example'],
      blocked,
    });
    harness.guard.handleBeforeNavigate({ tabId: 1, frameId: 0, url: 'https://dep-0a0a.example/' });
    harness.state.redirectFailures = 1;

    await harness.controller.refresh(true);
    assert.deepStrictEqual(harness.redirects, []);
    await harness.controller.refresh(true);
    assert.strictEqual(harness.redirects.length, 1, JSON.stringify(blocked));
  }
});

void test('waits for a held response instead of cancelling the new navigation', async () => {
  const harness = createEmbeddedHarness({
    open: { 1: 'https://dep-4c4c.example/' },
    embedded: ['dep-4c4c.example'],
  });
  const next = 'https://next.example/';
  harness.state.heldHost = 'next.example';
  harness.guard.handleBeforeNavigate({ tabId: 1, frameId: 0, url: next });
  const held = harness.guard.handleHeadersReceived(mainFrame(next, 'text/html'));

  await harness.controller.refresh(true);
  assert.deepStrictEqual(harness.redirects, []);
  harness.releaseAnswers();
  assert.deepStrictEqual(await held, {});
});

void test('a check redirect during a hold leaves nothing for the held response to add', async () => {
  const harness = createEmbeddedHarness({
    open: { 1: 'https://gone.example/' },
    embedded: ['dep-9e9e.example'],
    blocked: ['gone.example'],
  });
  const next = 'https://dep-9e9e.example/';
  harness.state.heldHost = 'dep-9e9e.example';
  harness.guard.handleBeforeNavigate({ tabId: 1, frameId: 0, url: next });
  const held = harness.guard.handleHeadersReceived(mainFrame(next, 'text/html'));

  await harness.controller.refresh(true);
  harness.releaseAnswers();

  assert.deepStrictEqual(await held, {}, 'no second redirect for this navigation');
  assert.deepStrictEqual(harness.redirects, [
    { tabId: 1, hostname: 'gone.example', error: WHITELIST_POLICY_REMOVED_REASON },
  ]);
  assert.deepStrictEqual(harness.saved, []);
});

void test('the commit check and reconciliation redirect a tab once', async () => {
  const url = 'https://dep-1d1d.example/';
  const harness = createEmbeddedHarness({ open: { 1: url }, embedded: ['dep-1d1d.example'] });
  harness.guard.handleBeforeNavigate({ tabId: 1, frameId: 0, url });
  harness.guard.handleCommitted({ tabId: 1, frameId: 0, url });

  await harness.controller.refresh(true);
  await new Promise((resolve) => setTimeout(resolve, 0));

  assert.deepStrictEqual(harness.redirects, [embeddedRedirect(1, 'dep-1d1d.example')]);
});

void test('a late answer adds nothing to a tab reconciliation already redirected', async () => {
  mock.timers.enable({ apis: ['setTimeout'] });
  try {
    const url = 'https://dep-2b2b.example/';
    const harness = createEmbeddedHarness({ open: { 1: url }, embedded: ['dep-2b2b.example'] });
    harness.state.heldHost = 'dep-2b2b.example';
    harness.guard.handleBeforeNavigate({ tabId: 1, frameId: 0, url });
    const held = harness.guard.handleHeadersReceived(mainFrame(url, 'text/html'));
    mock.timers.tick(EMBEDDED_ONLY_HOLD_TIMEOUT_MS);
    assert.deepStrictEqual(await held, {});

    harness.state.heldHost = '';
    await harness.controller.refresh(true);
    harness.releaseAnswers();
    for (let i = 0; i < 20; i += 1) await Promise.resolve();

    assert.deepStrictEqual(harness.redirects, [embeddedRedirect(1, 'dep-2b2b.example')]);
    assert.strictEqual(harness.saved.length, 1);
  } finally {
    mock.timers.reset();
  }
});

void test('local content tabs do not wait for the navigation policy', async () => {
  const redirects: number[] = [];
  const controller = createBackgroundTabReconciliationController({
    getPolicyVersion: () => Promise.resolve({ success: true, version: 'v1' }),
    checkDomains: () => verify([{ domain: 'dep-6c6c.example', inWhitelist: true }]),
    getLocalContentPolicyVerdict: () => ({ decision: 'blocked' }) as never,
    queryTabs: () =>
      Promise.resolve([tab(1, 'https://dep-6c6c.example/'), tab(2, 'file:///home/student/a.html')]),
    redirectToBlockedScreen: (redirect) => {
      redirects.push(redirect.tabId);
      return Promise.resolve();
    },
    embeddedOnly: {
      // Never answers, like a transport that is about to time out.
      getNavigationPolicy: () => new Promise(() => undefined),
      guard: {
        blockShownPage: () => Promise.resolve(false),
        getDocumentKind: () => undefined,
        isHoldingResponse: () => false,
        isRedirecting: () => false,
        noteBlockedScreenRedirect: () => (): void => undefined,
        onQueryFailure: () => undefined,
      },
    },
  });

  void controller.refresh(true);
  await new Promise<void>((resolve) => setImmediate(resolve));

  assert.deepStrictEqual(redirects, [2]);
});

void test('frees its reservation when the guard leaves the tab to another redirect', async () => {
  let asked = 0;
  const controller = createBackgroundTabReconciliationController({
    getPolicyVersion: () => Promise.resolve({ success: true, version: 'v1' }),
    checkDomains: () => verify([{ domain: 'dep-7d7d.example', inWhitelist: true }]),
    queryTabs: () => Promise.resolve([tab(1, 'https://dep-7d7d.example/')]),
    redirectToBlockedScreen: () => Promise.resolve(),
    embeddedOnly: {
      getNavigationPolicy: () =>
        Promise.resolve(new Map([['dep-7d7d.example', { embeddedOnly: true }]])),
      guard: {
        // The commit check got there first, and its redirect may still fail.
        blockShownPage: () => {
          asked += 1;
          return Promise.resolve(false);
        },
        getDocumentKind: () => undefined,
        isHoldingResponse: () => false,
        isRedirecting: () => false,
        noteBlockedScreenRedirect: () => (): void => undefined,
        onQueryFailure: () => undefined,
      },
    },
  });

  await controller.refresh(true);
  await settle();
  await controller.refresh(false);
  await settle();

  assert.strictEqual(asked, 2);
});

void test('neither the refresh nor init waits for the navigation policy', async () => {
  const harness = createEmbeddedHarness({
    open: { 1: 'https://dep-1a1a.example/' },
    embedded: ['dep-1a1a.example'],
  });
  harness.state.heldHost = 'dep-1a1a.example';
  const done: string[] = [];

  void harness.controller.init().then(() => done.push('init'));
  await settle();
  assert.deepStrictEqual(done, ['init']);

  // The version counts as reconciled: the next tick does not check again.
  assert.strictEqual(await harness.controller.refresh(false), true);
  assert.strictEqual(harness.checks.length, 1);

  harness.releaseAnswers();
  await settle();
  assert.deepStrictEqual(harness.redirects, [embeddedRedirect(1, 'dep-1a1a.example')]);
});

void test('keeps one embedded-only pass in flight per version', async () => {
  const harness = createEmbeddedHarness({
    open: { 1: 'https://dep-2a2a.example/' },
    embedded: ['dep-2a2a.example'],
  });
  harness.state.heldHost = 'dep-2a2a.example';

  await harness.controller.refresh(true);
  harness.tabUrls.set(2, 'https://dep-2a2a.example/later');
  await harness.controller.refresh(true);
  await harness.controller.refresh(false);
  assert.strictEqual(harness.policyQueries.length, 1);

  // The second forced refresh saw more than the pass in flight: look again.
  harness.state.heldHost = '';
  harness.releaseAnswers();
  await settle();
  await harness.controller.refresh(false);
  assert.deepStrictEqual(harness.redirects, [
    embeddedRedirect(1, 'dep-2a2a.example'),
    embeddedRedirect(2, 'dep-2a2a.example'),
  ]);
});

void test('a new version supersedes the pass in flight', async () => {
  const harness = createEmbeddedHarness({
    open: { 1: 'https://dep-3a3a.example/' },
    embedded: ['dep-3a3a.example'],
  });
  harness.state.heldHost = 'dep-3a3a.example';
  await harness.controller.refresh(true);

  // The new policy allows the host; the old answer arrives afterwards.
  harness.state.version = 'v2';
  harness.state.heldHost = '';
  harness.embedded.delete('dep-3a3a.example');
  await harness.controller.refresh(false);
  harness.releaseAnswers();
  await settle();

  assert.strictEqual(harness.policyQueries.length, 2);
  assert.deepStrictEqual(harness.redirects, []);
});

void test('blocks on the next tick after a failed policy query', async () => {
  const harness = createEmbeddedHarness({
    open: { 1: 'https://dep-4a4a.example/' },
    embedded: ['dep-4a4a.example'],
  });
  harness.state.policy = 'failing';
  await harness.controller.refresh(true);
  assert.deepStrictEqual(harness.redirects, []);

  harness.state.policy = 'available';
  await harness.controller.refresh(false);

  assert.deepStrictEqual(harness.redirects, [embeddedRedirect(1, 'dep-4a4a.example')]);
  assert.strictEqual(harness.checks.length, 1, 'only the embedded-only pass repeats');
  await harness.controller.refresh(false);
  assert.strictEqual(harness.policyQueries.length, 2, 'complete: nothing left to repeat');
});

void test('stops after three repeats until the version changes or the port is ready', async () => {
  const harness = createEmbeddedHarness({ open: { 1: 'https://dep-5a5a.example/' } });
  harness.state.policy = 'failing';
  const ticks = async (): Promise<void> => {
    for (let tick = 0; tick < 6; tick += 1) await harness.controller.refresh(false);
  };

  await harness.controller.refresh(true);
  await ticks();
  assert.strictEqual(harness.policyQueries.length, 4);

  harness.state.version = 'v2';
  await ticks();
  assert.strictEqual(harness.policyQueries.length, 8);

  await harness.controller.refresh(true);
  await ticks();
  assert.strictEqual(harness.policyQueries.length, 12);
});

void test('does not repeat while the navigation policy is not available', async () => {
  const harness = createEmbeddedHarness({ open: { 1: 'https://dep-6a6a.example/' } });
  harness.state.policy = 'unavailable';
  await harness.controller.refresh(true);
  await harness.controller.refresh(false);
  assert.strictEqual(harness.policyQueries.length, 1);

  // A failure followed by the port going away stops the repeats too.
  harness.state.policy = 'failing';
  await harness.controller.refresh(true);
  harness.state.policy = 'unavailable';
  await harness.controller.refresh(false);
  await harness.controller.refresh(false);
  assert.strictEqual(harness.policyQueries.length, 3);
});

void test('does not repeat for a skipped tab while the policy is not available', async () => {
  const harness = createEmbeddedHarness({ open: { 1: 'https://dep-6b6b.example/' } });
  harness.state.policy = 'unavailable';
  const identity = harness.navigationState.begin(1, 'https://next.example/');
  assert.ok(harness.navigationState.reserveRedirect(identity));
  await harness.controller.refresh(true);

  harness.navigationState.releaseRedirect(identity);
  await harness.controller.refresh(false);

  // A repeat would have taken the tab over from that navigation.
  assert.strictEqual(harness.navigationState.isCurrent(identity), true);
});

void test('revisits a tab skipped because its response was held', async () => {
  const url = 'https://dep-7a1b.example/';
  const harness = createEmbeddedHarness({ open: { 1: url } });
  harness.state.heldHost = 'dep-7a1b.example';
  harness.guard.handleBeforeNavigate({ tabId: 1, frameId: 0, url });
  const held = harness.guard.handleHeadersReceived(mainFrame(url, 'text/html'));
  harness.state.heldHost = '';
  harness.embedded.add('dep-7a1b.example');

  await harness.controller.refresh(true);
  assert.deepStrictEqual(harness.redirects, []);

  // Its own answer was taken before the host became embedded-only: it passes.
  harness.releaseAnswers();
  assert.deepStrictEqual(await held, {});
  await harness.controller.refresh(false);
  assert.deepStrictEqual(harness.redirects, [embeddedRedirect(1, 'dep-7a1b.example')]);
});

void test('revisits a tab skipped because a preflight was pending', async () => {
  const harness = createEmbeddedHarness({
    open: { 1: 'https://dep-8a8a.example/' },
    embedded: ['dep-8a8a.example'],
  });
  const identity = harness.navigationState.begin(1, 'https://next.example/');
  assert.ok(harness.navigationState.reserveRedirect(identity));
  await harness.controller.refresh(true);
  assert.deepStrictEqual(harness.redirects, []);

  harness.navigationState.releaseRedirect(identity);
  await harness.controller.refresh(false);
  assert.deepStrictEqual(harness.redirects, [embeddedRedirect(1, 'dep-8a8a.example')]);
});

void test('retries a failed embedded-only redirect on the next tick', async () => {
  const harness = createEmbeddedHarness({
    open: { 1: 'https://dep-9a9a.example/' },
    embedded: ['dep-9a9a.example'],
  });
  harness.state.redirectFailures = 1;
  await harness.controller.refresh(true);
  await harness.controller.refresh(false);

  assert.deepStrictEqual(harness.redirects, [embeddedRedirect(1, 'dep-9a9a.example')]);
});

void test('a repeat leaves the tabs the check condemned to the check', async () => {
  const harness = createEmbeddedHarness({
    open: { 1: 'https://gone.example/', 2: 'https://dep-0b0b.example/' },
    embedded: ['gone.example', 'dep-0b0b.example'],
    blocked: ['gone.example'],
  });
  harness.state.redirectFailures = 1;
  harness.state.policy = 'failing';
  await harness.controller.refresh(true);

  harness.state.policy = 'available';
  await harness.controller.refresh(false);

  assert.deepStrictEqual(harness.policyQueries.at(-1), ['dep-0b0b.example']);
  assert.deepStrictEqual(harness.redirects, [embeddedRedirect(2, 'dep-0b0b.example')]);
});

function readerUrl(url: string): string {
  return `about:reader?url=${encodeURIComponent(url)}`;
}

void test('handles Reader View tabs as the article they show', async () => {
  const harness = createEmbeddedHarness({
    open: {
      1: readerUrl('https://dep-1e1e.example/lesson'),
      2: `view-source:${readerUrl('https://dep-2e2e.example/lesson')}`,
      3: readerUrl('https://gone-3e3e.example/article'),
      4: readerUrl('https://lesson-4e4e.example/article'),
    },
    embedded: ['dep-1e1e.example', 'dep-2e2e.example'],
    blocked: ['gone-3e3e.example'],
  });

  assert.strictEqual(await harness.controller.refresh(true), true);

  assert.deepStrictEqual(harness.checks, [
    ['dep-1e1e.example', 'dep-2e2e.example', 'gone-3e3e.example', 'lesson-4e4e.example'],
  ]);
  assert.deepStrictEqual(harness.redirects, [
    { tabId: 3, hostname: 'gone-3e3e.example', error: WHITELIST_POLICY_REMOVED_REASON },
    embeddedRedirect(1, 'dep-1e1e.example'),
    embeddedRedirect(2, 'dep-2e2e.example'),
  ]);
});

/** A tab loads a page after the open tabs were already examined. */
async function loadAfterReconciling(
  policy: 'failing' | 'unavailable'
): Promise<EmbeddedHarness & { url: string }> {
  const url = 'https://dep-1f1f.example/';
  const harness = createEmbeddedHarness({ open: {}, embedded: ['dep-1f1f.example'] });
  await harness.controller.refresh(true);
  harness.state.policy = policy;
  harness.tabUrls.set(1, url);
  harness.guard.handleBeforeNavigate({ tabId: 1, frameId: 0, url });
  harness.guard.handleBeforeRequest({ tabId: 1, requestId: 'r1', url });
  return { ...harness, url };
}

async function ticks(harness: EmbeddedHarness, count = 6): Promise<void> {
  for (let tick = 0; tick < count; tick += 1) await harness.controller.refresh(false);
}

void test('asks again about a page whose query failed before it was shown', async () => {
  const harness = await loadAfterReconciling('failing');
  await harness.guard.handleHeadersReceived(mainFrame(harness.url, 'text/html'));
  harness.state.policy = 'available';
  assert.deepStrictEqual(harness.redirects, []);

  await harness.controller.refresh(false);

  assert.deepStrictEqual(harness.redirects, [embeddedRedirect(1, 'dep-1f1f.example')]);
  assert.strictEqual(harness.checks.length, 0, 'the version did not change');
});

void test('asks again when the query fails after the hold gave up', async () => {
  mock.timers.enable({ apis: ['setTimeout'] });
  try {
    const harness = await loadAfterReconciling('failing');
    harness.state.policy = 'available';
    harness.state.heldHost = 'dep-1f1f.example';
    const held = harness.guard.handleHeadersReceived(mainFrame(harness.url, 'text/html'));
    mock.timers.tick(EMBEDDED_ONLY_HOLD_TIMEOUT_MS);
    assert.deepStrictEqual(await held, {});
    await harness.controller.refresh(false);

    harness.releaseAnswers(new Error('transport timeout'));
    await settle();
    harness.state.heldHost = '';
    await harness.controller.refresh(false);

    assert.deepStrictEqual(harness.redirects, [embeddedRedirect(1, 'dep-1f1f.example')]);
  } finally {
    mock.timers.reset();
  }
});

void test('asks again about a page whose commit check failed', async () => {
  const harness = await loadAfterReconciling('failing');
  // No response headers: a history restore or a service worker answer.
  harness.guard.handleCommitted({ tabId: 1, frameId: 0, url: harness.url });
  await settle();
  harness.state.policy = 'available';

  await harness.controller.refresh(false);

  assert.deepStrictEqual(harness.redirects, [embeddedRedirect(1, 'dep-1f1f.example')]);
});

void test('a failed query gives three repeats, and each new failure three more', async () => {
  const harness = await loadAfterReconciling('failing');
  await harness.guard.handleHeadersReceived(mainFrame(harness.url, 'text/html'));
  await ticks(harness);
  assert.strictEqual(harness.policyQueries.length, 4);

  harness.guard.handleCommitted({ tabId: 1, frameId: 0, url: 'about:blank' });
  harness.guard.handleCommitted({ tabId: 1, frameId: 0, url: harness.url });
  await settle();
  await ticks(harness);
  assert.strictEqual(harness.policyQueries.length, 8);
});

void test('a failure during a pass makes the pass look again', async () => {
  const harness = createEmbeddedHarness({
    open: { 2: 'https://dep-2f2f.example/' },
    embedded: ['dep-1f1f.example'],
  });
  harness.state.heldHost = 'dep-2f2f.example';
  await harness.controller.refresh(true);

  const url = 'https://dep-1f1f.example/';
  harness.state.policy = 'failing';
  harness.tabUrls.set(1, url);
  harness.guard.handleBeforeNavigate({ tabId: 1, frameId: 0, url });
  await harness.guard.handleHeadersReceived(mainFrame(url, 'text/html'));
  harness.state.policy = 'available';
  harness.state.heldHost = '';
  harness.releaseAnswers();
  await settle();
  await harness.controller.refresh(false);

  assert.deepStrictEqual(harness.redirects, [embeddedRedirect(1, 'dep-1f1f.example')]);
});

void test('an answer of "not available" at load time is not repeated', async () => {
  const harness = await loadAfterReconciling('unavailable');
  await harness.guard.handleHeadersReceived(mainFrame(harness.url, 'text/html'));
  harness.state.policy = 'available';

  await ticks(harness);

  assert.strictEqual(harness.policyQueries.length, 1);
});

void test('a return to the reconciled version finishes the pass it had dropped', async () => {
  const harness = createEmbeddedHarness({
    open: { 1: 'https://dep-3f3f.example/' },
    embedded: ['dep-3f3f.example'],
  });
  harness.state.heldHost = 'dep-3f3f.example';
  await harness.controller.refresh(true);

  harness.state.version = 'v2';
  harness.state.checkFails = true;
  assert.strictEqual(await harness.controller.refresh(false), false);

  harness.state.version = 'v1';
  harness.state.checkFails = false;
  harness.state.heldHost = '';
  await harness.controller.refresh(false);
  harness.releaseAnswers();
  await settle();

  assert.deepStrictEqual(harness.redirects, [embeddedRedirect(1, 'dep-3f3f.example')]);
});

void test('a forced refresh that fails at check leaves the pass unfinished', async () => {
  for (const failure of ['unsuccessful', 'thrown']) {
    const harness = createEmbeddedHarness({ open: { 1: 'https://dep-4f4f.example/' } });
    await harness.controller.refresh(true);
    harness.embedded.add('dep-4f4f.example');

    if (failure === 'unsuccessful') {
      harness.state.checkFails = true;
      assert.strictEqual(await harness.controller.refresh(true), false);
    } else {
      harness.state.checkThrows = true;
      assert.strictEqual(await harness.controller.refresh(true), false);
    }
    harness.state.checkFails = false;
    harness.state.checkThrows = false;
    await harness.controller.refresh(false);

    assert.deepStrictEqual(harness.redirects, [embeddedRedirect(1, 'dep-4f4f.example')], failure);
  }
});

void test('a query that fails while the hosts are checked is not forgotten', async () => {
  const url = 'https://dep-5f5f.example/';
  const harness = createEmbeddedHarness({
    open: { 2: 'https://lesson.example/' },
    embedded: ['dep-5f5f.example'],
  });
  harness.state.duringCheck = async (): Promise<void> => {
    delete harness.state.duringCheck;
    harness.state.policy = 'failing';
    harness.tabUrls.set(1, url);
    harness.guard.handleBeforeNavigate({ tabId: 1, frameId: 0, url });
    await harness.guard.handleHeadersReceived(mainFrame(url, 'text/html'));
    harness.state.policy = 'available';
  };
  await harness.controller.refresh(true);

  await harness.controller.refresh(false);

  assert.deepStrictEqual(harness.redirects, [embeddedRedirect(1, 'dep-5f5f.example')]);
});

void test('a forced refresh that examines every tab leaves nothing to repeat', async () => {
  const harness = createEmbeddedHarness({ open: { 1: 'https://lesson.example/' } });
  harness.state.policy = 'failing';
  await harness.controller.refresh(true);
  harness.state.policy = 'available';
  await harness.controller.refresh(true);

  await harness.controller.refresh(false);

  assert.strictEqual(harness.policyQueries.length, 2);
});

void test('reconciliation redirects an open tab pointing to the machine own LAN IP when loopback is blocked', async () => {
  const harness = createEmbeddedHarness({
    open: { 7: 'http://172.23.1.50:8080/proxy', 8: 'http://172.23.0.1/portal' },
  });
  const selfHosts = {
    ips: ['172.23.1.50'],
    hostnames: ['aula-pc09', 'aula-pc09.local'],
    targets: new Set(['172.23.1.50', 'aula-pc09', 'aula-pc09.local']),
  };
  const controller = createBackgroundTabReconciliationController({
    getPolicyVersion: () => Promise.resolve({ success: true, version: 'v1' }),
    checkDomains: () =>
      Promise.resolve({
        success: true,
        results: [
          {
            domain: '172.23.1.50',
            inWhitelist: false,
            policyDecision: 'blocked',
            policyVersion: 'v1',
          },
          {
            domain: '172.23.0.1',
            inWhitelist: false,
            policyDecision: 'blocked',
            policyVersion: 'v1',
          },
        ],
      }),
    getCurrentTabUrl: (tabId) => Promise.resolve(harness.tabUrls.get(tabId)),
    getLoopbackPolicyVerdict: () => ({
      decision: 'blocked',
      reason: 'loopback-not-allowed',
      version: 'v1',
    }),
    getSelfHosts: () => selfHosts,
    queryTabs: () =>
      Promise.resolve([
        { id: 7, url: 'http://172.23.1.50:8080/proxy' } as Tabs.Tab,
        { id: 8, url: 'http://172.23.0.1/portal' } as Tabs.Tab,
      ]),
    redirectToBlockedScreen: (redirect) => {
      harness.redirects.push(redirect);
      return Promise.resolve();
    },
  });

  await controller.refresh(true);

  assert.deepStrictEqual(harness.redirects, [
    { tabId: 7, hostname: '172.23.1.50', error: 'LOOPBACK_NOT_ALLOWED:172.23.1.50' },
  ]);
});
