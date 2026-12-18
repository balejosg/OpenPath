import {
  ClassroomAppError,
  getClassroomAppRequestStatus as getClassroomAppRequestStatusPrimitive,
  listClassroomApprovedApps,
  submitClassroomAppRequest,
  type ClassroomAppRequestStatus,
} from '@openpath/domain-db/classroom-apps';
import type { ClassroomAppControlConfig, MachineAppRequestSubmit } from '@openpath/shared';

import { db } from '../db/index.js';
import type { AuthenticatedMachine } from '../lib/server-request-auth.js';

export type MachineClassroomAppErrorCode =
  | 'NOT_FOUND'
  | 'BAD_REQUEST'
  | 'NEVER_APPROVABLE'
  | 'CONFLICT';

export interface MachineClassroomAppError {
  code: MachineClassroomAppErrorCode;
  message: string;
}

export type MachineClassroomAppResult<T> =
  | { ok: true; data: T }
  | { ok: false; error: MachineClassroomAppError };

function mapDomainError(error: unknown): MachineClassroomAppError {
  if (error instanceof ClassroomAppError) {
    return { code: error.code, message: error.message };
  }
  throw error;
}

export async function getMachineAppControlConfig(
  classroomId: string
): Promise<ClassroomAppControlConfig> {
  const rows = await listClassroomApprovedApps(db, classroomId);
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
    return { ok: false, error: { code: 'NOT_FOUND', message: 'No classroom for this machine' } };
  }

  try {
    const result = await submitClassroomAppRequest(db, {
      classroomId: machine.classroomId,
      machineHostname: machine.hostname,
      publisherName: input.publisherName,
      productName: input.productName,
      displayName: input.displayName,
      sampleBinary: input.sampleBinary,
      reason: input.reason,
      clientVersion: input.clientVersion,
    });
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
    return { ok: false, error: { code: 'NOT_FOUND', message: 'No classroom for this machine' } };
  }

  const status = await getClassroomAppRequestStatusPrimitive(db, {
    requestId,
    classroomId: machine.classroomId,
  });
  if (status === null) {
    return { ok: false, error: { code: 'NOT_FOUND', message: 'Application request not found' } };
  }
  return { ok: true, data: status };
}
