import assert from 'node:assert/strict';
import { randomUUID } from 'node:crypto';
import { after, before, describe, test } from 'node:test';
import { and, eq, inArray } from 'drizzle-orm';

import {
  classrooms,
  db,
  machines,
  requests,
  users,
  whitelistGroups,
  whitelistRules,
} from '../src/db/index.js';
import type { JWTPayload } from '../src/lib/auth.js';
import * as classroomStorage from '../src/lib/classroom-storage.js';
import * as scheduleStorage from '../src/lib/schedule-storage.js';
import * as requestCommandService from '../src/services/request-command.service.js';
import * as requestQueryService from '../src/services/request-query.service.js';
import { resolveRequestClassContext } from '../src/services/request-approval-class-context.service.js';
import { registerRequestApiLifecycle } from './request-api-test-harness.js';
import { ensureWhitelistGroup } from './fixtures.js';

registerRequestApiLifecycle();

const adminUser: JWTPayload = {
  sub: 'class-context-admin',
  email: 'class-context-admin@example.test',
  name: 'Class Context Admin',
  roles: [{ role: 'admin', groupIds: [] }],
  type: 'access',
};

const cleanupClassroomIds: string[] = [];
const cleanupGroupIds: string[] = [];
const cleanupHostnames: string[] = [];
const cleanupRequestIds: string[] = [];
const cleanupUserIds: string[] = [];

async function createClassroom(input: {
  activeGroupId?: string | null;
  defaultGroupId?: string | null;
  displayName: string;
}): Promise<string> {
  const id = `classroom-${randomUUID().slice(0, 12)}`;
  await db.insert(classrooms).values({
    id,
    name: id,
    displayName: input.displayName,
    defaultGroupId: input.defaultGroupId ?? null,
    activeGroupId: input.activeGroupId ?? null,
  });
  cleanupClassroomIds.push(id);
  return id;
}

async function createMachine(classroomId: string): Promise<string> {
  const hostname = `host-${randomUUID().slice(0, 12)}.example.test`;
  await classroomStorage.registerMachine({ hostname, classroomId });
  cleanupHostnames.push(hostname);
  return hostname;
}

async function createGroupId(): Promise<string> {
  const groupId = `group-${randomUUID().slice(0, 12)}`;
  await ensureWhitelistGroup(groupId);
  cleanupGroupIds.push(groupId);
  return groupId;
}

async function createTeacherId(): Promise<string> {
  const id = `teacher-${randomUUID().slice(0, 12)}`;
  await db.insert(users).values({
    id,
    email: `${id}@example.test`,
    name: 'Class Context Teacher',
  });
  cleanupUserIds.push(id);
  return id;
}

void describe('request approval class context', () => {
  before(() => {
    // lifecycle registers the HTTP harness and default group
  });

  after(async () => {
    if (cleanupRequestIds.length > 0) {
      await db.delete(requests).where(inArray(requests.id, cleanupRequestIds));
    }
    if (cleanupHostnames.length > 0) {
      await db.delete(machines).where(inArray(machines.hostname, cleanupHostnames));
    }
    if (cleanupClassroomIds.length > 0) {
      await db.delete(classrooms).where(inArray(classrooms.id, cleanupClassroomIds));
    }
    if (cleanupGroupIds.length > 0) {
      await db.delete(whitelistRules).where(inArray(whitelistRules.groupId, cleanupGroupIds));
      await db.delete(whitelistGroups).where(inArray(whitelistGroups.id, cleanupGroupIds));
    }
    if (cleanupUserIds.length > 0) {
      await db.delete(users).where(inArray(users.id, cleanupUserIds));
    }
  });

  void test('resolves schedule source and end time from an active one-off class', async () => {
    const groupId = await createGroupId();
    const classroomId = await createClassroom({ displayName: 'Aula 3' });
    const hostname = await createMachine(classroomId);
    const teacherId = await createTeacherId();
    const quarterStart = new Date(Math.floor(Date.now() / (15 * 60_000)) * (15 * 60_000));
    const startAt = new Date(quarterStart.getTime() - 15 * 60_000);
    const endAt = new Date(quarterStart.getTime() + 15 * 60_000);
    await scheduleStorage.createOneOffSchedule({
      classroomId,
      teacherId,
      groupId,
      startAt,
      endAt,
    });
    const now = new Date();

    const context = await resolveRequestClassContext({ machineHostname: hostname }, now);
    assert.deepEqual(context, {
      classroomId,
      classroomDisplayName: 'Aula 3',
      groupId,
      source: 'schedule',
      scheduleEndsAt: endAt,
    });

    const created = await requestCommandService.createRequest({
      domain: `class-schedule-${randomUUID().slice(0, 10)}.example.test`,
      machineHostname: hostname,
      groupId,
      reason: 'Class schedule approval',
      requesterEmail: 'student@example.test',
    });
    assert.equal(created.ok, true);
    cleanupRequestIds.push(created.data.id);

    const approved = await requestCommandService.approveRequest(
      created.data.id,
      groupId,
      adminUser,
      { scope: 'host', unblock: false, duration: 'class' }
    );
    assert.equal(approved.ok, true);
    assert.equal(
      approved.data.resolutionNote,
      `Added to ${groupId}; Temporary until the class in Aula 3 ends`
    );

    const rows = await db
      .select()
      .from(whitelistRules)
      .where(
        and(eq(whitelistRules.groupId, groupId), eq(whitelistRules.value, created.data.domain))
      );
    assert.equal(rows.length, 1);
    const [row] = rows;
    assert.ok(row);
    assert.equal(row.expiresAt?.getTime(), endAt.getTime());
    assert.equal(row.boundClassroomId, classroomId);
    assert.equal(row.boundGroupSource, 'schedule');
  });

  void test('uses manual source with end-of-day expiry and reports availability in listRequests', async () => {
    const groupId = await createGroupId();
    const otherGroupId = await createGroupId();
    const classroomId = await createClassroom({
      activeGroupId: groupId,
      displayName: 'Aula Manual',
    });
    const hostname = await createMachine(classroomId);
    const noHostRequestId = `req-${randomUUID().slice(0, 12)}`;
    const mismatchRequestId = `req-${randomUUID().slice(0, 12)}`;
    const manualRequestId = `req-${randomUUID().slice(0, 12)}`;
    cleanupRequestIds.push(noHostRequestId, mismatchRequestId, manualRequestId);

    await db.insert(requests).values([
      {
        id: manualRequestId,
        domain: `manual-${randomUUID().slice(0, 10)}.example.test`,
        requesterEmail: 'student@example.test',
        groupId,
        machineHostname: hostname,
        status: 'pending',
      },
      {
        id: mismatchRequestId,
        domain: `mismatch-${randomUUID().slice(0, 10)}.example.test`,
        requesterEmail: 'student@example.test',
        groupId: otherGroupId,
        machineHostname: hostname,
        status: 'pending',
      },
      {
        id: noHostRequestId,
        domain: `nohost-${randomUUID().slice(0, 10)}.example.test`,
        requesterEmail: 'student@example.test',
        groupId,
        machineHostname: null,
        status: 'pending',
      },
    ]);

    const listed = await requestQueryService.listRequests(null, adminUser);
    const byId = new Map(listed.map((request) => [request.id, request]));
    assert.equal(byId.get(manualRequestId)?.classDurationAvailable, true);
    assert.equal(byId.get(mismatchRequestId)?.classDurationAvailable, false);
    assert.equal(byId.get(noHostRequestId)?.classDurationAvailable, false);
  });

  void test('rejects class duration for ended schedules and classrooms with another active group', async () => {
    const targetGroupId = await createGroupId();
    const otherGroupId = await createGroupId();
    const teacherId = await createTeacherId();

    const endedClassroomId = await createClassroom({ displayName: 'Aula Terminada' });
    const endedHost = await createMachine(endedClassroomId);
    const quarterStart = new Date(Math.floor(Date.now() / (15 * 60_000)) * (15 * 60_000));
    await scheduleStorage.createOneOffSchedule({
      classroomId: endedClassroomId,
      teacherId,
      groupId: targetGroupId,
      startAt: new Date(quarterStart.getTime() - 60 * 60_000),
      endAt: new Date(quarterStart.getTime() - 15 * 60_000),
    });

    const endedRequest = await requestCommandService.createRequest({
      domain: `ended-${randomUUID().slice(0, 10)}.example.test`,
      machineHostname: endedHost,
      groupId: targetGroupId,
      reason: 'Ended class rejection',
      requesterEmail: 'student@example.test',
    });
    assert.equal(endedRequest.ok, true);
    cleanupRequestIds.push(endedRequest.data.id);
    const endedApproval = await requestCommandService.approveRequest(
      endedRequest.data.id,
      targetGroupId,
      adminUser,
      { scope: 'host', unblock: false, duration: 'class' }
    );
    assert.deepEqual(endedApproval, {
      ok: false,
      error: {
        code: 'BAD_REQUEST',
        message: 'Class duration is not available for this request',
        reason: 'class_duration_unavailable',
      },
    });

    const otherClassroomId = await createClassroom({
      activeGroupId: otherGroupId,
      displayName: 'Aula Otro Grupo',
    });
    const otherHost = await createMachine(otherClassroomId);
    const otherRequest = await requestCommandService.createRequest({
      domain: `other-${randomUUID().slice(0, 10)}.example.test`,
      machineHostname: otherHost,
      groupId: targetGroupId,
      reason: 'Other group rejection',
      requesterEmail: 'student@example.test',
    });
    assert.equal(otherRequest.ok, true);
    cleanupRequestIds.push(otherRequest.data.id);
    const otherApproval = await requestCommandService.approveRequest(
      otherRequest.data.id,
      targetGroupId,
      adminUser,
      { scope: 'host', unblock: false, duration: 'class' }
    );
    assert.deepEqual(otherApproval, {
      ok: false,
      error: {
        code: 'BAD_REQUEST',
        message: 'Class duration is not available for this request',
        reason: 'class_duration_unavailable',
      },
    });

    const rows = await db
      .select()
      .from(whitelistRules)
      .where(inArray(whitelistRules.groupId, [targetGroupId]));
    assert.equal(rows.length, 0);
  });
});
