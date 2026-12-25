import { describe, it } from 'node:test';
import assert from 'node:assert/strict';

import scheduleServiceDefault, { ScheduleService } from '../src/services/schedule.service.js';
import * as scheduleCommand from '../src/services/schedule-command.service.js';
import * as scheduleQuery from '../src/services/schedule-query.service.js';
import {
  badRequestResult,
  conflictResult,
  parseOneOffUpdateInput,
  toErrorMessage,
  validateGroupChange,
} from '../src/services/schedule-command-shared.js';
import type { JWTPayload } from '../src/types/index.js';

function makeUser(overrides: Partial<JWTPayload> = {}): JWTPayload {
  return {
    sub: 'user-1',
    email: 'teacher@example.com',
    name: 'Teacher',
    roles: [{ role: 'teacher', groupIds: ['group-1'] }],
    type: 'access',
    iat: 1,
    exp: 9999999999,
    ...overrides,
  };
}

void describe('schedule.service facade', () => {
  void it('exposes the exact 10 keys on ScheduleService and default export with strict identity', () => {
    const expectedMap: Record<string, unknown> = {
      getSchedulesByClassroom: scheduleQuery.getSchedulesByClassroom,
      getSchedulesByTeacher: scheduleQuery.getSchedulesByTeacher,
      getMySchedules: scheduleQuery.getMySchedules,
      createSchedule: scheduleCommand.createSchedule,
      createOneOffSchedule: scheduleCommand.createOneOffSchedule,
      updateSchedule: scheduleCommand.updateSchedule,
      updateOneOffSchedule: scheduleCommand.updateOneOffSchedule,
      deleteSchedule: scheduleCommand.deleteSchedule,
      getCurrentSchedule: scheduleQuery.getCurrentSchedule,
      getCurrentScheduleForUser: scheduleQuery.getCurrentScheduleForUser,
    };

    const expectedKeys = Object.keys(expectedMap).sort();
    assert.equal(expectedKeys.length, 10);
    assert.equal(scheduleServiceDefault, ScheduleService);
    assert.deepEqual(Object.keys(ScheduleService).sort(), expectedKeys);

    for (const [key, expectedFn] of Object.entries(expectedMap)) {
      assert.equal(
        (ScheduleService as Record<string, unknown>)[key],
        expectedFn,
        `ScheduleService.${key} mismatch`
      );
    }
  });
});

void describe('schedule-command-shared pure helpers', () => {
  void it('validates group changes for empty group, unchanged group, admin, and teachers', () => {
    const admin = makeUser({ roles: [{ role: 'admin', groupIds: [] }] });
    const teacher = makeUser({ roles: [{ role: 'teacher', groupIds: ['group-1', 'group-2'] }] });

    assert.deepEqual(validateGroupChange(teacher, 'group-1', '   '), {
      ok: false,
      error: { code: 'BAD_REQUEST', message: 'groupId cannot be empty' },
    });

    assert.equal(validateGroupChange(teacher, 'group-1', 'group-1'), null);
    assert.equal(validateGroupChange(teacher, 'group-1', undefined), null);
    assert.equal(validateGroupChange(admin, 'group-1', 'group-other'), null);
    assert.equal(validateGroupChange(teacher, 'group-1', 'group-2'), null);

    assert.deepEqual(validateGroupChange(teacher, 'group-1', 'group-forbidden'), {
      ok: false,
      error: { code: 'FORBIDDEN', message: 'You can only use your assigned groups' },
    });
  });

  void it('parses one-off schedule update inputs and rejects invalid dates', () => {
    assert.deepEqual(parseOneOffUpdateInput({ startAt: 'not-a-date' }), {
      ok: false,
      error: { code: 'BAD_REQUEST', message: 'startAt must be a valid date' },
    });

    assert.deepEqual(parseOneOffUpdateInput({ endAt: 'not-a-date' }), {
      ok: false,
      error: { code: 'BAD_REQUEST', message: 'endAt must be a valid date' },
    });

    const parsed = parseOneOffUpdateInput({
      startAt: '2026-06-01T08:00:00.000Z',
      endAt: '2026-06-01T09:00:00.000Z',
      groupId: 'group-2',
    });

    assert.ok(parsed.ok);
    assert.equal(parsed.data.startAt?.toISOString(), '2026-06-01T08:00:00.000Z');
    assert.equal(parsed.data.endAt?.toISOString(), '2026-06-01T09:00:00.000Z');
    assert.equal(parsed.data.groupId, 'group-2');
  });

  void it('builds conflictResult, badRequestResult, and formats error messages', () => {
    assert.deepEqual(conflictResult(), {
      ok: false,
      error: { code: 'CONFLICT', message: 'This time slot is already reserved' },
    });
    assert.deepEqual(badRequestResult('Invalid input'), {
      ok: false,
      error: { code: 'BAD_REQUEST', message: 'Invalid input' },
    });
    assert.equal(toErrorMessage(new Error('schedule failure')), 'schedule failure');
    assert.equal(toErrorMessage('raw error'), 'raw error');
  });
});
