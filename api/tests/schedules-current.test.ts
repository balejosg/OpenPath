import { describe, test } from 'node:test';
import assert from 'node:assert';

import { config, setConfigForTests } from '../src/config.js';
import * as scheduleStorage from '../src/lib/schedule-storage.js';
import { schedules } from '../src/db/schema.js';
import {
  db,
  oneOffGroupId,
  registerSchedulesLifecycle,
  testClassroomId,
  testGroupId,
  testTeacherId,
  weeklyGroupId,
} from './schedules-test-harness.js';

registerSchedulesLifecycle();

void describe('Schedule storage - current schedule resolution', () => {
  void test('should return null on weekends', async () => {
    await scheduleStorage.createSchedule({
      classroomId: testClassroomId,
      teacherId: testTeacherId,
      groupId: testGroupId,
      dayOfWeek: 1,
      startTime: '08:00',
      endTime: '09:00',
    });

    const sunday = new Date('2025-01-05T09:00:00');
    const result = await scheduleStorage.getCurrentSchedule(testClassroomId, sunday);
    assert.strictEqual(result, null);
  });

  void test('should return one-off schedule on weekends', async () => {
    const schedule = await scheduleStorage.createOneOffSchedule({
      classroomId: testClassroomId,
      teacherId: testTeacherId,
      groupId: oneOffGroupId,
      startAt: new Date(2026, 1, 28, 9, 0, 0, 0),
      endAt: new Date(2026, 1, 28, 10, 0, 0, 0),
    });

    const saturday = new Date(2026, 1, 28, 9, 15, 0, 0);
    const result = await scheduleStorage.getCurrentSchedule(testClassroomId, saturday);

    assert.ok(result);
    assert.strictEqual(result.id, schedule.id);
    assert.strictEqual(result.groupId, oneOffGroupId);
    assert.strictEqual(result.recurrence, 'one_off');
  });

  void test('one-off schedule takes precedence over an overlapping legacy weekly schedule', async () => {
    await scheduleStorage.createSchedule({
      classroomId: testClassroomId,
      teacherId: testTeacherId,
      groupId: weeklyGroupId,
      dayOfWeek: 1,
      startTime: '09:00',
      endTime: '10:00',
    });

    // The storage API now rejects weekly/one-off overlaps; rows written before
    // that rule can still overlap and must keep resolving to the one-off.
    await db.insert(schedules).values({
      id: crypto.randomUUID(),
      classroomId: testClassroomId,
      teacherId: testTeacherId,
      groupId: oneOffGroupId,
      dayOfWeek: null,
      startTime: null,
      endTime: null,
      startAt: new Date(2026, 1, 23, 9, 0, 0, 0),
      endAt: new Date(2026, 1, 23, 10, 0, 0, 0),
      recurrence: 'one_off',
    });

    const monday = new Date(2026, 1, 23, 9, 30, 0, 0);
    const result = await scheduleStorage.getCurrentSchedule(testClassroomId, monday);

    assert.ok(result);
    assert.strictEqual(result.groupId, oneOffGroupId);
    assert.strictEqual(result.recurrence, 'one_off');
  });

  void test('should return correct schedule for current time', async () => {
    await scheduleStorage.createSchedule({
      classroomId: testClassroomId,
      teacherId: testTeacherId,
      groupId: testGroupId,
      dayOfWeek: 3,
      startTime: '08:00',
      endTime: '09:00',
    });

    const wednesday = new Date('2025-01-08T08:30:00');
    const result = await scheduleStorage.getCurrentSchedule(testClassroomId, wednesday);

    assert.ok(result !== null);
    assert.strictEqual(result.groupId, testGroupId);
  });

  void test('should return null outside scheduled times', async () => {
    await scheduleStorage.createSchedule({
      classroomId: testClassroomId,
      teacherId: testTeacherId,
      groupId: testGroupId,
      dayOfWeek: 3,
      startTime: '08:00',
      endTime: '09:00',
    });

    const wednesday = new Date('2025-01-08T10:00:00');
    const result = await scheduleStorage.getCurrentSchedule(testClassroomId, wednesday);
    assert.strictEqual(result, null);
  });

  void test('evaluates weekly schedules in SCHEDULE_TIMEZONE, not the process timezone', async () => {
    const originalConfig = config;
    setConfigForTests({ ...originalConfig, scheduleTimeZone: 'Europe/Madrid' });
    try {
      await scheduleStorage.createSchedule({
        classroomId: testClassroomId,
        teacherId: testTeacherId,
        groupId: testGroupId,
        dayOfWeek: 5,
        startTime: '08:30',
        endTime: '09:25',
      });

      // Friday 08:42 in Madrid (CET) is 07:42 UTC.
      const insideClass = new Date('2026-12-04T07:42:00Z');
      const current = await scheduleStorage.getCurrentSchedule(testClassroomId, insideClass);
      assert.ok(current);
      assert.strictEqual(current.groupId, testGroupId);

      const byClassroom = await scheduleStorage.getCurrentSchedulesByClassroomIds(
        [testClassroomId],
        insideClass
      );
      assert.strictEqual(byClassroom.get(testClassroomId)?.groupId, testGroupId);

      // 09:30 Madrid (08:30 UTC) is after the class even though UTC reads 08:30.
      const afterClass = new Date('2026-12-04T08:30:00Z');
      assert.strictEqual(
        await scheduleStorage.getCurrentSchedule(testClassroomId, afterClass),
        null
      );

      assert.deepStrictEqual(
        await scheduleStorage.getClassroomIdsWithBoundaryAt(new Date('2026-12-04T07:30:20Z')),
        [testClassroomId]
      );
      assert.deepStrictEqual(await scheduleStorage.getClassroomIdsWithBoundaryAt(afterClass), []);
    } finally {
      setConfigForTests(originalConfig);
    }
  });
});
