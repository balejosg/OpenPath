import assert from 'node:assert/strict';
import { describe, test } from 'node:test';

import {
  endOfScheduleDay,
  resolveTemporaryApprovalBounds,
  type ApprovalClassContext,
} from '../src/temporary-approval.js';

const groupId = 'group-1';

function makeClassContext(overrides: Partial<ApprovalClassContext> = {}): ApprovalClassContext {
  return {
    classroomId: 'classroom-1',
    groupId,
    source: 'schedule',
    scheduleEndsAt: null,
    ...overrides,
  };
}

void describe('temporary approval bounds', () => {
  void test('permanent returns no bounds', () => {
    const result = resolveTemporaryApprovalBounds({
      duration: 'permanent',
      now: new Date('2026-12-19T10:00:00Z'),
      targetGroupId: groupId,
      classContext: null,
    });
    assert.deepEqual(result, { ok: true, bounds: null });
  });

  void test('1h and 2h add fixed offsets without classroom binding', () => {
    const now = new Date('2026-12-19T10:00:00Z');

    const oneHour = resolveTemporaryApprovalBounds({
      duration: '1h',
      now,
      targetGroupId: groupId,
      classContext: null,
    });
    assert.deepEqual(oneHour, {
      ok: true,
      bounds: {
        expiresAt: new Date(now.getTime() + 3_600_000),
        boundClassroomId: null,
        boundGroupSource: null,
      },
    });

    const twoHours = resolveTemporaryApprovalBounds({
      duration: '2h',
      now,
      targetGroupId: groupId,
      classContext: null,
    });
    assert.deepEqual(twoHours, {
      ok: true,
      bounds: {
        expiresAt: new Date(now.getTime() + 7_200_000),
        boundClassroomId: null,
        boundGroupSource: null,
      },
    });
  });

  void test('end_of_day resolves next midnight in the schedule timezone', () => {
    const result = resolveTemporaryApprovalBounds({
      duration: 'end_of_day',
      now: new Date('2026-12-19T22:30:00Z'),
      targetGroupId: groupId,
      classContext: null,
      timeZone: 'Europe/Madrid',
    });
    assert.deepEqual(result, {
      ok: true,
      bounds: {
        expiresAt: new Date('2026-12-19T23:00:00Z'),
        boundClassroomId: null,
        boundGroupSource: null,
      },
    });
  });

  void test('end_of_day handles the DST change day in the schedule timezone', () => {
    const now = new Date('2026-03-29T10:00:00Z');
    assert.equal(endOfScheduleDay(now, 'Europe/Madrid').toISOString(), '2026-03-29T22:00:00.000Z');

    const result = resolveTemporaryApprovalBounds({
      duration: 'end_of_day',
      now,
      targetGroupId: groupId,
      classContext: null,
      timeZone: 'Europe/Madrid',
    });
    assert.equal(result.ok, true);
    if (result.ok) {
      assert.equal(result.bounds?.expiresAt.toISOString(), '2026-03-29T22:00:00.000Z');
    }
  });

  void test('class via schedule uses the schedule end and stores the binding', () => {
    const now = new Date('2026-12-19T10:00:00Z');
    const scheduleEndsAt = new Date(now.getTime() + 25 * 60_000);
    const result = resolveTemporaryApprovalBounds({
      duration: 'class',
      now,
      targetGroupId: groupId,
      classContext: makeClassContext({ scheduleEndsAt }),
      timeZone: 'Europe/Madrid',
    });
    assert.deepEqual(result, {
      ok: true,
      bounds: {
        expiresAt: scheduleEndsAt,
        boundClassroomId: 'classroom-1',
        boundGroupSource: 'schedule',
      },
    });
  });

  void test('class via schedule crossing midnight is capped at end of day', () => {
    const now = new Date('2026-12-19T22:30:00Z');
    const scheduleEndsAt = new Date('2026-12-19T23:30:00Z');
    const result = resolveTemporaryApprovalBounds({
      duration: 'class',
      now,
      targetGroupId: groupId,
      classContext: makeClassContext({ scheduleEndsAt }),
      timeZone: 'Europe/Madrid',
    });
    assert.deepEqual(result, {
      ok: true,
      bounds: {
        expiresAt: new Date('2026-12-19T23:00:00Z'),
        boundClassroomId: 'classroom-1',
        boundGroupSource: 'schedule',
      },
    });
  });

  void test('class via manual and default ends at the end of the schedule day', () => {
    const now = new Date('2026-12-19T10:00:00Z');
    for (const source of ['manual', 'default'] as const) {
      const result = resolveTemporaryApprovalBounds({
        duration: 'class',
        now,
        targetGroupId: groupId,
        classContext: makeClassContext({ source }),
        timeZone: 'Europe/Madrid',
      });
      assert.deepEqual(result, {
        ok: true,
        bounds: {
          expiresAt: endOfScheduleDay(now, 'Europe/Madrid'),
          boundClassroomId: 'classroom-1',
          boundGroupSource: source,
        },
      });
    }
  });

  void test('class rejects missing, mismatched or already-ended contexts', () => {
    const now = new Date('2026-12-19T10:00:00Z');

    for (const classContext of [
      null,
      makeClassContext({ groupId: 'other-group' }),
      makeClassContext({ scheduleEndsAt: now }),
      makeClassContext({ scheduleEndsAt: new Date(now.getTime() - 60_000) }),
      makeClassContext({ scheduleEndsAt: null }),
    ]) {
      const result = resolveTemporaryApprovalBounds({
        duration: 'class',
        now,
        targetGroupId: groupId,
        classContext,
      });
      assert.deepEqual(result, { ok: false, code: 'CLASS_DURATION_UNAVAILABLE' });
    }
  });
});
