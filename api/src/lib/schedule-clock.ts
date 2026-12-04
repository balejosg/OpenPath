/**
 * OpenPath - Strict Internet Access Control
 * Copyright (C) 2025 OpenPath Authors
 *
 * Schedule clock: weekly schedules store wall-clock times (day of week +
 * HH:MM) without a timezone. They must be evaluated in the timezone the
 * schedules were written for, not in the server process timezone (containers
 * usually run in UTC). SCHEDULE_TIMEZONE selects that IANA timezone; when it
 * is unset the process timezone is used.
 */

import { config } from '../config.js';

const WEEKDAY_BY_SHORT_EN: Readonly<Record<string, number>> = {
  Sun: 0,
  Mon: 1,
  Tue: 2,
  Wed: 3,
  Thu: 4,
  Fri: 5,
  Sat: 6,
};

export interface ScheduleClock {
  dayOfWeek: number;
  timeHHMM: string;
}

interface ZonedParts {
  year: number;
  month: number;
  day: number;
  hour: number;
  minute: number;
  second: number;
  weekday: number;
}

function getZonedParts(date: Date, timeZone: string): ZonedParts {
  const parts = new Intl.DateTimeFormat('en-US', {
    timeZone,
    weekday: 'short',
    year: 'numeric',
    month: '2-digit',
    day: '2-digit',
    hour: '2-digit',
    minute: '2-digit',
    second: '2-digit',
    hourCycle: 'h23',
  }).formatToParts(date);

  const read = (type: Intl.DateTimeFormatPartTypes): string =>
    parts.find((part) => part.type === type)?.value ?? '';
  const weekday = WEEKDAY_BY_SHORT_EN[read('weekday')];
  if (weekday === undefined) {
    throw new Error(`Unable to resolve weekday in timezone ${timeZone}`);
  }

  return {
    year: Number(read('year')),
    month: Number(read('month')),
    day: Number(read('day')),
    hour: Number(read('hour')) % 24,
    minute: Number(read('minute')),
    second: Number(read('second')),
    weekday,
  };
}

function pad2(value: number): string {
  return String(value).padStart(2, '0');
}

export function getConfiguredScheduleTimeZone(): string | undefined {
  return config.scheduleTimeZone;
}

/**
 * Day of week (0 = Sunday) and HH:MM of `date` in the schedule timezone.
 */
export function getScheduleClock(
  date: Date,
  timeZone: string | undefined = getConfiguredScheduleTimeZone()
): ScheduleClock {
  if (!timeZone) {
    return { dayOfWeek: date.getDay(), timeHHMM: date.toTimeString().slice(0, 5) };
  }

  const parts = getZonedParts(date, timeZone);
  return { dayOfWeek: parts.weekday, timeHHMM: `${pad2(parts.hour)}:${pad2(parts.minute)}` };
}

function getTimeZoneOffsetMs(date: Date, timeZone: string): number {
  const parts = getZonedParts(date, timeZone);
  const asUtc = Date.UTC(
    parts.year,
    parts.month - 1,
    parts.day,
    parts.hour,
    parts.minute,
    parts.second
  );
  return asUtc - Math.floor(date.getTime() / 1000) * 1000;
}

/**
 * The instant at which the schedule-timezone wall clock reads hours:minutes on
 * the same schedule-timezone calendar day as `reference`.
 */
export function resolveScheduleWallTime(
  reference: Date,
  hours: number,
  minutes: number,
  timeZone: string | undefined = getConfiguredScheduleTimeZone()
): Date {
  if (!timeZone) {
    const local = new Date(reference);
    local.setHours(hours, minutes, 0, 0);
    return local;
  }

  const day = getZonedParts(reference, timeZone);
  const wallAsUtc = Date.UTC(day.year, day.month - 1, day.day, hours, minutes, 0, 0);
  const firstGuess = wallAsUtc - getTimeZoneOffsetMs(new Date(wallAsUtc), timeZone);
  // Re-evaluate the offset at the candidate instant so DST transitions land correctly.
  return new Date(wallAsUtc - getTimeZoneOffsetMs(new Date(firstGuess), timeZone));
}
