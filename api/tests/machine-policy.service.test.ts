import assert from 'node:assert/strict';
import { after, before, beforeEach, describe, test } from 'node:test';

process.env.NODE_ENV = 'test';
process.env.JWT_SECRET = 'test-jwt-secret';

const { db, machines, whitelistRules } = await import('../src/db/index.js');
const { eq } = await import('drizzle-orm');
const { resetDb } = await import('./test-utils.js');
const { createFixtureClassroom } = await import('./fixtures.js');
const { createUnknownMachineTokenReporter, hashMachineToken } =
  await import('../src/lib/machine-download-token.js');
const classroomStorage = await import('../src/lib/classroom-storage.js');
const { createMachineRequestToken } = await import('../src/lib/machine-request-token.js');
const { getGroupWhitelistCacheStats, resetGroupWhitelistCacheForTests } =
  await import('../src/lib/group-whitelist-snapshot.js');
const {
  FAIL_OPEN_RESPONSE,
  resolveMachineClientConfig,
  resolveMachineEventsAccess,
  resolveMachineWhitelist,
} = await import('../src/services/machine-policy.service.js');

async function createMachineToken(params: {
  groupId: string;
  hostname: string;
  classroomName: string;
}): Promise<{ machineId: string; token: string }> {
  const classroomId = await createFixtureClassroom({
    name: params.classroomName,
    groupId: params.groupId,
  });
  const machine = await classroomStorage.registerMachine({
    hostname: params.hostname,
    classroomId,
  });
  const token = `token-${params.hostname}`;
  await classroomStorage.setMachineDownloadTokenHash(machine.id, hashMachineToken(token));
  await db.insert(whitelistRules).values({
    id: `rule-${params.hostname}`,
    groupId: params.groupId,
    type: 'whitelist',
    value: `${params.hostname}.example.com`,
  });
  return { machineId: machine.id, token };
}

async function readLastSeen(machineId: string): Promise<Date | null> {
  const [row] = await db
    .select({ lastSeen: machines.lastSeen })
    .from(machines)
    .where(eq(machines.id, machineId));
  return row?.lastSeen ?? null;
}

await describe('machine policy service', async () => {
  before(async () => {
    await resetDb();
  });

  beforeEach(async () => {
    await resetDb();
    resetGroupWhitelistCacheForTests();
  });

  after(async () => {
    await resetDb();
  });

  await test('fails open when the machine token is missing', async () => {
    const result = await resolveMachineWhitelist(
      undefined,
      new Date('2026-04-14T12:00:00Z'),
      undefined
    );

    assert.deepEqual(result, {
      kind: 'content',
      body: FAIL_OPEN_RESPONSE,
      cacheControl: 'no-store, max-age=0',
      pragma: 'no-cache',
    });
  });

  await test('a repeating or random client cannot flood the unknown token log', () => {
    const lines: Record<string, unknown>[] = [];
    let now = 0;
    const report = createUnknownMachineTokenReporter({
      warn: (_message, meta) => lines.push(meta),
      now: () => now,
      windowMs: 1000,
      maxPerWindow: 3,
    });

    for (let attempt = 0; attempt < 50; attempt += 1) {
      report('repeated');
    }
    assert.deepEqual(lines, [{ tokenHash: 'repeated' }]);

    for (let attempt = 0; attempt < 50; attempt += 1) {
      report(`random-${attempt.toString()}`);
    }
    assert.deepEqual(lines.slice(1), [
      { tokenHash: 'random-0' },
      { tokenHash: 'random-1' },
      { maxPerWindow: 3 },
    ]);

    now = 1000;
    report('repeated');
    assert.deepEqual(lines.slice(4), [{ suppressed: 48 }, { tokenHash: 'repeated' }]);
  });

  await test('serves the group list when recording last_seen throws', async () => {
    const { token } = await createMachineToken({
      groupId: 'policy-last-seen-group',
      hostname: 'policy-last-seen-pc',
      classroomName: 'Policy Last Seen Classroom',
    });

    const result = await resolveMachineWhitelist(
      token,
      new Date('2026-12-11T12:00:00Z'),
      undefined,
      {
        onMachineSeen: () => Promise.reject(new Error('last_seen write failed')),
      }
    );

    assert.strictEqual(result.kind, 'content');
    assert.notStrictEqual(result.body, FAIL_OPEN_RESPONSE);
    assert.ok(result.body.includes('policy-last-seen-pc.example.com'));
    assert.ok(result.etag);
    assert.strictEqual(result.cacheControl, 'private, no-cache');
  });

  await test('does not touch a fresh last_seen', async () => {
    const { machineId, token } = await createMachineToken({
      groupId: 'policy-fresh-group',
      hostname: 'policy-fresh-pc',
      classroomName: 'Policy Fresh Classroom',
    });
    const fresh = new Date(Date.now() - 30_000);
    await db.update(machines).set({ lastSeen: fresh }).where(eq(machines.id, machineId));

    const result = await resolveMachineWhitelist(
      token,
      new Date('2026-12-11T12:00:00Z'),
      undefined
    );

    assert.strictEqual(result.kind, 'content');
    assert.strictEqual((await readLastSeen(machineId))?.getTime(), fresh.getTime());
  });

  await test('two machines of the same group share one fill', async () => {
    const groupId = 'policy-shared-group';
    const classroomId = await createFixtureClassroom({
      name: 'Policy Shared Classroom',
      groupId,
    });
    await db.insert(whitelistRules).values({
      id: 'rule-policy-shared',
      groupId,
      type: 'whitelist',
      value: 'shared.example.com',
    });

    const tokens: string[] = [];
    for (const hostname of ['policy-shared-a', 'policy-shared-b']) {
      const machine = await classroomStorage.registerMachine({ hostname, classroomId });
      const token = `token-${hostname}`;
      await classroomStorage.setMachineDownloadTokenHash(machine.id, hashMachineToken(token));
      tokens.push(token);
    }

    resetGroupWhitelistCacheForTests();
    const now = new Date('2026-12-11T12:00:00Z');
    const first = await resolveMachineWhitelist(tokens[0] ?? '', now, undefined);
    const second = await resolveMachineWhitelist(tokens[1] ?? '', now, undefined);

    assert.strictEqual(first.kind, 'content');
    assert.strictEqual(second.kind, 'content');
    assert.strictEqual(first.etag, second.etag);

    const stats = getGroupWhitelistCacheStats();
    assert.strictEqual(stats.fills, 1);
    assert.strictEqual(stats.hits, 1);
  });

  await test('304 does not fill', async () => {
    const { token } = await createMachineToken({
      groupId: 'policy-304-group',
      hostname: 'policy-304-pc',
      classroomName: 'Policy 304 Classroom',
    });
    const now = new Date('2026-12-11T12:00:00Z');

    const first = await resolveMachineWhitelist(token, now, undefined);
    assert.strictEqual(first.kind, 'content');
    const fillsAfterFirst = getGroupWhitelistCacheStats().fills;

    const notModified = await resolveMachineWhitelist(token, now, first.etag);

    assert.strictEqual(notModified.kind, 'not-modified');
    assert.strictEqual(notModified.etag, first.etag);
    assert.strictEqual(getGroupWhitelistCacheStats().fills, fillsAfterFirst);
    assert.strictEqual(getGroupWhitelistCacheStats().hits, 1);
  });

  await test('resolveMachineClientConfig includes appControl with an empty approved list', async () => {
    const { token } = await createMachineToken({
      groupId: 'policy-app-control-group',
      hostname: 'policy-app-control-pc',
      classroomName: 'Policy App Control Classroom',
    });
    const machine = await classroomStorage.getMachineByDownloadTokenHash(hashMachineToken(token));
    assert.ok(machine);

    const result = await resolveMachineClientConfig(machine);

    assert.ok(result.ok);
    assert.deepEqual(result.data.appControl, { approvedApplications: [] });
  });

  await test('client config of a machine without a token hash carries no request token', async () => {
    const { token } = await createMachineToken({
      groupId: 'policy-request-token-group',
      hostname: 'policy-request-token-pc',
      classroomName: 'Policy Request Token Classroom',
    });
    const machine = await classroomStorage.getMachineByDownloadTokenHash(hashMachineToken(token));
    assert.ok(machine);

    const enrolled = await resolveMachineClientConfig(machine);
    const unenrolled = await resolveMachineClientConfig({ ...machine, downloadTokenHash: null });

    assert.ok(enrolled.ok && unenrolled.ok);
    assert.equal(enrolled.data.requestToken, createMachineRequestToken(machine));
    assert.equal('requestToken' in unenrolled.data, false);
  });

  await test('requires a machine token to open an events stream', async () => {
    const result = await resolveMachineEventsAccess({});

    assert.deepEqual(result, {
      ok: false,
      error: {
        code: 'UNAUTHORIZED',
        message: 'Machine token required (Authorization: Bearer or query param)',
        reason: 'missing_machine_token',
      },
    });
  });
});
