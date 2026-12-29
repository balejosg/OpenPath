/**
 * Schedule clock helpers: weekly schedules store wall-clock times (day of week
 * plus HH:MM) without a timezone. They must be evaluated in the timezone the
 * schedules were written for, not in the server process timezone (containers
 * usually run in UTC). Callers resolve the configured IANA timezone and pass
 * it explicitly; when it is omitted the process timezone is used.
 */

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

/**
 * Day of week (0 = Sunday) and HH:MM of `date` in the schedule timezone.
 */
export function getScheduleClock(date: Date, timeZone?: string): ScheduleClock {
  if (timeZone === undefined || timeZone.length === 0) {
    return { dayOfWeek: date.getDay(), timeHHMM: date.toTimeString().slice(0, 5) };
  }

  const parts = getZonedParts(date, timeZone);
  return { dayOfWeek: parts.weekday, timeHHMM: `${pad2(parts.hour)}:${pad2(parts.minute)}` };
}

export function parseTimeHHMM(time: string): { hours: number; minutes: number } | null {
  const match = /^([01]\d|2[0-3]):([0-5]\d)(?::([0-5]\d))?$/.exec(time);
  if (!match) return null;
  const hours = Number(match[1]);
  const minutes = Number(match[2]);
  if (!Number.isInteger(hours) || !Number.isInteger(minutes)) return null;
  return { hours, minutes };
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
  timeZone?: string
): Date {
  if (timeZone === undefined || timeZone.length === 0) {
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

export interface ScheduleEndInput {
  recurrence?: string | null | undefined;
  endTime?: string | null | undefined;
  endAt?: Date | null | undefined;
}

/**
 * End instant of the schedule that is active at `now`, or null when the schedule
 * has no valid end or it has already passed. Never throws.
 */
export function resolveScheduleEnd(
  schedule: ScheduleEndInput,
  now: Date,
  timeZone?: string
): Date | null {
  if (!Number.isFinite(now.getTime())) return null;

  if (schedule.recurrence === 'one_off') {
    const endAt = schedule.endAt;
    if (!(endAt instanceof Date) || !Number.isFinite(endAt.getTime())) return null;
    return endAt.getTime() > now.getTime() ? endAt : null;
  }

  const endTime = schedule.endTime;
  if (typeof endTime !== 'string' || endTime.length === 0) return null;
  const parts = parseTimeHHMM(endTime);
  if (!parts) return null;

  try {
    const end = resolveScheduleWallTime(now, parts.hours, parts.minutes, timeZone);
    const secondsMatch = /^\d{2}:\d{2}:(\d{2})$/.exec(endTime);
    if (secondsMatch) {
      end.setSeconds(end.getSeconds() + Number(secondsMatch[1]));
    }
    if (!Number.isFinite(end.getTime())) return null;
    return end.getTime() > now.getTime() ? end : null;
  } catch {
    // An unknown timezone makes Intl throw; the caller still needs the list.
    return null;
  }
}
