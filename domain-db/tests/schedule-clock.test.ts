import assert from 'node:assert/strict';
import { describe, test } from 'node:test';

import { getScheduleClock, resolveScheduleWallTime } from '../src/schedule-clock.js';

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
});
