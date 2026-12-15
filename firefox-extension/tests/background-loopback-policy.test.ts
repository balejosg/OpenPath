import assert from 'node:assert/strict';
import { readFileSync } from 'node:fs';
import { test } from 'node:test';

import {
  createBackgroundLoopbackPolicyController,
  evaluateLoopbackPolicy,
  isLoopbackHostname,
  LOOPBACK_NOT_ALLOWED_REASON,
} from '../src/lib/background-loopback-policy.js';
import type { VerifyResponse } from '../src/lib/native-messaging-client.js';

interface LoopbackFixtureCase {
  host: string;
  loopback: boolean;
}

function loadLoopbackFixture(): LoopbackFixtureCase[] {
  const fixtureUrl = new URL('../../tests/contracts/loopback-hosts.json', import.meta.url);
  return JSON.parse(readFileSync(fixtureUrl, 'utf8')) as LoopbackFixtureCase[];
}

void test('classifies every host in the shared loopback fixture', () => {
  for (const fixtureCase of loadLoopbackFixture()) {
    assert.equal(isLoopbackHostname(fixtureCase.host), fixtureCase.loopback, fixtureCase.host);
  }
});

void test('URL canonicalization feeds non-canonical IPv4 forms into the loopback class', () => {
  for (const raw of ['http://127.1/', 'http://0x7f.1/', 'http://2130706433/']) {
    const hostname = new URL(raw).hostname;
    assert.equal(hostname, '127.0.0.1');
    assert.equal(isLoopbackHostname(hostname), true);
  }
});

function makeVerifyResponse(
  decision: 'allowed' | 'blocked' | 'unknown',
  version = 'v1',
  reason?: string
): VerifyResponse {
  return {
    success: decision !== 'unknown',
    results: [
      {
        domain: 'localhost',
        inWhitelist: decision === 'allowed',
        policyActive: true,
        policyDecision: decision,
        policyReason: reason ?? (decision === 'blocked' ? 'loopback-not-allowed' : 'loopback'),
        policyVersion: version,
      },
    ],
  };
}

void test('loopback controller starts without a verdict and stores allowed and blocked verdicts', async () => {
  const checked: string[][] = [];
  let next = makeVerifyResponse('blocked', 'v1');
  const controller = createBackgroundLoopbackPolicyController({
    checkDomains: (domains) => {
      checked.push(domains);
      return Promise.resolve(next);
    },
  });

  assert.equal(controller.getVerdict(), null);
  assert.equal(await controller.refresh(true), true);
  assert.deepEqual(checked, [['localhost']]);
  assert.deepEqual(controller.getVerdict(), {
    decision: 'blocked',
    reason: 'loopback-not-allowed',
    version: 'v1',
  });

  next = makeVerifyResponse('allowed', 'v2');
  assert.equal(await controller.refresh(true), true);
  assert.deepEqual(controller.getVerdict(), {
    decision: 'allowed',
    reason: 'loopback',
    version: 'v2',
  });
  assert.equal(checked.length, 2);
});

void test('loopback controller preserves the last known verdict on native errors', async () => {
  let fail = false;
  const controller = createBackgroundLoopbackPolicyController({
    checkDomains: () => {
      if (fail) {
        return Promise.reject(new Error('native exploded'));
      }
      return Promise.resolve(makeVerifyResponse('blocked', 'v1'));
    },
  });

  assert.equal(await controller.refresh(true), true);
  const previous = controller.getVerdict();
  fail = true;
  assert.equal(await controller.refresh(true), false);
  assert.deepEqual(controller.getVerdict(), previous);

  const neverSucceeded = createBackgroundLoopbackPolicyController({
    checkDomains: () => Promise.reject(new Error('native missing')),
  });
  assert.equal(await neverSucceeded.refresh(true), false);
  assert.equal(neverSucceeded.getVerdict(), null);

  const unknownPolicy = createBackgroundLoopbackPolicyController({
    checkDomains: () =>
      Promise.resolve({
        success: true,
        results: [
          {
            domain: 'localhost',
            inWhitelist: false,
            policyActive: true,
            policyDecision: 'unknown',
            policyReason: 'policy-unavailable',
            policyVersion: 'v1',
          },
        ],
      }),
  });
  assert.equal(await unknownPolicy.refresh(true), true);
  assert.equal(unknownPolicy.getVerdict(), null);

  const failedPolicy = createBackgroundLoopbackPolicyController({
    checkDomains: () => Promise.resolve(makeVerifyResponse('unknown')),
  });
  assert.equal(await failedPolicy.refresh(true), false);
  assert.equal(failedPolicy.getVerdict(), null);
});

void test('loopback controller skips check on fallback refresh when policy version is current', async () => {
  let checkCount = 0;
  let policyVersion = 'v1';
  const controller = createBackgroundLoopbackPolicyController({
    checkDomains: () => {
      checkCount++;
      return Promise.resolve(
        makeVerifyResponse(checkCount === 1 ? 'blocked' : 'allowed', policyVersion)
      );
    },
    getPolicyVersion: () => Promise.resolve({ success: true, version: policyVersion }),
  });

  assert.equal(await controller.refresh(true), true);
  assert.equal(checkCount, 1);

  assert.equal(await controller.refresh(false), true);
  assert.equal(checkCount, 1);

  policyVersion = 'v2';
  assert.equal(await controller.refresh(false), true);
  assert.equal(checkCount, 2);
  assert.equal(controller.getVerdict()?.decision, 'allowed');
  assert.equal(controller.getVerdict()?.version, 'v2');
});

void test('loopback controller refreshes every 60 seconds and replaces an existing timer', () => {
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
    const controller = createBackgroundLoopbackPolicyController({
      checkDomains: () => Promise.resolve(makeVerifyResponse('blocked', 'v1')),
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

const BLOCKED_VERDICT = {
  decision: 'blocked' as const,
  reason: 'loopback-not-allowed',
  version: 'v1',
};

void test('evaluateLoopbackPolicy redirects main frames and cancels loopback subresources', () => {
  const options = { extensionOrigin: 'moz-extension://unit-test/', verdict: BLOCKED_VERDICT };

  const main = evaluateLoopbackPolicy(
    {
      type: 'main_frame',
      url: 'http://127.0.0.1:8080/game',
      originUrl: 'https://origin.example',
      documentUrl: 'https://origin.example/page',
    },
    options
  );
  assert.ok(main?.redirectUrl);
  const redirect = new URL(main.redirectUrl);
  assert.equal(redirect.pathname, '/blocked/blocked.html');
  assert.equal(redirect.searchParams.get('domain'), '127.0.0.1');
  assert.equal(redirect.searchParams.get('error'), `${LOOPBACK_NOT_ALLOWED_REASON}:127.0.0.1`);
  assert.equal(redirect.searchParams.get('origin'), 'origin.example');

  for (const type of ['sub_frame', 'xmlhttprequest', 'websocket', 'image', 'script']) {
    for (const url of [
      'http://localhost:8080/game',
      'http://127.0.0.1:8080/game',
      'ws://localhost:8081/socket',
      'wss://127.0.0.1:8082/socket',
      'http://[::1]:8080/game',
      'http://app.localhost:8080/game',
    ]) {
      const hostname = new URL(url).hostname.toLowerCase();
      assert.deepEqual(
        evaluateLoopbackPolicy({ type, url }, options),
        { cancel: true, reason: `${LOOPBACK_NOT_ALLOWED_REASON}:${hostname}` },
        `${type} ${url}`
      );
    }
  }
});

void test('evaluateLoopbackPolicy applies to file documents without leaking their path', () => {
  const outcome = evaluateLoopbackPolicy(
    {
      type: 'main_frame',
      url: 'http://localhost:8080/game',
      documentUrl: 'file:///C:/Users/alumno/juego.html',
    },
    { extensionOrigin: 'moz-extension://unit-test/', verdict: BLOCKED_VERDICT }
  );
  assert.ok(outcome?.redirectUrl);
  const redirect = new URL(outcome.redirectUrl);
  assert.equal(redirect.searchParams.get('origin'), null);
  assert.equal(redirect.searchParams.get('error'), `${LOOPBACK_NOT_ALLOWED_REASON}:localhost`);
  assert.equal(outcome.redirectUrl.includes('juego.html'), false);
  assert.equal(outcome.redirectUrl.includes('Users'), false);
});

void test('evaluateLoopbackPolicy skips extension documents and non-blocked verdicts', () => {
  const blockedOptions = {
    extensionOrigin: 'moz-extension://unit-test/',
    verdict: BLOCKED_VERDICT,
  };
  assert.equal(
    evaluateLoopbackPolicy(
      {
        type: 'xmlhttprequest',
        url: 'http://localhost:8080/api',
        originUrl: 'moz-extension://abc/blocked/blocked.html',
      },
      blockedOptions
    ),
    null
  );
  assert.equal(
    evaluateLoopbackPolicy(
      {
        type: 'xmlhttprequest',
        url: 'http://localhost:8080/api',
        documentUrl: 'moz-extension://abc/blocked/blocked.html',
      },
      blockedOptions
    ),
    null
  );
  assert.equal(
    evaluateLoopbackPolicy(
      { type: 'main_frame', url: 'http://localhost:8080/' },
      {
        extensionOrigin: 'moz-extension://unit-test/',
        verdict: { decision: 'allowed', reason: 'loopback', version: 'v1' },
      }
    ),
    null
  );
  assert.equal(
    evaluateLoopbackPolicy(
      { type: 'main_frame', url: 'http://localhost:8080/' },
      { extensionOrigin: 'moz-extension://unit-test/', verdict: null }
    ),
    null
  );
  assert.equal(
    evaluateLoopbackPolicy({ type: 'main_frame', url: 'https://example.com/' }, blockedOptions),
    null
  );
});
