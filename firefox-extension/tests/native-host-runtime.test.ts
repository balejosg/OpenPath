import assert from 'node:assert/strict';
import {
  chmodSync,
  existsSync,
  mkdirSync,
  mkdtempSync,
  readFileSync,
  readdirSync,
  statSync,
  writeFileSync,
} from 'node:fs';
import { tmpdir } from 'node:os';
import { join } from 'node:path';
import { spawn, spawnSync } from 'node:child_process';
import { test } from 'node:test';
import { resolveNativeHostBinary } from './native-host-binary';

function encodeNativeMessage(payload: unknown): Buffer {
  const body = Buffer.from(JSON.stringify(payload), 'utf8');
  const header = Buffer.alloc(4);
  header.writeUInt32LE(body.length, 0);
  return Buffer.concat([header, body]);
}

function decodeNativeMessage(output: Buffer): unknown {
  assert.ok(output.length >= 4, 'native host did not write a response header');
  const bodyLength = output.readUInt32LE(0);
  const body = output.subarray(4, 4 + bodyLength).toString('utf8');
  return JSON.parse(body);
}

function baseEnv(runtimeDir: string): NodeJS.ProcessEnv {
  mkdirSync(join(runtimeDir, 'queue'), { recursive: true });
  return {
    ...process.env,
    OPENPATH_DATA_DIR: runtimeDir,
    OPENPATH_ETC_DIR: join(runtimeDir, 'etc'),
    OPENPATH_WHITELIST_FILE: join(runtimeDir, 'whitelist.txt'),
    OPENPATH_RUNTIME_DEPENDENCY_OVERLAY_FILE: join(runtimeDir, 'runtime-dependency-overlay.json'),
    OPENPATH_RUNTIME_DEPENDENCY_QUEUE_DIR: join(runtimeDir, 'queue'),
    OPENPATH_LOG_PATH: join(runtimeDir, 'native-host.log'),
    OPENPATH_BROWSER_ACTIVITY_PATH: join(runtimeDir, 'browser-activity.json'),
    OPENPATH_SYSTEM_DISABLED_FLAG: join(runtimeDir, 'system-disabled.flag'),
    OPENPATH_DISABLE_DNS_LOOKUP: '1',
    OPENPATH_DISABLE_PORTAL_PROBE: '1',
  };
}

function runNativeHostOnce(env: NodeJS.ProcessEnv, payload: unknown): unknown {
  const result = spawnSync(resolveNativeHostBinary(), [], {
    env,
    input: encodeNativeMessage(payload),
  });
  assert.equal(result.status, 0, result.stderr.toString('utf8'));
  return decodeNativeMessage(result.stdout);
}

function runNativeHostAsync(env: NodeJS.ProcessEnv, payload: unknown): Promise<unknown> {
  return new Promise((resolve, reject) => {
    const child = spawn(resolveNativeHostBinary(), [], { env });
    const stdoutChunks: Buffer[] = [];
    const stderrChunks: Buffer[] = [];
    child.stdout.on('data', (chunk: Buffer) => stdoutChunks.push(chunk));
    child.stderr.on('data', (chunk: Buffer) => stderrChunks.push(chunk));
    child.on('error', reject);
    child.on('close', (code) => {
      const stderr = Buffer.concat(stderrChunks).toString('utf8');
      if (code !== 0) {
        const exitCode = code === null ? 'unknown' : String(code);
        reject(new Error(stderr || `native host exited with code ${exitCode}`));
        return;
      }
      try {
        resolve(decodeNativeMessage(Buffer.concat(stdoutChunks)));
      } catch (error) {
        reject(error instanceof Error ? error : new Error(String(error)));
      }
    });
    child.stdin.end(encodeNativeMessage(payload));
  });
}

function runNativeHostCheck(env: NodeJS.ProcessEnv, domains: string[]): unknown {
  return runNativeHostOnce(env, { action: 'check', domains });
}

function firstResult<T>(results: T[]): T {
  const first = results[0];
  assert.ok(first, 'response must contain at least one result');
  return first;
}

interface PersistentNativeHost {
  close: () => Promise<void>;
  send: (payload: unknown) => Promise<unknown>;
}

function startPersistentNativeHost(env: NodeJS.ProcessEnv): PersistentNativeHost {
  const child = spawn(resolveNativeHostBinary(), [], { env });
  let buffer = Buffer.alloc(0);
  const waiters: ((response: unknown) => void)[] = [];
  const stderrChunks: Buffer[] = [];

  child.stderr.on('data', (chunk: Buffer) => stderrChunks.push(chunk));
  child.stdout.on('data', (chunk: Buffer) => {
    buffer = Buffer.concat([buffer, chunk]);
    while (buffer.length >= 4) {
      const bodyLength = buffer.readUInt32LE(0);
      if (buffer.length < 4 + bodyLength) {
        break;
      }
      const body = buffer.subarray(4, 4 + bodyLength).toString('utf8');
      buffer = buffer.subarray(4 + bodyLength);
      const waiter = waiters.shift();
      if (waiter) {
        waiter(JSON.parse(body));
      }
    }
  });

  return {
    send: (payload: unknown) =>
      new Promise((resolve) => {
        waiters.push(resolve);
        child.stdin.write(encodeNativeMessage(payload));
      }),
    close: async (): Promise<void> => {
      await new Promise<void>((resolve) => {
        child.on('close', () => {
          resolve();
        });
        child.stdin.end();
        const timer = setTimeout(() => {
          child.kill();
          resolve();
        }, 2_000);
        timer.unref();
      });
      const stderr = Buffer.concat(stderrChunks).toString('utf8');
      assert.equal(stderr, '', `native host wrote to stderr: ${stderr}`);
    },
  };
}

function setupWhitelist(runtimeDir: string, content: string): void {
  mkdirSync(runtimeDir, { recursive: true });
  writeFileSync(join(runtimeDir, 'whitelist.txt'), content, 'utf8');
}

void test('native host confirms local policy decisions without DNS', () => {
  const runtimeDir = mkdtempSync(join(tmpdir(), 'openpath-native-host-'));
  setupWhitelist(
    runtimeDir,
    '## WHITELIST\nallowed.example\nlocalhost\n## BLOCKED-SUBDOMAINS\nblocked.allowed.example\n'
  );
  const env = baseEnv(runtimeDir);
  writeFileSync(
    join(runtimeDir, 'runtime-dependency-overlay.json'),
    JSON.stringify({
      version: 1,
      generation: 1,
      appliedGeneration: 1,
      entries: [
        { anchorHost: 'allowed.example', dependencyHost: 'cdn.dependency.example', generation: 1 },
      ],
    }),
    'utf8'
  );
  writeFileSync(
    join(runtimeDir, 'config.json'),
    JSON.stringify({ captivePortalDomains: ['portal.example'] }),
    'utf8'
  );

  const response = runNativeHostCheck(env, [
    'allowed.example',
    'blocked.allowed.example',
    'cdn.dependency.example',
    'portal.example',
    'unlisted.example',
    'localhost',
  ]) as {
    results?: {
      domain?: string;
      in_whitelist?: boolean;
      policy_active?: boolean;
      policy_decision?: string;
      policy_reason?: string;
      policy_version?: string;
    }[];
    success?: boolean;
  };

  assert.equal(response.success, true);
  assert.deepStrictEqual(
    (response.results ?? []).map((result) => [
      result.domain,
      result.policy_decision,
      result.policy_reason,
    ]),
    [
      ['allowed.example', 'allowed', 'whitelist-domain'],
      ['blocked.allowed.example', 'blocked', 'blocked-subdomain'],
      ['cdn.dependency.example', 'allowed', 'runtime-dependency-exact'],
      ['portal.example', 'allowed', 'captive-portal-domain'],
      ['unlisted.example', 'blocked', 'default-deny'],
      ['localhost', 'allowed', 'loopback'],
    ]
  );
  for (const result of response.results ?? []) {
    assert.equal(result.policy_active, true);
    assert.match(result.policy_version ?? '', /^[a-f0-9]{64}$/);
  }
});

void test('native host distinguishes inactive and unreadable policy snapshots', () => {
  const runtimeDir = mkdtempSync(join(tmpdir(), 'openpath-native-host-policy-state-'));
  setupWhitelist(runtimeDir, '#DESACTIVADO\n## WHITELIST\n');
  const env = baseEnv(runtimeDir);
  const inactive = runNativeHostCheck(env, ['blocked.example']) as {
    results: Record<string, unknown>[];
    success?: boolean;
  };
  assert.equal(inactive.success, true);
  const inactiveResult = firstResult(inactive.results);
  assert.equal(inactiveResult.in_whitelist, true);
  assert.equal(inactiveResult.policy_active, false);
  assert.equal(inactiveResult.policy_reason, 'policy-inactive');

  const missing = runNativeHostCheck(
    { ...env, OPENPATH_WHITELIST_FILE: join(runtimeDir, 'missing.txt') },
    ['blocked.example']
  ) as { results: Record<string, unknown>[]; success?: boolean };
  assert.equal(missing.success, false);
  const missingResult = firstResult(missing.results);
  assert.equal(missingResult.policy_decision, 'unknown');
  assert.equal(missingResult.policy_reason, 'policy-unavailable');

  setupWhitelist(runtimeDir, '## WHITELIST\nallowed.example\n');
  writeFileSync(join(runtimeDir, 'system-disabled.flag'), '1', 'utf8');
  const flagDisabled = runNativeHostCheck(env, ['blocked.example']) as {
    results: Record<string, unknown>[];
  };
  const flagDisabledResult = firstResult(flagDisabled.results);
  assert.equal(flagDisabledResult.policy_decision, 'allowed');
  assert.equal(flagDisabledResult.policy_reason, 'policy-inactive');
});

void test('native host serves get-local-content-policy from the same snapshot', () => {
  const runtimeDir = mkdtempSync(join(tmpdir(), 'openpath-native-host-local-content-'));
  setupWhitelist(runtimeDir, '## WHITELIST\nallowed.example\nfile:/\n## BLOCKED-PATHS\nfile://\n');
  const env = baseEnv(runtimeDir);

  const blocked = runNativeHostOnce(env, { action: 'get-local-content-policy' }) as {
    success?: boolean;
    action?: string;
    policy_decision?: string;
    policy_reason?: string;
    policy_version?: string;
  };
  const version = runNativeHostOnce(env, { action: 'get-policy-version' }) as { version?: string };
  assert.equal(blocked.success, true);
  assert.equal(blocked.action, 'get-local-content-policy');
  assert.equal(blocked.policy_decision, 'blocked');
  assert.equal(blocked.policy_reason, 'local-content-not-allowed');
  assert.equal(blocked.policy_version, version.version);

  setupWhitelist(runtimeDir, '## WHITELIST\nallowed.example\n FILE:// \n');
  const allowed = runNativeHostOnce(env, { action: 'get-local-content-policy' }) as {
    success?: boolean;
    policy_decision?: string;
    policy_reason?: string;
  };
  assert.equal(allowed.success, true);
  assert.equal(allowed.policy_decision, 'allowed');
  assert.equal(allowed.policy_reason, 'local-content');

  setupWhitelist(runtimeDir, '#DESACTIVADO\n## WHITELIST\nallowed.example\n');
  const disabled = runNativeHostOnce(env, { action: 'get-local-content-policy' }) as {
    policy_decision?: string;
    policy_reason?: string;
  };
  assert.equal(disabled.policy_decision, 'allowed');
  assert.equal(disabled.policy_reason, 'policy-inactive');

  const missing = runNativeHostOnce(
    { ...env, OPENPATH_WHITELIST_FILE: join(runtimeDir, 'missing.txt') },
    { action: 'get-local-content-policy' }
  ) as { success?: boolean; error?: string };
  assert.equal(missing.success, false);
  assert.equal(missing.error, 'policy-unavailable');
});

void test('native host applies the localhost and local-content rules to shared fixtures', () => {
  const fixturePath = new URL('../../tests/contracts/loopback-hosts.json', import.meta.url);
  const fixture = JSON.parse(readFileSync(fixturePath, 'utf8')) as {
    host: string;
    loopback: boolean;
  }[];
  const nativeHostFixture = fixture.filter((entry) => !entry.host.startsWith('['));
  const domains = nativeHostFixture.map((entry) => entry.host);
  const runtimeDir = mkdtempSync(join(tmpdir(), 'openpath-native-host-loopback-'));
  const env = baseEnv(runtimeDir);

  setupWhitelist(runtimeDir, '## WHITELIST\nallowed.example\n');
  const withoutRule = runNativeHostCheck(env, domains) as {
    results?: { policy_decision?: string; policy_reason?: string; in_whitelist?: boolean }[];
  };
  assert.deepStrictEqual(
    (withoutRule.results ?? []).map((result) => [result.policy_decision, result.policy_reason]),
    nativeHostFixture.map((entry) => [
      'blocked',
      entry.loopback ? 'loopback-not-allowed' : 'default-deny',
    ])
  );
  for (const result of withoutRule.results ?? []) {
    assert.equal(result.in_whitelist, false);
  }

  setupWhitelist(runtimeDir, '## WHITELIST\nallowed.example\n LOCALHOST. \n');
  const withRule = runNativeHostCheck(env, domains) as {
    results?: { policy_decision?: string; policy_reason?: string; in_whitelist?: boolean }[];
  };
  assert.deepStrictEqual(
    (withRule.results ?? []).map((result) => [result.policy_decision, result.policy_reason]),
    nativeHostFixture.map((entry) => [
      entry.loopback ? 'allowed' : 'blocked',
      entry.loopback ? 'loopback' : 'default-deny',
    ])
  );
  for (const [index, result] of (withRule.results ?? []).entries()) {
    assert.equal(result.in_whitelist, nativeHostFixture[index]?.loopback);
  }

  setupWhitelist(runtimeDir, '#DESACTIVADO\n## WHITELIST\nallowed.example\n');
  const disabled = runNativeHostCheck(env, ['localhost', '127.0.0.1', '0.0.0.0']) as {
    results?: { policy_decision?: string; policy_reason?: string }[];
  };
  for (const result of disabled.results ?? []) {
    assert.equal(result.policy_decision, 'allowed');
    assert.equal(result.policy_reason, 'policy-inactive');
  }
});

void test('native host keeps protected infrastructure ahead of loopback', () => {
  const runtimeDir = mkdtempSync(join(tmpdir(), 'openpath-native-host-loopback-protected-'));
  setupWhitelist(runtimeDir, '## WHITELIST\nallowed.example\n');
  mkdirSync(join(runtimeDir, 'etc'), { recursive: true });
  writeFileSync(join(runtimeDir, 'etc', 'api-url.conf'), 'https://127.0.0.1\n', 'utf8');
  const response = runNativeHostCheck(baseEnv(runtimeDir), ['127.0.0.1']) as {
    results: { policy_decision?: string; policy_reason?: string }[];
  };
  const responseResult = firstResult(response.results);
  assert.equal(responseResult.policy_decision, 'allowed');
  assert.equal(responseResult.policy_reason, 'protected-infrastructure');
});

void test('native host policy revision changes when an exact runtime dependency changes', () => {
  const runtimeDir = mkdtempSync(join(tmpdir(), 'openpath-native-host-policy-version-'));
  setupWhitelist(runtimeDir, '## WHITELIST\nallowed.example\n');
  const overlayPath = join(runtimeDir, 'runtime-dependency-overlay.json');
  writeFileSync(
    overlayPath,
    JSON.stringify({ version: 1, generation: 1, appliedGeneration: 1, entries: [] }),
    'utf8'
  );
  const env = baseEnv(runtimeDir);
  const before = runNativeHostCheck(env, ['blocked.example']) as {
    results?: { policy_version?: string }[];
  };
  writeFileSync(
    overlayPath,
    JSON.stringify({
      version: 1,
      generation: 1,
      appliedGeneration: 1,
      entries: [
        {
          anchorHost: 'allowed.example',
          dependencyHost: 'cdn.dependency.example',
          generation: 1,
          expiresAt: '2099-01-01T00:00:00.0000000Z',
        },
      ],
    }),
    'utf8'
  );
  const after = runNativeHostCheck(env, ['blocked.example']) as {
    results?: { policy_version?: string }[];
  };
  const beforeVersion = before.results?.[0]?.policy_version ?? '';
  const afterVersion = after.results?.[0]?.policy_version ?? '';
  assert.match(beforeVersion, /^[a-f0-9]{64}$/);
  assert.match(afterVersion, /^[a-f0-9]{64}$/);
  assert.notEqual(afterVersion, beforeVersion);
});

function readQueuedRuntimeDependency(queueDir: string): Record<string, unknown> {
  const files = readdirSync(queueDir).filter((entry) => entry.endsWith('.json'));
  assert.equal(files.length, 1);
  const [queueFile] = files;
  assert.ok(queueFile);
  return JSON.parse(readFileSync(join(queueDir, queueFile), 'utf8')) as Record<string, unknown>;
}

void test('native host queues blocking and duplicate local runtime dependency requests', () => {
  const runtimeDir = mkdtempSync(join(tmpdir(), 'openpath-native-host-runtime-dependency-'));
  setupWhitelist(runtimeDir, '## WHITELIST\nallowed.example\n');
  const env = {
    ...baseEnv(runtimeDir),
    OPENPATH_RUNTIME_DEPENDENCY_READY_TIMEOUT_MS: '40',
    OPENPATH_RUNTIME_DEPENDENCY_READY_POLL_MS: '10',
  };

  for (let attempt = 0; attempt < 2; attempt += 1) {
    const response = runNativeHostOnce(env, {
      action: 'allow-local-runtime-dependency',
      anchorHost: 'Allowed.Example.',
      dependencyHost: 'CDN.Example',
      requestType: 'FETCH',
    }) as {
      action?: string;
      anchorHost?: string;
      dependencyHost?: string;
      queued?: boolean;
      ready?: boolean;
      requestType?: string;
      runtimeDependencyState?: string;
      success?: boolean;
    };
    assert.equal(response.success, true);
    assert.equal(response.action, 'allow-local-runtime-dependency');
    assert.equal(response.anchorHost, 'allowed.example');
    assert.equal(response.dependencyHost, 'cdn.example');
    assert.equal(response.requestType, 'fetch');
    assert.equal(response.queued, true);
    assert.equal(response.ready, false);
    assert.equal(response.runtimeDependencyState, 'pending');
  }

  const queueDir = join(runtimeDir, 'queue');
  const queued = readQueuedRuntimeDependency(queueDir);
  assert.deepEqual(Object.keys(queued).sort(), [
    'anchorHost',
    'dependencyHost',
    'queuedAt',
    'requestType',
    'source',
    'version',
  ]);
  assert.equal(queued.version, 1);
  assert.match(String(queued.queuedAt), /^\d{4}-\d{2}-\d{2}T\d{2}:\d{2}:\d{2}Z$/);
  assert.equal(queued.anchorHost, 'allowed.example');
  assert.equal(queued.dependencyHost, 'cdn.example');
  assert.equal(queued.requestType, 'fetch');
  assert.equal(queued.source, 'firefox-webrequest-local');
  const queuedFile = readdirSync(queueDir).find((entry) => entry.endsWith('.json'));
  assert.ok(queuedFile);
  assert.equal(statSync(join(queueDir, queuedFile)).mode & 0o777, 0o600);
});

void test('linux native host fails when runtime dependency queue is not provisioned', () => {
  const runtimeDir = mkdtempSync(
    join(tmpdir(), 'openpath-native-host-runtime-dependency-missing-')
  );
  setupWhitelist(runtimeDir, '## WHITELIST\nallowed.example\n');
  const queueDir = join(runtimeDir, 'missing-queue');
  const env = {
    ...baseEnv(runtimeDir),
    OPENPATH_RUNTIME_DEPENDENCY_QUEUE_DIR: queueDir,
  };

  const response = runNativeHostOnce(env, {
    action: 'allow-local-runtime-dependency',
    anchorHost: 'allowed.example',
    dependencyHost: 'cdn.example',
    requestType: 'fetch',
  }) as {
    error?: string;
    success?: boolean;
  };

  assert.equal(response.success, false);
  assert.match(response.error ?? '', /Queue directory not configured/);
  assert.equal(existsSync(queueDir), false);
});

void test('linux native host keeps queueing when stale overlay contains dependency', () => {
  const runtimeDir = mkdtempSync(
    join(tmpdir(), 'openpath-native-host-runtime-dependency-overlay-')
  );
  setupWhitelist(runtimeDir, '## WHITELIST\nallowed.example\n');
  const queueDir = join(runtimeDir, 'queue');
  const overlayPath = join(runtimeDir, 'runtime-dependency-overlay.json');
  mkdirSync(queueDir, { recursive: true });
  writeFileSync(
    overlayPath,
    JSON.stringify({
      version: 1,
      entries: [
        {
          anchorHost: 'allowed.example',
          dependencyHost: 'cdn.example',
          requestTypes: ['fetch'],
          expiresAt: '2000-01-02T00:00:00Z',
        },
      ],
    }),
    'utf8'
  );

  const response = runNativeHostOnce(
    {
      ...baseEnv(runtimeDir),
      OPENPATH_RUNTIME_DEPENDENCY_READY_TIMEOUT_MS: '40',
      OPENPATH_RUNTIME_DEPENDENCY_OVERLAY_FILE: overlayPath,
    },
    {
      action: 'allow-local-runtime-dependency',
      anchorHost: 'allowed.example',
      dependencyHost: 'cdn.example',
      requestType: 'fetch',
    }
  ) as {
    queued?: boolean;
    success?: boolean;
  };

  assert.equal(response.success, true);
  assert.equal(response.queued, true);
  assert.equal(readdirSync(queueDir).filter((entry) => entry.endsWith('.json')).length, 1);
});

void test('native host validates runtime dependency schema before queueing', () => {
  const runtimeDir = mkdtempSync(
    join(tmpdir(), 'openpath-native-host-runtime-dependency-invalid-')
  );
  setupWhitelist(runtimeDir, '## WHITELIST\nallowed.example\n');
  const env = {
    ...baseEnv(runtimeDir),
    OPENPATH_RUNTIME_DEPENDENCY_READY_TIMEOUT_MS: '30',
  };
  const cases = [
    { anchorHost: 'allowed.local', dependencyHost: 'cdn.example', requestType: 'fetch' },
    { anchorHost: 'allowed.example', dependencyHost: 'cdn.example', requestType: 'main_frame' },
    { anchorHost: 'allowed.example', dependencyHost: 'bad_host.example', requestType: 'script' },
    {
      anchorHost: 'allowed.example',
      dependencyHost: 'cdn.example',
      requestType: 'script',
      url: 'https://example.invalid',
    },
  ];
  for (const entry of cases) {
    const response = runNativeHostOnce(env, {
      action: 'allow-local-runtime-dependency',
      ...entry,
    }) as { action?: string; error?: string; success?: boolean };
    assert.equal(response.success, false);
    assert.equal(response.action, 'allow-local-runtime-dependency');
    assert.match(
      response.error ?? '',
      /Invalid runtime dependency payload|main_frame dependencies are not supported|Sensitive fields are not accepted/
    );
  }
  const queueDir = join(runtimeDir, 'queue');
  assert.equal(existsSync(queueDir) ? readdirSync(queueDir).length : 0, 0);
});

void test('native host enqueue mode answers immediately and reuses applied overlay state', () => {
  const runtimeDir = mkdtempSync(join(tmpdir(), 'openpath-native-host-enqueue-'));
  setupWhitelist(runtimeDir, '## WHITELIST\nallowed.example\n');
  const env = baseEnv(runtimeDir);

  const pending = runNativeHostOnce(env, {
    action: 'allow-local-runtime-dependency',
    id: 'req-1',
    mode: 'enqueue',
    anchorHost: 'Allowed.Example.',
    dependencyHost: 'CDN.Example',
    requestType: 'FETCH',
  }) as {
    dependencyHost?: string;
    id?: string;
    mode?: string;
    queued?: boolean;
    ready?: boolean;
    runtimeDependencyState?: string;
    success?: boolean;
  };
  assert.equal(pending.success, true);
  assert.equal(pending.mode, 'enqueue');
  assert.equal(pending.id, 'req-1');
  assert.equal(pending.dependencyHost, 'cdn.example');
  assert.equal(pending.queued, true);
  assert.equal(pending.ready, false);
  assert.equal(pending.runtimeDependencyState, 'pending');
  assert.equal(
    readdirSync(join(runtimeDir, 'queue')).filter((entry) => entry.endsWith('.json')).length,
    1
  );

  writeFileSync(
    join(runtimeDir, 'runtime-dependency-overlay.json'),
    JSON.stringify({
      version: 1,
      generation: 1,
      appliedGeneration: 1,
      entries: [{ anchorHost: 'allowed.example', dependencyHost: 'cdn.example', generation: 1 }],
    }),
    'utf8'
  );
  const ready = runNativeHostOnce(env, {
    action: 'allow-local-runtime-dependency',
    id: 2,
    mode: 'enqueue',
    anchorHost: 'allowed.example',
    dependencyHost: 'cdn.example',
    requestType: 'fetch',
  }) as {
    id?: number;
    queued?: boolean;
    ready?: boolean;
    runtimeDependencyState?: string;
  };
  assert.equal(ready.ready, true);
  assert.equal(ready.queued, false);
  assert.equal(ready.runtimeDependencyState, 'ready');
  assert.equal(ready.id, 2);
  assert.equal(
    readdirSync(join(runtimeDir, 'queue')).filter((entry) => entry.endsWith('.json')).length,
    1
  );
});

void test('native host enqueue batch and blocking batch answer per-entry states and enforce limits', () => {
  const runtimeDir = mkdtempSync(join(tmpdir(), 'openpath-native-host-enqueue-batch-'));
  setupWhitelist(runtimeDir, '## WHITELIST\nallowed.example\n');
  writeFileSync(
    join(runtimeDir, 'runtime-dependency-overlay.json'),
    JSON.stringify({
      version: 1,
      generation: 1,
      appliedGeneration: 1,
      entries: [
        { anchorHost: 'allowed.example', dependencyHost: 'cdn-ready.example', generation: 1 },
      ],
    }),
    'utf8'
  );
  const env = {
    ...baseEnv(runtimeDir),
    OPENPATH_RUNTIME_DEPENDENCY_READY_TIMEOUT_MS: '30',
  };
  const response = runNativeHostOnce(env, {
    action: 'allow-local-runtime-dependency-batch',
    mode: 'enqueue',
    entries: [
      { anchorHost: 'allowed.example', dependencyHost: 'cdn-ready.example', requestType: 'fetch' },
      { anchorHost: 'allowed.example', dependencyHost: 'cdn-new.example', requestType: 'script' },
    ],
  }) as {
    queuedCount?: number;
    results?: {
      dependencyHost?: string;
      queued?: boolean;
      ready?: boolean;
      runtimeDependencyState?: string;
    }[];
    success?: boolean;
  };
  assert.equal(response.success, true);
  assert.equal(response.queuedCount, 1);
  assert.deepStrictEqual(
    (response.results ?? []).map((result) => [
      result.dependencyHost,
      result.queued,
      result.ready,
      result.runtimeDependencyState,
    ]),
    [
      ['cdn-ready.example', false, true, 'ready'],
      ['cdn-new.example', true, false, 'pending'],
    ]
  );

  const entries = Array.from({ length: 21 }, (_, index) => ({
    anchorHost: 'allowed.example',
    dependencyHost: `cdn${index.toString()}.example`,
    requestType: 'fetch',
  }));
  const limited = runNativeHostOnce(env, {
    action: 'allow-local-runtime-dependency-batch',
    mode: 'enqueue',
    entries,
  }) as {
    count?: number;
    queuedCount?: number;
    results?: { error?: string; success?: boolean }[];
    success?: boolean;
  };
  assert.equal(limited.success, false);
  assert.equal(limited.count, 21);
  assert.equal(limited.queuedCount, 20);
  assert.equal(
    limited.results?.some((entry) => entry.error === 'Runtime dependency batch limit exceeded'),
    true
  );
  assert.equal(
    readdirSync(join(runtimeDir, 'queue')).filter((entry) => entry.endsWith('.json')).length,
    21
  );
});

void test('native host reports per-entry readiness and echoes ids for batch checks', () => {
  const runtimeDir = mkdtempSync(join(tmpdir(), 'openpath-native-host-entry-ready-'));
  setupWhitelist(runtimeDir, '## WHITELIST\nallowed.example\n');
  writeFileSync(
    join(runtimeDir, 'runtime-dependency-overlay.json'),
    JSON.stringify({
      version: 1,
      generation: 2,
      appliedGeneration: 1,
      entries: [
        { anchorHost: 'allowed.example', dependencyHost: 'cdn.example', generation: 1 },
        { anchorHost: 'allowed.example', dependencyHost: 'cdn2.example', generation: 2 },
      ],
    }),
    'utf8'
  );
  const env = baseEnv(runtimeDir);
  const applied = runNativeHostOnce(env, {
    action: 'check-local-runtime-dependency',
    anchorHost: 'allowed.example',
    dependencyHost: 'cdn.example',
  }) as { ready?: boolean; runtimeDependencyState?: string };
  assert.equal(applied.ready, true, JSON.stringify(applied));
  assert.equal(applied.runtimeDependencyState, 'ready');

  const pending = runNativeHostOnce(env, {
    action: 'check-local-runtime-dependency',
    anchorHost: 'allowed.example',
    dependencyHost: 'cdn2.example',
  }) as { ready?: boolean; runtimeDependencyState?: string };
  assert.equal(pending.ready, false);
  assert.equal(pending.runtimeDependencyState, 'pending');

  const batch = runNativeHostOnce(env, {
    action: 'check-local-runtime-dependency',
    id: 'port-7',
    entries: [
      { anchorHost: 'allowed.example', dependencyHost: 'cdn.example' },
      { anchorHost: 'allowed.example', dependencyHost: 'cdn2.example' },
    ],
  }) as {
    count?: number;
    id?: string;
    results?: { dependencyHost?: string; ready?: boolean; runtimeDependencyState?: string }[];
    success?: boolean;
  };
  assert.equal(batch.success, true);
  assert.equal(batch.id, 'port-7');
  assert.equal(batch.count, 2);
  assert.deepStrictEqual(
    (batch.results ?? []).map((result) => [
      result.dependencyHost,
      result.ready,
      result.runtimeDependencyState,
    ]),
    [
      ['cdn.example', true, 'ready'],
      ['cdn2.example', false, 'pending'],
    ]
  );
});

void test('native host returns blocked subdomains and always-populated path responses', () => {
  const runtimeDir = mkdtempSync(join(tmpdir(), 'openpath-native-host-'));
  setupWhitelist(
    runtimeDir,
    [
      '## WHITELIST',
      'allowed.example',
      '## BLOCKED-SUBDOMAINS',
      'ads.example.org',
      'cdn.example.org',
      '## BLOCKED-PATHS',
      'example.org/private',
      '## ALLOWED-PATHS',
      'allowed.example/ok',
      '',
    ].join('\n')
  );
  const env = baseEnv(runtimeDir);

  const subdomains = runNativeHostOnce(env, { action: 'get-blocked-subdomains' }) as {
    success?: boolean;
    subdomains?: string[];
    action?: string;
    count?: number;
    hash?: string;
  };
  assert.equal(subdomains.success, true);
  assert.equal(subdomains.action, 'get-blocked-subdomains');
  assert.deepEqual(subdomains.subdomains, ['ads.example.org', 'cdn.example.org']);
  assert.equal(subdomains.count, 2);
  assert.match(subdomains.hash ?? '', /^[a-f0-9]{64}$/);

  const blocked = runNativeHostOnce(env, { action: 'get-blocked-paths' }) as {
    paths?: string[];
    count?: number;
  };
  const allowed = runNativeHostOnce(env, { action: 'get-allowed-paths' }) as {
    paths?: string[];
    count?: number;
  };
  assert.deepEqual(blocked.paths, ['example.org/private']);
  assert.deepEqual(allowed.paths, ['allowed.example/ok']);
});

void test('native host update-whitelist triggers the update script, waits for convergence, and times out', () => {
  const runtimeDir = mkdtempSync(join(tmpdir(), 'openpath-native-host-update-'));
  setupWhitelist(runtimeDir, '## WHITELIST\nallowed.example\n');
  const updateScript = join(runtimeDir, 'openpath-update.sh');
  const markerPath = join(runtimeDir, 'update-invocations.txt');
  writeFileSync(
    updateScript,
    [
      '#!/bin/sh',
      'printf "triggered\\n" >> "$OPENPATH_UPDATE_MARKER"',
      '(sleep 0.2; printf "## WHITELIST\\nallowed.example\\ncdn.redditstatic.com\\n" > "$OPENPATH_WHITELIST_FILE") &',
      'exit 0',
      '',
    ].join('\n'),
    'utf8'
  );
  chmodSync(updateScript, 0o755);
  const env = {
    ...baseEnv(runtimeDir),
    OPENPATH_NATIVE_HOST_UPDATE_SCRIPT: updateScript,
    OPENPATH_NATIVE_HOST_UPDATE_LOCK: join(runtimeDir, 'update.lock'),
    OPENPATH_NATIVE_HOST_UPDATE_TIMEOUT_MS: '4000',
    OPENPATH_UPDATE_MARKER: markerPath,
  };

  const response = runNativeHostOnce(env, {
    action: 'update-whitelist',
    domains: ['cdn.redditstatic.com'],
  }) as {
    success?: boolean;
    action?: string;
    message?: string;
    domains?: string[];
    error?: string;
  };
  assert.equal(response.success, true);
  assert.equal(response.action, 'update-whitelist');
  assert.equal(response.message, 'OpenPath update wrote expected domains');
  assert.deepEqual(response.domains, ['cdn.redditstatic.com']);
  assert.match(readFileSync(join(runtimeDir, 'whitelist.txt'), 'utf8'), /cdn\.redditstatic\.com/);
  assert.match(readFileSync(markerPath, 'utf8'), /triggered/);

  setupWhitelist(runtimeDir, '## WHITELIST\nallowed.example\n');
  const timeout = runNativeHostOnce(
    { ...env, OPENPATH_NATIVE_HOST_UPDATE_TIMEOUT_MS: '200' },
    { action: 'update-whitelist', domains: ['never.example'] }
  ) as { success?: boolean; error?: string };
  assert.equal(timeout.success, false);
  assert.match(timeout.error ?? '', /did not write expected domains/i);

  const noDomains = runNativeHostOnce(env, { action: 'update-whitelist' }) as {
    success?: boolean;
    message?: string;
  };
  assert.equal(noDomains.success, true);
  assert.equal(noDomains.message, 'OpenPath update triggered');
});

void test('native host update-whitelist waits until localhost reaches the local whitelist', () => {
  const runtimeDir = mkdtempSync(join(tmpdir(), 'openpath-native-host-update-localhost-'));
  setupWhitelist(runtimeDir, '## WHITELIST\nallowed.example\n');
  const updateScript = join(runtimeDir, 'openpath-update.sh');
  const markerPath = join(runtimeDir, 'update-invocations.txt');
  writeFileSync(
    updateScript,
    [
      '#!/bin/sh',
      'printf "triggered\\n" >> "$OPENPATH_UPDATE_MARKER"',
      '(sleep 0.2; printf "## WHITELIST\\nallowed.example\\nlocalhost\\n" > "$OPENPATH_WHITELIST_FILE") &',
      'exit 0',
      '',
    ].join('\n'),
    'utf8'
  );
  chmodSync(updateScript, 0o755);
  const env = {
    ...baseEnv(runtimeDir),
    OPENPATH_NATIVE_HOST_UPDATE_SCRIPT: updateScript,
    OPENPATH_NATIVE_HOST_UPDATE_LOCK: join(runtimeDir, 'update.lock'),
    OPENPATH_NATIVE_HOST_UPDATE_TIMEOUT_MS: '4000',
    OPENPATH_UPDATE_MARKER: markerPath,
  };

  const response = runNativeHostOnce(env, {
    action: 'update-whitelist',
    domains: ['localhost'],
  }) as {
    success?: boolean;
    action?: string;
    message?: string;
    domains?: string[];
    error?: string;
  };
  assert.equal(response.success, true);
  assert.equal(response.action, 'update-whitelist');
  assert.equal(response.message, 'OpenPath update wrote expected domains');
  assert.deepEqual(response.domains, ['localhost']);
  assert.match(readFileSync(join(runtimeDir, 'whitelist.txt'), 'utf8'), /^localhost$/m);
  assert.match(readFileSync(markerPath, 'utf8'), /triggered/);
});

void test('native host update-whitelist coalesces concurrent requests behind a single trigger', async () => {
  const runtimeDir = mkdtempSync(join(tmpdir(), 'openpath-native-host-update-coalesce-'));
  setupWhitelist(runtimeDir, '## WHITELIST\nallowed.example\n');
  const updateScript = join(runtimeDir, 'openpath-update.sh');
  const markerPath = join(runtimeDir, 'update-invocations.txt');
  const lockPath = join(runtimeDir, 'native-update.lock');
  writeFileSync(
    updateScript,
    [
      '#!/bin/sh',
      'printf "triggered\\n" >> "$OPENPATH_UPDATE_MARKER"',
      '(sleep 1; printf "## WHITELIST\\nallowed.example\\nemoji.redditmedia.com\\n" > "$OPENPATH_WHITELIST_FILE") &',
      'exit 0',
      '',
    ].join('\n'),
    'utf8'
  );
  chmodSync(updateScript, 0o755);

  const env = {
    ...baseEnv(runtimeDir),
    OPENPATH_NATIVE_HOST_UPDATE_SCRIPT: updateScript,
    OPENPATH_NATIVE_HOST_UPDATE_LOCK: lockPath,
    OPENPATH_NATIVE_HOST_UPDATE_TIMEOUT_MS: '4000',
    OPENPATH_UPDATE_MARKER: markerPath,
  };
  const [firstResponse, secondResponse] = (await Promise.all([
    runNativeHostAsync(env, {
      action: 'update-whitelist',
      domains: ['emoji.redditmedia.com'],
    }),
    runNativeHostAsync(env, {
      action: 'update-whitelist',
      domains: ['emoji.redditmedia.com'],
    }),
  ])) as [{ success?: boolean }, { success?: boolean }];

  assert.equal(firstResponse.success, true);
  assert.equal(secondResponse.success, true);
  assert.equal(
    readFileSync(markerPath, 'utf8')
      .split('\n')
      .filter((line) => line === 'triggered').length,
    1
  );
});

void test('native host announces persistent transport capabilities and honours retirement switches', () => {
  const runtimeDir = mkdtempSync(join(tmpdir(), 'openpath-native-host-capabilities-'));
  const env = baseEnv(runtimeDir);
  const ping = runNativeHostOnce(env, { action: 'ping' }) as {
    capabilities?: string[];
    protocolVersion?: number;
    success?: boolean;
  };
  assert.equal(ping.success, true);
  assert.equal(ping.protocolVersion, 2);
  assert.deepEqual(ping.capabilities, [
    'runtime-dependency-enqueue',
    'runtime-dependency-check-batch',
    'message-id-echo',
    'signed-policy',
    'navigation-policy',
    'local-hosts',
    'runtime-dependency-auto-reload',
    'extension-diagnostics',
    'browser-activity',
  ]);

  const diagnosticsSwitch = join(runtimeDir, 'extension-diagnostics.conf');
  writeFileSync(diagnosticsSwitch, 'disabled\n', 'utf8');
  const diagnosticsOff = runNativeHostOnce(
    { ...env, OPENPATH_EXTENSION_DIAGNOSTICS_CONF: diagnosticsSwitch },
    { action: 'ping' }
  ) as { capabilities?: string[] };
  assert.deepEqual(diagnosticsOff.capabilities, [
    'runtime-dependency-enqueue',
    'runtime-dependency-check-batch',
    'message-id-echo',
    'signed-policy',
    'navigation-policy',
    'local-hosts',
    'runtime-dependency-auto-reload',
    'browser-activity',
  ]);

  const transportSwitch = join(runtimeDir, 'runtime-dependency-persistent-transport.conf');
  writeFileSync(transportSwitch, 'disabled\n', 'utf8');
  const transportOff = runNativeHostOnce(
    { ...env, OPENPATH_RUNTIME_DEPENDENCY_TRANSPORT_CONF: transportSwitch },
    { action: 'ping' }
  ) as { capabilities?: string[]; protocolVersion?: number };
  assert.equal(transportOff.protocolVersion, 2);
  assert.deepEqual(transportOff.capabilities, [
    'runtime-dependency-check-batch',
    'message-id-echo',
    'signed-policy',
    'navigation-policy',
    'local-hosts',
  ]);
});

void test('native host returns sorted non-loopback local hosts and own hostname', () => {
  const runtimeDir = mkdtempSync(join(tmpdir(), 'openpath-native-host-local-hosts-'));
  setupWhitelist(runtimeDir, '## WHITELIST\nallowed.example\n');
  const env = baseEnv(runtimeDir);
  const response = runNativeHostOnce(env, { action: 'get-local-hosts' }) as {
    success?: boolean;
    action?: string;
    ips?: string[];
    hostnames?: string[];
  };

  assert.equal(response.success, true);
  assert.equal(response.action, 'get-local-hosts');
  assert.ok(Array.isArray(response.ips));
  assert.ok(Array.isArray(response.hostnames));
  assert.deepEqual(response.ips, [...new Set(response.ips)].sort());
  assert.deepEqual(response.hostnames, [...new Set(response.hostnames)].sort());
  assert.equal(response.ips.includes('127.0.0.1'), false);
  assert.equal(response.ips.includes('::1'), false);
  assert.equal(response.ips.includes('0.0.0.0'), false);
  assert.equal(response.ips.includes('::'), false);
  assert.equal(response.hostnames.includes('localhost'), false);
  assert.ok(
    response.hostnames.some((name) => name.endsWith('.local')),
    `expected at least one .local hostname, got ${JSON.stringify(response.hostnames)}`
  );
});

void test('native host marks only exactly learned domains as embedded-only', () => {
  const runtimeDir = mkdtempSync(join(tmpdir(), 'openpath-native-host-navigation-'));
  setupWhitelist(runtimeDir, '## WHITELIST\nallowed.example\n');
  const env = baseEnv(runtimeDir);
  const learned = 'dep-k4t9.example';
  writeFileSync(
    join(runtimeDir, 'runtime-dependency-overlay.json'),
    JSON.stringify({
      version: 1,
      generation: 1,
      appliedGeneration: 1,
      entries: [{ anchorHost: 'allowed.example', dependencyHost: learned, generation: 1 }],
    }),
    'utf8'
  );
  const query = {
    action: 'get-navigation-policy',
    domains: [learned, `www.${learned}`, 'allowed.example'],
  };
  const read = (): { domain: string; embedded_only: boolean; policy_version: string }[] => {
    const response = runNativeHostOnce(env, query) as {
      action?: string;
      results?: { domain: string; embedded_only: boolean; policy_version: string }[];
      success?: boolean;
    };
    assert.equal(response.success, true);
    assert.equal(response.action, 'get-navigation-policy');
    return response.results ?? [];
  };

  const active = read();
  assert.deepEqual(
    active.map((result) => [result.domain, result.embedded_only]),
    [
      [learned, true],
      [`www.${learned}`, false],
      ['allowed.example', false],
    ]
  );
  assert.match(firstResult(active).policy_version, /^[0-9a-f]{64}$/);

  mkdirSync(join(runtimeDir, 'etc'), { recursive: true });
  writeFileSync(join(runtimeDir, 'etc', 'embedded-only-navigation-guard.conf'), 'disabled\n');
  const suspended = read();
  assert.equal(firstResult(suspended).embedded_only, false);
  assert.notEqual(firstResult(suspended).policy_version, firstResult(active).policy_version);
});

void test('native host writes sanitized extension diagnostics and caps the batch', () => {
  const runtimeDir = mkdtempSync(join(tmpdir(), 'openpath-native-host-diag-log-'));
  const events = [];
  for (let index = 0; index < 60; index += 1) {
    events.push({
      kind: 'hold',
      dependencyHost: 'cdn.example',
      anchorHost: 'https://evil.example/private?token=secret',
      reason: 'https://tracker.example/pixel?id=1',
      tabId: index,
      ms: 12,
      unexpected: 'must-be-dropped',
    });
  }
  const env = baseEnv(runtimeDir);
  const response = runNativeHostOnce(env, {
    id: 42,
    action: 'report-extension-diagnostics',
    events,
  }) as {
    dropped?: number;
    id?: number;
    success?: boolean;
    written?: number;
  };
  assert.equal(response.success, true);
  assert.equal(response.written, 50);
  assert.equal(response.dropped, 10);
  assert.equal(response.id, 42);

  const logContent = readFileSync(join(runtimeDir, 'native-host.log'), 'utf8');
  const lines = logContent
    .split('\n')
    .filter((line) => line.includes('stage=extension-diagnostic '));
  assert.equal(lines.length, 50);
  const first = lines[0] ?? '';
  assert.match(first, /"kind":"hold"/);
  assert.match(first, /cdn\.example/);
  assert.match(first, /"ms":12/);
  assert.doesNotMatch(first, /evil\.example/);
  assert.doesNotMatch(first, /tracker\.example/);
  assert.doesNotMatch(first, /unexpected/);
  assert.doesNotMatch(first, /must-be-dropped/);
});

void test('native host records only activityCount and lastActivityAt', () => {
  const runtimeDir = mkdtempSync(join(tmpdir(), 'openpath-native-host-activity-'));
  const env = baseEnv(runtimeDir);
  const first = runNativeHostOnce(env, { action: 'record-browser-activity' }) as {
    activityCount?: number;
    lastActivityAt?: string;
  };
  const second = runNativeHostOnce(env, {
    action: 'record-browser-activity',
    url: 'https://example.invalid/private',
  }) as { activityCount?: number; url?: string };
  assert.equal(first.activityCount, 1);
  assert.equal(second.activityCount, 2);
  assert.equal(second.url, undefined);
  const stored = JSON.parse(
    readFileSync(join(runtimeDir, 'browser-activity.json'), 'utf8')
  ) as Record<string, unknown>;
  assert.deepEqual(Object.keys(stored).sort(), ['activityCount', 'lastActivityAt']);
  assert.doesNotMatch(JSON.stringify(stored), /example\.invalid/);
});

void test('persistent native host picks up whitelist changes and logs readiness transitions', async () => {
  const runtimeDir = mkdtempSync(join(tmpdir(), 'openpath-native-host-persistent-'));
  setupWhitelist(runtimeDir, '## WHITELIST\nallowed.example\n');
  writeFileSync(
    join(runtimeDir, 'runtime-dependency-overlay.json'),
    JSON.stringify({ version: 1, generation: 1, appliedGeneration: 1, entries: [] }),
    'utf8'
  );
  const env = baseEnv(runtimeDir);
  const host = startPersistentNativeHost(env);
  try {
    const before = (await host.send({
      action: 'check',
      domains: ['freshness.example'],
    })) as { results?: { in_whitelist?: boolean }[] };
    assert.equal(before.results?.[0]?.in_whitelist, false);

    writeFileSync(
      join(runtimeDir, 'whitelist.txt'),
      '## WHITELIST\nallowed.example\nfreshness.example\n',
      'utf8'
    );
    const after = (await host.send({
      action: 'check',
      domains: ['freshness.example'],
    })) as { results?: { in_whitelist?: boolean }[] };
    assert.equal(after.results?.[0]?.in_whitelist, true);

    await host.send({ action: 'ping' });
    for (let attempt = 0; attempt < 3; attempt += 1) {
      const poll = (await host.send({
        action: 'check-local-runtime-dependency',
        anchorHost: 'allowed.example',
        dependencyHost: 'cdn.example',
      })) as { ready?: boolean };
      assert.equal(poll.ready, false);
    }
    writeFileSync(
      join(runtimeDir, 'runtime-dependency-overlay.json'),
      JSON.stringify({
        version: 1,
        generation: 1,
        appliedGeneration: 2,
        entries: [{ anchorHost: 'allowed.example', dependencyHost: 'cdn.example', generation: 1 }],
      }),
      'utf8'
    );
    const applied = (await host.send({
      action: 'check-local-runtime-dependency',
      anchorHost: 'allowed.example',
      dependencyHost: 'cdn.example',
    })) as { ready?: boolean };
    assert.equal(applied.ready, true);
  } finally {
    await host.close();
  }

  const logContent = readFileSync(join(runtimeDir, 'native-host.log'), 'utf8');
  assert.match(logContent, /runtime-dependency-ready-transition/);
  assert.doesNotMatch(logContent, /Received:/);
});
