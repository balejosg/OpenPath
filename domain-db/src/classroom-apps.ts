import { randomUUID } from 'node:crypto';
import { and, asc, desc, eq, inArray, sql } from 'drizzle-orm';
import { ClassroomAppIdentitySchema, isNeverApprovableProduct } from '@openpath/shared';
import type { DbExecutor } from './executor.js';
import type { ClassroomAppRequest, ClassroomApprovedApp } from './schema.js';
import { classroomAppRequests, classroomApprovedApps } from './schema.js';

export type ClassroomAppErrorCode = 'NOT_FOUND' | 'CONFLICT' | 'BAD_REQUEST' | 'NEVER_APPROVABLE';

export class ClassroomAppError extends Error {
  public readonly code: ClassroomAppErrorCode;

  public constructor(code: ClassroomAppErrorCode, message: string) {
    super(message);
    this.code = code;
  }
}

type TransactionCapableExecutor = DbExecutor & {
  transaction?: <T>(operation: (transaction: DbExecutor) => Promise<T>) => Promise<T>;
};

async function withTransaction<T>(
  executor: DbExecutor,
  operation: (transaction: DbExecutor) => Promise<T>
): Promise<T> {
  const transactional = executor as TransactionCapableExecutor;
  if (typeof transactional.transaction === 'function') {
    return transactional.transaction(operation);
  }
  return operation(executor);
}

function validateIdentity(publisherName: string, productName: string): void {
  if (isNeverApprovableProduct(productName)) {
    throw new ClassroomAppError('NEVER_APPROVABLE', 'Product is never approvable');
  }
  const identity = ClassroomAppIdentitySchema.safeParse({ publisherName, productName });
  if (!identity.success) {
    throw new ClassroomAppError('BAD_REQUEST', 'Invalid application identity');
  }
}

export interface SubmitClassroomAppRequestInput {
  classroomId: string;
  machineHostname: string;
  publisherName: string;
  productName: string;
  displayName: string;
  sampleBinary: string;
  reason?: string | undefined;
  clientVersion?: string | undefined;
}

export interface SubmitClassroomAppRequestResult {
  requestId: string | null;
  status: 'pending' | 'already_approved';
  aggregated: boolean;
}

export async function submitClassroomAppRequest(
  executor: DbExecutor,
  input: SubmitClassroomAppRequestInput
): Promise<SubmitClassroomAppRequestResult> {
  const parsed = ClassroomAppIdentitySchema.safeParse({
    publisherName: input.publisherName,
    productName: input.productName,
  });
  if (!parsed.success) {
    throw new ClassroomAppError('BAD_REQUEST', 'Invalid application identity');
  }
  validateIdentity(input.publisherName, input.productName);
  if (
    input.displayName.trim().length === 0 ||
    input.displayName.length > 255 ||
    input.sampleBinary.trim().length === 0 ||
    input.sampleBinary.length > 255 ||
    (input.reason !== undefined && input.reason.length > 200) ||
    (input.clientVersion !== undefined && input.clientVersion.length > 50) ||
    input.machineHostname.trim().length === 0 ||
    input.machineHostname.length > 255
  ) {
    throw new ClassroomAppError('BAD_REQUEST', 'Invalid application request metadata');
  }

  const existingApproved = await executor
    .select({ id: classroomApprovedApps.id })
    .from(classroomApprovedApps)
    .where(
      and(
        eq(classroomApprovedApps.classroomId, input.classroomId),
        eq(classroomApprovedApps.publisherName, input.publisherName),
        eq(classroomApprovedApps.productName, input.productName)
      )
    )
    .limit(1);
  if (existingApproved.length > 0) {
    return { requestId: null, status: 'already_approved', aggregated: false };
  }

  const normalizedReason =
    input.reason !== undefined && input.reason.trim().length > 0 ? input.reason.trim() : null;
  const id = `appreq_${randomUUID().replace(/-/g, '').slice(0, 32)}`;
  const inserted = await executor
    .insert(classroomAppRequests)
    .values({
      id,
      classroomId: input.classroomId,
      publisherName: input.publisherName,
      productName: input.productName,
      displayName: input.displayName,
      sampleBinary: input.sampleBinary,
      reason: normalizedReason,
      clientVersion: input.clientVersion ?? null,
      status: 'pending',
      requestCount: 1,
      machineHostnames: [input.machineHostname],
    })
    .onConflictDoUpdate({
      target: [
        classroomAppRequests.classroomId,
        classroomAppRequests.publisherName,
        classroomAppRequests.productName,
      ],
      targetWhere: sql`${classroomAppRequests.status} = 'pending'`,
      set: {
        requestCount: sql`${classroomAppRequests.requestCount} + 1`,
        machineHostnames: sql`CASE WHEN ${input.machineHostname} = ANY(${classroomAppRequests.machineHostnames}) THEN ${classroomAppRequests.machineHostnames} ELSE array_append(${classroomAppRequests.machineHostnames}, ${input.machineHostname}) END`,
        reason: sql`COALESCE(${classroomAppRequests.reason}, ${normalizedReason})`,
        updatedAt: sql`now()`,
      },
    })
    .returning({
      id: classroomAppRequests.id,
      inserted: sql<boolean>`xmax = 0`,
    });

  const row = inserted[0];
  if (!row) {
    throw new ClassroomAppError('CONFLICT', 'Could not submit application request');
  }
  return {
    requestId: row.id,
    status: 'pending',
    aggregated: !row.inserted,
  };
}

export async function listClassroomApprovedApps(
  executor: DbExecutor,
  classroomId: string
): Promise<ClassroomApprovedApp[]> {
  return executor
    .select()
    .from(classroomApprovedApps)
    .where(eq(classroomApprovedApps.classroomId, classroomId))
    .orderBy(asc(classroomApprovedApps.productName));
}

export interface GetClassroomAppRequestStatusInput {
  requestId: string;
  classroomId: string;
}

export async function getClassroomAppRequestStatus(
  executor: DbExecutor,
  input: GetClassroomAppRequestStatusInput
): Promise<{ status: 'pending' | 'approved' | 'rejected'; resolutionNote: string | null } | null> {
  const rows = await executor
    .select({
      status: classroomAppRequests.status,
      resolutionNote: classroomAppRequests.resolutionNote,
    })
    .from(classroomAppRequests)
    .where(
      and(
        eq(classroomAppRequests.id, input.requestId),
        eq(classroomAppRequests.classroomId, input.classroomId)
      )
    )
    .limit(1);
  const row = rows[0];
  if (!row) {
    return null;
  }
  return {
    status: row.status as 'pending' | 'approved' | 'rejected',
    resolutionNote: row.resolutionNote ?? null,
  };
}

export type ClassroomAppRequestStatus = 'pending' | 'approved' | 'rejected';

export async function listClassroomAppRequests(
  executor: DbExecutor,
  input: { classroomIds: string[]; status?: ClassroomAppRequestStatus | undefined }
): Promise<ClassroomAppRequest[]> {
  if (input.classroomIds.length === 0) {
    return [];
  }
  const conditions = [inArray(classroomAppRequests.classroomId, input.classroomIds)];
  if (input.status !== undefined) {
    conditions.push(eq(classroomAppRequests.status, input.status));
  }
  return executor
    .select()
    .from(classroomAppRequests)
    .where(and(...conditions))
    .orderBy(desc(classroomAppRequests.createdAt));
}

export async function getClassroomAppRequestClassroomId(
  executor: DbExecutor,
  requestId: string
): Promise<string | null> {
  const rows = await executor
    .select({ classroomId: classroomAppRequests.classroomId })
    .from(classroomAppRequests)
    .where(eq(classroomAppRequests.id, requestId))
    .limit(1);
  return rows[0]?.classroomId ?? null;
}

export async function getClassroomApprovedAppClassroomId(
  executor: DbExecutor,
  approvedAppId: string
): Promise<string | null> {
  const rows = await executor
    .select({ classroomId: classroomApprovedApps.classroomId })
    .from(classroomApprovedApps)
    .where(eq(classroomApprovedApps.id, approvedAppId))
    .limit(1);
  return rows[0]?.classroomId ?? null;
}

export async function approveClassroomAppRequest(
  executor: DbExecutor,
  input: { requestId: string; approvedBy: string }
): Promise<{ classroomId: string; approvedAppId: string }> {
  return withTransaction(executor, async (transaction) => {
    const requests = await transaction
      .select({
        id: classroomAppRequests.id,
        classroomId: classroomAppRequests.classroomId,
        publisherName: classroomAppRequests.publisherName,
        productName: classroomAppRequests.productName,
        status: classroomAppRequests.status,
      })
      .from(classroomAppRequests)
      .where(eq(classroomAppRequests.id, input.requestId))
      .limit(1);
    const request = requests[0];
    if (!request) {
      throw new ClassroomAppError('NOT_FOUND', 'Application request not found');
    }
    if (request.status !== 'pending') {
      throw new ClassroomAppError('CONFLICT', 'Application request is not pending');
    }
    validateIdentity(request.publisherName, request.productName);

    const now = new Date();
    const updated = await transaction
      .update(classroomAppRequests)
      .set({
        status: 'approved',
        resolvedAt: now,
        resolvedBy: input.approvedBy,
        updatedAt: now,
      })
      .where(
        and(
          eq(classroomAppRequests.id, input.requestId),
          eq(classroomAppRequests.status, 'pending')
        )
      )
      .returning({ id: classroomAppRequests.id });
    if (updated.length === 0) {
      throw new ClassroomAppError('CONFLICT', 'Application request is not pending');
    }

    const approvedAppId = `app_${randomUUID().replace(/-/g, '').slice(0, 32)}`;
    const inserted = await transaction
      .insert(classroomApprovedApps)
      .values({
        id: approvedAppId,
        classroomId: request.classroomId,
        publisherName: request.publisherName,
        productName: request.productName,
        approvedBy: input.approvedBy,
        approvedAt: now,
        sourceRequestId: request.id,
      })
      .onConflictDoNothing({
        target: [
          classroomApprovedApps.classroomId,
          classroomApprovedApps.publisherName,
          classroomApprovedApps.productName,
        ],
      })
      .returning({ id: classroomApprovedApps.id });

    if (inserted[0]) {
      return { classroomId: request.classroomId, approvedAppId: inserted[0].id };
    }
    const existing = await transaction
      .select({ id: classroomApprovedApps.id })
      .from(classroomApprovedApps)
      .where(
        and(
          eq(classroomApprovedApps.classroomId, request.classroomId),
          eq(classroomApprovedApps.publisherName, request.publisherName),
          eq(classroomApprovedApps.productName, request.productName)
        )
      )
      .limit(1);
    if (!existing[0]) {
      throw new ClassroomAppError('CONFLICT', 'Could not approve application request');
    }
    return { classroomId: request.classroomId, approvedAppId: existing[0].id };
  });
}

export async function rejectClassroomAppRequest(
  executor: DbExecutor,
  input: { requestId: string; resolvedBy: string; note?: string | undefined }
): Promise<{ classroomId: string }> {
  if (input.note !== undefined && input.note.length > 500) {
    throw new ClassroomAppError('BAD_REQUEST', 'Resolution note is too long');
  }
  const requests = await executor
    .select({
      id: classroomAppRequests.id,
      classroomId: classroomAppRequests.classroomId,
      status: classroomAppRequests.status,
    })
    .from(classroomAppRequests)
    .where(eq(classroomAppRequests.id, input.requestId))
    .limit(1);
  const request = requests[0];
  if (!request) {
    throw new ClassroomAppError('NOT_FOUND', 'Application request not found');
  }
  if (request.status !== 'pending') {
    throw new ClassroomAppError('CONFLICT', 'Application request is not pending');
  }
  const now = new Date();
  const updated = await executor
    .update(classroomAppRequests)
    .set({
      status: 'rejected',
      resolvedAt: now,
      resolvedBy: input.resolvedBy,
      resolutionNote: input.note ?? null,
      updatedAt: now,
    })
    .where(
      and(eq(classroomAppRequests.id, input.requestId), eq(classroomAppRequests.status, 'pending'))
    )
    .returning({ id: classroomAppRequests.id });
  if (updated.length === 0) {
    throw new ClassroomAppError('CONFLICT', 'Application request is not pending');
  }
  return { classroomId: request.classroomId };
}

export async function removeClassroomApprovedApp(
  executor: DbExecutor,
  input: { approvedAppId: string }
): Promise<{ classroomId: string }> {
  const deleted = await executor
    .delete(classroomApprovedApps)
    .where(eq(classroomApprovedApps.id, input.approvedAppId))
    .returning({ classroomId: classroomApprovedApps.classroomId });
  const row = deleted[0];
  if (!row) {
    throw new ClassroomAppError('NOT_FOUND', 'Approved application not found');
  }
  return { classroomId: row.classroomId };
}
