interface TimeParts {
  hours: number;
  minutes: number;
  seconds: number;
}

/**
 * Granularity (in minutes) that schedule start/end times must align to.
 *
 * This is the single source of truth for the allowed minute step across the
 * SPA time inputs and the backend validators. Classes may start/end on any
 * multiple of this value (e.g. :00, :05, :20, :35).
 */
export const SCHEDULE_TIME_STEP_MINUTES = 5;

/**
 * Normalize a time string to HH:MM.
 *
 * Accepts values like "09:30" or "09:30:00" (DB may include seconds).
 * For unknown formats, returns the input unchanged.
 */
export function normalizeTimeHHMM(time: string): string {
  const match = /^([01]\d|2[0-3]):([0-5]\d)(?::([0-5]\d))?$/.exec(time);
  if (!match) return time;
  const hh = match[1];
  const mm = match[2];
  if (hh === undefined || mm === undefined) return time;
  return `${hh}:${mm}`;
}

/**
 * Parse a time string (HH:MM) to minutes since midnight.
 *
 * Returns NaN for invalid input.
 */
export function parseTimeToMinutes(time: string): number {
  const parts = time.split(':');
  const hh = parts[0];
  const mm = parts[1];
  const h = Number(hh);
  const m = Number(mm);
  if (!Number.isInteger(h) || !Number.isInteger(m)) return Number.NaN;
  if (h < 0 || h > 23 || m < 0 || m > 59) return Number.NaN;
  return h * 60 + m;
}

/**
 * Strict time parser used for validation.
 *
 * Accepts HH:MM or HH:MM:SS.
 */
export function parseTimeParts(time: string): TimeParts {
  const match = /^([01]\d|2[0-3]):([0-5]\d)(?::([0-5]\d))?$/.exec(time);
  if (!match) {
    throw new Error('Invalid time format. Use HH:MM (24h)');
  }

  const hours = Number(match[1]);
  const minutes = Number(match[2]);
  const seconds = Number(match[3] ?? '0');

  return { hours, minutes, seconds };
}

// Name kept for historical/back-compat reasons; the allowed step is now
// SCHEDULE_TIME_STEP_MINUTES (5), not a quarter hour.
export function assertQuarterHourTime(time: string): void {
  const { minutes, seconds } = parseTimeParts(time);
  if (seconds !== 0) {
    throw new Error('Time must not include seconds');
  }
  if (minutes % SCHEDULE_TIME_STEP_MINUTES !== 0) {
    throw new Error(`Time must be in ${String(SCHEDULE_TIME_STEP_MINUTES)}-minute increments`);
  }
}

// Name kept for historical/back-compat reasons; the allowed step is now
// SCHEDULE_TIME_STEP_MINUTES (5), not a quarter hour.
export function assertQuarterHourInstant(date: Date): void {
  if (!Number.isFinite(date.getTime())) {
    throw new Error('Invalid date');
  }

  if (date.getUTCSeconds() !== 0 || date.getUTCMilliseconds() !== 0) {
    throw new Error('Time must not include seconds');
  }

  if (date.getUTCMinutes() % SCHEDULE_TIME_STEP_MINUTES !== 0) {
    throw new Error(`Time must be in ${String(SCHEDULE_TIME_STEP_MINUTES)}-minute increments`);
  }
}

/** A weekly recurring slot: wall-clock times in the schedule timezone. */
export interface WeeklyScheduleSlot {
  /** 0 = Sunday … 6 = Saturday (schedules use 1-5). */
  dayOfWeek: number;
  /** HH:MM or HH:MM:SS. */
  startTime: string;
  endTime: string;
}

interface ZonedDate {
  year: number;
  month: number;
  day: number;
  weekday: number;
}

const WEEKDAY_INDEX_BY_SHORT_EN: Readonly<Record<string, number>> = {
  Sun: 0,
  Mon: 1,
  Tue: 2,
  Wed: 3,
  Thu: 4,
  Fri: 5,
  Sat: 6,
};

const DAY_MS = 24 * 60 * 60 * 1000;

function zonedDate(date: Date, timeZone: string | undefined): ZonedDate {
  if (timeZone === undefined || timeZone === '') {
    return {
      year: date.getFullYear(),
      month: date.getMonth() + 1,
      day: date.getDate(),
      weekday: date.getDay(),
    };
  }
  const parts = new Intl.DateTimeFormat('en-US', {
    timeZone,
    weekday: 'short',
    year: 'numeric',
    month: '2-digit',
    day: '2-digit',
  }).formatToParts(date);
  const read = (type: Intl.DateTimeFormatPartTypes): string =>
    parts.find((part) => part.type === type)?.value ?? '';
  const weekday = WEEKDAY_INDEX_BY_SHORT_EN[read('weekday')];
  if (weekday === undefined) {
    throw new Error(`Unable to resolve weekday in timezone ${timeZone}`);
  }
  return {
    year: Number(read('year')),
    month: Number(read('month')),
    day: Number(read('day')),
    weekday,
  };
}

function zoneOffsetMs(instant: Date, timeZone: string): number {
  const parts = new Intl.DateTimeFormat('en-US', {
    timeZone,
    year: 'numeric',
    month: '2-digit',
    day: '2-digit',
    hour: '2-digit',
    minute: '2-digit',
    second: '2-digit',
    hourCycle: 'h23',
  }).formatToParts(instant);
  const read = (type: Intl.DateTimeFormatPartTypes): number =>
    Number(parts.find((part) => part.type === type)?.value ?? '0');
  const asUtc = Date.UTC(
    read('year'),
    read('month') - 1,
    read('day'),
    read('hour') % 24,
    read('minute'),
    read('second')
  );
  return asUtc - Math.floor(instant.getTime() / 1000) * 1000;
}

/** The instant at which the wall clock in `timeZone` reads `minutesOfDay` on the given date. */
function wallTimeInstant(
  date: ZonedDate,
  minutesOfDay: number,
  timeZone: string | undefined
): Date {
  const hours = Math.floor(minutesOfDay / 60);
  const minutes = minutesOfDay % 60;
  if (timeZone === undefined || timeZone === '') {
    return new Date(date.year, date.month - 1, date.day, hours, minutes, 0, 0);
  }
  const wallAsUtc = Date.UTC(date.year, date.month - 1, date.day, hours, minutes, 0, 0);
  const firstGuess = wallAsUtc - zoneOffsetMs(new Date(wallAsUtc), timeZone);
  // Re-evaluate the offset at the candidate instant so DST transitions land correctly.
  return new Date(wallAsUtc - zoneOffsetMs(new Date(firstGuess), timeZone));
}

/**
 * Whether any occurrence of a weekly slot intersects the half-open interval
 * [startAt, endAt). Weekly wall-clock times are read in `timeZone` (the
 * schedule timezone); when it is undefined the process timezone is used.
 *
 * Used to keep weekly and one-off reservations of the same classroom from
 * overlapping each other.
 */
export function weeklySlotOverlapsInterval(
  slot: WeeklyScheduleSlot,
  startAt: Date,
  endAt: Date,
  timeZone?: string
): boolean {
  const slotStart = parseTimeToMinutes(normalizeTimeHHMM(slot.startTime));
  const slotEnd = parseTimeToMinutes(normalizeTimeHHMM(slot.endTime));
  if (!Number.isFinite(slotStart) || !Number.isFinite(slotEnd) || slotEnd <= slotStart) {
    return false;
  }
  if (!(startAt.getTime() < endAt.getTime())) {
    return false;
  }
  // An interval of 8+ days fully contains at least one calendar day of every weekday.
  if (endAt.getTime() - startAt.getTime() >= 8 * DAY_MS) {
    return true;
  }

  const seen = new Set<string>();
  // Step by half a day so DST shifts can never skip a calendar date.
  for (let t = startAt.getTime(); t < endAt.getTime() + DAY_MS; t += DAY_MS / 2) {
    const date = zonedDate(new Date(t), timeZone);
    const key = `${String(date.year)}-${String(date.month)}-${String(date.day)}`;
    if (seen.has(key)) continue;
    seen.add(key);
    if (date.weekday !== slot.dayOfWeek) continue;

    const occurrenceStart = wallTimeInstant(date, slotStart, timeZone);
    const occurrenceEnd = wallTimeInstant(date, slotEnd, timeZone);
    if (
      occurrenceStart.getTime() < endAt.getTime() &&
      occurrenceEnd.getTime() > startAt.getTime()
    ) {
      return true;
    }
  }
  return false;
}
