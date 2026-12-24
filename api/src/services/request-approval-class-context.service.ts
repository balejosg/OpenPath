import { inArray } from 'drizzle-orm';
import type {
  ApprovalClassContext,
  TemporaryGroupSource,
} from '@openpath/domain-db/temporary-approval';
import { classrooms, db, machines } from '../db/index.js';
import { getMachineByHostname } from '../lib/classroom-storage-machines.js';
import { resolveClassroomPolicyScope } from '../lib/classroom-storage-policy.js';
import { resolveClassroomPolicyScopesForClassrooms } from '../lib/classroom-storage-policy.js';
import type { ClassroomPolicyScope } from '../lib/classroom-storage-shared.js';
import { getCurrentSchedule } from '../lib/schedule-storage-query.js';
import { getCurrentSchedulesByClassroomIds } from '../lib/schedule-storage-query.js';
import type { DBSchedule } from '../lib/schedule-storage-shared.js';
import { resolveScheduleWallTime } from '../lib/schedule-clock.js';

export interface RequestApprovalClassContext extends ApprovalClassContext {
  classroomDisplayName: string;
}

function toTemporaryGroupSource(
  source: ClassroomPolicyScope['currentGroupSource']
): TemporaryGroupSource | null {
  return source === 'manual' || source === 'schedule' || source === 'default' ? source : null;
}

function parseEndTime(endTime: string | null): { hours: number; minutes: number } | null {
  if (!endTime) return null;
  const [hoursRaw, minutesRaw] = endTime.split(':');
  const hours = Number.parseInt(hoursRaw ?? '', 10);
  const minutes = Number.parseInt(minutesRaw ?? '', 10);
  if (!Number.isFinite(hours) || !Number.isFinite(minutes)) return null;
  return { hours, minutes };
}

export function resolveScheduleEndAt(
  schedule: DBSchedule | null | undefined,
  now: Date
): Date | null {
  if (!schedule) return null;
  if (schedule.recurrence === 'one_off') {
    return schedule.endAt ?? null;
  }
  const parsed = parseEndTime(schedule.endTime);
  if (!parsed) return null;
  return resolveScheduleWallTime(now, parsed.hours, parsed.minutes);
}

function buildContextForScope(
  scope: ClassroomPolicyScope,
  schedule: DBSchedule | null | undefined,
  now: Date
): RequestApprovalClassContext | null {
  if (scope.currentGroupId === null) return null;
  const source = toTemporaryGroupSource(scope.currentGroupSource);
  if (source === null) return null;
  return {
    classroomId: scope.classroomId,
    classroomDisplayName: scope.classroomDisplayName,
    groupId: scope.currentGroupId,
    source,
    scheduleEndsAt: source === 'schedule' ? resolveScheduleEndAt(schedule, now) : null,
  };
}

export async function resolveRequestClassContext(
  request: { machineHostname: string | null },
  now: Date = new Date()
): Promise<RequestApprovalClassContext | null> {
  const hostname = request.machineHostname?.trim();
  if (!hostname) return null;

  const machine = await getMachineByHostname(hostname);
  if (!machine?.classroomId) return null;

  return resolveClassroomClassContext(machine.classroomId, now);
}

export async function resolveClassroomClassContext(
  classroomId: string,
  now: Date = new Date()
): Promise<RequestApprovalClassContext | null> {
  const scope = await resolveClassroomPolicyScope(classroomId, now);
  if (!scope) return null;

  const schedule =
    scope.currentGroupSource === 'schedule' ? await getCurrentSchedule(classroomId, now) : null;
  return buildContextForScope(scope, schedule, now);
}

export async function resolveRequestClassContextsByHostname(
  hostnames: readonly (string | null | undefined)[],
  now: Date = new Date()
): Promise<Map<string, RequestApprovalClassContext>> {
  const normalizedHostnames = [
    ...new Set(
      hostnames
        .map((hostname) => hostname?.trim().toLowerCase())
        .filter((hostname): hostname is string => Boolean(hostname))
    ),
  ];
  const contexts = new Map<string, RequestApprovalClassContext>();
  if (normalizedHostnames.length === 0) return contexts;

  const machineRows = await db
    .select({ hostname: machines.hostname, classroomId: machines.classroomId })
    .from(machines)
    .where(inArray(machines.hostname, normalizedHostnames));

  const classroomIds = [
    ...new Set(
      machineRows
        .map((row) => row.classroomId)
        .filter((classroomId): classroomId is string => classroomId !== null)
    ),
  ];
  if (classroomIds.length === 0) return contexts;

  const classroomRows = await db
    .select()
    .from(classrooms)
    .where(inArray(classrooms.id, classroomIds));

  const [scopes, schedules] = await Promise.all([
    resolveClassroomPolicyScopesForClassrooms(classroomRows, now),
    getCurrentSchedulesByClassroomIds(classroomIds, now),
  ]);

  for (const machine of machineRows) {
    if (!machine.classroomId) continue;
    const scope = scopes.get(machine.classroomId);
    if (!scope) continue;
    const context = buildContextForScope(scope, schedules.get(machine.classroomId), now);
    if (context) {
      contexts.set(machine.hostname.trim().toLowerCase(), context);
    }
  }

  return contexts;
}
