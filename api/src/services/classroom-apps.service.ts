import {
  ClassroomAppError,
  approveClassroomAppRequest as approveClassroomAppRequestPrimitive,
  getClassroomAppRequestClassroomId,
  getClassroomAppRequestStatus as getClassroomAppRequestStatusPrimitive,
  getClassroomApprovedAppClassroomId,
  listClassroomAppRequests as listClassroomAppRequestsPrimitive,
  listClassroomApprovedApps as listClassroomApprovedAppsPrimitive,
  rejectClassroomAppRequest as rejectClassroomAppRequestPrimitive,
  removeClassroomApprovedApp as removeClassroomApprovedAppPrimitive,
  submitClassroomAppRequest as submitClassroomAppRequestPrimitive,
  type ClassroomAppRequestStatus,
} from '@openpath/domain-db/classroom-apps';
import {
  getPublisherOrganization,
  hasInterpreterWarning,
  type ClassroomAppControlConfig,
  type ClassroomAppRequest,
  type ClassroomApprovedApp,
  type MachineAppRequestSubmit,
} from '@openpath/shared';

import { db } from '../db/index.js';
import * as auth from '../lib/auth.js';
import * as classroomStorage from '../lib/classroom-storage.js';
import * as groupsStorage from '../lib/groups-storage.js';
import { logger } from '../lib/logger.js';
import { notifyMachinesRefresh } from '../lib/rule-events.js';
import type { AuthenticatedMachine } from '../lib/server-request-auth.js';
import { ensureUserCanAccessClassroom } from './classroom-access.service.js';
import { listClassrooms } from './classroom-query.service.js';
import type {
  ClassroomResult,
  ClassroomServiceError,
  ClassroomUser,
} from './classroom-service-shared.js';
import { formatErrorMessage } from './classroom-service-shared.js';
import { annotateRequestLog } from '@openpath/shared/request-log';
import type { Reason } from '../lib/reasons.js';

export type MachineClassroomAppErrorCode =
  | 'NOT_FOUND'
  | 'BAD_REQUEST'
  | 'NEVER_APPROVABLE'
  | 'CONFLICT';

export interface MachineClassroomAppError {
  code: MachineClassroomAppErrorCode;
  message: string;
  reason: Reason;
}

const APP_ERROR_REASONS = {
  NOT_FOUND: 'app_request_not_found',
  BAD_REQUEST: 'invalid_app_request',
  NEVER_APPROVABLE: 'app_never_approvable',
  CONFLICT: 'app_request_conflict',
} as const satisfies Record<MachineClassroomAppErrorCode, Reason>;

export type MachineClassroomAppResult<T> =
  | { ok: true; data: T }
  | { ok: false; error: MachineClassroomAppError };

function mapDomainError(error: unknown): MachineClassroomAppError {
  if (error instanceof ClassroomAppError) {
    return { code: error.code, message: error.message, reason: APP_ERROR_REASONS[error.code] };
  }
  throw error;
}

export async function getMachineAppControlConfig(
  classroomId: string
): Promise<ClassroomAppControlConfig> {
  const rows = await listClassroomApprovedAppsPrimitive(db, classroomId);
  return {
    approvedApplications: rows.map((row) => ({
      publisherName: row.publisherName,
      productName: row.productName,
    })),
  };
}

export async function submitMachineAppRequest(
  machine: AuthenticatedMachine,
  input: MachineAppRequestSubmit
): Promise<
  MachineClassroomAppResult<{
    requestId: string | null;
    status: 'pending' | 'already_approved';
    aggregated: boolean;
  }>
> {
  if (!machine.classroomId) {
    return {
      ok: false,
      error: {
        code: 'NOT_FOUND',
        message: 'No classroom for this machine',
        reason: 'machine_without_classroom',
      },
    };
  }

  try {
    const result = await submitClassroomAppRequestPrimitive(db, {
      classroomId: machine.classroomId,
      machineHostname: machine.hostname,
      publisherName: input.publisherName,
      productName: input.productName,
      displayName: input.displayName,
      sampleBinary: input.sampleBinary,
      reason: input.reason,
      clientVersion: input.clientVersion,
    });
    annotateRequestLog({ 'openpath.request.id': result.requestId ?? undefined });
    return { ok: true, data: result };
  } catch (error: unknown) {
    if (error instanceof ClassroomAppError) {
      return { ok: false, error: mapDomainError(error) };
    }
    throw error;
  }
}

export async function getMachineAppRequestStatus(
  machine: AuthenticatedMachine,
  requestId: string
): Promise<
  MachineClassroomAppResult<{
    status: ClassroomAppRequestStatus;
    resolutionNote: string | null;
  }>
> {
  if (!machine.classroomId) {
    return {
      ok: false,
      error: {
        code: 'NOT_FOUND',
        message: 'No classroom for this machine',
        reason: 'machine_without_classroom',
      },
    };
  }

  const status = await getClassroomAppRequestStatusPrimitive(db, {
    requestId,
    classroomId: machine.classroomId,
  });
  if (status === null) {
    return {
      ok: false,
      error: {
        code: 'NOT_FOUND',
        message: 'Application request not found',
        reason: 'app_request_not_found',
      },
    };
  }
  annotateRequestLog({ 'openpath.request.id': requestId });
  return { ok: true, data: status };
}

export const classroomAppEvents = {
  notifyMachinesRefresh: (hostnames: string[]): Promise<void> => notifyMachinesRefresh(hostnames),
};

export async function notifyClassroomMachinesRefresh(classroomId: string): Promise<void> {
  try {
    const machines = await classroomStorage.getMachinesByClassroom(classroomId);
    const hostnames = machines
      .map((machine) => machine.hostname)
      .filter((hostname) => hostname.trim().length > 0);
    if (hostnames.length === 0) {
      return;
    }
    await classroomAppEvents.notifyMachinesRefresh(hostnames);
  } catch (error: unknown) {
    logger.warn('Failed to notify classroom machines refresh for app change', {
      classroomId,
      error: formatErrorMessage(error),
    });
  }
}

function toApprovedAppDto(
  row: Awaited<ReturnType<typeof listClassroomApprovedAppsPrimitive>>[number]
): ClassroomApprovedApp {
  return {
    id: row.id,
    classroomId: row.classroomId,
    publisherName: row.publisherName,
    productName: row.productName,
    approvedBy: row.approvedBy,
    approvedAt: (row.approvedAt ?? new Date(0)).toISOString(),
    sourceRequestId: row.sourceRequestId ?? null,
    publisherOrganization: getPublisherOrganization(row.publisherName),
    interpreterWarning: hasInterpreterWarning(row.productName),
  };
}

function toAppRequestDto(
  row: Awaited<ReturnType<typeof listClassroomAppRequestsPrimitive>>[number]
): ClassroomAppRequest {
  return {
    id: row.id,
    classroomId: row.classroomId,
    publisherName: row.publisherName,
    productName: row.productName,
    displayName: row.displayName,
    sampleBinary: row.sampleBinary,
    reason: row.reason ?? null,
    clientVersion: row.clientVersion ?? null,
    status: row.status as ClassroomAppRequestStatus,
    requestCount: row.requestCount,
    machineHostnames: [...row.machineHostnames],
    createdAt: (row.createdAt ?? new Date(0)).toISOString(),
    updatedAt: (row.updatedAt ?? new Date(0)).toISOString(),
    resolvedAt: row.resolvedAt?.toISOString() ?? null,
    resolvedBy: row.resolvedBy ?? null,
    resolutionNote: row.resolutionNote ?? null,
    publisherOrganization: getPublisherOrganization(row.publisherName),
    interpreterWarning: hasInterpreterWarning(row.productName),
  };
}

function mapClassroomAppError(error: unknown): ClassroomServiceError {
  if (error instanceof ClassroomAppError) {
    if (error.code === 'NEVER_APPROVABLE') {
      return { code: 'BAD_REQUEST', message: error.message };
    }
    return { code: error.code, message: error.message };
  }
  return { code: 'INTERNAL_SERVER_ERROR', message: formatErrorMessage(error) };
}

function resolveApprovedBy(user: ClassroomUser): string {
  const email = user.email.trim();
  return email.length > 0 ? email : user.sub;
}

export async function listClassroomApprovedAppsForUser(
  user: ClassroomUser,
  classroomId: string
): Promise<ClassroomResult<ClassroomApprovedApp[]>> {
  const access = await ensureUserCanAccessClassroom(user, classroomId);
  if (!access.ok) {
    return access;
  }
  try {
    const rows = await listClassroomApprovedAppsPrimitive(db, classroomId);
    return { ok: true, data: rows.map(toApprovedAppDto) };
  } catch (error: unknown) {
    return { ok: false, error: mapClassroomAppError(error) };
  }
}

export interface ListClassroomAppRequestsInput {
  classroomId?: string | undefined;
  status?: ClassroomAppRequestStatus | undefined;
  scope?: 'own' | 'all' | undefined;
}

async function filterOwnClassroomsForAdmin(
  user: ClassroomUser,
  classrooms: Awaited<ReturnType<typeof listClassrooms>>
): Promise<Awaited<ReturnType<typeof listClassrooms>>> {
  if (!auth.isAdminToken(user)) return classrooms;

  const groups = await groupsStorage.getAllGroups();
  const ownedGroupIds = new Set(
    groups.filter((group) => group.ownerUserId === user.sub).map((group) => group.id)
  );
  return classrooms.filter((classroom) =>
    [classroom.currentGroupId, classroom.defaultGroupId, classroom.activeGroupId].some(
      (groupId) => groupId !== null && ownedGroupIds.has(groupId)
    )
  );
}

export async function listClassroomAppRequestsForUser(
  user: ClassroomUser,
  input: ListClassroomAppRequestsInput
): Promise<ClassroomResult<ClassroomAppRequest[]>> {
  let classroomIds: string[];
  if (input.classroomId !== undefined) {
    const access = await ensureUserCanAccessClassroom(user, input.classroomId);
    if (!access.ok) {
      return access;
    }
    classroomIds = [input.classroomId];
  } else {
    let accessible = await listClassrooms(user);
    if (input.scope === 'own') {
      accessible = await filterOwnClassroomsForAdmin(user, accessible);
    }
    classroomIds = accessible.map((classroom) => classroom.id);
  }
  if (classroomIds.length === 0) {
    return { ok: true, data: [] };
  }
  try {
    const rows = await listClassroomAppRequestsPrimitive(db, {
      classroomIds,
      status: input.status,
    });
    return { ok: true, data: rows.map(toAppRequestDto) };
  } catch (error: unknown) {
    return { ok: false, error: mapClassroomAppError(error) };
  }
}

export async function approveClassroomAppRequestForUser(
  user: ClassroomUser,
  requestId: string
): Promise<ClassroomResult<ClassroomApprovedApp>> {
  const classroomId = await getClassroomAppRequestClassroomId(db, requestId);
  if (classroomId === null) {
    return { ok: false, error: { code: 'NOT_FOUND', message: 'Application request not found' } };
  }
  const access = await ensureUserCanAccessClassroom(user, classroomId);
  if (!access.ok) {
    return access;
  }
  try {
    const approved = await approveClassroomAppRequestPrimitive(db, {
      requestId,
      approvedBy: resolveApprovedBy(user),
    });
    await notifyClassroomMachinesRefresh(approved.classroomId);
    const rows = await listClassroomApprovedAppsPrimitive(db, approved.classroomId);
    const row = rows.find((entry) => entry.id === approved.approvedAppId);
    if (!row) {
      return {
        ok: false,
        error: { code: 'INTERNAL_SERVER_ERROR', message: 'Approved application not found' },
      };
    }
    return { ok: true, data: toApprovedAppDto(row) };
  } catch (error: unknown) {
    return { ok: false, error: mapClassroomAppError(error) };
  }
}

export async function rejectClassroomAppRequestForUser(
  user: ClassroomUser,
  input: { requestId: string; note?: string | undefined }
): Promise<ClassroomResult<{ ok: true }>> {
  const classroomId = await getClassroomAppRequestClassroomId(db, input.requestId);
  if (classroomId === null) {
    return { ok: false, error: { code: 'NOT_FOUND', message: 'Application request not found' } };
  }
  const access = await ensureUserCanAccessClassroom(user, classroomId);
  if (!access.ok) {
    return access;
  }
  try {
    await rejectClassroomAppRequestPrimitive(db, {
      requestId: input.requestId,
      resolvedBy: resolveApprovedBy(user),
      note: input.note,
    });
    return { ok: true, data: { ok: true } };
  } catch (error: unknown) {
    return { ok: false, error: mapClassroomAppError(error) };
  }
}

export async function removeClassroomApprovedAppForUser(
  user: ClassroomUser,
  approvedAppId: string
): Promise<ClassroomResult<{ ok: true }>> {
  const classroomId = await getClassroomApprovedAppClassroomId(db, approvedAppId);
  if (classroomId === null) {
    return { ok: false, error: { code: 'NOT_FOUND', message: 'Approved application not found' } };
  }
  const access = await ensureUserCanAccessClassroom(user, classroomId);
  if (!access.ok) {
    return access;
  }
  try {
    const removed = await removeClassroomApprovedAppPrimitive(db, { approvedAppId });
    await notifyClassroomMachinesRefresh(removed.classroomId);
    return { ok: true, data: { ok: true } };
  } catch (error: unknown) {
    return { ok: false, error: mapClassroomAppError(error) };
  }
}
