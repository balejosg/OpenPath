import { after, describe, mock, test } from 'node:test';
import assert from 'node:assert/strict';
import { once } from 'node:events';
import type { AddressInfo } from 'node:net';

import { captureLogLines, linesOf, type LogLine } from './helpers/log-capture.js';

process.env.NODE_ENV = 'test';
process.env.JWT_SECRET = 'request-log-trpc-test-secret';

const { createApp } = await import('../src/app.js');
const { loadConfig, setConfigForTests } = await import('../src/config.js');
const auth = await import('../src/lib/auth.js');
const { db, users } = await import('../src/db/index.js');
const { default: HealthcheckService } = await import('../src/services/healthcheck.service.js');

const config = loadConfig({ ...process.env, ENABLE_SWAGGER: 'false' });
setConfigForTests(config);
const { app } = await createApp(config);
const server = app.listen(0, '127.0.0.1');
await once(server, 'listening');
const base = `http://127.0.0.1:${String((server.address() as AddressInfo).port)}`;

after(() => {
  server.closeAllConnections();
  server.close();
});

async function call(url: string, init?: RequestInit): Promise<{ output: string; line: LogLine }> {
  const output = await captureLogLines(async () => {
    const response = await fetch(`${base}${url}`, init);
    await response.arrayBuffer();
    await new Promise((resolve) => setTimeout(resolve, 50));
  });
  const lines = linesOf(output, 'HTTP request completed');
  assert.equal(lines.length, 1, output);
  const [line] = lines;
  assert.ok(line);
  return { output, line };
}

const recorded = (line: LogLine): unknown[] => [line['trpc.procedures'], line['trpc.result_codes']];

const batch = (procedures: string): string =>
  `/trpc/${procedures}?batch=1&input=${encodeURIComponent('{}')}`;

async function ensureLogUser(id: string): Promise<void> {
  await db
    .insert(users)
    .values({
      id,
      email: `${id}@school.example`,
      name: 'Log User',
      passwordHash: 'placeholder',
      isActive: true,
      emailVerified: true,
    })
    .onConflictDoUpdate({
      target: users.id,
      set: {
        email: `${id}@school.example`,
        name: 'Log User',
        passwordHash: 'placeholder',
        googleId: null,
        isActive: true,
        emailVerified: true,
      },
    });
}

function bearer(role: 'admin' | 'teacher' | null): Record<string, string> {
  const id = `log-user-${role ?? 'none'}`;
  const { accessToken } = auth.generateTokens(
    {
      id,
      email: `${id}@school.example`,
      name: 'Log User',
      passwordHash: 'placeholder',
      googleId: undefined,
      createdAt: new Date().toISOString(),
      updatedAt: new Date().toISOString(),
      isActive: true,
      emailVerified: true,
    },
    role === null ? [] : [{ role, groupIds: [] }]
  );
  return { authorization: `Bearer ${accessToken}` };
}

await Promise.all([
  ensureLogUser('log-user-admin'),
  ensureLogUser('log-user-teacher'),
  ensureLogUser('log-user-none'),
]);

await describe('tRPC calls on the request line', async () => {
  await test('lists every call of a batch with its code, in the order asked', async () => {
    const { line } = await call(batch('healthcheck.live,healthcheck.systemInfo,nope.nothing'));
    assert.deepEqual(recorded(line), [
      'healthcheck.live,healthcheck.systemInfo,unknown',
      'OK,NOT_FOUND,NOT_FOUND',
    ]);
    assert.equal(line['http.route'], '/trpc/:procedure');

    const reversed = await call(batch('nope.nothing,healthcheck.live'));
    assert.deepEqual(recorded(reversed.line), ['unknown,healthcheck.live', 'NOT_FOUND,OK']);
  });

  await test('says what was wrong with a refused input, without repeating it', async () => {
    const { line, output } = await call('/trpc/auth.login', {
      method: 'POST',
      headers: { 'content-type': 'application/json' },
      body: JSON.stringify({ email: 'not an address' }),
    });

    assert.deepEqual(recorded(line), ['auth.login', 'BAD_REQUEST']);
    const [detail, ...others] = linesOf(output, 'tRPC request failed');
    assert.equal(others.length, 0);
    assert.ok(detail);
    assert.equal(detail.level, 'warn');
    assert.match(String(detail.error), /email/);
    assert.doesNotMatch(JSON.stringify(detail), /not an address/);
  });

  await test('records a refused authentication', async () => {
    const { line } = await call('/trpc/users.list');
    assert.deepEqual(recorded(line), ['users.list', 'UNAUTHORIZED']);
    assert.equal(line['user.id'], undefined);
  });

  await test('names a teacher or an admin, and nobody else', async () => {
    for (const role of ['teacher', 'admin'] as const) {
      const { line } = await call('/trpc/healthcheck.live', { headers: bearer(role) });
      assert.deepEqual([line['user.id'], line['user.role']], [`log-user-${role}`, role]);
    }

    const { line, output } = await call('/trpc/healthcheck.live', { headers: bearer(null) });
    assert.deepEqual([line['user.id'], line['user.role']], [undefined, undefined]);
    assert.doesNotMatch(output, /school\.example/);
  });

  await test('names the user of a REST route too', async () => {
    const { line } = await call('/api/enroll/no-such-classroom/ticket', {
      method: 'POST',
      headers: bearer('teacher'),
    });
    assert.deepEqual([line['user.id'], line['user.role']], ['log-user-teacher', 'teacher']);
  });

  await test('logs a refused classroom change without its values', async () => {
    const name = `room-${String(Date.now())}`;
    const post = (procedure: string, body: unknown): Promise<{ output: string; line: LogLine }> =>
      call(`/trpc/${procedure}`, {
        method: 'POST',
        headers: { ...bearer('admin'), 'content-type': 'application/json' },
        body: JSON.stringify(body),
      });
    await post('classrooms.create', { name, displayName: name });

    const again = await post('classrooms.create', { name, displayName: 'Pupils of Somebody' });
    const [created] = linesOf(again.output, 'classrooms.create error');
    assert.deepEqual(created?.changedFields, ['name', 'displayName'], again.output);
    assert.doesNotMatch(JSON.stringify(created), /Pupils of Somebody/);

    const bad = await post('classrooms.update', {
      id: 'some-classroom',
      displayName: 'Pupils of Somebody',
      captivePortalDomains: ['not a domain'],
    });
    const [updated] = linesOf(bad.output, 'classrooms.update error');
    assert.equal(updated?.['openpath.classroom.id'], undefined);
    assert.equal(updated?.id, 'some-classroom', bad.output);
    assert.deepEqual(updated.changedFields, ['displayName', 'captivePortalDomains']);
    assert.doesNotMatch(JSON.stringify(updated), /Pupils of Somebody/);
  });

  await test('says where an internal failure comes from', async () => {
    mock.method(HealthcheckService, 'getReadinessStatus', () =>
      Promise.reject(
        Object.assign(new Error('connect to db.school.example refused'), { code: 'ECONNREFUSED' })
      )
    );
    try {
      const { line, output } = await call('/trpc/healthcheck.ready');
      const [failure, ...others] = linesOf(output, 'tRPC request failed');
      assert.equal(others.length, 0);
      assert.ok(failure);

      for (const entry of [line, failure]) {
        assert.equal(entry.level, 'error');
        assert.equal(entry['error.type'], 'ECONNREFUSED');
        assert.equal(entry['code.file.path'], 'api/tests/request-log-trpc.test.ts');
        assert.equal(typeof entry['code.line.number'], 'number');
      }
      assert.deepEqual(recorded(line), ['healthcheck.ready', 'INTERNAL_SERVER_ERROR']);
      // The message and the stack stay on the error line.
      assert.match(String(failure.stack), /connect to db/);
      assert.equal(line.error, undefined);
    } finally {
      mock.restoreAll();
    }
  });
});
