import assert from 'node:assert/strict';
import { after, beforeEach, describe, mock, test } from 'node:test';
import { eq } from 'drizzle-orm';

import { db, classrooms, machines } from '../src/db/index.js';
import { createFixtureClassroom, ensureWhitelistGroup } from './fixtures.js';
import { resetDb } from './test-utils.js';
import * as classroomStorage from '../src/lib/classroom-storage.js';
import type { JWTPayload } from '../src/types/index.js';
import { classroomAppEvents } from '../src/services/classroom-apps.service.js';
import { resolveMachineClientConfig } from '../src/services/machine-policy.service.js';
import { hashMachineToken } from '../src/lib/machine-download-token.js';
import {
  allowVmInternetForUser,
  blockVmInternetForUser,
  getVmInternetForUser,
  setVmInternetDefaultForUser,
} from '../src/services/classroom-vm-internet.service.js';

const GROUP_ID = 'vm-internet-group';
const OTHER_GROUP_ID = 'vm-internet-other-group';

function makeUser(groupIds: string[] = [GROUP_ID, OTHER_GROUP_ID]): JWTPayload {
  return {
    sub: 'teacher-1',
    email: 'teacher@example.com',
    name: 'Teacher',
    roles: [{ role: 'teacher', groupIds }],
    type: 'access',
    iat: 1,
    exp: 9999999999,
  };
}

function makeAdmin(): JWTPayload {
  return { ...makeUser(), sub: 'admin-1', roles: [{ role: 'admin', groupIds: [] }] };
}

async function createClassroom(groupId: string | null = GROUP_ID): Promise<string> {
  const suffix = `${Date.now().toString()}-${Math.random().toString(36).slice(2, 8)}`;
  return createFixtureClassroom({ name: `vm-internet-${suffix}`, groupId });
}

async function addMachine(
  classroomId: string,
  hostname: string,
  posture?: string
): Promise<string> {
  const machine = await classroomStorage.registerMachine({ hostname, classroomId });
  if (posture !== undefined) {
    await db
      .update(machines)
      .set({ configPosture: { vmInternet: posture } })
      .where(eq(machines.id, machine.id));
  }
  return machine.id;
}

async function readClientConfig(classroomId: string): Promise<unknown> {
  const hostname = `vm-config-${Math.random().toString(36).slice(2, 8)}`;
  const machineId = await addMachine(classroomId, hostname);
  const tokenHash = hashMachineToken(`token-${hostname}`);
  await classroomStorage.setMachineDownloadTokenHash(machineId, tokenHash);
  const machine = await classroomStorage.getMachineByDownloadTokenHash(tokenHash);
  assert.ok(machine);
  const result = await resolveMachineClientConfig(machine);
  assert.ok(result.ok);
  return result.data.vmInternet;
}

async function captureRefreshes(run: () => Promise<void>): Promise<string[][]> {
  const calls: string[][] = [];
  const spy = mock.method(classroomAppEvents, 'notifyMachinesRefresh', (hostnames: string[]) => {
    calls.push([...hostnames]);
    return Promise.resolve();
  });
  try {
    await run();
  } finally {
    spy.mock.restore();
  }
  return calls;
}

beforeEach(async () => {
  await resetDb();
});

after(async () => {
  await resetDb();
});

void describe('classroom VM internet service', () => {
  void test('a classroom row without the new values is blocked and delivered as blocked', async () => {
    const classroomId = await createClassroom();

    const status = await getVmInternetForUser(makeUser(), classroomId);

    assert.ok(status.ok);
    assert.deepEqual(status.data, {
      classroomId,
      blockedByDefault: true,
      allowedUntil: null,
      effective: 'blocked',
      classActive: true,
      classEndAvailable: true,
      machines: {
        total: 0,
        blocked: 0,
        allowed: 0,
        withoutVirtualBox: 0,
        pending: [],
        failed: [],
        unconfirmed: 0,
      },
    });
    assert.deepEqual(await readClientConfig(classroomId), { blocked: true, allowedUntil: null });
  });

  void test('allowing and blocking change the delivered config and notify machines', async () => {
    const classroomId = await createClassroom();
    await addMachine(classroomId, 'vm-notify-pc');
    let allowedUntil: string | null = null;

    const allowCalls = await captureRefreshes(async () => {
      const allowed = await allowVmInternetForUser(makeUser(), { classroomId, duration: '1h' });
      assert.ok(allowed.ok);
      assert.equal(allowed.data.effective, 'allowed');
      allowedUntil = allowed.data.allowedUntil;
      assert.match(allowed.data.allowedUntil ?? '', /T.*Z$/);
    });
    assert.deepEqual(allowCalls, [['vm-notify-pc']]);
    assert.deepEqual(await readClientConfig(classroomId), { blocked: true, allowedUntil });

    const blockCalls = await captureRefreshes(async () => {
      const blocked = await blockVmInternetForUser(makeUser(), classroomId);
      assert.ok(blocked.ok);
      assert.equal(blocked.data.effective, 'blocked');
      assert.equal(blocked.data.allowedUntil, null);
    });
    assert.equal(blockCalls.length, 1);
  });

  void test('an expired permission is delivered as allowedUntil null', async () => {
    const classroomId = await createClassroom();
    await db
      .update(classrooms)
      .set({ vmInternetAllowedUntil: new Date(Date.now() - 1000) })
      .where(eq(classrooms.id, classroomId));

    assert.deepEqual(await readClientConfig(classroomId), { blocked: true, allowedUntil: null });
  });

  void test('a class permission stops when the classroom changes group', async () => {
    const classroomId = await createClassroom();
    const allowed = await allowVmInternetForUser(makeUser(), { classroomId, duration: 'class' });
    assert.ok(allowed.ok);
    assert.equal(allowed.data.effective, 'allowed');

    await ensureWhitelistGroup(OTHER_GROUP_ID);
    await db
      .update(classrooms)
      .set({ activeGroupId: OTHER_GROUP_ID })
      .where(eq(classrooms.id, classroomId));

    assert.deepEqual(await readClientConfig(classroomId), { blocked: true, allowedUntil: null });
  });

  void test('class duration without a class is rejected and does not notify', async () => {
    const classroomId = await createClassroom(null);

    const calls = await captureRefreshes(async () => {
      const result = await allowVmInternetForUser(makeAdmin(), { classroomId, duration: 'class' });
      assert.deepEqual(result, {
        ok: false,
        error: { code: 'BAD_REQUEST', message: 'CLASS_DURATION_UNAVAILABLE' },
      });
    });

    assert.equal(calls.length, 0);
    const status = await getVmInternetForUser(makeAdmin(), classroomId);
    assert.ok(status.ok);
    assert.equal(status.data.classActive, false);
    assert.equal(status.data.classEndAvailable, false);
  });

  void test('changing the default notifies machines and changes the delivered config', async () => {
    const classroomId = await createClassroom();
    await addMachine(classroomId, 'vm-default-pc');

    const calls = await captureRefreshes(async () => {
      const result = await setVmInternetDefaultForUser(makeAdmin(), {
        classroomId,
        blocked: false,
      });
      assert.ok(result.ok);
      assert.equal(result.data.blockedByDefault, false);
      assert.equal(result.data.effective, 'allowed');
    });

    assert.equal(calls.length, 1);
    assert.deepEqual(await readClientConfig(classroomId), { blocked: false, allowedUntil: null });
  });

  void test('every machine is counted in exactly one bucket', async () => {
    const classroomId = await createClassroom();
    const postures = [
      'blocked',
      'blocked',
      'allowed',
      'none',
      'pending',
      'failed',
      undefined,
      'odd',
    ];
    for (const [index, posture] of postures.entries()) {
      await addMachine(classroomId, `vm-bucket-${index.toString()}`, posture);
    }

    const status = await getVmInternetForUser(makeUser(), classroomId);

    assert.ok(status.ok);
    assert.deepEqual(status.data.machines, {
      total: 8,
      blocked: 2,
      allowed: 1,
      withoutVirtualBox: 1,
      pending: ['vm-bucket-4'],
      failed: ['vm-bucket-5'],
      unconfirmed: 2,
    });
  });

  void test('a teacher without access to the classroom is forbidden everywhere', async () => {
    const classroomId = await createClassroom();
    const outsider = makeUser(['unrelated-group']);

    const calls = await captureRefreshes(async () => {
      for (const result of [
        await getVmInternetForUser(outsider, classroomId),
        await allowVmInternetForUser(outsider, { classroomId, duration: '1h' }),
        await blockVmInternetForUser(outsider, classroomId),
        await setVmInternetDefaultForUser(outsider, { classroomId, blocked: false }),
      ]) {
        assert.ok(!result.ok);
        assert.equal(result.error.code, 'FORBIDDEN');
      }
    });

    assert.equal(calls.length, 0);
  });
});
