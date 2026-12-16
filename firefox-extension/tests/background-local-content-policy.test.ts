import assert from 'node:assert/strict';
import { readFileSync } from 'node:fs';
import { test } from 'node:test';

import {
  classifyLocalDocument,
  createBackgroundLocalContentPolicyController,
  getLocalContentDisplayName,
  LOCAL_CONTENT_NOT_ALLOWED_REASON,
  type LocalContentPolicyResponse,
} from '../src/lib/background-local-content-policy.js';

interface LocalContentFixtureCase {
  url: string;
  class: 'none' | 'safe' | 'governed';
}

function loadFixture(): LocalContentFixtureCase[] {
  const fixtureUrl = new URL('../../tests/contracts/local-content-urls.json', import.meta.url);
  return JSON.parse(readFileSync(fixtureUrl, 'utf8')) as LocalContentFixtureCase[];
}

function allowed(version = 'v1'): LocalContentPolicyResponse {
  return {
    success: true,
    action: 'get-local-content-policy',
    policy_decision: 'allowed',
    policy_reason: 'local-content',
    policy_version: version,
  };
}

function blocked(version = 'v1'): LocalContentPolicyResponse {
  return {
    success: true,
    action: 'get-local-content-policy',
    policy_decision: 'blocked',
    policy_reason: 'local-content-not-allowed',
    policy_version: version,
  };
}

void test('classifies every URL in the local content fixture', () => {
  for (const fixtureCase of loadFixture()) {
    assert.equal(classifyLocalDocument(fixtureCase.url), fixtureCase.class, fixtureCase.url);
  }
  assert.equal(classifyLocalDocument('not a url'), 'none');
  assert.equal(LOCAL_CONTENT_NOT_ALLOWED_REASON, 'LOCAL_CONTENT_NOT_ALLOWED');
});

void test('derives a safe display name without paths or UNC servers', () => {
  assert.equal(getLocalContentDisplayName('file:///C:/Users/alumno/juego.html'), 'juego.html');
  assert.equal(getLocalContentDisplayName('file://servidor/recurso/juego.html'), 'juego.html');
  assert.equal(getLocalContentDisplayName('jar:file:///C:/x.zip!/index.html'), 'index.html');
  assert.equal(getLocalContentDisplayName('data:text/html,<h1>x</h1>'), 'data:');
  assert.equal(getLocalContentDisplayName('blob:https://example.org/1'), 'blob:');
  assert.equal(getLocalContentDisplayName('about:blank'), 'about:blank');
  assert.equal(getLocalContentDisplayName('not a url'), 'local-content');
  const all = [
    getLocalContentDisplayName('file:///C:/Users/alumno/juego.html'),
    getLocalContentDisplayName('file://servidor/recurso/juego.html'),
  ].join(' ');
  assert.equal(all.includes('C:/Users'), false);
  assert.equal(all.includes('servidor'), false);
});

void test('local content controller stores allowed and blocked verdicts', async () => {
  const messages: unknown[] = [];
  let next = blocked('v1');
  const controller = createBackgroundLocalContentPolicyController({
    getLocalContentPolicy: () => {
      messages.push({ action: 'get-local-content-policy' });
      return Promise.resolve(next);
    },
  });

  assert.equal(controller.getVerdict(), null);
  assert.equal(await controller.refresh(true), true);
  assert.deepEqual(controller.getVerdict(), {
    decision: 'blocked',
    reason: 'local-content-not-allowed',
    version: 'v1',
  });
  next = allowed('v2');
  assert.equal(await controller.refresh(true), true);
  assert.deepEqual(controller.getVerdict(), {
    decision: 'allowed',
    reason: 'local-content',
    version: 'v2',
  });
  assert.deepEqual(messages, [
    { action: 'get-local-content-policy' },
    { action: 'get-local-content-policy' },
  ]);
});

void test('local content controller skips checks for the current version and preserves errors', async () => {
  let checks = 0;
  let version = 'v1';
  let fail = false;
  const controller = createBackgroundLocalContentPolicyController({
    getLocalContentPolicy: () => {
      checks++;
      if (fail) {
        return Promise.reject(new Error('native exploded'));
      }
      return Promise.resolve(blocked(version));
    },
    getPolicyVersion: () => Promise.resolve({ success: true, version }),
  });

  assert.equal(await controller.refresh(true), true);
  assert.equal(await controller.refresh(false), true);
  assert.equal(checks, 1);
  version = 'v2';
  assert.equal(await controller.refresh(false), true);
  assert.equal(checks, 2);
  assert.equal(controller.getVerdict()?.version, 'v2');

  const previous = controller.getVerdict();
  fail = true;
  assert.equal(await controller.refresh(true), false);
  assert.deepEqual(controller.getVerdict(), previous);

  const unknownAction = createBackgroundLocalContentPolicyController({
    getLocalContentPolicy: () =>
      Promise.resolve({ success: false, error: 'Unknown action: get-local-content-policy' }),
  });
  assert.equal(await unknownAction.refresh(true), false);
  assert.equal(unknownAction.getVerdict(), null);
});

void test('local content controller waits for a cold-start verdict up to the timeout', async () => {
  let resolvePolicy!: (value: ReturnType<typeof blocked>) => void;
  const pending = new Promise<ReturnType<typeof blocked>>((resolve) => {
    resolvePolicy = resolve;
  });
  const controller = createBackgroundLocalContentPolicyController({
    getLocalContentPolicy: () => pending,
  });

  const waiting = controller.waitForVerdict(100);
  resolvePolicy(blocked('cold'));
  assert.deepEqual(await waiting, {
    decision: 'blocked',
    reason: 'local-content-not-allowed',
    version: 'cold',
  });

  const never = createBackgroundLocalContentPolicyController({
    getLocalContentPolicy: () =>
      Promise.resolve({ success: false, error: 'Unknown action: get-local-content-policy' }),
  });
  const timedOut = await never.waitForVerdict(20);
  assert.equal(timedOut, null);

  const cached = createBackgroundLocalContentPolicyController({
    getLocalContentPolicy: () => Promise.resolve(allowed('cached')),
  });
  assert.equal(await cached.refresh(true), true);
  const before = await cached.waitForVerdict(1);
  assert.equal(before?.decision, 'allowed');
});

void test('local content controller refreshes every 60 seconds and replaces timers', () => {
  const originalSetInterval = globalThis.setInterval;
  const originalClearInterval = globalThis.clearInterval;
  const intervals: { handler: TimerHandler; ms: number }[] = [];
  const cleared: unknown[] = [];

  globalThis.setInterval = ((handler: TimerHandler, ms?: number) => {
    intervals.push({ handler, ms: ms ?? 0 });
    return intervals.length as never;
  }) as unknown as typeof setInterval;
  globalThis.clearInterval = ((timer: unknown) => {
    cleared.push(timer);
  }) as unknown as typeof clearInterval;

  try {
    const controller = createBackgroundLocalContentPolicyController({
      getLocalContentPolicy: () => Promise.resolve(blocked('v1')),
    });
    controller.startRefreshLoop();
    controller.startRefreshLoop();
    assert.equal(intervals.length, 2);
    assert.equal(intervals[0]?.ms, 60000);
    assert.deepEqual(cleared, [1]);
  } finally {
    globalThis.setInterval = originalSetInterval;
    globalThis.clearInterval = originalClearInterval;
  }
});
