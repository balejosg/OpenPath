import assert from 'node:assert/strict';
import { after, before, beforeEach, describe, mock, test } from 'node:test';
import { eq } from 'drizzle-orm';

import { db, classroomApprovedApps, classrooms, users, whitelistGroups } from '../src/db/index.js';
import { createFixtureClassroom } from './fixtures.js';
import { resetDb } from './test-utils.js';
import * as classroomStorage from '../src/lib/classroom-storage.js';
import { submitClassroomAppRequest } from '@openpath/domain-db/classroom-apps';
import type { JWTPayload } from '../src/types/index.js';
import {
  approveClassroomAppRequestForUser,
  classroomAppEvents,
  listClassroomAppRequestsForUser,
  listClassroomApprovedAppsForUser,
  rejectClassroomAppRequestForUser,
  removeClassroomApprovedAppForUser,
} from '../src/services/classroom-apps.service.js';

const GROUP_ID = 'classroom-apps-service-group';
const PUBLISHER = 'O=MICROSOFT CORPORATION, L=REDMOND, S=WASHINGTON, C=US';
const VSCODE_PRODUCT = 'VISUAL STUDIO CODE';

function makeUser(overrides: Partial<JWTPayload> = {}): JWTPayload {
  return {
    sub: 'teacher-1',
    email: 'teacher@example.com',
    name: 'Teacher',
    roles: [{ role: 'teacher', groupIds: [GROUP_ID] }],
    type: 'access',
    iat: 1,
    exp: 9999999999,
    ...overrides,
  };
}

function makeAdmin(overrides: Partial<JWTPayload> = {}): JWTPayload {
  return makeUser({
    sub: 'admin-1',
    email: 'admin@example.com',
    roles: [{ role: 'admin', groupIds: [] }],
    ...overrides,
  });
}

async function createClassroomWithMachines(
  prefix: string,
  hostnames: string[] = ['pc01', 'pc02'],
  groupId: string | null = GROUP_ID
): Promise<string> {
  const suffix = `${Date.now().toString()}-${Math.random().toString(36).slice(2, 8)}`;
  const classroomId = await createFixtureClassroom({
    name: `${prefix}-${suffix}`,
    groupId,
  });
  for (const hostname of hostnames) {
    await classroomStorage.registerMachine({
      hostname: `${prefix}-${suffix}-${hostname}`,
      classroomId,
    });
  }
  return classroomId;
}

async function submitRequest(
  classroomId: string,
  overrides: {
    productName?: string;
    publisherName?: string;
    machineHostname?: string;
  } = {}
): Promise<string> {
  const result = await submitClassroomAppRequest(db, {
    classroomId,
    machineHostname: overrides.machineHostname ?? 'pc01',
    publisherName: overrides.publisherName ?? PUBLISHER,
    productName: overrides.productName ?? VSCODE_PRODUCT,
    displayName: 'Visual Studio Code',
    sampleBinary: 'Code.exe',
  });
  assert.ok(result.requestId);
  return result.requestId;
}

before(async () => {
  await resetDb();
});

beforeEach(async () => {
  await resetDb();
});

after(async () => {
  await resetDb();
});

void describe('classroom apps user service', () => {
  void test('approving notifies every classroom machine even though the group does not change', async () => {
    const classroomId = await createClassroomWithMachines('apps-approve');
    const requestId = await submitRequest(classroomId);
    const before = await db
      .select({ activeGroupId: classrooms.activeGroupId })
      .from(classrooms)
      .where(eq(classrooms.id, classroomId));
    const calls: string[][] = [];
    const spy = mock.method(classroomAppEvents, 'notifyMachinesRefresh', (hostnames: string[]) => {
      calls.push([...hostnames]);
      return Promise.resolve();
    });

    try {
      const result = await approveClassroomAppRequestForUser(makeUser(), requestId);
      assert.ok(result.ok);
      assert.equal(result.data.approvedBy, 'teacher@example.com');
      assert.equal(result.data.productName, VSCODE_PRODUCT);
      assert.equal(result.data.publisherOrganization, 'MICROSOFT CORPORATION');
      assert.equal(result.data.interpreterWarning, true);
      assert.equal(calls.length, 1);
      const firstCall = calls[0];
      assert.ok(firstCall);
      assert.equal(firstCall.length, 2);
      assert.equal(
        firstCall.some((hostname) => hostname.startsWith('apps-approve-')),
        true
      );
      const after = await db
        .select({ activeGroupId: classrooms.activeGroupId })
        .from(classrooms)
        .where(eq(classrooms.id, classroomId));
      assert.equal(after[0]?.activeGroupId, before[0]?.activeGroupId);
    } finally {
      spy.mock.restore();
    }
  });

  void test('removing notifies machines, rejecting does not notify', async () => {
    const classroomId = await createClassroomWithMachines('apps-mutate');
    const requestId = await submitRequest(classroomId);
    const approved = await approveClassroomAppRequestForUser(makeUser(), requestId);
    assert.ok(approved.ok);
    const approvedId = approved.data.id;

    const rejectedRequestId = await submitRequest(classroomId, {
      productName: 'WINDOWS TERMINAL',
      machineHostname: 'pc02',
    });
    const calls: string[][] = [];
    const spy = mock.method(classroomAppEvents, 'notifyMachinesRefresh', (hostnames: string[]) => {
      calls.push([...hostnames]);
      return Promise.resolve();
    });

    try {
      const rejected = await rejectClassroomAppRequestForUser(makeUser(), {
        requestId: rejectedRequestId,
        note: 'No hace falta',
      });
      assert.ok(rejected.ok);
      assert.deepEqual(rejected.data, { ok: true });
      assert.equal(calls.length, 0);

      const removed = await removeClassroomApprovedAppForUser(makeUser(), approvedId);
      assert.ok(removed.ok);
      assert.deepEqual(removed.data, { ok: true });
      assert.equal(calls.length, 1);
      const removeCall = calls[0];
      assert.ok(removeCall);
      assert.equal(removeCall.length, 2);

      const remaining = await db
        .select()
        .from(classroomApprovedApps)
        .where(eq(classroomApprovedApps.id, approvedId));
      assert.equal(remaining.length, 0);
    } finally {
      spy.mock.restore();
    }
  });

  void test('an admin can remove an app from a free classroom without a default group', async () => {
    const suffix = `${Date.now().toString()}-${Math.random().toString(36).slice(2, 8)}`;
    const classroomId = await createFixtureClassroom({
      name: `apps-free-${suffix}`,
      groupId: null,
    });
    const requestId = await submitRequest(classroomId);
    const approved = await approveClassroomAppRequestForUser(makeAdmin(), requestId);
    assert.ok(approved.ok);
    const approvedId = approved.data.id;

    const spy = mock.method(classroomAppEvents, 'notifyMachinesRefresh', () => Promise.resolve());
    try {
      const removed = await removeClassroomApprovedAppForUser(makeAdmin(), approvedId);
      assert.equal(removed.ok, true);
    } finally {
      spy.mock.restore();
    }
  });

  void test('listAppRequests derives publisherOrganization and interpreterWarning', async () => {
    const classroomId = await createClassroomWithMachines('apps-list', []);
    await submitRequest(classroomId, { productName: 'WINDOWS TERMINAL' });

    const listed = await listClassroomAppRequestsForUser(makeUser(), { classroomId });
    assert.ok(listed.ok);
    assert.equal(listed.data.length, 1);
    const listedRequest = listed.data[0];
    assert.ok(listedRequest);
    assert.equal(listedRequest.publisherOrganization, 'MICROSOFT CORPORATION');
    assert.equal(listedRequest.interpreterWarning, true);
    assert.equal(listedRequest.productName, 'WINDOWS TERMINAL');

    const approved = await listClassroomApprovedAppsForUser(makeUser(), classroomId);
    assert.ok(approved.ok);
    assert.deepEqual(approved.data, []);
  });

  void test('listAppRequests own scope only returns classrooms in groups owned by the admin', async () => {
    const admin = makeAdmin();
    await db.insert(users).values({
      id: admin.sub,
      email: admin.email,
      name: admin.name,
      passwordHash: 'hashed-password',
      isActive: true,
    });

    const ownedGroupId = `classroom-apps-owned-${Date.now().toString()}`;
    const otherGroupId = `classroom-apps-other-${Date.now().toString()}`;
    const ownedClassroomId = await createClassroomWithMachines('apps-owned', [], ownedGroupId);
    const otherClassroomId = await createClassroomWithMachines('apps-other', [], otherGroupId);
    await db
      .update(whitelistGroups)
      .set({ ownerUserId: admin.sub })
      .where(eq(whitelistGroups.id, ownedGroupId));
    await submitRequest(ownedClassroomId);
    await submitRequest(otherClassroomId);

    const allListed = await listClassroomAppRequestsForUser(admin, { status: 'pending' });
    assert.ok(allListed.ok);
    assert.equal(allListed.data.length, 2);

    const ownListed = await listClassroomAppRequestsForUser(admin, {
      status: 'pending',
      scope: 'own',
    });
    assert.ok(ownListed.ok);
    assert.deepEqual(
      ownListed.data.map((request) => request.classroomId),
      [ownedClassroomId]
    );
  });
});
