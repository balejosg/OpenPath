/**
 * Actions on requests that were already reviewed: allow, change the duration,
 * remove the access (and undo it) and clear the history.
 */
import { filterRequestsByExclusiveAccess } from '@openpath/domain-db/classroom-exclusive-access';
import {
  deleteReviewedRequests,
  getRequestOrigins,
  restoreRequestAccess,
  revokeRequestAccess,
  setRequestAccessDuration,
} from '@openpath/domain-db/request-access';
import type { ApprovalDurationValue } from '@openpath/domain-db/temporary-approval';
import {
  touchWhitelistGroupsUpdatedAt,
  WhitelistRuleError,
} from '@openpath/domain-db/whitelist-rules';
import type { RequestAccessUndo, RevokeAccessMode } from '@openpath/shared/schemas';

import { db, withTransaction, type DbExecutor } from '../db/index.js';
import * as auth from '../lib/auth.js';
import type { JWTPayload } from '../lib/auth.js';

import { hasUnknownClassroom } from './groups-rules-shared.js';
import {
  applyRequestApproval,
  resolveApprovalDuration,
  type ApproveRequestOptions,
} from './request-command-review.service.js';
import {
  annotateAccessRequest,
  getStoredRequestById,
  type StoredDomainRequest,
} from './request-command-shared.js';
import { canReachRequestClassroom } from './request-query.service.js';
import type { RequestResult } from './request-service-shared.js';
import {
  defaultWhitelistRuleCommandDependencies,
  withWhitelistEvents,
} from './whitelist-rule-command.service.js';
import { reasonOf } from '../lib/reasons.js';

async function getManageableRequest(
  id: string,
  user: JWTPayload
): Promise<RequestResult<StoredDomainRequest>> {
  const request = await getStoredRequestById(id);
  if (!request) {
    return {
      ok: false,
      error: { code: 'NOT_FOUND', message: 'Request not found', reason: 'request_not_found' },
    };
  }

  if (
    !auth.canApproveGroup(user, request.groupId) ||
    !(await canReachRequestClassroom(user, request))
  ) {
    return {
      ok: false,
      error: {
        code: 'FORBIDDEN',
        message: 'You do not have permission to manage this request',
        reason: auth.canApproveGroup(user, request.groupId)
          ? 'classroom_exclusive'
          : 'group_permission_denied',
      },
    };
  }

  annotateAccessRequest(request);
  return { ok: true, data: request };
}

/**
 * Run a rule change on the request's group in one transaction. Endpoints are told
 * only after the commit, and only when a rule changed.
 */
async function changeGroupRules<TResult>(
  groupId: string,
  operation: (tx: DbExecutor) => Promise<{ data: TResult; rulesChanged: boolean }>
): Promise<RequestResult<TResult>> {
  try {
    const data = await withWhitelistEvents(
      defaultWhitelistRuleCommandDependencies,
      async (tx, events) => {
        const outcome = await operation(tx);
        if (outcome.rulesChanged) {
          await touchWhitelistGroupsUpdatedAt(tx, [groupId]);
          events.publishWhitelistChanged(groupId);
        }
        return outcome.data;
      }
    );
    return { ok: true, data };
  } catch (error) {
    if (error instanceof WhitelistRuleError) {
      return {
        ok: false,
        error: { code: error.code, message: error.message, ...reasonOf(error) },
      };
    }
    throw error;
  }
}

function reviewedRequestInput(
  request: StoredDomainRequest,
  user: JWTPayload,
  now: Date
): { requestId: string; groupId: string; domain: string; resolvedBy: string; now: Date } {
  return {
    requestId: request.id,
    groupId: request.groupId,
    domain: request.domain,
    resolvedBy: user.name,
    now,
  };
}

async function getStoredRequestAfterChange(
  id: string
): Promise<RequestResult<StoredDomainRequest>> {
  const updated = await getStoredRequestById(id);
  return updated
    ? { ok: true, data: updated }
    : {
        ok: false,
        error: { code: 'NOT_FOUND', message: 'Request not found', reason: 'request_not_found' },
      };
}

export async function allowRequest(
  id: string,
  user: JWTPayload,
  options: ApproveRequestOptions
): Promise<RequestResult<StoredDomainRequest>> {
  const found = await getManageableRequest(id, user);
  if (!found.ok) {
    return found;
  }

  if (found.data.status === 'pending') {
    return {
      ok: false,
      error: {
        code: 'BAD_REQUEST',
        message: 'Request is still pending',
        reason: 'request_still_pending',
      },
    };
  }

  return applyRequestApproval(found.data, undefined, user, options);
}

export async function setRequestDuration(
  id: string,
  user: JWTPayload,
  duration: ApprovalDurationValue
): Promise<RequestResult<StoredDomainRequest>> {
  const found = await getManageableRequest(id, user);
  if (!found.ok) {
    return found;
  }

  const now = new Date();
  const resolved = await resolveApprovalDuration(found.data, found.data.groupId, duration, now);
  if (!resolved.ok) {
    return resolved;
  }

  const changed = await changeGroupRules(found.data.groupId, async (tx) => {
    await setRequestAccessDuration(tx, {
      ...reviewedRequestInput(found.data, user, now),
      bounds: resolved.bounds,
      note: resolved.temporaryNote ?? 'Made permanent',
    });
    return { data: undefined, rulesChanged: true };
  });

  return changed.ok ? getStoredRequestAfterChange(id) : changed;
}

export async function revokeRequest(
  id: string,
  user: JWTPayload,
  mode: RevokeAccessMode
): Promise<RequestResult<{ undo: RequestAccessUndo }>> {
  const found = await getManageableRequest(id, user);
  if (!found.ok) {
    return found;
  }

  return changeGroupRules(found.data.groupId, async (tx) => {
    const undo = await revokeRequestAccess(tx, {
      ...reviewedRequestInput(found.data, user, new Date()),
      mode,
    });
    return { data: { undo }, rulesChanged: true };
  });
}

export async function restoreRequest(
  id: string,
  user: JWTPayload,
  undo: RequestAccessUndo
): Promise<RequestResult<{ restored: boolean }>> {
  const found = await getManageableRequest(id, user);
  if (!found.ok) {
    return found;
  }

  if (await hasUnknownClassroom(undo.removedRules)) {
    return {
      ok: false,
      error: {
        code: 'BAD_REQUEST',
        message: 'Classroom does not exist',
        reason: 'classroom_not_found',
      },
    };
  }

  return changeGroupRules(found.data.groupId, async (tx) => {
    const data = await restoreRequestAccess(tx, {
      ...reviewedRequestInput(found.data, user, new Date()),
      undo,
    });
    return { data, rulesChanged: data.restored };
  });
}

/** Delete reviewed requests. No rule changes, so endpoints are not told anything. */
export async function clearRequestHistory(
  ids: readonly string[],
  user: JWTPayload
): Promise<RequestResult<{ deleted: number }>> {
  const origins = await getRequestOrigins(db, ids);
  const reachable = await filterRequestsByExclusiveAccess(db, origins, {
    userId: user.sub,
    admin: auth.isAdminToken(user),
  });
  const hasGroupPermission = origins.every((origin) => auth.canApproveGroup(user, origin.groupId));
  if (reachable.length < origins.length || !hasGroupPermission) {
    return {
      ok: false,
      error: {
        code: 'FORBIDDEN',
        message: 'You do not have permission to manage these requests',
        reason: hasGroupPermission ? 'classroom_exclusive' : 'group_permission_denied',
      },
    };
  }

  const deleted = await withTransaction((tx) => deleteReviewedRequests(tx, ids));
  return { ok: true, data: { deleted } };
}
