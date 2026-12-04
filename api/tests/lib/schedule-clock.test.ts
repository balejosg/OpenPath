import { describe, test } from 'node:test';
import assert from 'node:assert';

import { loadConfig } from '../../src/config-loader.js';
import { config, setConfigForTests } from '../../src/config.js';
import { buildExpiresAtForScheduleEnd } from '../../src/lib/exemption-storage-shared.js';
import { getScheduleClock, resolveScheduleWallTime } from '../../src/lib/schedule-clock.js';

void describe('schedule clock', () => {
  void test('evaluates weekday and time in the configured schedule timezone', () => {
    // 07:42 UTC on Friday 2026-12-04 is 08:42 in Europe/Madrid (CET, UTC+1).
    const instant = new Date('2026-12-04T07:42:59Z');

    assert.deepStrictEqual(getScheduleClock(instant, 'Europe/Madrid'), {
      dayOfWeek: 5,
      timeHHMM: '08:42',
    });
    assert.deepStrictEqual(getScheduleClock(instant, 'UTC'), {
      dayOfWeek: 5,
      timeHHMM: '07:42',
    });
  });

  void test('crosses midnight into the zoned weekday', () => {
    // 23:30 UTC on Sunday is 00:30 Monday in Europe/Madrid.
    const instant = new Date('2026-12-06T23:30:00Z');

    assert.deepStrictEqual(getScheduleClock(instant, 'Europe/Madrid'), {
      dayOfWeek: 1,
      timeHHMM: '00:30',
    });
  });

  void test('follows daylight saving time', () => {
    // 06:30 UTC in July is 08:30 in Europe/Madrid (CEST, UTC+2).
    assert.deepStrictEqual(getScheduleClock(new Date('2026-07-03T06:30:00Z'), 'Europe/Madrid'), {
      dayOfWeek: 5,
      timeHHMM: '08:30',
    });
  });

  void test('falls back to the process timezone when none is configured', () => {
    const instant = new Date(2026, 11, 4, 8, 42, 0, 0);

    assert.deepStrictEqual(getScheduleClock(instant, undefined), {
      dayOfWeek: instant.getDay(),
      timeHHMM: instant.toTimeString().slice(0, 5),
    });
  });

  void test('resolves a wall-clock time on the zoned day of a reference instant', () => {
    const reference = new Date('2026-12-04T07:42:59Z');

    assert.strictEqual(
      resolveScheduleWallTime(reference, 9, 25, 'Europe/Madrid').toISOString(),
      '2026-12-04T08:25:00.000Z'
    );
    assert.strictEqual(
      resolveScheduleWallTime(
        new Date('2026-07-03T06:30:00Z'),
        9,
        25,
        'Europe/Madrid'
      ).toISOString(),
      '2026-07-03T07:25:00.000Z'
    );
    assert.strictEqual(
      resolveScheduleWallTime(reference, 9, 25, 'UTC').toISOString(),
      '2026-12-04T09:25:00.000Z'
    );
  });

  void test('resolves wall-clock times in the process timezone when none is configured', () => {
    const reference = new Date(2026, 11, 4, 8, 42, 0, 0);
    const expected = new Date(reference);
    expected.setHours(9, 25, 0, 0);

    assert.strictEqual(
      resolveScheduleWallTime(reference, 9, 25, undefined).getTime(),
      expected.getTime()
    );
  });
});

void describe('schedule timezone config', () => {
  void test('reads SCHEDULE_TIMEZONE', () => {
    assert.strictEqual(
      loadConfig({ NODE_ENV: 'test', SCHEDULE_TIMEZONE: ' Europe/Madrid ' }).scheduleTimeZone,
      'Europe/Madrid'
    );
  });

  void test('leaves the timezone unset when SCHEDULE_TIMEZONE is empty', () => {
    assert.strictEqual(loadConfig({ NODE_ENV: 'test' }).scheduleTimeZone, undefined);
    assert.strictEqual(
      loadConfig({ NODE_ENV: 'test', SCHEDULE_TIMEZONE: '  ' }).scheduleTimeZone,
      undefined
    );
  });

  void test('rejects an unknown timezone', () => {
    assert.throws(
      () => loadConfig({ NODE_ENV: 'test', SCHEDULE_TIMEZONE: 'Mars/Olympus' }),
      /SCHEDULE_TIMEZONE/
    );
  });
});

void describe('scheduled exemption expiry', () => {
  void test('expires at the schedule end in the configured schedule timezone', () => {
    const originalConfig = config;
    setConfigForTests({ ...originalConfig, scheduleTimeZone: 'Europe/Madrid' });
    try {
      assert.strictEqual(
        buildExpiresAtForScheduleEnd(new Date('2026-12-04T07:42:00Z'), '09:25:00').toISOString(),
        '2026-12-04T08:25:00.000Z'
      );
      assert.throws(
        () => buildExpiresAtForScheduleEnd(new Date('2026-12-04T08:30:00Z'), '09:25:00'),
        /Schedule is not active/
      );
    } finally {
      setConfigForTests(originalConfig);
    }
  });
});
