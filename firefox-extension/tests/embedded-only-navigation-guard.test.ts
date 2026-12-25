import assert from 'node:assert/strict';
import { describe, mock, test } from 'node:test';

import {
  createEmbeddedOnlyNavigationGuard,
  EMBEDDED_ONLY_HOLD_TIMEOUT_MS,
  EMBEDDED_ONLY_NAVIGATION_ERROR,
  REDIRECT_IN_FLIGHT_TTL_MS,
  type EmbeddedOnlyNavigationGuard,
  type MainFrameHeadersDetails,
} from '../src/lib/embedded-only-navigation-guard.js';
import { createNavigationState } from '../src/lib/navigation-state.js';

const EXTENSION_ORIGIN = 'moz-extension://unit-test/';

function randomHost(): string {
  return `dep-${Math.random().toString(36).slice(2, 10)}.example`;
}

async function flush(): Promise<void> {
  for (let i = 0; i < 20; i += 1) {
    await Promise.resolve();
  }
}

interface Answer {
  resolve: (embeddedOnly: boolean | null) => void;
  reject: (error: Error) => void;
}

interface Harness {
  guard: EmbeddedOnlyNavigationGuard;
  navigationState: ReturnType<typeof createNavigationState>;
  queries: string[][];
  answers: Answer[];
  blocked: unknown[][];
  saved: unknown[][];
  redirects: unknown[];
  diagnostics: Record<string, unknown>[];
  clock: { now: number };
  /** What `tabs.get` reports; `closed` makes it reject. */
  tab: { url: string; closed: boolean };
}

/** `verdict` answers every query at once; `'manual'` leaves them in `answers`. */
function createHarness(verdict: boolean | null | 'manual' = true): Harness {
  const harness = {
    navigationState: createNavigationState(),
    queries: [] as string[][],
    answers: [] as Answer[],
    blocked: [] as unknown[][],
    saved: [] as unknown[][],
    redirects: [] as unknown[],
    diagnostics: [] as Record<string, unknown>[],
    clock: { now: 1000 },
    tab: { url: '', closed: false },
  };
  const toResults = (
    hosts: string[],
    embeddedOnly: boolean | null
  ): Map<string, { embeddedOnly: boolean; policyVersion: string }> | null =>
    embeddedOnly === null
      ? null
      : new Map(hosts.map((host) => [host, { embeddedOnly, policyVersion: 'v1' }]));
  const guard = createEmbeddedOnlyNavigationGuard({
    extensionOrigin: EXTENSION_ORIGIN,
    getNavigationPolicy: (hosts) => {
      harness.queries.push(hosts);
      if (verdict !== 'manual') {
        return Promise.resolve(toResults(hosts, verdict));
      }
      return new Promise((resolve, reject) => {
        harness.answers.push({
          resolve: (embeddedOnly) => {
            resolve(toResults(hosts, embeddedOnly));
          },
          reject,
        });
      });
    },
    addBlockedDomain: (...args) => {
      harness.blocked.push(args);
    },
    saveBlockedPageContext: (...args) => {
      harness.saved.push(args);
    },
    redirectToBlockedScreen: (context) => {
      harness.redirects.push(context);
      return Promise.resolve();
    },
    navigationState: harness.navigationState,
    getCurrentTabUrl: () =>
      harness.tab.closed
        ? Promise.reject(new Error('no such tab'))
        : Promise.resolve(harness.tab.url),
    recordDiagnostic: (event) => {
      harness.diagnostics.push({ ...event });
    },
    now: () => harness.clock.now,
  });
  return { ...harness, guard };
}

function headers(
  url: string,
  overrides: Partial<MainFrameHeadersDetails> & { contentType?: string } = {}
): MainFrameHeadersDetails {
  const { contentType = 'text/html', ...rest } = overrides;
  return {
    tabId: 1,
    requestId: 'r1',
    url,
    statusCode: 200,
    responseHeaders: [{ name: 'Content-Type', value: contentType }],
    ...rest,
  };
}

/** onBeforeNavigate + onBeforeRequest, as at the start of a top-level load. */
function start(harness: Harness, url: string, requestId = 'r1', tabId = 1): void {
  harness.guard.handleBeforeNavigate({ tabId, frameId: 0, url });
  harness.guard.handleBeforeRequest({ tabId, requestId, url });
}

function redirectUrlFor(host: string, origin?: string): string {
  const url = new URL('blocked/blocked.html', EXTENSION_ORIGIN);
  url.searchParams.set('domain', host);
  url.searchParams.set('error', EMBEDDED_ONLY_NAVIGATION_ERROR);
  if (origin) {
    url.searchParams.set('origin', origin);
  }
  return url.toString();
}

void describe('embedded-only navigation guard', () => {
  void test('replaces an embedded-only page with the blocked screen', async () => {
    const harness = createHarness(true);
    const host = randomHost();
    const url = `https://${host}/lesson?q=1#part`;
    harness.navigationState.begin(1, url);
    start(harness, url);

    const response = await harness.guard.handleHeadersReceived(
      headers(url, { originUrl: 'https://school.example/a' })
    );

    assert.equal(EMBEDDED_ONLY_NAVIGATION_ERROR, 'EMBEDDED_ONLY_NAVIGATION');
    assert.deepEqual(response, { redirectUrl: redirectUrlFor(host, 'school.example') });
    assert.deepEqual(harness.queries, [[host]]);
    assert.deepEqual(harness.blocked, [
      [1, host, EMBEDDED_ONLY_NAVIGATION_ERROR, 'https://school.example/a'],
    ]);
    assert.deepEqual(harness.saved, [[1, host, url]]);
    assert.deepEqual(harness.redirects, []);
    assert.equal(harness.navigationState.get(1), null);
    assert.deepEqual(harness.diagnostics, [
      { kind: 'navigation-guard', host, outcome: 'blocked', ms: 0, tabId: 1 },
    ]);
  });

  void test('lets the page pass when not embedded-only, not available or failing', async () => {
    for (const verdict of [false, null, 'manual'] as const) {
      const harness = createHarness(verdict);
      const url = `http://${randomHost()}/`;
      start(harness, url);

      const pending = harness.guard.handleHeadersReceived(headers(url));
      harness.answers[0]?.reject(new Error('port closed'));

      assert.deepEqual(await pending, {});
      assert.equal(harness.blocked.length + harness.saved.length + harness.redirects.length, 0);
      assert.deepEqual(harness.diagnostics, []);
    }
  });

  void test('never asks about documents, followed redirects or requests without a tab', async () => {
    const harness = createHarness(true);
    const url = `http://${randomHost()}/file`;
    start(harness, url);

    assert.deepEqual(
      await harness.guard.handleHeadersReceived(headers(url, { contentType: 'application/pdf' })),
      {}
    );
    assert.deepEqual(
      await harness.guard.handleHeadersReceived(
        headers(url, {
          statusCode: 302,
          responseHeaders: [{ name: 'Location', value: 'http://next.example/' }],
        })
      ),
      {}
    );
    assert.deepEqual(await harness.guard.handleHeadersReceived(headers(url, { tabId: -1 })), {});
    assert.deepEqual(harness.queries, []);
  });

  void test('decides the final hop of a redirect chain by its own host', async () => {
    const harness = createHarness(true);
    const first = `http://${randomHost()}/`;
    const host = randomHost();
    const last = `http://${host}/landing`;
    start(harness, first);
    await harness.guard.handleHeadersReceived(
      headers(first, { statusCode: 302, responseHeaders: [{ name: 'Location', value: last }] })
    );
    harness.guard.handleBeforeRequest({ tabId: 1, requestId: 'r1', url: last });

    assert.deepEqual(await harness.guard.handleHeadersReceived(headers(last)), {
      redirectUrl: redirectUrlFor(host),
    });
    assert.deepEqual(harness.queries, [[host]]);
    assert.deepEqual(harness.saved, [[1, host, last]]);
  });

  void test('asks on every navigation and shares only an in-flight query', async () => {
    const harness = createHarness('manual');
    const url = `http://${randomHost()}/`;
    start(harness, url);
    const first = harness.guard.handleHeadersReceived(headers(url));
    const second = harness.guard.handleHeadersReceived(headers(url));
    assert.equal(harness.queries.length, 1);
    harness.answers[0]?.resolve(false);
    await Promise.all([first, second]);

    start(harness, url, 'r2');
    const third = harness.guard.handleHeadersReceived(headers(url, { requestId: 'r2' }));
    assert.equal(harness.queries.length, 2);
    harness.answers[1]?.resolve(false);
    await third;
  });

  async function holdUntilTimeout(harness: Harness, url: string): Promise<void> {
    let settled = false;
    const pending = Promise.resolve(harness.guard.handleHeadersReceived(headers(url))).then(
      (response) => {
        settled = true;
        return response;
      }
    );
    await flush();
    mock.timers.tick(EMBEDDED_ONLY_HOLD_TIMEOUT_MS - 1);
    await flush();
    assert.equal(settled, false, 'the response must still be held');
    harness.clock.now += EMBEDDED_ONLY_HOLD_TIMEOUT_MS;
    mock.timers.tick(1);
    assert.deepEqual(await pending, {});
  }

  async function withFakeTimers(run: () => Promise<void>): Promise<void> {
    mock.timers.enable({ apis: ['setTimeout'] });
    try {
      await run();
    } finally {
      mock.timers.reset();
    }
  }

  void test('releases the hold after 4 s and replaces the tab on a late embedded-only', async () => {
    assert.equal(EMBEDDED_ONLY_HOLD_TIMEOUT_MS, 4000);
    await withFakeTimers(async () => {
      const harness = createHarness('manual');
      const host = randomHost();
      const url = `http://${host}/`;
      start(harness, url);
      await holdUntilTimeout(harness, url);
      assert.deepEqual(harness.diagnostics, [
        { kind: 'navigation-guard', host, outcome: 'hold-timeout', ms: 4000, tabId: 1 },
      ]);
      // What Firefox emits while the released page loads.
      harness.guard.handleBeforeNavigate({ tabId: 1, frameId: 0, url });
      harness.guard.handleCommitted({ tabId: 1, frameId: 0, url });
      harness.guard.handleRequestFinished({ requestId: 'r1' });
      harness.navigationState.begin(1, url);

      harness.clock.now += 500;
      harness.answers[0]?.resolve(true);
      await flush();

      assert.deepEqual(harness.redirects, [
        {
          tabId: 1,
          hostname: host,
          error: EMBEDDED_ONLY_NAVIGATION_ERROR,
          origin: null,
          replaceHistoryEntry: true,
        },
      ]);
      assert.deepEqual(harness.blocked, [[1, host, EMBEDDED_ONLY_NAVIGATION_ERROR, undefined]]);
      assert.deepEqual(harness.saved, [[1, host, url]]);
      assert.equal(harness.navigationState.get(1), null);
      assert.deepEqual(harness.diagnostics[1], {
        kind: 'navigation-guard',
        host,
        outcome: 'late-blocked',
        ms: 4500,
        tabId: 1,
      });
    });
  });

  void test('ignores a late answer once the tab left that navigation', async () => {
    const url = `http://${randomHost()}/a`;
    const leave: Record<string, (harness: Harness) => void> = {
      'another URL started': (harness) => {
        harness.guard.handleBeforeNavigate({ tabId: 1, frameId: 0, url: `${url}b` });
      },
      'reload of a committed page': (harness) => {
        harness.guard.handleCommitted({ tabId: 1, frameId: 0, url });
        harness.guard.handleBeforeNavigate({ tabId: 1, frameId: 0, url });
      },
      'a newer request for the same URL': (harness) => {
        harness.guard.handleBeforeRequest({ tabId: 1, requestId: 'r2', url });
      },
      'the blocked screen committed': (harness) => {
        harness.guard.handleCommitted({
          tabId: 1,
          frameId: 0,
          url: `${EXTENSION_ORIGIN}blocked/blocked.html`,
        });
      },
      'the preflight redirected': (harness) => {
        harness.guard.noteBlockedScreenRedirect(1);
      },
      'the tab closed': (harness) => {
        harness.guard.disposeTab(1);
      },
    };

    for (const [name, action] of Object.entries(leave)) {
      await withFakeTimers(async () => {
        const harness = createHarness('manual');
        start(harness, url);
        await holdUntilTimeout(harness, url);
        action(harness);

        harness.answers[0]?.resolve(true);
        await flush();

        assert.deepEqual(harness.redirects, [], name);
        assert.deepEqual(harness.blocked, [], name);
        assert.deepEqual(harness.saved, [], name);
      });
    }
  });

  void test('does nothing on a late answer that is not embedded-only or fails', async () => {
    for (const outcome of [false, null, 'error'] as const) {
      await withFakeTimers(async () => {
        const harness = createHarness('manual');
        const url = `http://${randomHost()}/`;
        start(harness, url);
        await holdUntilTimeout(harness, url);

        if (outcome === 'error') {
          harness.answers[0]?.reject(new Error('timed out'));
        } else {
          harness.answers[0]?.resolve(outcome);
        }
        await flush();

        assert.equal(harness.redirects.length + harness.blocked.length, 0);
        // A verdict settles the load; without one the commit asks again.
        harness.tab.url = url;
        harness.guard.handleCommitted({ tabId: 1, frameId: 0, url });
        assert.equal(harness.queries.length, outcome === false ? 1 : 2);
      });
    }
  });

  void test('cancels a view-source load and shows the blocked screen in the tab', async () => {
    const harness = createHarness(true);
    const host = randomHost();
    const url = `http://${host}/code`;
    harness.guard.handleBeforeNavigate({ tabId: 1, frameId: 0, url: `view-source:${url}` });
    harness.guard.handleBeforeRequest({ tabId: 1, requestId: 'r1', url });

    assert.deepEqual(await harness.guard.handleHeadersReceived(headers(url)), { cancel: true });
    assert.deepEqual(harness.redirects, [
      {
        tabId: 1,
        hostname: host,
        error: EMBEDDED_ONLY_NAVIGATION_ERROR,
        origin: null,
        replaceHistoryEntry: true,
      },
    ]);
    assert.deepEqual(harness.saved, [[1, host, url]]);
    assert.equal(harness.blocked.length, 1);

    // A later ordinary load of the same URL is redirected as usual.
    start(harness, url, 'r2');
    assert.deepEqual(await harness.guard.handleHeadersReceived(headers(url, { requestId: 'r2' })), {
      redirectUrl: redirectUrlFor(host),
    });
  });

  void test('adds nothing when the preflight already redirected the tab', async () => {
    const harness = createHarness('manual');
    const url = `http://${randomHost()}/`;
    start(harness, url);
    const pending = harness.guard.handleHeadersReceived(headers(url));
    harness.guard.noteBlockedScreenRedirect(1);
    // The redirect to the extension page is announced before the answer arrives.
    harness.guard.handleBeforeNavigate({
      tabId: 1,
      frameId: 0,
      url: `${EXTENSION_ORIGIN}blocked/blocked.html`,
    });
    harness.answers[0]?.resolve(true);

    assert.deepEqual(await pending, {});
    assert.equal(harness.blocked.length + harness.saved.length + harness.redirects.length, 0);
    assert.deepEqual(harness.diagnostics, []);
  });

  void test('still redirects a held load left for another page, recording nothing', async () => {
    const harness = createHarness('manual');
    const host = randomHost();
    const url = `http://${host}/`;
    start(harness, url);
    const pending = harness.guard.handleHeadersReceived(headers(url));
    harness.guard.handleBeforeNavigate({ tabId: 1, frameId: 0, url: 'http://other.example/' });
    const identity = harness.navigationState.begin(1, 'http://other.example/');
    harness.answers[0]?.resolve(true);

    assert.deepEqual(await pending, { redirectUrl: redirectUrlFor(host) });
    assert.equal(
      harness.navigationState.isCurrent(identity),
      true,
      'the newer navigation keeps its state'
    );
    assert.deepEqual(harness.blocked, []);
    assert.deepEqual(harness.saved, []);
    assert.deepEqual(harness.diagnostics, []);
    assert.deepEqual(harness.redirects, []);
  });

  void test('records nothing for a held load that was reloaded, and decides the reload', async () => {
    const harness = createHarness('manual');
    const host = randomHost();
    const url = `http://${host}/`;
    start(harness, url);
    const first = harness.guard.handleHeadersReceived(headers(url));
    start(harness, url, 'r2');
    harness.answers[0]?.resolve(true);

    assert.deepEqual(await first, { redirectUrl: redirectUrlFor(host) });
    assert.deepEqual(harness.blocked, []);
    assert.deepEqual(harness.saved, []);
    assert.equal(harness.diagnostics.length, 0);

    const second = harness.guard.handleHeadersReceived(headers(url, { requestId: 'r2' }));
    harness.answers[1]?.resolve(true);

    assert.deepEqual(await second, { redirectUrl: redirectUrlFor(host) });
    assert.equal(harness.blocked.length, 1);
    assert.equal(harness.saved.length, 1);
    assert.deepEqual(
      harness.diagnostics.map((event) => event.outcome),
      ['blocked']
    );
  });

  void test('does not take over the tab for a superseded view-source load', async () => {
    const harness = createHarness('manual');
    const url = `http://${randomHost()}/`;
    harness.guard.handleBeforeNavigate({ tabId: 1, frameId: 0, url: `view-source:${url}` });
    harness.guard.handleBeforeRequest({ tabId: 1, requestId: 'r1', url });
    const pending = harness.guard.handleHeadersReceived(headers(url));
    harness.guard.handleBeforeRequest({ tabId: 1, requestId: 'r2', url: 'http://other.example/' });
    harness.answers[0]?.resolve(true);

    assert.deepEqual(await pending, { cancel: true });
    assert.deepEqual(harness.redirects, []);
  });

  void test('drops the navigation state when the blocked screen commits', () => {
    const harness = createHarness(true);
    harness.navigationState.begin(1, 'http://a.example/');

    harness.guard.handleCommitted({ tabId: 1, frameId: 1, url: `${EXTENSION_ORIGIN}x.html` });
    assert.notEqual(harness.navigationState.get(1), null);
    harness.guard.handleCommitted({ tabId: 1, frameId: 0, url: `${EXTENSION_ORIGIN}x.html` });
    assert.equal(harness.navigationState.get(1), null);
  });

  void test('remembers the kind per tab and URL without fragment, 50 URLs at most', async () => {
    const harness = createHarness(false);
    const host = randomHost();
    const urls = Array.from(
      { length: 51 },
      (_value, index) => `http://${host}/${index.toString()}`
    );
    // Only documents take a place in the memory.
    for (const [index, url] of urls.entries()) {
      await load(harness, `${url}#top`, `r${index.toString()}`, 'image/png');
    }

    assert.equal(harness.guard.getDocumentKind(1, `${urls[50] ?? ''}#other`), 'document');
    assert.equal(harness.guard.getDocumentKind(2, urls[50] ?? ''), undefined);
    restore(harness, urls[1] ?? '');
    assert.equal(harness.guard.getDocumentKind(1, urls[1] ?? ''), 'document');
    restore(harness, urls[0] ?? '');
    assert.equal(harness.guard.getDocumentKind(1, urls[0] ?? ''), 'page');
  });

  void test('holds no state after the request ends and the tab closes', async () => {
    const harness = createHarness('manual');
    const url = `http://${randomHost()}/`;
    start(harness, url);
    const pending = harness.guard.handleHeadersReceived(headers(url));
    assert.deepEqual(harness.guard.getDebugState(), { pendingQueries: 1, tabs: 1 });

    harness.guard.handleRequestFinished({ requestId: 'r1' });
    harness.guard.disposeTab(1);
    harness.guard.noteBlockedScreenRedirect(1);
    harness.guard.handleCommitted({ tabId: 1, frameId: 0, url });
    assert.deepEqual(harness.guard.getDebugState(), { pendingQueries: 0, tabs: 0 });

    harness.answers[0]?.resolve(false);
    await pending;
    assert.deepEqual(harness.guard.getDebugState(), { pendingQueries: 0, tabs: 0 });
  });
});

/** A commit with no response headers before it: bfcache or a service worker answer. */
function restore(harness: Harness, url: string, tabId = 1): void {
  harness.tab.url = url;
  harness.guard.handleBeforeNavigate({ tabId, frameId: 0, url });
  harness.guard.handleCommitted({ tabId, frameId: 0, url });
}

function shownRedirect(host: string): Record<string, unknown> {
  return {
    tabId: 1,
    hostname: host,
    error: EMBEDDED_ONLY_NAVIGATION_ERROR,
    origin: null,
    replaceHistoryEntry: true,
  };
}

void describe('embedded-only commit check', () => {
  void test('blocks a page shown without response headers', async () => {
    for (const scheme of ['', 'view-source:']) {
      const harness = createHarness(true);
      const host = randomHost();
      const url = `${scheme}https://${host}/lesson#part`;
      harness.navigationState.begin(1, url);
      restore(harness, url);
      await flush();

      assert.deepEqual(harness.queries, [[host]]);
      assert.deepEqual(harness.redirects, [shownRedirect(host)]);
      assert.deepEqual(harness.blocked, [[1, host, EMBEDDED_ONLY_NAVIGATION_ERROR, undefined]]);
      assert.deepEqual(harness.saved, [[1, host, url]]);
      assert.equal(harness.navigationState.get(1), null);
      assert.deepEqual(harness.diagnostics, [
        { kind: 'navigation-guard', host, outcome: 'commit-blocked', ms: 0, tabId: 1 },
      ]);
    }
  });

  void test('asks again when a page loaded before comes back from history', async () => {
    const harness = createHarness(false);
    const url = `http://${randomHost()}/`;
    start(harness, url);
    await harness.guard.handleHeadersReceived(headers(url));
    harness.tab.url = url;
    harness.guard.handleCommitted({ tabId: 1, frameId: 0, url });
    await flush();
    assert.equal(harness.queries.length, 1, 'the headers already decided it');

    restore(harness, url);
    await flush();
    assert.equal(harness.queries.length, 2);
    assert.deepEqual(harness.redirects, []);
  });

  void test('does not ask while the late answer of a released hold is pending', async () => {
    mock.timers.enable({ apis: ['setTimeout'] });
    try {
      const harness = createHarness('manual');
      const host = randomHost();
      const url = `http://${host}/`;
      start(harness, url);
      const pending = harness.guard.handleHeadersReceived(headers(url));
      await flush();
      assert.equal(harness.guard.isHoldingResponse(1), true);
      mock.timers.tick(EMBEDDED_ONLY_HOLD_TIMEOUT_MS);
      await pending;
      assert.equal(harness.guard.isHoldingResponse(1), false);

      harness.tab.url = url;
      harness.guard.handleCommitted({ tabId: 1, frameId: 0, url });
      await flush();
      assert.equal(harness.queries.length, 1);

      harness.answers[0]?.resolve(true);
      await flush();
      assert.equal(harness.redirects.length, 1);
      assert.equal(harness.guard.isRedirecting(1), true);
    } finally {
      mock.timers.reset();
    }
  });

  void test('asks at commit when the headers got no verdict', async () => {
    const harness = createHarness('manual');
    const url = `http://${randomHost()}/`;
    start(harness, url);
    const pending = harness.guard.handleHeadersReceived(headers(url));
    harness.answers[0]?.resolve(null);
    await pending;

    harness.tab.url = url;
    harness.guard.handleCommitted({ tabId: 1, frameId: 0, url });
    assert.equal(harness.queries.length, 2);
  });

  void test('leaves documents, other frames and other schemes alone', async () => {
    const harness = createHarness(true);
    const url = `http://${randomHost()}/file.pdf`;
    start(harness, url);
    await harness.guard.handleHeadersReceived(headers(url, { contentType: 'application/pdf' }));
    harness.guard.handleCommitted({ tabId: 1, frameId: 0, url });
    restore(harness, url);
    restore(harness, 'about:blank');
    restore(harness, 'file:///home/a.html');
    harness.guard.handleCommitted({ tabId: 1, frameId: 3, url: `http://${randomHost()}/` });
    await flush();

    assert.deepEqual(harness.queries, []);
    assert.deepEqual(harness.redirects, []);
  });

  void test('does nothing unless the tab is still on an embedded-only page', async () => {
    const url = `http://${randomHost()}/a`;
    const cases: Record<string, (harness: Harness) => void> = {
      'not embedded-only': (harness) => harness.answers[0]?.resolve(false),
      unavailable: (harness) => harness.answers[0]?.resolve(null),
      failed: (harness) => harness.answers[0]?.reject(new Error('timed out')),
      'the tab moved to another host': (harness) => {
        harness.tab.url = `http://${randomHost()}/a`;
        harness.answers[0]?.resolve(true);
      },
      'tabs.get fails': (harness) => {
        harness.tab.closed = true;
        harness.answers[0]?.resolve(true);
      },
      'the tab was disposed': (harness) => {
        harness.guard.disposeTab(1);
        harness.answers[0]?.resolve(true);
      },
      'the preflight redirected': (harness) => {
        harness.guard.noteBlockedScreenRedirect(1);
        harness.answers[0]?.resolve(true);
      },
    };

    for (const [name, answer] of Object.entries(cases)) {
      const harness = createHarness('manual');
      restore(harness, url);
      assert.equal(harness.queries.length, 1, name);
      answer(harness);
      await flush();

      assert.deepEqual(harness.redirects, [], name);
      assert.deepEqual(harness.blocked, [], name);
      assert.deepEqual(harness.saved, [], name);
    }
  });

  void test('never cancels a navigation that started while the policy was asked', async () => {
    for (const stage of ['before its headers', 'with its response held']) {
      const harness = createHarness('manual');
      const shown = `http://${randomHost()}/`;
      const next = `http://${randomHost()}/`;
      restore(harness, shown);

      // The tab still reports the old URL until the new document commits.
      start(harness, next, 'r2');
      const preflight = harness.navigationState.begin(1, next);
      const held =
        stage === 'with its response held'
          ? harness.guard.handleHeadersReceived(headers(next, { requestId: 'r2' }))
          : null;
      harness.answers[0]?.resolve(true);
      await flush();

      assert.deepEqual(harness.redirects, [], stage);
      assert.deepEqual(harness.blocked, [], stage);
      assert.equal(harness.navigationState.isCurrent(preflight), true, stage);
      harness.answers[1]?.resolve(false);
      await held;
    }
  });

  void test('a repeated event for the load on screen is not a newer navigation', async () => {
    for (const scheme of ['', 'view-source:']) {
      const harness = createHarness('manual');
      const url = `${scheme}http://${randomHost()}/`;
      restore(harness, url);
      harness.guard.handleBeforeNavigate({ tabId: 1, frameId: 0, url });
      harness.answers[0]?.resolve(true);
      await flush();

      assert.equal(harness.redirects.length, 1);
    }
  });

  void test('blocks by host when the page rewrote its URL before the answer', async () => {
    const harness = createHarness('manual');
    const host = randomHost();
    const url = `https://${host}/start`;
    restore(harness, url);

    // history.replaceState or pushState: no navigation events.
    harness.tab.url = `https://${host}/other?step=2`;
    harness.answers[0]?.resolve(true);
    await flush();

    assert.deepEqual(harness.redirects, [shownRedirect(host)]);
    assert.deepEqual(harness.saved, [[1, host, url]]);
  });

  void test('blocks a page that rewrote its URL to one seen as a document', async () => {
    const harness = createHarness('manual');
    const host = randomHost();
    const file = `http://${host}/file.pdf`;
    await load(harness, file, 'r1', 'application/pdf');
    restore(harness, `http://${host}/viewer`);

    // history.replaceState: the tab still shows the viewer page.
    rewrite(harness, file);
    harness.answers[0]?.resolve(true);
    await flush();

    assert.deepEqual(harness.redirects, [shownRedirect(host)]);
    assert.equal(harness.guard.getDocumentKind(1, file), 'page');
  });

  void test('does not take the kind of an older load for the page on screen', async () => {
    const harness = createHarness('manual');
    const host = randomHost();
    const file = `http://${host}/robots.txt`;
    const page = `http://${host}/viewer`;
    await load(harness, file, 'r1', 'text/plain');
    restore(harness, page);
    harness.answers[0]?.resolve(false);
    await flush();

    // The tab reports another URL than the committed one, with no event for it.
    harness.tab.url = file;
    assert.equal(harness.guard.getDocumentKind(1, file), undefined);
    assert.equal(harness.guard.getDocumentKind(1, page), 'page');
  });

  void test('redirects once per navigation and again on the next one', async () => {
    const harness = createHarness('manual');
    const host = randomHost();
    const url = `http://${host}/`;
    restore(harness, url);
    harness.guard.handleCommitted({ tabId: 1, frameId: 0, url });
    for (const answer of harness.answers) {
      answer.resolve(true);
    }
    await flush();
    assert.equal(harness.redirects.length, 1);

    harness.guard.handleCommitted({
      tabId: 1,
      frameId: 0,
      url: `${EXTENSION_ORIGIN}blocked/blocked.html`,
    });
    restore(harness, url);
    harness.answers.at(-1)?.resolve(true);
    await flush();
    assert.equal(harness.redirects.length, 2);
  });

  void test('lets the student go back from the blocked screen to an allowed page', async () => {
    const harness = createHarness('manual');
    const allowed = `http://${randomHost()}/`;
    restore(harness, `http://${randomHost()}/`);
    harness.answers[0]?.resolve(true);
    await flush();
    harness.guard.handleCommitted({
      tabId: 1,
      frameId: 0,
      url: `${EXTENSION_ORIGIN}blocked/blocked.html`,
    });
    assert.equal(harness.guard.isRedirecting(1), false);

    restore(harness, allowed);
    harness.answers[1]?.resolve(false);
    await flush();

    assert.equal(harness.queries.length, 2);
    assert.equal(harness.redirects.length, 1);
  });

  void test('forgets a noted redirect that did not happen', () => {
    const harness = createHarness(false);
    harness.guard.handleBeforeNavigate({ tabId: 1, frameId: 0, url: 'http://a.example/' });
    const undo = harness.guard.noteBlockedScreenRedirect(1);
    assert.equal(harness.guard.isRedirecting(1), true);
    undo();
    assert.equal(harness.guard.isRedirecting(1), false);
  });

  void test('can be asked to block a shown page, once, retrying a failed redirect', async () => {
    const failing = { value: true };
    const redirects: unknown[] = [];
    const guard = createEmbeddedOnlyNavigationGuard({
      extensionOrigin: EXTENSION_ORIGIN,
      getNavigationPolicy: () => Promise.resolve(null),
      getCurrentTabUrl: () => Promise.resolve(undefined),
      addBlockedDomain: () => undefined,
      saveBlockedPageContext: () => undefined,
      redirectToBlockedScreen: (context) => {
        if (failing.value) {
          return Promise.reject(new Error('tab is busy'));
        }
        redirects.push(context);
        return Promise.resolve();
      },
      navigationState: createNavigationState(),
    });
    const host = randomHost();
    const page = {
      tabId: 1,
      url: `http://${host}/`,
      hostname: host,
      outcome: 'open-tab-blocked' as const,
      startedAt: 0,
    };

    await assert.rejects(guard.blockShownPage(page), /tab is busy/);
    failing.value = false;
    assert.equal(await guard.blockShownPage(page), true);
    assert.equal(await guard.blockShownPage(page), false);
    assert.deepEqual(redirects, [shownRedirect(host)]);
  });

  void test('does not grow with the number of navigations', async () => {
    const harness = createHarness(true);
    for (let index = 0; index < 200; index += 1) {
      const url = `http://${randomHost()}/${index.toString()}`;
      restore(harness, url);
      await flush();
    }

    assert.equal(harness.redirects.length, 200);
    assert.deepEqual(harness.guard.getDebugState(), { pendingQueries: 0, tabs: 1 });
    harness.guard.disposeTab(1);
    assert.deepEqual(harness.guard.getDebugState(), { pendingQueries: 0, tabs: 0 });
  });
});

/** A load answered with headers that reaches the screen. */
async function load(
  harness: Harness,
  url: string,
  requestId: string,
  contentType = 'text/html'
): Promise<void> {
  start(harness, url, requestId);
  await harness.guard.handleHeadersReceived(headers(url, { requestId, contentType }));
  harness.tab.url = url;
  harness.guard.handleCommitted({ tabId: 1, frameId: 0, url });
  harness.guard.handleRequestFinished({ requestId });
}

/** The commit of a "back" or "forward". */
function back(harness: Harness, url: string): void {
  harness.tab.url = url;
  harness.guard.handleCommitted({
    tabId: 1,
    frameId: 0,
    url,
    transitionQualifiers: ['forward_back'],
  });
}

/** history.pushState or replaceState: the document on screen stays. */
function rewrite(harness: Harness, url: string): void {
  harness.tab.url = url;
  harness.guard.handleHistoryStateUpdated({ tabId: 1, frameId: 0, url });
}

function readerUrl(url: string): string {
  return `about:reader?url=${encodeURIComponent(url)}`;
}

void describe('the kind of the document a tab shows', () => {
  void test('a page stays a page after taking the URL of a text file', async () => {
    const harness = createHarness(false);
    const host = randomHost();
    const file = `http://${host}/robots.txt`;
    const page = `http://${host}/page`;
    await load(harness, file, 'r1', 'text/plain');
    await load(harness, page, 'r2');

    rewrite(harness, file);
    assert.equal(harness.guard.getDocumentKind(1, file), 'page');

    // Away and back from the history cache: the commit carries the rewritten URL.
    await load(harness, `http://${randomHost()}/`, 'r3');
    const asked = harness.queries.length;
    restore(harness, file);
    await flush();

    assert.deepEqual(harness.queries.slice(asked), [[host]]);
    assert.equal(harness.guard.getDocumentKind(1, file), 'page');
  });

  void test('a new request for a URL forgets the kind it had', async () => {
    const harness = createHarness(true);
    const host = randomHost();
    const url = `http://${host}/entry`;
    await load(harness, url, 'r1', 'text/plain');

    // A service worker answers the next load: a request and no response headers.
    start(harness, url, 'r2');
    harness.tab.url = url;
    harness.guard.handleCommitted({ tabId: 1, frameId: 0, url });
    await flush();

    assert.deepEqual(harness.redirects, [shownRedirect(host)]);
    assert.equal(harness.guard.getDocumentKind(1, url), 'page');
  });

  void test('a document keeps its kind through history updates and restores', async () => {
    const harness = createHarness(true);
    const host = randomHost();
    for (const [requestId, path, contentType] of [
      ['r1', 'a.pdf', 'application/pdf'],
      ['r2', 'a.png', 'image/png'],
      ['r3', 'a.txt', 'text/plain'],
    ] as const) {
      const file = `http://${host}/${path}`;
      await load(harness, file, requestId, contentType);
      // The PDF viewer updates the history entry of the URL it shows.
      rewrite(harness, file);
      rewrite(harness, `${file}?page=2`);
      assert.equal(harness.guard.getDocumentKind(1, `${file}?page=2`), 'document', path);

      // Reload: the request forgets the kind and the headers set it again.
      await load(harness, file, `${requestId}-reload`, contentType);
      // Away and back from the history cache.
      restore(harness, 'about:blank');
      restore(harness, file);
      assert.equal(harness.guard.getDocumentKind(1, file), 'document', path);
    }
    await flush();

    assert.deepEqual(harness.queries, []);
    assert.deepEqual(harness.redirects, []);
  });

  void test('a file stays a document after a load of its URL is abandoned', async () => {
    const harness = createHarness(false);
    const host = randomHost();
    const file = `http://${host}/a.png`;
    await load(harness, file, 'r1', 'image/png');

    // Reload, stopped before the answer.
    start(harness, file, 'r2');
    harness.guard.handleRequestFinished({ requestId: 'r2' });
    await load(harness, `http://${randomHost()}/`, 'r3');
    const asked = harness.queries.length;
    restore(harness, file);
    await flush();

    assert.deepEqual(harness.queries.slice(asked), []);
    assert.equal(harness.guard.getDocumentKind(1, file), 'document');
  });

  void test('a file restored while a load of it is in flight stays a document', async () => {
    // Firefox reports the abandoned request before or after the restore commits.
    for (const failsFirst of [true, false]) {
      const harness = createHarness(false);
      const file = `http://${randomHost()}/a.txt`;
      await load(harness, file, 'r1', 'text/plain');
      await load(harness, `http://${randomHost()}/`, 'r2');
      const asked = harness.queries.length;

      start(harness, file, 'r3');
      const fail = (): void => {
        harness.guard.handleRequestFinished({ requestId: 'r3' });
      };
      harness.tab.url = file;
      harness.guard.handleBeforeNavigate({ tabId: 1, frameId: 0, url: file });
      if (failsFirst) {
        fail();
      }
      back(harness, file);
      if (!failsFirst) {
        fail();
      }
      await flush();

      assert.deepEqual(harness.queries.slice(asked), [], String(failsFirst));
      assert.equal(harness.guard.getDocumentKind(1, file), 'document', String(failsFirst));
    }
  });

  void test('a history load that has its own answer is what that answer says', async () => {
    const harness = createHarness(false);
    const url = `http://${randomHost()}/entry`;
    await load(harness, url, 'r1', 'text/plain');
    await load(harness, `http://${randomHost()}/`, 'r2');

    start(harness, url, 'r3');
    await harness.guard.handleHeadersReceived(headers(url, { requestId: 'r3' }));
    back(harness, url);

    assert.equal(harness.guard.getDocumentKind(1, url), 'page');
  });

  /** "Back" to a file, whose commit is still to come when another load starts. */
  async function leaveBackToFile(harness: Harness): Promise<string> {
    const file = `http://${randomHost()}/a.txt`;
    await load(harness, file, 'r1', 'text/plain');
    await load(harness, `http://${randomHost()}/b.txt`, 'r2', 'text/plain');
    harness.guard.handleBeforeNavigate({ tabId: 1, frameId: 0, url: file });
    return file;
  }

  void test('a late history commit of another URL leaves a loading file alone', async () => {
    const harness = createHarness(true);
    const restored = await leaveBackToFile(harness);
    const url = `http://${randomHost()}/c.png`;

    start(harness, url, 'r3');
    await harness.guard.handleHeadersReceived(
      headers(url, { requestId: 'r3', contentType: 'image/png' })
    );
    back(harness, restored);
    harness.tab.url = url;
    harness.guard.handleCommitted({ tabId: 1, frameId: 0, url });
    await flush();

    assert.deepEqual(harness.queries, []);
    assert.deepEqual(harness.redirects, []);
    assert.deepEqual(harness.blocked, []);
    assert.equal(harness.guard.getDocumentKind(1, url), 'document');
  });

  void test('a late history commit of another URL leaves a held page to be blocked', async () => {
    const harness = createHarness('manual');
    const restored = await leaveBackToFile(harness);
    const host = randomHost();
    const url = `http://${host}/`;

    start(harness, url, 'r3');
    const response = harness.guard.handleHeadersReceived(headers(url, { requestId: 'r3' }));
    back(harness, restored);
    assert.equal(harness.guard.isHoldingResponse(1), true);
    harness.answers[0]?.resolve(true);

    assert.deepEqual(await response, { redirectUrl: redirectUrlFor(host) });
    assert.deepEqual(harness.blocked, [[1, host, EMBEDDED_ONLY_NAVIGATION_ERROR, undefined]]);
    assert.deepEqual(harness.saved, [[1, host, url]]);
  });

  void test('the URL rewrites of another page do not push a file out of the memory', async () => {
    const harness = createHarness(false);
    const file = `http://${randomHost()}/a.png`;
    const app = `http://${randomHost()}/`;
    await load(harness, file, 'r1', 'image/png');
    await load(harness, app, 'r2');
    for (let index = 0; index < 50; index += 1) {
      rewrite(harness, `${app}map?c=${index.toString()}`);
    }
    const asked = harness.queries.length;

    restore(harness, file);
    await flush();

    assert.deepEqual(harness.queries.slice(asked), []);
    assert.equal(harness.guard.getDocumentKind(1, file), 'document');
  });

  void test('a download from the URL of a page does not make the page a document', async () => {
    const harness = createHarness(false);
    const host = randomHost();
    const page = `http://${host}/report`;
    await load(harness, page, 'r1');

    // The page posts to itself and gets a file: the response never commits.
    start(harness, page, 'r2');
    await harness.guard.handleHeadersReceived(
      headers(page, {
        requestId: 'r2',
        responseHeaders: [
          { name: 'Content-Type', value: 'text/csv' },
          { name: 'Content-Disposition', value: 'attachment; filename=a.csv' },
        ],
      })
    );
    harness.guard.handleRequestFinished({ requestId: 'r2' });
    await load(harness, `http://${randomHost()}/`, 'r3');
    const asked = harness.queries.length;
    restore(harness, page);
    await flush();

    assert.deepEqual(harness.queries.slice(asked), [[host]]);
    assert.equal(harness.guard.getDocumentKind(1, page), 'page');
  });

  void test('a file URL that commits as a page is no longer remembered as a document', async () => {
    const harness = createHarness(false);
    const host = randomHost();
    const url = `http://${host}/entry`;
    await load(harness, url, 'r1', 'text/plain');
    await load(harness, url, 'r2');
    await load(harness, `http://${randomHost()}/`, 'r3');
    const asked = harness.queries.length;

    restore(harness, url);
    await flush();

    assert.deepEqual(harness.queries.slice(asked), [[host]]);
  });

  void test('the last answer of a request says what its URL is', async () => {
    const harness = createHarness(false);
    const url = `http://${randomHost()}/private`;
    start(harness, url);
    // An authentication challenge in plain text, then the page, on one request.
    await harness.guard.handleHeadersReceived(
      headers(url, { statusCode: 401, contentType: 'text/plain' })
    );
    await harness.guard.handleHeadersReceived(headers(url));
    harness.guard.handleCommitted({ tabId: 1, frameId: 0, url });

    assert.equal(harness.guard.getDocumentKind(1, url), 'page');
  });

  void test('Reader View of a URL does not change what the URL is remembered as', async () => {
    const harness = createHarness(false);
    const file = `http://${randomHost()}/a.txt`;
    await load(harness, file, 'r1', 'text/plain');
    restore(harness, readerUrl(file));
    await flush();
    const asked = harness.queries.length;

    restore(harness, file);
    await flush();

    assert.deepEqual(harness.queries.slice(asked), []);
    assert.equal(harness.guard.getDocumentKind(1, file), 'document');
  });

  void test('ignores history updates of frames and of tabs it does not know', async () => {
    const harness = createHarness(true);
    const file = `http://${randomHost()}/a.pdf`;
    rewrite(harness, file);
    assert.deepEqual(harness.guard.getDebugState(), { pendingQueries: 0, tabs: 0 });

    await load(harness, file, 'r1', 'application/pdf');
    harness.guard.handleHistoryStateUpdated({ tabId: 1, frameId: 2, url: `${file}?frame` });
    assert.equal(harness.guard.getDocumentKind(1, file), 'document');
  });
});

void describe('embedded-only commit check in Reader View', () => {
  void test('replaces the article of an embedded-only host', async () => {
    for (const scheme of ['', 'view-source:']) {
      const harness = createHarness(true);
      const host = randomHost();
      const article = `https://${host}/lesson`;
      const url = `${scheme}${readerUrl(article)}`;
      harness.navigationState.begin(1, article);
      restore(harness, url);
      await flush();

      assert.deepEqual(harness.queries, [[host]], scheme);
      assert.deepEqual(harness.redirects, [shownRedirect(host)], scheme);
      assert.deepEqual(harness.saved, [[1, host, url]], scheme);
    }
  });

  void test('is asked about even after the same URL was seen as a document', async () => {
    const harness = createHarness(true);
    const host = randomHost();
    const article = `http://${host}/notes.txt`;
    await load(harness, article, 'r1', 'text/plain');
    assert.deepEqual(harness.queries, []);

    restore(harness, readerUrl(article));
    await flush();

    assert.deepEqual(harness.redirects, [shownRedirect(host)]);
  });

  void test('is asked about even when the last request for the article is still open', async () => {
    const harness = createHarness(false);
    const host = randomHost();
    const article = `http://${host}/lesson`;
    start(harness, article);
    await harness.guard.handleHeadersReceived(headers(article));
    assert.equal(harness.queries.length, 1);

    restore(harness, readerUrl(article));
    await flush();

    assert.equal(harness.queries.length, 2);
  });

  void test('leaves the article of an allowed host alone', async () => {
    const harness = createHarness(false);
    const host = randomHost();
    restore(harness, readerUrl(`http://${host}/lesson`));
    await flush();

    assert.deepEqual(harness.queries, [[host]]);
    assert.deepEqual(harness.redirects, []);
  });
});

void describe('failed policy queries', () => {
  void test('are reported to the listener; other answers are not', async () => {
    for (const [name, verdict, failures] of [
      ['not embedded-only', false, 0],
      ['not available', null, 0],
      ['embedded-only', true, 0],
      ['failed', 'fail', 1],
    ] as const) {
      for (const path of ['headers', 'commit']) {
        const harness = createHarness('manual');
        let reported = 0;
        harness.guard.onQueryFailure(() => {
          reported += 1;
        });
        const url = `http://${randomHost()}/`;
        let pending: Promise<unknown> = Promise.resolve();
        if (path === 'headers') {
          start(harness, url);
          pending = harness.guard.handleHeadersReceived(headers(url));
        } else {
          restore(harness, url);
        }
        if (verdict === 'fail') {
          harness.answers[0]?.reject(new Error('timed out'));
        } else {
          harness.answers[0]?.resolve(verdict);
        }
        await pending;
        await flush();

        assert.equal(reported, failures, `${name} at ${path}`);
      }
    }
  });
});

void describe('redirect state recovery and cold commits', () => {
  void test('onBeforeRequest for a new navigation before onBeforeNavigate clears stale redirecting state', async () => {
    const harness = createHarness('manual');
    const first = `http://${randomHost()}/first`;
    const secondHost = randomHost();
    const second = `http://${secondHost}/second`;
    harness.tab.url = first;

    harness.guard.handleBeforeRequest({ tabId: 1, requestId: 'r1', url: first });
    harness.guard.handleCommitted({ tabId: 1, frameId: 0, url: first });
    harness.answers[0]?.resolve(true);
    await flush();
    assert.equal(harness.guard.isRedirecting(1), true);

    // R2 starts via onBeforeRequest before onBeforeNavigate fires.
    harness.tab.url = second;
    harness.guard.handleBeforeRequest({ tabId: 1, requestId: 'r2', url: second });
    assert.equal(harness.guard.isRedirecting(1), false);
    harness.guard.handleBeforeNavigate({ tabId: 1, frameId: 0, url: second });
    harness.guard.handleCommitted({ tabId: 1, frameId: 0, url: second });
    assert.equal(harness.queries.length, 2);
    harness.answers[1]?.resolve(true);
    await flush();
    assert.equal(harness.redirects.length, 2);
    assert.equal((harness.redirects[1] as { hostname?: string }).hostname, secondHost);
  });

  void test('a rejected late redirect clears redirecting state and navigation.blocked', async () => {
    mock.timers.enable({ apis: ['setTimeout'] });
    try {
      const answers: Answer[] = [];
      const redirects: { replaceHistoryEntry?: boolean }[] = [];
      const clock = { now: 1000 };
      const navigationState = createNavigationState();
      const guard = createEmbeddedOnlyNavigationGuard({
        extensionOrigin: EXTENSION_ORIGIN,
        getNavigationPolicy: (hosts) =>
          new Promise((resolve, reject) => {
            answers.push({
              resolve: (embeddedOnly) => {
                resolve(
                  embeddedOnly === null
                    ? null
                    : new Map(hosts.map((host) => [host, { embeddedOnly }]))
                );
              },
              reject,
            });
          }),
        addBlockedDomain: () => undefined,
        saveBlockedPageContext: () => undefined,
        redirectToBlockedScreen: (context) => {
          redirects.push(context);
          return Promise.reject(new Error('tab busy'));
        },
        getCurrentTabUrl: () => Promise.resolve(url),
        navigationState,
        now: () => clock.now,
      });
      const host = randomHost();
      const url = `http://${host}/`;
      guard.handleBeforeNavigate({ tabId: 1, frameId: 0, url });
      guard.handleBeforeRequest({ tabId: 1, requestId: 'r1', url });
      const pending = guard.handleHeadersReceived(headers(url));
      await flush();
      mock.timers.tick(EMBEDDED_ONLY_HOLD_TIMEOUT_MS);
      clock.now += EMBEDDED_ONLY_HOLD_TIMEOUT_MS;
      await pending;
      guard.handleBeforeNavigate({ tabId: 1, frameId: 0, url });
      guard.handleCommitted({ tabId: 1, frameId: 0, url });

      answers[0]?.resolve(true);
      await flush();

      assert.equal(guard.isRedirecting(1), false);
      assert.equal(redirects[0]?.replaceHistoryEntry, true);
      const retried = await guard
        .blockShownPage({
          tabId: 1,
          url,
          hostname: host,
          outcome: 'open-tab-blocked',
          startedAt: clock.now,
        })
        .catch(() => 'rejected');
      assert.equal(retried, 'rejected');
      assert.equal(guard.isRedirecting(1), false);
    } finally {
      mock.timers.reset();
    }
  });

  void test('an abandoned redirect expires after REDIRECT_IN_FLIGHT_TTL_MS', async () => {
    const harness = createHarness(true);
    const host = randomHost();
    const url = `http://${host}/stay`;
    const blocked = await harness.guard.blockShownPage({
      tabId: 1,
      url,
      hostname: host,
      outcome: 'open-tab-blocked',
      startedAt: harness.clock.now,
    });
    assert.equal(blocked, true);
    assert.equal(harness.guard.isRedirecting(1), true);

    harness.clock.now += REDIRECT_IN_FLIGHT_TTL_MS;
    assert.equal(harness.guard.isRedirecting(1), false);
    const again = await harness.guard.blockShownPage({
      tabId: 1,
      url,
      hostname: host,
      outcome: 'open-tab-blocked',
      startedAt: harness.clock.now,
    });
    assert.equal(again, true);
    assert.equal(harness.redirects.length, 2);
  });

  void test('handleCommitted examines an unseen tabId without prior navigate/request events', async () => {
    const harness = createHarness(true);
    const host = randomHost();
    const url = `https://${host}/restored`;
    harness.tab.url = url;

    harness.guard.handleCommitted({ tabId: 42, frameId: 0, url });
    await flush();

    assert.deepEqual(harness.queries, [[host]]);
    assert.equal(harness.redirects.length, 1);
    const redirect = harness.redirects[0] as { tabId?: number; hostname?: string };
    assert.equal(redirect.tabId, 42);
    assert.equal(redirect.hostname, host);
  });
});
