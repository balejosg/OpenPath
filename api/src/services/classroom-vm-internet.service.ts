import {
  clearClassroomVmInternetAllowance,
  getClassroomVmInternet,
  resolveVmInternetAllowance,
  resolveVmInternetState,
  setClassroomVmInternetAllowance,
  setClassroomVmInternetDefault,
  summarizeVmInternetPostures,
  type ResolveVmInternetAllowanceResult,
  type VmInternetAllowDuration,
  type VmInternetState,
} from '@openpath/domain-db/classroom-vm-internet';
import type { ClassroomVmInternetStatus, MachineVmInternetConfig } from '@openpath/shared';

import { db } from '../db/index.js';
import * as classroomStorage from '../lib/classroom-storage.js';
import { getConfiguredScheduleTimeZone } from '../lib/schedule-clock.js';
import { ensureUserCanAccessClassroom } from './classroom-access.service.js';
import { notifyClassroomMachinesRefresh } from './classroom-apps.service.js';
import type { ClassroomResult, ClassroomUser } from './classroom-service-shared.js';
import {
  resolveClassroomClassContext,
  type RequestApprovalClassContext,
} from './request-approval-class-context.service.js';

const NOT_FOUND = {
  ok: false,
  error: { code: 'NOT_FOUND', message: 'Classroom not found', reason: 'classroom_not_found' },
} as const;

interface VmInternetSnapshot {
  classContext: RequestApprovalClassContext | null;
  state: VmInternetState;
}

async function resolveSnapshot(classroomId: string, now: Date): Promise<VmInternetSnapshot | null> {
  const [row, classContext] = await Promise.all([
    getClassroomVmInternet(db, classroomId),
    resolveClassroomClassContext(classroomId, now),
  ]);
  if (!row) return null;
  return { classContext, state: resolveVmInternetState(row, { now, classContext }) };
}

function resolveAllowance(
  duration: VmInternetAllowDuration,
  now: Date,
  classContext: RequestApprovalClassContext | null
): ResolveVmInternetAllowanceResult {
  return resolveVmInternetAllowance({
    duration,
    now,
    classContext,
    timeZone: getConfiguredScheduleTimeZone(),
  });
}

export async function getMachineVmInternetConfig(
  classroomId: string,
  now: Date = new Date()
): Promise<MachineVmInternetConfig> {
  const snapshot = await resolveSnapshot(classroomId, now);
  return {
    // A classroom that vanished mid-request stays blocked.
    blocked: snapshot?.state.blockedByDefault ?? true,
    allowedUntil: snapshot?.state.allowedUntil?.toISOString() ?? null,
  };
}

async function buildStatus(
  classroomId: string
): Promise<ClassroomResult<ClassroomVmInternetStatus>> {
  const now = new Date();
  const snapshot = await resolveSnapshot(classroomId, now);
  if (!snapshot) return NOT_FOUND;
  const machines = await classroomStorage.getMachinesByClassroom(classroomId);
  const { classContext, state } = snapshot;
  return {
    ok: true,
    data: {
      classroomId,
      blockedByDefault: state.blockedByDefault,
      allowedUntil: state.allowedUntil?.toISOString() ?? null,
      effective: state.effective,
      classActive: classContext !== null,
      classEndAvailable: resolveAllowance('class', now, classContext).ok,
      machines: summarizeVmInternetPostures(machines),
    },
  };
}

async function finishWrite(
  classroomId: string,
  exists: boolean
): Promise<ClassroomResult<ClassroomVmInternetStatus>> {
  if (!exists) return NOT_FOUND;
  await notifyClassroomMachinesRefresh(classroomId);
  return buildStatus(classroomId);
}

export async function getVmInternetForUser(
  user: ClassroomUser,
  classroomId: string
): Promise<ClassroomResult<ClassroomVmInternetStatus>> {
  const access = await ensureUserCanAccessClassroom(user, classroomId);
  if (!access.ok) return access;
  return buildStatus(classroomId);
}

export async function allowVmInternetForUser(
  user: ClassroomUser,
  input: { classroomId: string; duration: VmInternetAllowDuration }
): Promise<ClassroomResult<ClassroomVmInternetStatus>> {
  const access = await ensureUserCanAccessClassroom(user, input.classroomId);
  if (!access.ok) return access;

  const now = new Date();
  const classContext =
    input.duration === 'class' ? await resolveClassroomClassContext(input.classroomId, now) : null;
  const result = resolveAllowance(input.duration, now, classContext);
  if (!result.ok) {
    return { ok: false, error: { code: 'BAD_REQUEST', message: result.code } };
  }
  const exists = await setClassroomVmInternetAllowance(db, {
    classroomId: input.classroomId,
    allowance: result.allowance,
  });
  return finishWrite(input.classroomId, exists);
}

export async function blockVmInternetForUser(
  user: ClassroomUser,
  classroomId: string
): Promise<ClassroomResult<ClassroomVmInternetStatus>> {
  const access = await ensureUserCanAccessClassroom(user, classroomId);
  if (!access.ok) return access;
  return finishWrite(classroomId, await clearClassroomVmInternetAllowance(db, { classroomId }));
}

export async function setVmInternetDefaultForUser(
  user: ClassroomUser,
  input: { classroomId: string; blocked: boolean }
): Promise<ClassroomResult<ClassroomVmInternetStatus>> {
  const access = await ensureUserCanAccessClassroom(user, input.classroomId);
  if (!access.ok) return access;
  return finishWrite(input.classroomId, await setClassroomVmInternetDefault(db, input));
}
