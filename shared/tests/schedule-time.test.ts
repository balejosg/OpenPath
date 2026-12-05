import { describe, it } from 'node:test';
import assert from 'node:assert';

import {
  SCHEDULE_TIME_STEP_MINUTES,
  normalizeTimeHHMM,
  parseTimeToMinutes,
  parseTimeParts,
  assertQuarterHourTime,
  assertQuarterHourInstant,
  weeklySlotOverlapsInterval,
} from '../src/schedule-time.js';

describe('schedule-time', () => {
  describe('normalizeTimeHHMM', () => {
    it('keeps HH:MM unchanged', () => {
      assert.strictEqual(normalizeTimeHHMM('09:30'), '09:30');
    });

    it('trims seconds from HH:MM:SS', () => {
      assert.strictEqual(normalizeTimeHHMM('09:30:00'), '09:30');
    });

    it('returns unknown formats unchanged', () => {
      assert.strictEqual(normalizeTimeHHMM('not-a-time'), 'not-a-time');
    });
  });

  describe('parseTimeToMinutes', () => {
    it('parses valid HH:MM', () => {
      assert.strictEqual(parseTimeToMinutes('00:00'), 0);
      assert.strictEqual(parseTimeToMinutes('10:15'), 10 * 60 + 15);
      assert.strictEqual(parseTimeToMinutes('23:59'), 23 * 60 + 59);
    });

    it('returns NaN for invalid input', () => {
      assert.ok(Number.isNaN(parseTimeToMinutes('not-a-time')));
      assert.ok(Number.isNaN(parseTimeToMinutes('24:00')));
      assert.ok(Number.isNaN(parseTimeToMinutes('10:60')));
    });
  });

  describe('parseTimeParts', () => {
    it('accepts HH:MM', () => {
      assert.deepStrictEqual(parseTimeParts('10:15'), { hours: 10, minutes: 15, seconds: 0 });
    });

    it('accepts HH:MM:SS', () => {
      assert.deepStrictEqual(parseTimeParts('10:15:30'), { hours: 10, minutes: 15, seconds: 30 });
    });

    it('throws for invalid input', () => {
      assert.throws(
        () => parseTimeParts('99:99'),
        (err: unknown) => {
          assert.ok(err instanceof Error);
          assert.match(err.message, /Invalid time format/i);
          return true;
        }
      );
    });
  });

  describe('SCHEDULE_TIME_STEP_MINUTES', () => {
    it('is the 5-minute granularity used across schedule validation', () => {
      assert.strictEqual(SCHEDULE_TIME_STEP_MINUTES, 5);
    });
  });

  describe('assertQuarterHourTime', () => {
    it('accepts times aligned to the 5-minute step without seconds', () => {
      assert.doesNotThrow(() => {
        assertQuarterHourTime('10:00');
      });
      assert.doesNotThrow(() => {
        assertQuarterHourTime('10:05');
      });
      assert.doesNotThrow(() => {
        assertQuarterHourTime('10:20');
      });
      assert.doesNotThrow(() => {
        assertQuarterHourTime('10:35');
      });
    });

    it('rejects minutes that are not on the 5-minute step', () => {
      assert.throws(
        () => {
          assertQuarterHourTime('10:03');
        },
        (err: unknown) => {
          assert.ok(err instanceof Error);
          assert.match(err.message, /5-minute/i);
          return true;
        }
      );
    });

    it('rejects seconds', () => {
      assert.throws(
        () => {
          assertQuarterHourTime('10:15:01');
        },
        (err: unknown) => {
          assert.ok(err instanceof Error);
          assert.match(err.message, /must not include seconds/i);
          return true;
        }
      );
    });
  });

  describe('assertQuarterHourInstant', () => {
    it('accepts instants aligned to the 5-minute step', () => {
      assert.doesNotThrow(() => {
        assertQuarterHourInstant(new Date('2025-01-01T10:20:00.000Z'));
      });
    });

    it('rejects invalid date', () => {
      assert.throws(
        () => {
          assertQuarterHourInstant(new Date('not-a-date'));
        },
        (err: unknown) => {
          assert.ok(err instanceof Error);
          assert.match(err.message, /Invalid date/i);
          return true;
        }
      );
    });

    it('rejects seconds/milliseconds', () => {
      assert.throws(
        () => {
          assertQuarterHourInstant(new Date('2025-01-01T10:15:01.000Z'));
        },
        (err: unknown) => {
          assert.ok(err instanceof Error);
          assert.match(err.message, /must not include seconds/i);
          return true;
        }
      );
    });

    it('rejects minutes that are not on the 5-minute step', () => {
      assert.throws(
        () => {
          assertQuarterHourInstant(new Date('2025-01-01T10:16:00.000Z'));
        },
        (err: unknown) => {
          assert.ok(err instanceof Error);
          assert.match(err.message, /5-minute/i);
          return true;
        }
      );
    });
  });

  describe('weeklySlotOverlapsInterval', () => {
    const madrid = 'Europe/Madrid';
    // Thursday 2026-12-10, 12:00-14:00 Madrid (CET, UTC+1).
    const oneOffStart = new Date('2026-12-10T11:00:00Z');
    const oneOffEnd = new Date('2026-12-10T13:00:00Z');
    const overlaps = (dayOfWeek: number, startTime: string, endTime: string, tz = madrid) =>
      weeklySlotOverlapsInterval({ dayOfWeek, startTime, endTime }, oneOffStart, oneOffEnd, tz);

    it('detects a weekly occurrence that partially overlaps the one-off', () => {
      assert.strictEqual(overlaps(4, '13:00', '15:00'), true);
      assert.strictEqual(overlaps(4, '11:00', '12:05'), true);
      assert.strictEqual(overlaps(4, '12:30', '13:00:00'), true);
    });

    it('treats touching boundaries and other days or hours as free', () => {
      assert.strictEqual(overlaps(4, '14:00', '15:00'), false);
      assert.strictEqual(overlaps(4, '10:00', '12:00'), false);
      assert.strictEqual(overlaps(3, '12:00', '14:00'), false);
      assert.strictEqual(overlaps(5, '12:00', '14:00'), false);
    });

    it('reads weekly wall-clock times in the given timezone', () => {
      assert.strictEqual(overlaps(4, '11:00', '12:00', 'UTC'), true);
      assert.strictEqual(overlaps(4, '11:00', '12:00', madrid), false);
    });

    it('handles the day after a DST change', () => {
      // Monday 2026-03-30 09:00-10:00 Madrid (CEST, UTC+2).
      const start = new Date('2026-03-30T07:00:00Z');
      const end = new Date('2026-03-30T08:00:00Z');
      const slot = (startTime: string, endTime: string) =>
        weeklySlotOverlapsInterval({ dayOfWeek: 1, startTime, endTime }, start, end, madrid);
      assert.strictEqual(slot('09:00', '10:00'), true);
      assert.strictEqual(slot('10:00', '11:00'), false);
    });

    it('checks every day of a multi-day one-off', () => {
      // Friday 2026-12-11 20:00 -> Monday 2026-12-14 08:30 Madrid.
      const start = new Date('2026-12-11T19:00:00Z');
      const end = new Date('2026-12-14T07:30:00Z');
      const slot = (dayOfWeek: number, startTime: string, endTime: string) =>
        weeklySlotOverlapsInterval({ dayOfWeek, startTime, endTime }, start, end, madrid);
      assert.strictEqual(slot(1, '08:00', '09:00'), true);
      assert.strictEqual(slot(5, '19:00', '20:30'), true);
      assert.strictEqual(slot(5, '08:00', '09:00'), false);
      assert.strictEqual(slot(2, '08:00', '09:00'), false);
    });

    it('treats an interval of eight or more days as covering every slot', () => {
      const start = new Date('2026-12-01T00:00:00Z');
      const end = new Date('2026-12-09T00:00:00Z');
      assert.strictEqual(
        weeklySlotOverlapsInterval(
          { dayOfWeek: 2, startTime: '09:00', endTime: '10:00' },
          start,
          end,
          madrid
        ),
        true
      );
    });

    it('ignores invalid slots and empty intervals', () => {
      assert.strictEqual(overlaps(4, '15:00', '13:00'), false);
      assert.strictEqual(overlaps(4, 'bad', '13:00'), false);
      assert.strictEqual(
        weeklySlotOverlapsInterval(
          { dayOfWeek: 4, startTime: '12:00', endTime: '14:00' },
          oneOffEnd,
          oneOffStart,
          madrid
        ),
        false
      );
    });

    it('uses the process timezone when no timezone is given', () => {
      const local = new Date(2026, 11, 10, 12, 0, 0, 0);
      const localEnd = new Date(2026, 11, 10, 14, 0, 0, 0);
      assert.strictEqual(
        weeklySlotOverlapsInterval(
          { dayOfWeek: 4, startTime: '13:00', endTime: '15:00' },
          local,
          localEnd
        ),
        true
      );
    });
  });
});
