import assert from 'node:assert/strict';
import { readFile } from 'node:fs/promises';
import { beforeEach, describe, mock, test } from 'node:test';

import {
  createEmbeddedOnlyNavigationGuard,
  EMBEDDED_ONLY_HOLD_TIMEOUT_MS,
} from '../src/lib/embedded-only-navigation-guard.js';
import type { ExtensionDiagnosticEvent } from '../src/lib/extension-diagnostics.js';

import {
  configureExtensionDiagnostics,
  drainExtensionDiagnostics,
  getExtensionDiagnosticsSnapshot,
  onExtensionDiagnostic,
  pendingExtensionDiagnostics,
  prependExtensionDiagnostics,
  recordExtensionDiagnostic,
  resetExtensionDiagnosticsForTests,
} from '../src/lib/extension-diagnostics.js';

await describe('extension diagnostics buffer (Phase 2E E1)', async () => {
  beforeEach(() => {
    resetExtensionDiagnosticsForTests();
  });

  await test('records sanitized events and drains them in FIFO order', () => {
    recordExtensionDiagnostic({
      kind: 'hold',
      tabId: 4,
      frameId: 0,
      type: 'stylesheet',
      anchorHost: 'www.reddit.com',
      dependencyHost: 'www.redditstatic.com',
      transport: 'ready',
    });
    recordExtensionDiagnostic({ kind: 'hold-outcome', outcome: 'ready', ms: 1234 });

    const drained = drainExtensionDiagnostics(10);
    assert.equal(drained.length, 2);
    const [first, second] = drained;
    assert.ok(first && second);
    assert.equal(first.kind, 'hold');
    assert.equal(first.dependencyHost, 'www.redditstatic.com');
    assert.equal(second.outcome, 'ready');
    assert.equal(second.ms, 1234);
    assert.equal(getExtensionDiagnosticsSnapshot().pending, 0);
  });

  await test('never records URL-shaped values (hosts and reasons only)', () => {
    recordExtensionDiagnostic({
      kind: 'hold',
      anchorHost: 'https://www.reddit.com/r/secret?token=abc',
      dependencyHost: 'cdn.example',
      reason: 'https://tracker.example/pixel?id=1',
    });
    const [event] = drainExtensionDiagnostics(10);
    assert.ok(event);
    assert.equal(event.anchorHost, undefined);
    assert.equal(event.reason, undefined);
    assert.equal(event.dependencyHost, 'cdn.example');
  });

  await test('is bounded by maxEvents and counts drops', () => {
    configureExtensionDiagnostics({ maxEvents: 3 });
    for (let index = 0; index < 5; index += 1) {
      recordExtensionDiagnostic({ kind: 'transport', from: 'idle', to: 'ready', ms: index });
    }
    const snapshot = getExtensionDiagnosticsSnapshot();
    assert.equal(snapshot.pending, 3);
    assert.equal(snapshot.dropped, 2);
    const drained = drainExtensionDiagnostics(10);
    assert.equal(drained.length, 3);
    assert.equal(drained[0]?.ms, 2);
  });

  await test('requeues failed batches at the front and reports the pending count', () => {
    recordExtensionDiagnostic({ kind: 'hold', ts: 1 });
    const drained = drainExtensionDiagnostics(10);
    assert.equal(drained.length, 1);
    assert.equal(pendingExtensionDiagnostics(), 0);

    prependExtensionDiagnostics(drained);
    assert.equal(pendingExtensionDiagnostics(), 1);
    recordExtensionDiagnostic({ kind: 'transport', ts: 2 });
    const drainedAgain = drainExtensionDiagnostics(10);
    assert.equal(drainedAgain[0]?.ts, 1, 'the requeued event keeps its position at the front');
    assert.equal(drainedAgain[1]?.ts, 2);

    // Capacity stays bounded: the oldest requeued events are dropped.
    configureExtensionDiagnostics({ maxEvents: 2 });
    prependExtensionDiagnostics([
      { ts: 10, kind: 'hold' },
      { ts: 11, kind: 'hold' },
      { ts: 12, kind: 'hold' },
    ] as ExtensionDiagnosticEvent[]);
    assert.equal(pendingExtensionDiagnostics(), 2);
  });

  await test('stops recording when disabled and notifies subscribers', () => {
    let notifications = 0;
    onExtensionDiagnostic(() => {
      notifications += 1;
    });
    recordExtensionDiagnostic({ kind: 'background-start' });
    configureExtensionDiagnostics({ enabled: false });
    recordExtensionDiagnostic({ kind: 'background-start' });
    assert.equal(notifications, 1);
    assert.equal(drainExtensionDiagnostics(10).length, 1);
  });

  await test('navigation-guard events use only fields both native hosts accept, no URLs', async () => {
    const source = await readFile(
      new URL('../../rust/crates/openpath-core/src/diagnostics.rs', import.meta.url),
      'utf8'
    );
    const list = /EXTENSION_DIAGNOSTIC_ALLOWED_FIELDS[^=]*=\s*&\[([^\]]*)\]/.exec(source)?.[1];
    const allowed = new Set([...(list ?? '').matchAll(/"(\w+)"/g)].map((match) => match[1]));
    assert.ok(allowed.has('host') && allowed.has('outcome'));

    let answer: Promise<boolean> = Promise.resolve(true);
    const guard = createEmbeddedOnlyNavigationGuard({
      extensionOrigin: 'moz-extension://unit-test/',
      getNavigationPolicy: async (hosts) => {
        const embeddedOnly = await answer;
        return new Map(hosts.map((host) => [host, { embeddedOnly }]));
      },
      addBlockedDomain: () => undefined,
      saveBlockedPageContext: () => undefined,
      redirectToBlockedScreen: () => Promise.resolve(),
      getCurrentTabUrl: () => Promise.resolve(null),
      navigationState: { dispose: () => undefined },
      recordDiagnostic: recordExtensionDiagnostic,
    });
    const load = (tabId: number): Promise<unknown> =>
      guard.handleHeadersReceived({
        tabId,
        requestId: `request-${tabId.toString()}`,
        url: `https://dep-${tabId.toString()}f2.example/secret?token=abc`,
        statusCode: 200,
        responseHeaders: [{ name: 'content-type', value: 'text/html' }],
      });

    await load(1);
    for (const [tabId, outcome] of [
      [2, 'open-tab-blocked'],
      [3, 'commit-blocked'],
    ] as const) {
      await guard.blockShownPage({
        tabId,
        url: `https://dep-${tabId.toString()}f2.example/secret`,
        hostname: `dep-${tabId.toString()}f2.example`,
        outcome,
        startedAt: Date.now(),
      });
    }
    mock.timers.enable({ apis: ['setTimeout'] });
    try {
      let release: (embeddedOnly: boolean) => void = () => undefined;
      answer = new Promise((resolve) => {
        release = resolve;
      });
      const held = load(4);
      mock.timers.tick(EMBEDDED_ONLY_HOLD_TIMEOUT_MS);
      await held;
      release(true);
      await new Promise((resolve) => setImmediate(resolve));
    } finally {
      mock.timers.reset();
    }

    const events = drainExtensionDiagnostics(20);
    assert.deepEqual(
      events.map((event) => event.outcome),
      ['blocked', 'open-tab-blocked', 'commit-blocked', 'hold-timeout', 'late-blocked']
    );
    for (const event of events) {
      assert.ok(event.host?.endsWith('.example'));
      assert.equal(typeof event.ms, 'number');
      for (const [field, value] of Object.entries(event)) {
        assert.ok(allowed.has(field), field);
        assert.ok(!String(value).includes('://'), field);
      }
    }
  });
});
