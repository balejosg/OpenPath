import { or, eq, isNull } from 'drizzle-orm';
import { schedules } from '../db/index.js';
import { buildExpiresAtForScheduleEnd as buildDomainExpiresAtForScheduleEnd } from '@openpath/domain-db/machine-exemptions';
import { getConfiguredScheduleTimeZone } from './schedule-clock.js';

export {
  MachineExemptionError,
  UNRESTRICTED_GROUP_ID,
  type ActiveMachineExemption,
  type CreateMachineExemptionInput,
  type CreateOperationalMachineExemptionInput,
  type MachineExemptionErrorCode,
  type MachineExemptionRow,
  type MachineExemptionSource,
  parseTimeHHMM,
} from '@openpath/domain-db/machine-exemptions';

export function weeklyRecurrenceWhereClause(): ReturnType<typeof or> {
  return or(eq(schedules.recurrence, 'weekly'), isNull(schedules.recurrence));
}

export function buildExpiresAtForScheduleEnd(now: Date, endTimeRaw: string): Date {
  return buildDomainExpiresAtForScheduleEnd(now, endTimeRaw, getConfiguredScheduleTimeZone());
}
