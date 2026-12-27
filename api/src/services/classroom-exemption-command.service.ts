import {
  MachineExemptionError,
  createMachineExemption,
  createOperationalMachineExemption,
  deleteMachineExemption,
  getActiveMachineExemptionsByClassroom,
  getMachineExemptionById,
} from '../lib/exemption-storage.js';
import { canApproveGroup } from '../lib/auth-authorization.js';

import * as auth from '../lib/auth.js';
import { isAdmin } from '../lib/role-storage.js';
import { getCurrentSchedule } from '../lib/schedule-storage.js';
import DomainEventsService from './domain-events.service.js';
import { ensureUserCanAccessClassroom } from './classroom-access.service.js';
import type {
  ClassroomResult,
  ClassroomUser,
  CreateMachineExemptionInput,
  CreateOperationalMachineExemptionInput,
  MachineExemptionInfo,
} from './classroom-service-shared.js';
import { toMachineExemptionInfo } from './classroom-service-shared.js';
import { reasonOf } from '../lib/reasons.js';

export async function createExemptionForClassroom(
  user: ClassroomUser,
  input: CreateMachineExemptionInput
): Promise<ClassroomResult<MachineExemptionInfo>> {
  const access = await ensureUserCanAccessClassroom(user, input.classroomId);
  if (!access.ok) {
    return access;
  }

  if (access.data.currentGroupSource !== 'schedule') {
    return {
      ok: false,
      error: {
        code: 'BAD_REQUEST',
        message: 'Machine exemptions are only available while a schedule controls the classroom',
        reason: 'exemption_requires_schedule',
      },
    };
  }

  const currentSchedule = await getCurrentSchedule(input.classroomId, new Date());
  if (currentSchedule?.id !== input.scheduleId) {
    return {
      ok: false,
      error: {
        code: 'BAD_REQUEST',
        message: 'Schedule is not active for this classroom',
        reason: 'schedule_not_active',
      },
    };
  }

  if (input.groupId && !canApproveGroup(user, input.groupId)) {
    return {
      ok: false,
      error: {
        code: 'FORBIDDEN',
        message: 'You cannot apply this group',
        reason: 'group_permission_denied',
      },
    };
  }

  try {
    const created = await DomainEventsService.withQueuedEvents(async (events) => {
      const exemption = await createMachineExemption({
        machineId: input.machineId,
        classroomId: input.classroomId,
        scheduleId: input.scheduleId,
        createdBy: input.createdBy,
        groupId: input.groupId ?? null,
      });
      events.publishClassroomChanged(input.classroomId);
      return exemption;
    });

    return { ok: true, data: toMachineExemptionInfo(created) };
  } catch (error: unknown) {
    if (error instanceof MachineExemptionError) {
      return {
        ok: false,
        error: { code: error.code, message: error.message, ...reasonOf(error) },
      };
    }

    return {
      ok: false,
      error: { code: 'INTERNAL_SERVER_ERROR', message: 'Failed to create machine exemption' },
    };
  }
}

export async function createOperationalExemptionForClassroom(
  user: ClassroomUser,
  input: CreateOperationalMachineExemptionInput
): Promise<ClassroomResult<MachineExemptionInfo>> {
  const access = await ensureUserCanAccessClassroom(user, input.classroomId);
  if (!access.ok) {
    return access;
  }

  if (input.groupId && !canApproveGroup(user, input.groupId)) {
    return {
      ok: false,
      error: {
        code: 'FORBIDDEN',
        message: 'You cannot apply this group',
        reason: 'group_permission_denied',
      },
    };
  }

  try {
    const created = await DomainEventsService.withQueuedEvents(async (events) => {
      const exemption = await createOperationalMachineExemption({
        machineId: input.machineId,
        classroomId: input.classroomId,
        durationHours: input.durationHours,
        durationMinutes: input.durationMinutes,
        reason: input.reason,
        createdBy: input.createdBy,
        groupId: input.groupId ?? null,
      });
      events.publishClassroomChanged(input.classroomId);
      return exemption;
    });

    return { ok: true, data: toMachineExemptionInfo(created) };
  } catch (error: unknown) {
    if (error instanceof MachineExemptionError) {
      return {
        ok: false,
        error: { code: error.code, message: error.message, ...reasonOf(error) },
      };
    }

    return {
      ok: false,
      error: {
        code: 'INTERNAL_SERVER_ERROR',
        message: 'Failed to create operational machine exemption',
      },
    };
  }
}

export async function deleteExemptionForClassroom(
  user: ClassroomUser,
  exemptionId: string
): Promise<ClassroomResult<{ success: true }>> {
  const existing = await getMachineExemptionById(exemptionId);
  if (!existing) {
    return {
      ok: false,
      error: { code: 'NOT_FOUND', message: 'Exemption not found', reason: 'exemption_not_found' },
    };
  }

  const access = await ensureUserCanAccessClassroom(user, existing.classroomId);
  if (!access.ok) {
    return access;
  }

  if (
    existing.source === 'operational' &&
    !auth.isAdminToken(user) &&
    !(await isRevocableByTeacher(existing.createdBy))
  ) {
    return {
      ok: false,
      error: {
        code: 'FORBIDDEN',
        message: 'Only administrators can revoke exemptions created by an administrator',
        reason: 'exemption_admin_owned',
      },
    };
  }

  const deleted = await DomainEventsService.withQueuedEvents(async (events) => {
    const removed = await deleteMachineExemption(exemptionId);
    if (removed) {
      events.publishClassroomChanged(removed.classroomId);
    }
    return removed;
  });
  if (!deleted) {
    return {
      ok: false,
      error: { code: 'NOT_FOUND', message: 'Exemption not found', reason: 'exemption_not_found' },
    };
  }
  return { ok: true, data: { success: true } };
}

/**
 * Teachers may revoke timed exemptions created by teachers (any teacher with
 * access to the classroom), never those created by an administrator. An
 * exemption whose creator is unknown is treated as administrator-owned.
 */
async function isRevocableByTeacher(createdBy: string | null): Promise<boolean> {
  if (createdBy === null) {
    return false;
  }
  return !(await isAdmin(createdBy));
}

export async function listExemptionsForClassroom(
  user: ClassroomUser,
  classroomId: string
): Promise<ClassroomResult<{ classroomId: string; exemptions: MachineExemptionInfo[] }>> {
  const access = await ensureUserCanAccessClassroom(user, classroomId);
  if (!access.ok) {
    return access;
  }

  const rows = await getActiveMachineExemptionsByClassroom(classroomId, new Date());
  return {
    ok: true,
    data: {
      classroomId,
      exemptions: rows.map(toMachineExemptionInfo),
    },
  };
}
