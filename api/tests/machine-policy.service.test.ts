import assert from 'node:assert/strict';
import { after, before, beforeEach, describe, test } from 'node:test';

process.env.NODE_ENV = 'test';
process.env.JWT_SECRET = 'test-jwt-secret';

const { db, machines, whitelistRules } = await import('../src/db/index.js');
const { eq } = await import('drizzle-orm');
const { resetDb } = await import('./test-utils.js');
const { createFixtureClassroom } = await import('./fixtures.js');
const { hashMachineToken } = await import('../src/lib/machine-download-token.js');
const classroomStorage = await import('../src/lib/classroom-storage.js');
const { FAIL_OPEN_RESPONSE, resolveMachineEventsAccess, resolveMachineWhitelist } =
  await import('../src/services/machine-policy.service.js');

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

  await test('requires a machine token to open an events stream', async () => {
    const result = await resolveMachineEventsAccess({});

    assert.deepEqual(result, {
      ok: false,
      error: {
        code: 'UNAUTHORIZED',
        message: 'Machine token required (Authorization: Bearer or query param)',
      },
    });
  });
});
