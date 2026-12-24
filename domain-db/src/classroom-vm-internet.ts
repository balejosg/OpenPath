import { eq } from 'drizzle-orm';
import type { ClassroomVmInternetStatus } from '@openpath/shared';
import type { DbExecutor } from './executor.js';
import { classrooms } from './schema.js';
import {
  resolveTemporaryApprovalBounds,
  type ApprovalClassContext,
  type TemporaryGroupSource,
} from './temporary-approval.js';

export type VmInternetAllowDuration = 'class' | '1h' | '2h' | 'end_of_day';

export interface VmInternetAllowance {
  allowedUntil: Date;
  boundGroupId: string | null;
  boundGroupSource: TemporaryGroupSource | null;
}

export type ResolveVmInternetAllowanceResult =
  | { ok: true; allowance: VmInternetAllowance }
  | { ok: false; code: 'CLASS_DURATION_UNAVAILABLE' };

export interface ClassroomVmInternetRow {
  vmInternetBlocked: boolean;
  vmInternetAllowedUntil: Date | null;
  vmInternetBoundGroupId: string | null;
  vmInternetBoundGroupSource: string | null;
}

export interface VmInternetState {
  blockedByDefault: boolean;
  allowedUntil: Date | null;
  effective: 'blocked' | 'allowed';
}

export type VmInternetMachineSummary = ClassroomVmInternetStatus['machines'];

export function resolveVmInternetAllowance(input: {
  duration: VmInternetAllowDuration;
  now: Date;
  classContext: ApprovalClassContext | null;
  timeZone?: string | undefined;
}): ResolveVmInternetAllowanceResult {
  const { duration, now, classContext, timeZone } = input;
  const result = resolveTemporaryApprovalBounds({
    duration,
    now,
    targetGroupId: classContext?.groupId ?? '',
    classContext,
    timeZone,
  });
  // Only 'permanent' yields null bounds, and it is not an allowance duration.
  if (!result.ok || result.bounds === null) {
    return { ok: false, code: 'CLASS_DURATION_UNAVAILABLE' };
  }
  const { expiresAt, boundGroupSource } = result.bounds;
  return {
    ok: true,
    allowance: {
      allowedUntil: expiresAt,
      boundGroupId: boundGroupSource === null ? null : (classContext?.groupId ?? null),
      boundGroupSource,
    },
  };
}

export function resolveVmInternetState(
  row: ClassroomVmInternetRow,
  context: { now: Date; classContext: ApprovalClassContext | null }
): VmInternetState {
  const { now, classContext } = context;
  const bound = row.vmInternetBoundGroupId !== null || row.vmInternetBoundGroupSource !== null;
  const boundStillApplies =
    !bound ||
    (classContext !== null &&
      classContext.groupId === row.vmInternetBoundGroupId &&
      classContext.source === row.vmInternetBoundGroupSource);
  const until = row.vmInternetAllowedUntil;
  const allowedUntil =
    until !== null && until.getTime() > now.getTime() && boundStillApplies ? until : null;

  return {
    blockedByDefault: row.vmInternetBlocked,
    allowedUntil,
    effective: !row.vmInternetBlocked || allowedUntil !== null ? 'allowed' : 'blocked',
  };
}

export async function getClassroomVmInternet(
  executor: DbExecutor,
  classroomId: string
): Promise<ClassroomVmInternetRow | null> {
  const [row] = await executor
    .select({
      vmInternetBlocked: classrooms.vmInternetBlocked,
      vmInternetAllowedUntil: classrooms.vmInternetAllowedUntil,
      vmInternetBoundGroupId: classrooms.vmInternetBoundGroupId,
      vmInternetBoundGroupSource: classrooms.vmInternetBoundGroupSource,
    })
    .from(classrooms)
    .where(eq(classrooms.id, classroomId))
    .limit(1);
  return row ?? null;
}

async function updateClassroomVmInternet(
  executor: DbExecutor,
  classroomId: string,
  values: Partial<ClassroomVmInternetRow>
): Promise<boolean> {
  const updated = await executor
    .update(classrooms)
    .set({ ...values, updatedAt: new Date() })
    .where(eq(classrooms.id, classroomId))
    .returning({ id: classrooms.id });
  return updated.length > 0;
}

export async function setClassroomVmInternetAllowance(
  executor: DbExecutor,
  input: { classroomId: string; allowance: VmInternetAllowance }
): Promise<boolean> {
  return updateClassroomVmInternet(executor, input.classroomId, {
    vmInternetAllowedUntil: input.allowance.allowedUntil,
    vmInternetBoundGroupId: input.allowance.boundGroupId,
    vmInternetBoundGroupSource: input.allowance.boundGroupSource,
  });
}

export async function clearClassroomVmInternetAllowance(
  executor: DbExecutor,
  input: { classroomId: string }
): Promise<boolean> {
  return updateClassroomVmInternet(executor, input.classroomId, {
    vmInternetAllowedUntil: null,
    vmInternetBoundGroupId: null,
    vmInternetBoundGroupSource: null,
  });
}

export async function setClassroomVmInternetDefault(
  executor: DbExecutor,
  input: { classroomId: string; blocked: boolean }
): Promise<boolean> {
  return updateClassroomVmInternet(executor, input.classroomId, {
    vmInternetBlocked: input.blocked,
  });
}

/** Puts every machine in exactly one bucket, from its last reported posture. */
export function summarizeVmInternetPostures(
  machines: readonly {
    hostname: string;
    configPosture?: Record<string, string> | null | undefined;
  }[]
): VmInternetMachineSummary {
  const summary: VmInternetMachineSummary = {
    total: machines.length,
    blocked: 0,
    allowed: 0,
    withoutVirtualBox: 0,
    pending: [],
    failed: [],
    unconfirmed: 0,
  };
  for (const { hostname, configPosture } of machines) {
    switch (configPosture?.vmInternet) {
      case 'blocked':
        summary.blocked += 1;
        break;
      case 'allowed':
        summary.allowed += 1;
        break;
      case 'none':
        summary.withoutVirtualBox += 1;
        break;
      case 'pending':
        summary.pending.push(hostname);
        break;
      case 'failed':
        summary.failed.push(hostname);
        break;
      default:
        summary.unconfirmed += 1;
    }
  }
  summary.pending.sort();
  summary.failed.sort();
  return summary;
}
