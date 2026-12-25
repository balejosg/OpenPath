import assert from 'node:assert/strict';
import { readFileSync } from 'node:fs';
import { test } from 'node:test';

import {
  createBackgroundLoopbackPolicyController,
  createBackgroundSelfHostsController,
  createSelfHostSnapshot,
  evaluateLocalNetworkSubresourcePolicy,
  evaluateLoopbackPolicy,
  isLocalNetworkTargetHostname,
  isLoopbackHostname,
  isLoopbackOrSelfHostname,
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

void test('classifies local network targets (non-public non-loopback IPs and local names)', () => {
  const localTargets = [
    '10.0.0.1',
    '10.255.255.255',
    '172.16.0.1',
    '172.31.255.255',
    '192.168.1.1',
    '192.168.255.255',
    '100.64.0.1',
    '100.127.255.255',
    '169.254.1.1',
    '[fc00::1]',
    '[fd00::1]',
    '[fe80::1]',
    '[::ffff:192.168.1.1]',
    '[::ffff:10.1.2.3]',
    'pc27',
    'nas.local',
    'impresora.aula.local',
  ];
  for (const host of localTargets) {
    assert.equal(isLocalNetworkTargetHostname(host), true, host);
  }

  const notLocalTargets = [
    '8.8.8.8',
    '172.32.0.1',
    '100.128.0.1',
    '169.253.0.1',
    '192.169.1.1',
    '[2001:db8::1]',
    '[::1]',
    '[::]',
    '[::ffff:127.0.0.1]',
    'localhost',
    'app.localhost',
    'example.com',
    'localhost.example.com',
    '',
  ];
  for (const host of notLocalTargets) {
    assert.equal(isLocalNetworkTargetHostname(host), false, host);
  }
});

void test('local-network subresource policy cancels private and local targets from local documents', () => {
  const options = { extensionOrigin: 'moz-extension://unit-test/', verdict: BLOCKED_VERDICT };
  const localDocuments = [
    { documentUrl: 'file:///C:/Users/alumno/juego.html' },
    { documentUrl: 'file://servidor/recurso/juego.html' },
    { documentUrl: 'jar:file:///C:/x.zip!/index.html' },
    { documentUrl: 'data:text/html,<h1>x</h1>' },
    { documentUrl: 'blob:https://example.org/1234' },
    { documentUrl: 'about:blank' },
    {
      frameAncestors: [{ url: 'about:srcdoc' }, { url: 'file:///C:/Users/alumno/envoltorio.html' }],
    },
  ];
  const targets = [
    'http://10.1.2.3:8080/a',
    'http://172.16.1.2:8080/a',
    'http://192.168.1.10:8080/a',
    'http://100.64.1.2:8080/a',
    'http://169.254.1.2:8080/a',
    'http://[fe80::1]:8080/a',
    'http://[fd00::1]:8080/a',
    'http://[::ffff:192.168.1.1]:8080/a',
    'ws://192.168.1.10:8081/socket',
    'http://pc27:8080/a',
    'http://nas.local:8080/a',
  ];
  for (const document of localDocuments) {
    for (const type of ['sub_frame', 'xmlhttprequest', 'websocket', 'image']) {
      for (const url of targets) {
        const hostname = new URL(url).hostname.toLowerCase();
        assert.deepEqual(
          evaluateLocalNetworkSubresourcePolicy({ ...document, type, url }, options),
          { cancel: true, reason: `${LOOPBACK_NOT_ALLOWED_REASON}:${hostname}` },
          `${type} ${url} ${JSON.stringify(document)}`
        );
      }
    }
  }
});

void test('local-network subresource policy respects verdicts, top-level document and main frames', () => {
  const blockedOptions = {
    extensionOrigin: 'moz-extension://unit-test/',
    verdict: BLOCKED_VERDICT,
  };
  const request = {
    type: 'xmlhttprequest',
    url: 'http://192.168.1.10:8080/api',
    documentUrl: 'file:///C:/Users/alumno/juego.html',
  };

  assert.equal(
    evaluateLocalNetworkSubresourcePolicy(request, {
      ...blockedOptions,
      verdict: { decision: 'allowed', reason: 'loopback', version: 'v1' },
    }),
    null
  );
  assert.equal(
    evaluateLocalNetworkSubresourcePolicy(request, { ...blockedOptions, verdict: null }),
    null
  );

  for (const documentUrl of ['https://school.example/app', 'http://portal.example/login']) {
    assert.equal(
      evaluateLocalNetworkSubresourcePolicy({ ...request, documentUrl }, blockedOptions),
      null,
      documentUrl
    );
    assert.equal(
      evaluateLocalNetworkSubresourcePolicy(
        {
          ...request,
          frameAncestors: [{ url: 'file:///C:/outer.html' }, { url: documentUrl }],
        },
        blockedOptions
      ),
      null,
      `frameAncestors ${documentUrl}`
    );
  }

  assert.equal(
    evaluateLocalNetworkSubresourcePolicy({ ...request, type: 'main_frame' }, blockedOptions),
    null
  );
  assert.equal(
    evaluateLocalNetworkSubresourcePolicy(
      { ...request, originUrl: 'moz-extension://abc/blocked/blocked.html' },
      blockedOptions
    ),
    null
  );
  assert.equal(
    evaluateLocalNetworkSubresourcePolicy(
      { ...request, documentUrl: 'moz-extension://abc/blocked/blocked.html' },
      blockedOptions
    ),
    null
  );
  assert.equal(
    evaluateLocalNetworkSubresourcePolicy(
      { ...request, url: 'http://8.8.8.8/api' },
      blockedOptions
    ),
    null
  );
});

void test('evaluateLoopbackPolicy blocks own LAN IPs and hostnames while keeping other LAN hosts reachable', () => {
  const selfHosts = createSelfHostSnapshot({
    ips: ['172.23.1.50', '192.168.56.1', '2001:db8::1', 'fe80::1'],
    hostnames: ['aula-pc09', 'aula-pc09.lan', 'aula-pc09.local'],
  });
  const blockedOptions = {
    extensionOrigin: 'moz-extension://ext-id/',
    verdict: { decision: 'blocked' as const, reason: 'loopback-not-allowed', version: 'v1' },
    selfHosts,
  };

  for (const url of [
    'http://172.23.1.50:8080/proxy',
    'http://192.168.56.1:8080/',
    'http://[::ffff:172.23.1.50]:8080/',
    'http://[2001:0db8:0000:0000:0000:0000:0000:0001]:8080/',
    'http://[fe80::1]:8080/',
    'http://aula-pc09:8080/',
    'http://AULA-PC09.:8080/',
    'http://aula-pc09.local:8080/',
    'http://aula-pc09.lan:8080/',
  ]) {
    const mainFrame = evaluateLoopbackPolicy({ type: 'main_frame', url }, blockedOptions);
    assert.ok(mainFrame?.redirectUrl, `expected main_frame redirect for ${url}`);
    assert.ok(mainFrame.reason.startsWith(`${LOOPBACK_NOT_ALLOWED_REASON}:`));

    const sub = evaluateLoopbackPolicy({ type: 'xmlhttprequest', url }, blockedOptions);
    assert.equal(sub?.cancel, true, `expected subresource cancel for ${url}`);
  }

  // Other LAN hosts (gateways, captive portals, intranets) stay reachable.
  for (const url of [
    'http://172.23.0.1/',
    'http://192.168.1.1/login',
    'http://moodle.local/',
    'http://aula-pc10:8080/',
  ]) {
    assert.equal(evaluateLoopbackPolicy({ type: 'main_frame', url }, blockedOptions), null, url);
  }

  // Teacher allowing localhost also allows own IP and hostname.
  const allowedOptions = {
    ...blockedOptions,
    verdict: { decision: 'allowed' as const, reason: 'loopback', version: 'v2' },
  };
  assert.equal(
    evaluateLoopbackPolicy({ type: 'main_frame', url: 'http://172.23.1.50:8080/' }, allowedOptions),
    null
  );
  assert.equal(
    evaluateLoopbackPolicy({ type: 'main_frame', url: 'http://aula-pc09:8080/' }, allowedOptions),
    null
  );

  // Without selfHosts snapshot, classic loopback remains blocked.
  assert.equal(isLoopbackOrSelfHostname('172.23.1.50', null), false);
  assert.equal(isLoopbackOrSelfHostname('127.0.0.1', null), true);
  assert.ok(
    evaluateLoopbackPolicy(
      { type: 'main_frame', url: 'http://127.0.0.1:8080/' },
      { ...blockedOptions, selfHosts: null }
    )?.redirectUrl
  );
});

void test('selfHostsController preserves last valid snapshot across null and errors', async () => {
  let mode: 'ok' | 'null' | 'throw' = 'ok';
  const controller = createBackgroundSelfHostsController({
    getLocalHosts: () => {
      if (mode === 'null') return Promise.resolve(null);
      if (mode === 'throw') return Promise.reject(new Error('port closed'));
      return Promise.resolve({ ips: ['172.23.1.50'], hostnames: ['aula-pc09', 'aula-pc09.local'] });
    },
  });

  assert.equal(controller.getSelfHosts(), null);
  assert.equal(await controller.refresh(), true);
  assert.equal(isLoopbackOrSelfHostname('172.23.1.50', controller.getSelfHosts()), true);

  mode = 'null';
  assert.equal(await controller.refresh(), false);
  assert.equal(isLoopbackOrSelfHostname('172.23.1.50', controller.getSelfHosts()), true);

  mode = 'throw';
  assert.equal(await controller.refresh(), false);
  assert.equal(isLoopbackOrSelfHostname('aula-pc09', controller.getSelfHosts()), true);
});

void test('selfHostsController notifies onSelfHostsChanged only when snapshot changes after initial load', async () => {
  let payload: { ips: string[]; hostnames: string[] } = {
    ips: ['192.168.1.35'],
    hostnames: ['op-w11-pro', 'op-w11-pro.local'],
  };
  let changes = 0;
  const controller = createBackgroundSelfHostsController({
    getLocalHosts: () => Promise.resolve(payload),
    onSelfHostsChanged: () => {
      changes += 1;
    },
  });

  // Initial load establishes baseline without firing change notification.
  assert.equal(await controller.refresh(), true);
  assert.equal(changes, 0);

  // Identical set (even reordered) does not fire.
  payload = {
    ips: ['192.168.1.35'],
    hostnames: ['op-w11-pro.local', 'op-w11-pro'],
  };
  assert.equal(await controller.refresh(), true);
  assert.equal(changes, 0);

  // Added IP fires once.
  payload = {
    ips: ['192.168.1.35', '192.168.56.20'],
    hostnames: ['op-w11-pro', 'op-w11-pro.local'],
  };
  assert.equal(await controller.refresh(), true);
  assert.equal(changes, 1);

  // Removed IP fires once.
  payload = {
    ips: ['192.168.1.35'],
    hostnames: ['op-w11-pro', 'op-w11-pro.local'],
  };
  assert.equal(await controller.refresh(), true);
  assert.equal(changes, 2);
});
