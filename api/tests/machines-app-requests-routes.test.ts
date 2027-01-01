import assert from 'node:assert/strict';
import { after, before, describe, test } from 'node:test';
import { eq } from 'drizzle-orm';

import { startHttpTestHarness, type HttpTestHarness } from './http-test-harness.js';
import { config, setConfigForTests } from '../src/config.js';
import { db, classroomAppRequests, classroomApprovedApps } from '../src/db/index.js';
import { createFixtureClassroom } from './fixtures.js';
import * as classroomStorage from '../src/lib/classroom-storage.js';
import { generateMachineToken, hashMachineToken } from '../src/lib/machine-download-token.js';

let harness: HttpTestHarness | undefined;

const VSCODE_PUBLISHER = 'O=MICROSOFT CORPORATION, L=REDMOND, S=WASHINGTON, C=US';
const VSCODE_PRODUCT = 'VISUAL STUDIO CODE';

function getHarness(): HttpTestHarness {
  assert.ok(harness, 'Harness should be initialized');
  return harness;
}

async function createClassroomWithMachine(
  prefix: string,
  hostname?: string
): Promise<{ classroomId: string; hostname: string; token: string }> {
  const suffix = `${Date.now().toString()}-${Math.random().toString(36).slice(2, 8)}`;
  const classroomId = await createFixtureClassroom({ name: `${prefix}-${suffix}` });
  const machineHostname = hostname ?? `${prefix}-${suffix}`;
  const machine = await classroomStorage.registerMachine({
    hostname: machineHostname,
    classroomId,
  });
  const token = generateMachineToken();
  await classroomStorage.setMachineDownloadTokenHash(machine.id, hashMachineToken(token));
  return { classroomId, hostname: machineHostname, token };
}

function appPayload(overrides: Record<string, unknown> = {}): Record<string, unknown> {
  return {
    publisherName: VSCODE_PUBLISHER,
    productName: VSCODE_PRODUCT,
    displayName: 'Visual Studio Code',
    sampleBinary: 'Code.exe',
    reason: 'Clase de programación',
    clientVersion: '1.0.0',
    ...overrides,
  };
}

async function apiRequest(
  path: string,
  options: {
    method?: string;
    token?: string;
    body?: unknown;
    forwardedFor?: string;
  } = {}
): Promise<{ status: number; body: Record<string, unknown> | null }> {
  const runtime = getHarness();
  const headers: Record<string, string> = {
    'X-Forwarded-For': options.forwardedFor ?? '198.51.100.10',
  };
  if (options.token !== undefined) {
    headers.Authorization = `Bearer ${options.token}`;
  }
  if (options.body !== undefined) {
    headers['Content-Type'] = 'application/json';
  }
  const response = await fetch(`${runtime.apiUrl}${path}`, {
    method: options.method ?? 'GET',
    headers,
    ...(options.body !== undefined ? { body: JSON.stringify(options.body) } : {}),
  });
  let body: Record<string, unknown> | null;
  try {
    body = (await response.json()) as Record<string, unknown>;
  } catch {
    body = null;
  }
  return { status: response.status, body };
}

async function submitAppRequest(
  token: string,
  payload: Record<string, unknown> = appPayload(),
  forwardedFor = '198.51.100.10'
): Promise<{ status: number; body: Record<string, unknown> | null }> {
  return apiRequest('/api/machines/app-requests', {
    method: 'POST',
    token,
    body: payload,
    forwardedFor,
  });
}

before(async () => {
  harness = await startHttpTestHarness({
    env: {
      ENABLE_RATE_LIMIT_IN_TEST: 'true',
      JWT_SECRET: 'test-app-requests-secret',
      NODE_ENV: 'development',
      TRUST_PROXY: '1',
    },
    readyDelayMs: 100,
    resetDb: true,
  });
});

after(async () => {
  await harness?.close();
  harness = undefined;
});

void describe('machine app requests routes', () => {
  void test('POST and GET without a machine token return 401', async () => {
    const post = await apiRequest('/api/machines/app-requests', {
      method: 'POST',
      body: appPayload(),
    });
    const get = await apiRequest('/api/machines/app-requests/appreq-1');
    assert.equal(post.status, 401);
    assert.equal(get.status, 401);
  });

  void test('GET is scoped to the requesting classroom', async () => {
    const own = await createClassroomWithMachine('app-own');
    const other = await createClassroomWithMachine('app-other');
    const submitted = await submitAppRequest(own.token);
    assert.equal(submitted.status, 200);
    const requestId = submitted.body?.requestId;
    assert.equal(typeof requestId, 'string');

    const foreign = await apiRequest(`/api/machines/app-requests/${String(requestId)}`, {
      token: other.token,
    });
    assert.equal(foreign.status, 404);

    const mine = await apiRequest(`/api/machines/app-requests/${String(requestId)}`, {
      token: own.token,
    });
    assert.equal(mine.status, 200);
    assert.equal(mine.body?.status, 'pending');
  });

  void test('POST rejects never-approvable and unsigned identities', async () => {
    const { token } = await createClassroomWithMachine('app-reject');
    const chrome = await submitAppRequest(token, appPayload({ productName: 'GOOGLE CHROME' }));
    assert.equal(chrome.status, 403);
    assert.equal(chrome.body?.code, 'APP_NEVER_APPROVABLE');

    const unsigned = await submitAppRequest(token, appPayload({ publisherName: '-' }));
    assert.equal(unsigned.status, 400);
    assert.equal(unsigned.body?.code, 'APP_INVALID_IDENTITY');
  });

  void test('repeated POST returns the same requestId and marks the second as aggregated', async () => {
    const { token } = await createClassroomWithMachine('app-repeat');
    const first = await submitAppRequest(token);
    const second = await submitAppRequest(token);
    assert.equal(first.status, 200);
    assert.equal(second.status, 200);
    assert.equal(first.body?.requestId, second.body?.requestId);
    assert.equal(first.body?.aggregated, false);
    assert.equal(second.body?.aggregated, true);
  });

  void test('aggregated requests keep the first non-empty reason across machines', async () => {
    const suffix = `${Date.now().toString()}-${Math.random().toString(36).slice(2, 8)}`;
    const classroomId = await createFixtureClassroom({ name: `app-reason-${suffix}` });
    const tokens: string[] = [];
    for (let index = 0; index < 3; index += 1) {
      const hostname = `app-reason-${suffix}-${index.toString()}`;
      const machine = await classroomStorage.registerMachine({ hostname, classroomId });
      const token = generateMachineToken();
      await classroomStorage.setMachineDownloadTokenHash(machine.id, hashMachineToken(token));
      tokens.push(token);
    }

    const [firstToken, secondToken, thirdToken] = tokens;
    assert.ok(firstToken && secondToken && thirdToken);

    const first = await submitAppRequest(
      firstToken,
      appPayload({ reason: undefined }),
      '198.51.100.31'
    );
    assert.equal(first.status, 200);
    const requestId = String(first.body?.requestId);
    const readRow = async (): Promise<{ reason: string | null; requestCount: number }> => {
      const rows = await db
        .select()
        .from(classroomAppRequests)
        .where(eq(classroomAppRequests.id, requestId));
      const row = rows[0];
      assert.ok(row);
      return { reason: row.reason ?? null, requestCount: row.requestCount };
    };
    assert.deepEqual(await readRow(), { reason: null, requestCount: 1 });

    const second = await submitAppRequest(
      secondToken,
      appPayload({ reason: 'Práctica 3' }),
      '198.51.100.32'
    );
    assert.equal(second.body?.requestId, requestId);
    assert.deepEqual(await readRow(), { reason: 'Práctica 3', requestCount: 2 });

    const third = await submitAppRequest(
      thirdToken,
      appPayload({ reason: 'Otro motivo' }),
      '198.51.100.33'
    );
    assert.equal(third.body?.requestId, requestId);
    assert.deepEqual(await readRow(), { reason: 'Práctica 3', requestCount: 3 });
  });

  void test('30 machines from the same IP do not share a 429 and aggregate into one request', async () => {
    const suffix = `${Date.now().toString()}-${Math.random().toString(36).slice(2, 8)}`;
    const classroomId = await createFixtureClassroom({ name: `app-focus2-${suffix}` });
    const tokens: string[] = [];
    for (let index = 0; index < 30; index += 1) {
      const hostname = `app-focus2-${suffix}-${index.toString()}`;
      const machine = await classroomStorage.registerMachine({ hostname, classroomId });
      const token = generateMachineToken();
      await classroomStorage.setMachineDownloadTokenHash(machine.id, hashMachineToken(token));
      tokens.push(token);
    }

    const responses = await Promise.all(
      tokens.map((token) => submitAppRequest(token, appPayload(), '203.0.113.50'))
    );
    assert.equal(
      responses.some((response) => response.status === 429),
      false
    );
    assert.equal(
      responses.every((response) => response.status === 200),
      true
    );
    const requestId = responses[0]?.body?.requestId;
    assert.equal(typeof requestId, 'string');
    assert.equal(
      responses.every((response) => response.body?.requestId === requestId),
      true
    );

    const rows = await db
      .select()
      .from(classroomAppRequests)
      .where(eq(classroomAppRequests.id, String(requestId)));
    assert.equal(rows.length, 1);
    const row = rows[0];
    assert.ok(row);
    assert.equal(row.requestCount, 30);
    assert.equal(row.machineHostnames.length, 30);
    assert.equal(new Set(row.machineHostnames).size, 30);
  });

  void test('the sixth POST in a minute with the same token returns 429 APP_REQUEST_RATE_LIMITED', async () => {
    const { token } = await createClassroomWithMachine('app-limit');
    const statuses: number[] = [];
    let lastBody: Record<string, unknown> | null = null;
    for (let index = 0; index < 6; index += 1) {
      const response = await submitAppRequest(token, appPayload(), `198.51.101.${String(index)}`);
      statuses.push(response.status);
      lastBody = response.body;
    }
    assert.deepEqual(statuses.slice(0, 5), [200, 200, 200, 200, 200]);
    assert.equal(statuses[5], 429);
    assert.equal(lastBody?.code, 'APP_REQUEST_RATE_LIMITED');
  });

  void test('client-config returns empty appControl for a classroom without approved apps', async () => {
    const { token } = await createClassroomWithMachine('app-empty-config');
    const response = await apiRequest('/api/machines/client-config', { token });
    assert.equal(response.status, 200);
    assert.deepEqual(response.body?.appControl, { approvedApplications: [] });
    assert.deepEqual(response.body.branding, { name: null, iconPath: null });
  });

  void test('client-config returns the configured brand name', async () => {
    const { token } = await createClassroomWithMachine('app-brand-config');
    const originalConfig = config;
    try {
      setConfigForTests({
        ...originalConfig,
        brandName: 'Example School',
        brandIconPath: '/brand/example.ico',
      });
      const response = await apiRequest('/api/machines/client-config', { token });
      assert.equal(response.status, 200);
      assert.deepEqual(response.body?.branding, {
        name: 'Example School',
        iconPath: '/brand/example.ico',
      });
    } finally {
      setConfigForTests(originalConfig);
    }
  });

  void test('client-config includes approved apps with exact Unicode and no private data', async () => {
    const { classroomId, token } = await createClassroomWithMachine('app-config');
    const publisherName = 'O=EXAMPLE® CORPORACIÓN, C=ES';
    const productName = 'APLICACIÓN ÑANDÚ™';
    await db.insert(classroomApprovedApps).values({
      id: `app-config-${Date.now().toString()}`,
      classroomId,
      publisherName,
      productName,
      approvedBy: 'teacher@example.com',
    });
    await db.insert(classroomAppRequests).values({
      id: `appreq-config-${Date.now().toString()}`,
      classroomId,
      publisherName,
      productName,
      displayName: 'Aplicación',
      sampleBinary: 'app.exe',
      machineHostnames: ['secret-hostname-should-not-leak'],
    });

    const response = await apiRequest('/api/machines/client-config', { token });
    assert.equal(response.status, 200);
    assert.deepEqual(
      Object.keys(response.body ?? {}).sort(),
      [
        'appControl',
        'branding',
        'captivePortalDomains',
        'requestToken',
        'success',
        'vmInternet',
      ].sort()
    );
    assert.deepEqual(Object.keys(response.body?.vmInternet as object).sort(), [
      'allowedUntil',
      'blocked',
    ]);
    const appControl = response.body?.appControl as Record<string, unknown>;
    assert.deepEqual(Object.keys(appControl), ['approvedApplications']);
    const apps = appControl.approvedApplications as Record<string, unknown>[];
    assert.deepEqual(apps, [{ publisherName, productName }]);
    assert.equal(JSON.stringify(response.body).includes('secret-hostname-should-not-leak'), false);
    assert.equal(JSON.stringify(response.body).includes('app.exe'), false);
  });
});
