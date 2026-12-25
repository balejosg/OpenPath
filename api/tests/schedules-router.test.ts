import assert from 'node:assert/strict';
import { beforeEach, describe, mock, test } from 'node:test';
import { TRPCError } from '@trpc/server';

import { config, setConfigForTests } from '../src/config.js';
import { users } from '../src/db/schema.js';
import type { Context } from '../src/trpc/context.js';
import { appRouter } from '../src/trpc/routers/index.js';
import type { JWTPayload } from '../src/types/index.js';
import {
  db,
  defaultClassroomGroupId,
  oneOffGroupId,
  registerSchedulesLifecycle,
  secondaryGroupId,
  testClassroomId,
  testGroupId,
  testTeacherId,
} from './schedules-test-harness.js';

const otherTeacherId = 'teacher-2';
const allGroupIds = [defaultClassroomGroupId, testGroupId, secondaryGroupId, oneOffGroupId];

function callerFor(
  id: string,
  role: 'admin' | 'teacher',
  groupIds: string[]
): ReturnType<typeof appRouter.createCaller>['schedules'] {
  const user: JWTPayload = {
    sub: id,
    email: `${id}@test.com`,
    name: id,
    type: 'access',
    roles: [{ role, groupIds }],
  };
  return appRouter.createCaller({ user, req: { headers: {} }, res: {} } as unknown as Context)
    .schedules;
}

const teacher = callerFor(testTeacherId, 'teacher', allGroupIds);
const otherTeacher = callerFor(otherTeacherId, 'teacher', allGroupIds);
const outsider = callerFor('teacher-3', 'teacher', []);
const admin = callerFor('admin-1', 'admin', []);

function rejectsWith(code: TRPCError['code'], action: () => Promise<unknown>): Promise<void> {
  return assert.rejects(
    action,
    (error: unknown) => error instanceof TRPCError && error.code === code
  );
}

registerSchedulesLifecycle();

void describe('schedules router', () => {
  let weeklyId = '';
  let oneOffId = '';

  beforeEach(async () => {
    await db.insert(users).values({
      id: otherTeacherId,
      email: 'teacher-2@test.com',
      name: 'Other Teacher',
      passwordHash: 'hash',
    });
    weeklyId = (
      await teacher.create({
        classroomId: testClassroomId,
        groupId: testGroupId,
        dayOfWeek: 1,
        startTime: '08:00',
        endTime: '09:00',
      })
    ).id;
    oneOffId = (
      await teacher.createOneOff({
        classroomId: testClassroomId,
        groupId: oneOffGroupId,
        startAt: '2030-01-08T10:00:00.000Z',
        endAt: '2030-01-08T11:00:00.000Z',
      })
    ).id;
    await otherTeacher.create({
      classroomId: testClassroomId,
      groupId: secondaryGroupId,
      dayOfWeek: 2,
      startTime: '08:00',
      endTime: '09:00',
    });
  });

  void test('listMine returns only the own weekly and one-off schedules', async () => {
    const mine = await teacher.listMine();

    assert.deepEqual(
      mine.schedules.map(({ id, isMine, canEdit }) => ({ id, isMine, canEdit })),
      [{ id: weeklyId, isMine: true, canEdit: true }]
    );
    assert.deepEqual(
      mine.oneOffSchedules.map(({ id, isMine, canEdit }) => ({ id, isMine, canEdit })),
      [{ id: oneOffId, isMine: true, canEdit: true }]
    );
    assert.deepEqual(
      (await teacher.getMine()).map(({ id }) => id),
      [weeklyId]
    );
  });

  void test('getByClassroom marks who may edit each schedule', async () => {
    const seenByOther = await otherTeacher.getByClassroom({ classroomId: testClassroomId });
    assert.equal(seenByOther.classroom.id, testClassroomId);
    assert.deepEqual(
      seenByOther.schedules
        .map(({ teacherId, isMine, canEdit }) => ({ teacherId, isMine, canEdit }))
        .sort((left, right) => left.teacherId.localeCompare(right.teacherId)),
      [
        { teacherId: testTeacherId, isMine: false, canEdit: false },
        { teacherId: otherTeacherId, isMine: true, canEdit: true },
      ]
    );
    assert.deepEqual(
      seenByOther.oneOffSchedules.map(({ isMine, canEdit }) => ({ isMine, canEdit })),
      [{ isMine: false, canEdit: false }]
    );

    const seenByAdmin = await admin.getByClassroom({ classroomId: testClassroomId });
    assert.ok([...seenByAdmin.schedules, ...seenByAdmin.oneOffSchedules].every((s) => s.canEdit));
  });

  void test('the owner can update and delete schedules', async () => {
    const weekly = await teacher.update({ id: weeklyId, startTime: '08:30' });
    assert.equal(weekly.startTime, '08:30');

    const oneOff = await teacher.updateOneOff({ id: oneOffId, groupId: secondaryGroupId });
    assert.equal(oneOff.groupId, secondaryGroupId);

    await teacher.delete({ id: weeklyId });
    assert.deepEqual((await teacher.listMine()).schedules, []);
  });

  void test('another teacher cannot change them', async () => {
    await rejectsWith('FORBIDDEN', () => otherTeacher.update({ id: weeklyId, startTime: '08:30' }));
    await rejectsWith('FORBIDDEN', () =>
      otherTeacher.updateOneOff({ id: oneOffId, groupId: secondaryGroupId })
    );
    await rejectsWith('FORBIDDEN', () => otherTeacher.delete({ id: weeklyId }));
    assert.equal((await teacher.listMine()).schedules[0]?.startTime, '08:00');
  });

  void test('a teacher without access to the classroom cannot read its schedules', async () => {
    const input = { classroomId: testClassroomId };
    await rejectsWith('FORBIDDEN', () => outsider.getByClassroom(input));
    await rejectsWith('FORBIDDEN', () => outsider.getCurrentForClassroom(input));
  });

  void test('getCurrentForClassroom returns the active schedule or none', async () => {
    const input = { classroomId: testClassroomId };
    const originalConfig = config;
    setConfigForTests({ ...originalConfig, scheduleTimeZone: 'Europe/Madrid' });
    mock.timers.enable({ apis: ['Date'], now: new Date('2030-01-08T10:30:00.000Z') });
    try {
      const active = await teacher.getCurrentForClassroom(input);
      assert.equal(active.currentSchedule?.id, oneOffId);
      // Saturday: weekly schedules never apply.
      mock.timers.setTime(new Date('2030-01-12T10:30:00.000Z').getTime());
      assert.equal((await teacher.getCurrentForClassroom(input)).currentSchedule, null);
      // Monday 08:30 in Madrid.
      mock.timers.setTime(new Date('2030-01-14T07:30:00.000Z').getTime());
      assert.equal((await teacher.getCurrentForClassroom(input)).currentSchedule?.id, weeklyId);
    } finally {
      mock.timers.reset();
      setConfigForTests(originalConfig);
    }
  });
});
