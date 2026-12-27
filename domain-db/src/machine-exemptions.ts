import { randomUUID } from 'node:crypto';
import { and, desc, eq, gt, isNull, or, sql } from 'drizzle-orm';
import type { DbExecutor } from './executor.js';
import { machineExemptions, machines, schedules } from './schema.js';
import { withReason } from '@openpath/shared/request-log';
import { getScheduleClock, parseTimeHHMM, resolveScheduleWallTime } from './schedule-clock.js';

export { parseTimeHHMM } from './schedule-clock.js';

export const UNRESTRICTED_GROUP_ID = '__unrestricted__';

export type MachineExemptionErrorCode = 'NOT_FOUND' | 'BAD_REQUEST' | 'CONFLICT';
export type MachineExemptionSource = 'schedule' | 'operational';

export class MachineExemptionError extends Error {
  public readonly code: MachineExemptionErrorCode;

  public constructor(code: MachineExemptionErrorCode, message: string) {
    super(message);
    this.code = code;
  }
}

export function buildExpiresAtForScheduleEnd(
  now: Date,
  endTimeRaw: string,
  timeZone?: string
): Date {
  const parts = parseTimeHHMM(endTimeRaw);
  if (!parts) {
    throw new MachineExemptionError('BAD_REQUEST', 'Invalid schedule endTime');
  }

  const expiresAt = resolveScheduleWallTime(now, parts.hours, parts.minutes, timeZone);

  if (expiresAt.getTime() <= now.getTime()) {
    throw withReason(
      new MachineExemptionError('BAD_REQUEST', 'Schedule is not active'),
      'schedule_not_active'
    );
  }

  return expiresAt;
}

export interface CreateMachineExemptionInput {
  machineId: string;
  classroomId: string;
  scheduleId: string;
  createdBy: string | null;
  groupId?: string | null | undefined;
  now?: Date | undefined;
}

export interface CreateOperationalMachineExemptionInput {
  machineId: string;
  classroomId: string;
  durationHours?: number | undefined;
  durationMinutes?: number | undefined;
  reason: string;
  createdBy: string | null;
  groupId?: string | null | undefined;
  now?: Date | undefined;
}

export interface ScheduleMachineExemptionOptions {
  timeZone?: string | undefined;
  id?: string | undefined;
}

export interface OperationalMachineExemptionOptions {
  id?: string | undefined;
}

export interface UpsertMachineExemptionInput {
  machineId: string;
  classroomId: string;
  scheduleId: string | null;
  source: MachineExemptionSource;
  reason: string | null;
  createdBy: string | null;
  groupId?: string | null | undefined;
  expiresAt: Date;
  id?: string | undefined;
}

export type MachineExemptionRow = typeof machineExemptions.$inferSelect;

export interface ActiveMachineExemption {
  id: string;
  machineId: string;
  machineHostname: string;
  classroomId: string;
  scheduleId: string | null;
  source: MachineExemptionSource;
  groupId: string | null;
  reason: string | null;
  createdBy: string | null;
  createdAt: Date | null;
  expiresAt: Date;
}

function weeklyRecurrenceWhereClause(): ReturnType<typeof or> {
  return or(eq(schedules.recurrence, 'weekly'), isNull(schedules.recurrence));
}

export async function upsertMachineExemption(
  executor: DbExecutor,
  input: UpsertMachineExemptionInput
): Promise<MachineExemptionRow> {
  const nextGroupId = input.groupId ?? null;
  const id = input.id ?? `exempt_${randomUUID().slice(0, 8)}`;
  const inserted = await executor
    .insert(machineExemptions)
    .values({
      id,
      machineId: input.machineId,
      classroomId: input.classroomId,
      scheduleId: input.scheduleId,
      source: input.source,
      reason: input.reason,
      createdBy: input.createdBy,
      groupId: nextGroupId,
      expiresAt: input.expiresAt,
    })
    .onConflictDoNothing()
    .returning();

  const created = inserted[0];
  if (created) {
    return created;
  }

  const existing = await executor
    .select()
    .from(machineExemptions)
    .where(
      and(
        eq(machineExemptions.machineId, input.machineId),
        input.scheduleId === null
          ? sql`${machineExemptions.scheduleId} IS NULL`
          : eq(machineExemptions.scheduleId, input.scheduleId),
        eq(machineExemptions.source, input.source),
        eq(machineExemptions.expiresAt, input.expiresAt)
      )
    )
    .limit(1);

  const row = existing[0];
  if (!row) {
    throw new MachineExemptionError('CONFLICT', 'Could not create exemption');
  }

  if (row.groupId !== nextGroupId) {
    const updated = await executor
      .update(machineExemptions)
      .set({ groupId: nextGroupId })
      .where(eq(machineExemptions.id, row.id))
      .returning();
    return updated[0] ?? row;
  }

  return row;
}

export async function isMachineExempt(
  executor: DbExecutor,
  machineId: string,
  classroomId: string,
  now: Date = new Date()
): Promise<boolean> {
  const rows = await executor
    .select({ id: machineExemptions.id })
    .from(machineExemptions)
    .where(
      and(
        eq(machineExemptions.machineId, machineId),
        eq(machineExemptions.classroomId, classroomId),
        gt(machineExemptions.expiresAt, now)
      )
    )
    .limit(1);

  return rows.length > 0;
}

export async function getActiveMachineExemptionsByClassroom(
  executor: DbExecutor,
  classroomId: string,
  now: Date = new Date()
): Promise<ActiveMachineExemption[]> {
  const rows = await executor
    .select({
      id: machineExemptions.id,
      machineId: machineExemptions.machineId,
      machineHostname: machines.hostname,
      classroomId: machineExemptions.classroomId,
      scheduleId: machineExemptions.scheduleId,
      source: machineExemptions.source,
      groupId: machineExemptions.groupId,
      reason: machineExemptions.reason,
      createdBy: machineExemptions.createdBy,
      createdAt: machineExemptions.createdAt,
      expiresAt: machineExemptions.expiresAt,
    })
    .from(machineExemptions)
    .innerJoin(machines, eq(machines.id, machineExemptions.machineId))
    .where(
      and(eq(machineExemptions.classroomId, classroomId), gt(machineExemptions.expiresAt, now))
    )
    .orderBy(desc(machineExemptions.source), machineExemptions.expiresAt);

  return rows.map((r) => ({
    id: r.id,
    machineId: r.machineId,
    machineHostname: r.machineHostname,
    classroomId: r.classroomId,
    scheduleId: r.scheduleId,
    source: r.source === 'operational' ? 'operational' : 'schedule',
    groupId: r.groupId,
    reason: r.reason ?? null,
    createdBy: r.createdBy ?? null,
    createdAt: r.createdAt ?? null,
    expiresAt: r.expiresAt,
  }));
}

/**
 * Maps each exempt machine of a classroom to its exemption group, or to null
 * when the exemption is unrestricted. A machine with several active exemptions
 * gets the one getActiveMachineExemption chooses: the newest with a group, or
 * the newest of all.
 */
export async function getActiveExemptGroupIdsByClassroom(
  executor: DbExecutor,
  classroomId: string,
  now: Date = new Date()
): Promise<ReadonlyMap<string, string | null>> {
  const rows = await executor
    .select({ hostname: machines.hostname, groupId: machineExemptions.groupId })
    .from(machineExemptions)
    .innerJoin(machines, eq(machines.id, machineExemptions.machineId))
    .where(
      and(eq(machineExemptions.classroomId, classroomId), gt(machineExemptions.expiresAt, now))
    )
    .orderBy(desc(machineExemptions.createdAt));

  const groupIds = new Map<string, string | null>();
  for (const row of rows) {
    groupIds.set(row.hostname, groupIds.get(row.hostname) ?? row.groupId);
  }
  return groupIds;
}

export async function getActiveMachineExemption(
  executor: DbExecutor,
  machineId: string,
  classroomId: string,
  now: Date = new Date()
): Promise<{ id: string; groupId: string | null; source: MachineExemptionSource } | null> {
  const rows = await executor
    .select({
      id: machineExemptions.id,
      groupId: machineExemptions.groupId,
      source: machineExemptions.source,
    })
    .from(machineExemptions)
    .where(
      and(
        eq(machineExemptions.machineId, machineId),
        eq(machineExemptions.classroomId, classroomId),
        gt(machineExemptions.expiresAt, now)
      )
    )
    .orderBy(desc(machineExemptions.createdAt));

  const chosen = rows.find((r) => r.groupId !== null) ?? rows[0];
  if (!chosen) return null;
  return {
    id: chosen.id,
    groupId: chosen.groupId,
    source: chosen.source === 'operational' ? 'operational' : 'schedule',
  };
}

export async function getMachineExemptionById(
  executor: DbExecutor,
  id: string
): Promise<{
  id: string;
  classroomId: string;
  source: string;
  createdBy: string | null;
} | null> {
  const rows = await executor
    .select({
      id: machineExemptions.id,
      classroomId: machineExemptions.classroomId,
      source: machineExemptions.source,
      createdBy: machineExemptions.createdBy,
    })
    .from(machineExemptions)
    .where(eq(machineExemptions.id, id))
    .limit(1);

  return rows[0] ?? null;
}

export async function deleteMachineExemption(
  executor: DbExecutor,
  id: string
): Promise<{ classroomId: string } | null> {
  const deleted = await executor
    .delete(machineExemptions)
    .where(eq(machineExemptions.id, id))
    .returning({ classroomId: machineExemptions.classroomId });

  const row = deleted[0];
  if (!row) return null;
  return { classroomId: row.classroomId };
}

export async function createScheduleMachineExemption(
  executor: DbExecutor,
  input: CreateMachineExemptionInput,
  options?: ScheduleMachineExemptionOptions
): Promise<MachineExemptionRow> {
  const now = input.now ?? new Date();

  const machineRows = await executor
    .select({ id: machines.id, classroomId: machines.classroomId })
    .from(machines)
    .where(eq(machines.id, input.machineId))
    .limit(1);
  const machine = machineRows[0];
  if (!machine) {
    throw withReason(
      new MachineExemptionError('NOT_FOUND', 'Machine not found'),
      'machine_not_found'
    );
  }

  if (machine.classroomId !== input.classroomId) {
    throw withReason(
      new MachineExemptionError('BAD_REQUEST', 'Machine does not belong to classroom'),
      'machine_not_in_classroom'
    );
  }

  const oneOffRows = await executor
    .select({ id: schedules.id, endAt: schedules.endAt })
    .from(schedules)
    .where(
      and(
        eq(schedules.id, input.scheduleId),
        eq(schedules.classroomId, input.classroomId),
        eq(schedules.recurrence, 'one_off'),
        sql`${schedules.startAt} <= ${now} AND ${schedules.endAt} > ${now}`
      )
    )
    .limit(1);

  const oneOff = oneOffRows[0];
  if (oneOff) {
    const endAt = oneOff.endAt;
    if (!endAt) {
      throw new MachineExemptionError('BAD_REQUEST', 'Invalid one-off schedule endAt');
    }
    if (endAt.getTime() <= now.getTime()) {
      throw withReason(
        new MachineExemptionError('BAD_REQUEST', 'Schedule is not active'),
        'schedule_not_active'
      );
    }

    return await upsertMachineExemption(executor, {
      machineId: input.machineId,
      classroomId: input.classroomId,
      scheduleId: input.scheduleId,
      source: 'schedule',
      reason: null,
      createdBy: input.createdBy,
      groupId: input.groupId ?? null,
      expiresAt: endAt,
      id: options?.id,
    });
  }

  const { dayOfWeek, timeHHMM: currentTime } = getScheduleClock(now, options?.timeZone);
  if (dayOfWeek === 0 || dayOfWeek === 6) {
    throw withReason(
      new MachineExemptionError('BAD_REQUEST', 'Schedules are inactive on weekends'),
      'schedule_not_active'
    );
  }

  const scheduleRows = await executor
    .select({ id: schedules.id, endTime: schedules.endTime })
    .from(schedules)
    .where(
      and(
        eq(schedules.id, input.scheduleId),
        eq(schedules.classroomId, input.classroomId),
        weeklyRecurrenceWhereClause(),
        eq(schedules.dayOfWeek, dayOfWeek),
        sql`${schedules.startTime} <= ${currentTime}::time`,
        sql`${schedules.endTime} > ${currentTime}::time`
      )
    )
    .limit(1);

  const schedule = scheduleRows[0];
  if (!schedule) {
    throw withReason(
      new MachineExemptionError('BAD_REQUEST', 'Schedule is not active'),
      'schedule_not_active'
    );
  }

  if (schedule.endTime === null || schedule.endTime.length === 0) {
    throw new MachineExemptionError('BAD_REQUEST', 'Invalid schedule endTime');
  }

  return await upsertMachineExemption(executor, {
    machineId: input.machineId,
    classroomId: input.classroomId,
    scheduleId: input.scheduleId,
    source: 'schedule',
    reason: null,
    createdBy: input.createdBy,
    groupId: input.groupId ?? null,
    expiresAt: buildExpiresAtForScheduleEnd(now, schedule.endTime, options?.timeZone),
    id: options?.id,
  });
}

export async function createOperationalMachineExemption(
  executor: DbExecutor,
  input: CreateOperationalMachineExemptionInput,
  options?: OperationalMachineExemptionOptions
): Promise<MachineExemptionRow> {
  const now = input.now ?? new Date();
  const reason = input.reason.trim();

  let durationMs: number;
  if (input.durationMinutes !== undefined) {
    if (
      !Number.isInteger(input.durationMinutes) ||
      input.durationMinutes < 5 ||
      input.durationMinutes > 24 * 60
    ) {
      throw new MachineExemptionError(
        'BAD_REQUEST',
        'Duration must be an integer from 5 to 1440 minutes'
      );
    }
    durationMs = input.durationMinutes * 60 * 1000;
  } else if (
    input.durationHours !== undefined &&
    Number.isInteger(input.durationHours) &&
    input.durationHours >= 1 &&
    input.durationHours <= 24
  ) {
    durationMs = input.durationHours * 60 * 60 * 1000;
  } else {
    throw new MachineExemptionError(
      'BAD_REQUEST',
      'Duration must be an integer from 1 to 24 hours'
    );
  }

  if (reason.length < 3) {
    throw new MachineExemptionError('BAD_REQUEST', 'Reason is required');
  }

  const machineRows = await executor
    .select({ id: machines.id, classroomId: machines.classroomId })
    .from(machines)
    .where(eq(machines.id, input.machineId))
    .limit(1);
  const machine = machineRows[0];
  if (!machine) {
    throw withReason(
      new MachineExemptionError('NOT_FOUND', 'Machine not found'),
      'machine_not_found'
    );
  }

  if (machine.classroomId !== input.classroomId) {
    throw withReason(
      new MachineExemptionError('BAD_REQUEST', 'Machine does not belong to classroom'),
      'machine_not_in_classroom'
    );
  }

  return await upsertMachineExemption(executor, {
    machineId: input.machineId,
    classroomId: input.classroomId,
    scheduleId: null,
    source: 'operational',
    reason,
    createdBy: input.createdBy,
    groupId: input.groupId ?? null,
    expiresAt: new Date(now.getTime() + durationMs),
    id: options?.id,
  });
}
