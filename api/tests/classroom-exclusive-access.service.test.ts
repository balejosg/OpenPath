import assert from 'node:assert/strict';
import { after, before, beforeEach, describe, test } from 'node:test';
import { TRPCError } from '@trpc/server';
import { eq, inArray } from 'drizzle-orm';

import {
  classrooms,
  closeConnection,
  db,
  machines,
  requests,
  roles,
  schedules,
  users,
  whitelistGroups,
} from '../src/db/index.js';
import type { JWTPayload } from '../src/lib/auth.js';
import { hasPendingRequest } from '../src/lib/request-storage-query.js';
import {
  ensureUserCanAccessClassroom,
  ensureUserCanEnrollClassroom,
} from '../src/services/classroom-access.service.js';
import {
  previewExclusiveTeacher,
  setExclusiveTeacher,
} from '../src/services/classroom-exclusive-access.service.js';
import { getClassroom, listClassrooms } from '../src/services/classroom-query.service.js';
import { approveRequest, rejectRequest } from '../src/services/request-command-review.service.js';
import {
  allowRequest,
  clearRequestHistory,
  restoreRequest,
  revokeRequest,
  setRequestDuration,
} from '../src/services/request-history.service.js';
import { getRequest, listRequests } from '../src/services/request-query.service.js';
import { getMySchedules } from '../src/services/schedule-query.service.js';
import { classroomsRouter } from '../src/trpc/routers/classrooms.js';
import type { Context } from '../src/trpc/context.js';

const RUN = Math.random().toString(36).slice(2, 8);
const GROUP = `xa-group-${RUN}`;
const ROOM = `xa-room-${RUN}`;
const SHARED_ROOM = `xa-shared-${RUN}`;
const PC = `xa-pc-${RUN}`;
const SHARED_PC = `xa-shared-pc-${RUN}`;
const OWNER = `xa-owner-${RUN}`;
const OTHER = `xa-other-${RUN}`;
const ADMIN = `xa-admin-${RUN}`;
const USER_IDS = [OWNER, OTHER, ADMIN];
const HOUR = 60 * 60 * 1000;

function token(sub: string, role: 'admin' | 'teacher', groupIds: string[]): JWTPayload {
  return {
    sub,
    email: `${sub}@example.test`,
    name: sub,
    roles: [{ role, groupIds }],
    type: 'access',
  };
}

// The owner has no group of the classroom; the other teacher has it.
const owner = token(OWNER, 'teacher', []);
const other = token(OTHER, 'teacher', [GROUP]);
const admin = token(ADMIN, 'admin', []);

async function insertSchedule(
  teacherId: string,
  values: Partial<typeof schedules.$inferInsert> = {}
): Promise<string> {
  const [row] = await db
    .insert(schedules)
    .values({
      classroomId: ROOM,
      teacherId,
      groupId: GROUP,
      dayOfWeek: 1,
      startTime: '09:00',
      endTime: '10:00',
      recurrence: 'weekly',
      ...values,
    })
    .returning({ id: schedules.id });
  assert.ok(row);
  return row.id;
}

function oneOff(startOffset: number): Partial<typeof schedules.$inferInsert> {
  return {
    dayOfWeek: null,
    startTime: null,
    endTime: null,
    startAt: new Date(Date.now() + startOffset),
    endAt: new Date(Date.now() + startOffset + HOUR),
    recurrence: 'one_off',
  };
}

async function scheduleIds(): Promise<string[]> {
  const rows = await db
    .select({ id: schedules.id })
    .from(schedules)
    .where(eq(schedules.classroomId, ROOM));
  return rows.map((row) => row.id).sort();
}

async function assign(
  teacherId: string | null,
  confirmedReservationIds: string[] = []
): ReturnType<typeof setExclusiveTeacher> {
  return setExclusiveTeacher({ classroomId: ROOM, teacherId, confirmedReservationIds });
}

async function cleanUp(): Promise<void> {
  await db.delete(requests).where(eq(requests.groupId, GROUP));
  await db.delete(classrooms).where(inArray(classrooms.id, [ROOM, SHARED_ROOM]));
  await db.delete(whitelistGroups).where(eq(whitelistGroups.id, GROUP));
  await db.delete(users).where(inArray(users.id, USER_IDS));
}

void describe('classroom exclusive access', { concurrency: 1 }, () => {
  before(async () => {
    const { ensureTestSchema } = await import('./test-utils.js');
    await ensureTestSchema();
  });

  beforeEach(async () => {
    await cleanUp();
    await db
      .insert(users)
      .values(USER_IDS.map((id) => ({ id, email: `${id}@example.test`, name: `Name ${id}` })));
    await db.insert(roles).values([
      { id: `r-${OWNER}`, userId: OWNER, role: 'teacher', groupIds: [] },
      { id: `r-${OTHER}`, userId: OTHER, role: 'teacher', groupIds: [GROUP] },
      { id: `r-${ADMIN}`, userId: ADMIN, role: 'openpath-admin', groupIds: [] },
    ]);
    await db.insert(whitelistGroups).values({ id: GROUP, name: GROUP, displayName: GROUP });
    // Inserted without the new columns, like every classroom that existed before.
    await db.insert(classrooms).values([
      { id: ROOM, name: ROOM, displayName: 'Room', defaultGroupId: GROUP },
      { id: SHARED_ROOM, name: SHARED_ROOM, displayName: 'Shared', defaultGroupId: GROUP },
    ]);
    await db.insert(machines).values([
      { id: `m-${PC}`, hostname: PC, classroomId: ROOM },
      { id: `m-${SHARED_PC}`, hostname: SHARED_PC, classroomId: SHARED_ROOM },
    ]);
  });

  after(async () => {
    await cleanUp();
    await closeConnection();
  });

  void test('a classroom that existed before stays shared by group', async () => {
    assert.equal((await ensureUserCanAccessClassroom(other, ROOM)).ok, true);
    assert.equal((await ensureUserCanAccessClassroom(owner, ROOM)).ok, false);
    const room = await getClassroom(ROOM, admin);
    assert.ok(room.ok);
    assert.equal(room.data.exclusiveAccess, false);
    assert.equal(room.data.exclusiveTeacherId, null);
  });

  void test('only the teacher and administrators reach an exclusive classroom', async () => {
    assert.deepEqual(await assign(OWNER), {
      ok: true,
      data: { exclusiveAccess: true, exclusiveTeacherId: OWNER, removedReservations: 0 },
    });

    const cases: [JWTPayload, boolean][] = [
      [owner, true],
      [admin, true],
      [other, false],
      [{ ...owner, roles: [] }, false],
    ];
    for (const [user, allowed] of cases) {
      assert.equal((await ensureUserCanAccessClassroom(user, ROOM)).ok, allowed);
      assert.equal((await ensureUserCanEnrollClassroom(user, ROOM)).ok, allowed);
      assert.equal((await getClassroom(ROOM, user)).ok, allowed);
      const listed = (await listClassrooms(user)).map((room) => room.id);
      assert.equal(listed.includes(ROOM), allowed);
    }
    assert.equal((await ensureUserCanAccessClassroom(other, SHARED_ROOM)).ok, true);
  });

  void test('a classroom without a group cannot be enrolled by another teacher', async () => {
    await db.update(classrooms).set({ defaultGroupId: null }).where(eq(classrooms.id, ROOM));
    assert.equal((await ensureUserCanEnrollClassroom(other, ROOM)).ok, true);
    await assign(OWNER);
    assert.equal((await ensureUserCanEnrollClassroom(other, ROOM)).ok, false);
  });

  void test('sharing the classroom again restores access by group', async () => {
    await assign(OWNER);
    assert.equal((await assign(null)).ok, true);
    assert.equal((await ensureUserCanAccessClassroom(other, ROOM)).ok, true);
    assert.equal((await ensureUserCanAccessClassroom(owner, ROOM)).ok, false);
  });

  void test('deleting the teacher leaves the classroom to administrators', async () => {
    await assign(OWNER);
    await db.delete(users).where(eq(users.id, OWNER));

    assert.equal((await ensureUserCanAccessClassroom(other, ROOM)).ok, false);
    assert.equal((await ensureUserCanAccessClassroom(owner, ROOM)).ok, false);
    const room = await getClassroom(ROOM, admin);
    assert.ok(room.ok);
    assert.equal(room.data.exclusiveAccess, true);
    assert.equal(room.data.exclusiveTeacherId, null);
  });

  void test('previews and deletes only the current reservations of other teachers', async () => {
    const mine = await insertSchedule(OWNER);
    const adminOwned = await insertSchedule(ADMIN, { dayOfWeek: 2 });
    const finished = await insertSchedule(OTHER, oneOff(-3 * HOUR));
    const weekly = await insertSchedule(OTHER, { dayOfWeek: 3 });
    const legacyWeekly = await insertSchedule(OTHER, { dayOfWeek: 4, recurrence: null });
    const upcoming = await insertSchedule(OTHER, oneOff(HOUR));
    const elsewhere = await insertSchedule(OTHER, { classroomId: SHARED_ROOM });
    const displaced = [weekly, legacyWeekly, upcoming].sort();

    const preview = await previewExclusiveTeacher({ classroomId: ROOM, teacherId: OWNER });
    assert.ok(preview.ok);
    assert.deepEqual(preview.data.reservations.map((row) => row.id).sort(), displaced);
    assert.ok(preview.data.reservations.every((row) => row.teacherName === `Name ${OTHER}`));

    const result = await assign(OWNER, displaced);
    assert.ok(result.ok);
    assert.equal(result.data.removedReservations, 3);
    assert.deepEqual(await scheduleIds(), [mine, adminOwned, finished].sort());

    // The finished reservation stays stored, but its owner no longer sees it.
    const listed = await getMySchedules(other);
    assert.deepEqual(
      [...listed.schedules, ...listed.oneOffSchedules].map((row) => row.id),
      [elsewhere]
    );
  });

  void test('changes nothing when a reservation was not confirmed', async () => {
    const confirmed = await insertSchedule(OTHER);
    const late = await insertSchedule(OTHER, { dayOfWeek: 2 });

    assert.deepEqual(await assign(OWNER, [confirmed]), {
      ok: false,
      error: {
        code: 'CONFLICT',
        message: 'EXCLUSIVE_ACCESS_UNCONFIRMED_RESERVATIONS',
        reason: 'unconfirmed_reservations',
      },
    });
    assert.deepEqual(await scheduleIds(), [confirmed, late].sort());
    assert.equal((await ensureUserCanAccessClassroom(other, ROOM)).ok, true);
  });

  void test('rejects unknown classrooms and users who are not teachers', async () => {
    const missing = { classroomId: 'missing', teacherId: OWNER, confirmedReservationIds: [] };
    for (const result of [
      await previewExclusiveTeacher(missing),
      await setExclusiveTeacher(missing),
      await setExclusiveTeacher({ ...missing, teacherId: null }),
    ]) {
      assert.equal(result.ok ? null : result.error.code, 'NOT_FOUND');
    }
    for (const result of [
      await assign(ADMIN),
      await assign('missing'),
      await previewExclusiveTeacher({ classroomId: ROOM, teacherId: ADMIN }),
    ]) {
      assert.equal(result.ok ? null : result.error.message, 'EXCLUSIVE_ACCESS_NOT_A_TEACHER');
    }
  });

  void test('only administrators may preview or change exclusivity', async () => {
    await assign(OWNER);
    for (const user of [owner, other]) {
      const caller = classroomsRouter.createCaller({ user, req: {}, res: {} } as Context);
      for (const call of [
        caller.setExclusiveTeacher({ classroomId: ROOM, teacherId: null }),
        caller.setExclusiveTeacher({ classroomId: ROOM, teacherId: OTHER }),
        caller.previewExclusiveTeacher({ classroomId: ROOM, teacherId: OTHER }),
      ]) {
        await assert.rejects(
          call,
          (error: unknown) => error instanceof TRPCError && error.code === 'FORBIDDEN'
        );
      }
    }
    assert.equal((await ensureUserCanAccessClassroom(other, ROOM)).ok, false);
  });

  void test('requests from an exclusive classroom are hidden from other teachers', async () => {
    const fromExclusive = `xa-r1-${RUN}`;
    const fromShared = `xa-r2-${RUN}`;
    await db.insert(requests).values([
      // Requests keep the hostname as sent, so the case can differ.
      { id: fromExclusive, domain: 'a.test', groupId: GROUP, machineHostname: PC.toUpperCase() },
      { id: fromShared, domain: 'b.test', groupId: GROUP, machineHostname: SHARED_PC },
    ]);
    const visible = async (user: JWTPayload): Promise<string[]> =>
      (await listRequests('pending', user))
        .map((request) => request.id)
        .filter((id) => [fromExclusive, fromShared].includes(id))
        .sort();

    assert.deepEqual(await visible(other), [fromExclusive, fromShared]);
    await assign(OWNER);
    assert.deepEqual(await visible(other), [fromShared]);
    assert.deepEqual(await visible(admin), [fromExclusive, fromShared]);
    const ownerWithGroup = token(OWNER, 'teacher', [GROUP]);
    assert.deepEqual(await visible(ownerWithGroup), [fromExclusive, fromShared]);

    const options = { scope: 'host', unblock: false, duration: 'permanent' } as const;
    for (const result of [
      await getRequest(fromExclusive, other),
      await approveRequest(fromExclusive, undefined, other, options as never),
      await rejectRequest(fromExclusive, undefined, other),
    ]) {
      assert.equal(result.ok ? null : result.error.code, 'FORBIDDEN');
    }
    assert.equal((await rejectRequest(fromExclusive, undefined, ownerWithGroup)).ok, true);
  });

  void test('reviewed requests from an exclusive classroom cannot be managed by others', async () => {
    const fromExclusive = `xa-r4-${RUN}`;
    const fromShared = `xa-r5-${RUN}`;
    await db.insert(requests).values([
      {
        id: fromExclusive,
        domain: 'a.test',
        groupId: GROUP,
        status: 'approved',
        machineHostname: PC.toUpperCase(),
      },
      {
        id: fromShared,
        domain: 'b.test',
        groupId: GROUP,
        status: 'approved',
        machineHostname: SHARED_PC,
      },
    ]);
    await assign(OWNER);

    const options = { scope: 'host', unblock: false, duration: 'permanent' } as const;
    for (const result of [
      await allowRequest(fromExclusive, other, options),
      await setRequestDuration(fromExclusive, other, 'permanent'),
      await revokeRequest(fromExclusive, other, 'remove_rules'),
      await restoreRequest(fromExclusive, other, {
        removedRules: [],
        blockedHost: null,
        blockWasDisabled: false,
      }),
      // One request out of reach refuses the whole call.
      await clearRequestHistory([fromShared, fromExclusive], other),
    ]) {
      assert.equal(result.ok ? null : result.error.code, 'FORBIDDEN');
    }
    const left = await db.select().from(requests).where(eq(requests.groupId, GROUP));
    assert.equal(left.length, 2);

    const ownerWithGroup = token(OWNER, 'teacher', [GROUP]);
    assert.equal((await allowRequest(fromExclusive, ownerWithGroup, options)).ok, true);
    assert.equal((await setRequestDuration(fromExclusive, admin, '1h')).ok, true);
    assert.deepEqual(await clearRequestHistory([fromExclusive], ownerWithGroup), {
      ok: true,
      data: { deleted: 1 },
    });
    assert.deepEqual(await clearRequestHistory([fromShared], other), {
      ok: true,
      data: { deleted: 1 },
    });
  });

  void test('a pending request only suppresses requests with the same audience', async () => {
    await db.insert(requests).values({
      id: `xa-r3-${RUN}`,
      domain: 'c.test',
      groupId: GROUP,
      machineHostname: PC,
    });
    assert.equal(await hasPendingRequest('c.test', GROUP, SHARED_PC), true);
    await assign(OWNER);
    assert.equal(await hasPendingRequest('c.test', GROUP, SHARED_PC), false);
    assert.equal(await hasPendingRequest('c.test', GROUP), false);
    assert.equal(await hasPendingRequest('c.test', GROUP, PC), true);
    assert.equal(await hasPendingRequest('d.test', GROUP, PC), false);
  });
});
