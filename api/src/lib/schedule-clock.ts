/**
 * OpenPath API wrapper around the domain schedule-clock helpers. It injects
 * the configured schedule timezone; pure logic lives in @openpath/domain-db.
 */

import {
  getScheduleClock as getDomainScheduleClock,
  resolveScheduleEnd as resolveDomainScheduleEnd,
  resolveScheduleWallTime as resolveDomainScheduleWallTime,
  type ScheduleClock,
  type ScheduleEndInput,
} from '@openpath/domain-db/schedule-clock';
import { config } from '../config.js';

export type { ScheduleClock, ScheduleEndInput } from '@openpath/domain-db/schedule-clock';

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
  return getDomainScheduleClock(date, timeZone);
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
  return resolveDomainScheduleWallTime(reference, hours, minutes, timeZone);
}

/**
 * End instant of the schedule active at `now`, evaluated in the configured
 * schedule timezone; null when there is no valid end or it already passed.
 */
export function resolveScheduleEnd(
  schedule: ScheduleEndInput,
  now: Date,
  timeZone: string | undefined = getConfiguredScheduleTimeZone()
): Date | null {
  return resolveDomainScheduleEnd(schedule, now, timeZone);
}
