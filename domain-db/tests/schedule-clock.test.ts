import assert from 'node:assert/strict';
import { describe, test } from 'node:test';

import {
  getScheduleClock,
  resolveScheduleEnd,
  resolveScheduleWallTime,
} from '../src/schedule-clock.js';

void describe('domain schedule clock', () => {
  void test('evaluates weekday and time in an explicit timezone', () => {
    const instant = new Date('2026-12-04T07:42:59Z');

    assert.deepEqual(getScheduleClock(instant, 'Europe/Madrid'), {
      dayOfWeek: 5,
      timeHHMM: '08:42',
    });
    assert.deepEqual(getScheduleClock(instant, 'UTC'), {
      dayOfWeek: 5,
      timeHHMM: '07:42',
    });
  });

  void test('crosses midnight into the zoned weekday', () => {
    const instant = new Date('2026-12-06T23:30:00Z');

    assert.deepEqual(getScheduleClock(instant, 'Europe/Madrid'), {
      dayOfWeek: 1,
      timeHHMM: '00:30',
    });
  });

  void test('follows daylight saving time', () => {
    assert.deepEqual(getScheduleClock(new Date('2026-07-03T06:30:00Z'), 'Europe/Madrid'), {
      dayOfWeek: 5,
      timeHHMM: '08:30',
    });
  });

  void test('falls back to the process timezone when no timezone is provided', () => {
    const instant = new Date(2026, 11, 4, 8, 42, 0, 0);

    assert.deepEqual(getScheduleClock(instant), {
      dayOfWeek: instant.getDay(),
      timeHHMM: instant.toTimeString().slice(0, 5),
    });
  });

  void test('resolves a wall-clock time on the zoned day of a reference instant', () => {
    const reference = new Date('2026-12-04T07:42:59Z');

    assert.equal(
      resolveScheduleWallTime(reference, 9, 25, 'Europe/Madrid').toISOString(),
      '2026-12-04T08:25:00.000Z'
    );
    assert.equal(
      resolveScheduleWallTime(
        new Date('2026-07-03T06:30:00Z'),
        9,
        25,
        'Europe/Madrid'
      ).toISOString(),
      '2026-07-03T07:25:00.000Z'
    );
    assert.equal(
      resolveScheduleWallTime(reference, 9, 25, 'UTC').toISOString(),
      '2026-12-04T09:25:00.000Z'
    );
  });

  void test('resolves wall-clock times in the process timezone when no timezone is provided', () => {
    const reference = new Date(2026, 11, 4, 8, 42, 0, 0);
    const expected = new Date(reference);
    expected.setHours(9, 25, 0, 0);

    assert.equal(resolveScheduleWallTime(reference, 9, 25).getTime(), expected.getTime());
  });

  void test('resolves the end of a weekly class in winter and summer', () => {
    assert.equal(
      resolveScheduleEnd(
        { recurrence: 'weekly', endTime: '11:25:00', endAt: null },
        new Date('2026-12-04T08:42:00Z'),
        'Europe/Madrid'
      )?.toISOString(),
      '2026-12-04T10:25:00.000Z'
    );
    assert.equal(
      resolveScheduleEnd(
        { recurrence: 'weekly', endTime: '11:25:00', endAt: null },
        new Date('2026-07-03T06:30:00Z'),
        'Europe/Madrid'
      )?.toISOString(),
      '2026-07-03T09:25:00.000Z'
    );
  });

  void test('resolves the end of a weekly class on a daylight saving change day', () => {
    assert.equal(
      resolveScheduleEnd(
        { recurrence: 'weekly', endTime: '11:25', endAt: null },
        new Date('2026-03-29T08:00:00Z'),
        'Europe/Madrid'
      )?.toISOString(),
      '2026-03-29T09:25:00.000Z'
    );
    assert.equal(
      resolveScheduleEnd(
        { recurrence: 'weekly', endTime: '11:25', endAt: null },
        new Date('2026-10-25T08:00:00Z'),
        'Europe/Madrid'
      )?.toISOString(),
      '2026-10-25T10:25:00.000Z'
    );
  });

  void test('treats a null recurrence as weekly', () => {
    assert.equal(
      resolveScheduleEnd(
        { recurrence: null, endTime: '11:25', endAt: null },
        new Date('2026-12-04T08:42:00Z'),
        'Europe/Madrid'
      )?.toISOString(),
      '2026-12-04T10:25:00.000Z'
    );
  });

  void test('returns the endAt of a one-off schedule even when it ends on another day', () => {
    assert.equal(
      resolveScheduleEnd(
        { recurrence: 'one_off', endTime: null, endAt: new Date('2026-12-04T09:30:00Z') },
        new Date('2026-12-04T08:42:00Z'),
        'Europe/Madrid'
      )?.toISOString(),
      '2026-12-04T09:30:00.000Z'
    );
    assert.equal(
      resolveScheduleEnd(
        { recurrence: 'one_off', endTime: null, endAt: new Date('2026-12-05T01:00:00Z') },
        new Date('2026-12-04T23:00:00Z'),
        'Europe/Madrid'
      )?.toISOString(),
      '2026-12-05T01:00:00.000Z'
    );
    assert.equal(
      resolveScheduleEnd(
        { recurrence: 'one_off', endTime: null, endAt: null },
        new Date('2026-12-04T08:42:00Z'),
        'Europe/Madrid'
      ),
      null
    );
  });

  void test('returns null when the end time is missing or invalid', () => {
    const now = new Date('2026-12-04T08:42:00Z');
    for (const endTime of ['25:99', '', null]) {
      assert.equal(
        resolveScheduleEnd({ recurrence: 'weekly', endTime, endAt: null }, now, 'Europe/Madrid'),
        null
      );
    }
  });

  void test('adds seconds from HH:MM:SS to the end of the class', () => {
    assert.equal(
      resolveScheduleEnd(
        { recurrence: 'weekly', endTime: '10:30:30', endAt: null },
        new Date('2026-12-04T10:30:15Z'),
        'UTC'
      )?.toISOString(),
      '2026-12-04T10:30:30.000Z'
    );
  });

  void test('returns null when the end is not after now', () => {
    const now = new Date('2026-12-04T08:42:00Z');
    assert.equal(
      resolveScheduleEnd({ recurrence: 'weekly', endTime: '08:42', endAt: null }, now, 'UTC'),
      null
    );
    assert.equal(
      resolveScheduleEnd({ recurrence: 'weekly', endTime: '08:41:59', endAt: null }, now, 'UTC'),
      null
    );
  });

  void test('uses the process timezone when no timezone is provided', () => {
    const now = new Date(2026, 11, 4, 8, 42, 0, 0);
    const expected = new Date(now);
    expected.setHours(9, 25, 0, 0);

    assert.equal(
      resolveScheduleEnd({ recurrence: 'weekly', endTime: '09:25', endAt: null }, now)?.getTime(),
      expected.getTime()
    );
  });

  void test('returns null instead of throwing on an unknown timezone', () => {
    assert.equal(
      resolveScheduleEnd(
        { recurrence: 'weekly', endTime: '11:25', endAt: null },
        new Date('2026-12-04T08:42:00Z'),
        'Mars/Olympus'
      ),
      null
    );
  });

  void test('returns null for invalid dates', () => {
    assert.equal(
      resolveScheduleEnd(
        { recurrence: 'one_off', endTime: null, endAt: new Date('invalid') },
        new Date('2026-12-04T08:42:00Z'),
        'UTC'
      ),
      null
    );
    assert.equal(
      resolveScheduleEnd(
        { recurrence: 'weekly', endTime: '11:25', endAt: null },
        new Date('invalid'),
        'UTC'
      ),
      null
    );
  });
});
