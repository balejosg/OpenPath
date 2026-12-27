import {
  listMachineHealthSnapshots,
  type MachineHealthSnapshot,
} from '@openpath/domain-db/machine-health';
import { db } from '../db/index.js';
import * as auth from '../lib/auth.js';
import * as classroomStorage from '../lib/classroom-storage.js';
import { resolveScheduleEnd } from '../lib/schedule-clock.js';
import { getUserNamesByIds } from '../lib/user-storage-query.js';
import type {
  ClassroomCurrentClass,
  ClassroomMachineListItem,
  ClassroomResult,
  ClassroomUser,
  ClassroomWithMachines,
} from './classroom-service-shared.js';
import {
  buildClassroomWithMachines,
  isMachineEligibleForHealth,
  toClassroomMachineListItem,
} from './classroom-service-shared.js';
import { accessRefusalReason, canAccessClassroomScope } from './classroom-access.service.js';

export async function listClassrooms(
  user?: ClassroomUser,
  now: Date = new Date()
): Promise<ClassroomWithMachines[]> {
  const classrooms = await classroomStorage.getAllClassrooms();
  const [machinesByClassroomId, policyData] = await Promise.all([
    classroomStorage.getMachinesByClassroomIds(classrooms.map((classroom) => classroom.id)),
    classroomStorage.resolveClassroomPolicyScopesAndSchedulesForClassrooms(classrooms, now),
  ]);

  const isAdmin = user !== undefined && auth.isAdminToken(user);
  const currentClassByClassroomId = new Map<string, ClassroomCurrentClass>();
  let healthByHostname = new Map<string, MachineHealthSnapshot>();

  if (isAdmin) {
    const classEnds = new Map<string, { teacherId: string; endsAt: Date }>();
    for (const classroom of classrooms) {
      const schedule = policyData.schedules.get(classroom.id);
      if (!schedule) continue;
      const endsAt = resolveScheduleEnd(schedule, now);
      if (!endsAt) continue;
      classEnds.set(classroom.id, { teacherId: schedule.teacherId, endsAt });
    }

    const teacherIds = [...new Set([...classEnds.values()].map((entry) => entry.teacherId))];
    const hostnames: string[] = [];
    for (const classroom of classrooms) {
      for (const machine of machinesByClassroomId.get(classroom.id) ?? []) {
        if (isMachineEligibleForHealth(machine, now)) {
          hostnames.push(machine.hostname);
        }
      }
    }

    const [teacherNames, healthSnapshots] = await Promise.all([
      getUserNamesByIds(teacherIds),
      listMachineHealthSnapshots(db, { hostnames, now }),
    ]);
    healthByHostname = healthSnapshots;

    for (const [classroomId, entry] of classEnds) {
      const teacherName = teacherNames.get(entry.teacherId)?.trim() ?? '';
      currentClassByClassroomId.set(classroomId, {
        teacherName: teacherName.length > 0 ? teacherName : null,
        endsAt: entry.endsAt.toISOString(),
      });
    }
  }

  const result = classrooms.map((classroom) =>
    buildClassroomWithMachines(
      classroom,
      machinesByClassroomId.get(classroom.id) ?? [],
      policyData.scopes.get(classroom.id),
      now,
      isAdmin
        ? {
            currentClass: currentClassByClassroomId.get(classroom.id) ?? null,
            healthByHostname,
          }
        : undefined
    )
  );

  if (user === undefined || isAdmin) {
    return result;
  }

  return result.filter((classroom) => canAccessClassroomScope(user, classroom));
}

export async function getClassroom(
  id: string,
  user?: ClassroomUser
): Promise<ClassroomResult<ClassroomWithMachines>> {
  const classroom = await classroomStorage.getClassroomById(id);
  if (!classroom) {
    return {
      ok: false,
      error: { code: 'NOT_FOUND', message: 'Classroom not found', reason: 'classroom_not_found' },
    };
  }

  const [rawMachines, scope] = await Promise.all([
    classroomStorage.getMachinesByClassroom(id),
    classroomStorage.resolveClassroomPolicyScope(id),
  ]);
  const result = buildClassroomWithMachines(classroom, rawMachines, scope);

  if (user && !canAccessClassroomScope(user, result)) {
    return {
      ok: false,
      error: {
        code: 'FORBIDDEN',
        message: 'You do not have access to this classroom',
        reason: accessRefusalReason(result),
      },
    };
  }

  return { ok: true, data: result };
}

export async function getStats(): Promise<Awaited<ReturnType<typeof classroomStorage.getStats>>> {
  return await classroomStorage.getStats();
}

export async function listMachines(classroomId?: string): Promise<ClassroomMachineListItem[]> {
  const allMachines = await classroomStorage.getAllMachines(classroomId);
  return allMachines.map(toClassroomMachineListItem);
}
