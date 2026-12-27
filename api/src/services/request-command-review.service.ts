import * as auth from '../lib/auth.js';
import {
  findAllowingRule,
  findBlockingRules,
  getRequestBlockCause,
} from '../lib/request-block-cause.js';
import { normalizeRequestHost, ruleValueForApprovalScope } from '@openpath/shared/domain';
import type { ApprovalScope } from '@openpath/shared/schemas';
import {
  resolveTemporaryApprovalBounds,
  type ApprovalDurationValue,
  type TemporaryApprovalBounds,
} from '@openpath/domain-db/temporary-approval';
import { getConfiguredScheduleTimeZone, getScheduleClock } from '../lib/schedule-clock.js';
import { canReachRequestClassroom } from './request-query.service.js';
import { resolveRequestClassContext } from './request-approval-class-context.service.js';

import type { RequestResult } from './request-service-shared.js';
import {
  annotateAccessRequest,
  canApproveResolvedTarget,
  getStoredRequestById,
  resolveGroupTarget,
  toErrorMessage,
  updateStoredRequestStatus,
  type StoredDomainRequest,
} from './request-command-shared.js';
import { approveWhitelistRequest } from './whitelist-rule-command.service.js';
import type { JWTPayload } from '../lib/auth.js';
import type { Reason } from '../lib/reasons.js';

export interface ApproveRequestOptions {
  scope: ApprovalScope;
  unblock: boolean;
  duration: ApprovalDurationValue;
}

export type ResolveApprovalDurationResult =
  | { ok: true; bounds: TemporaryApprovalBounds | null; temporaryNote: string | undefined }
  | { ok: false; error: { code: 'BAD_REQUEST'; message: string; reason: Reason } };

/** How long an access granted now lasts, with the note that says so. */
export async function resolveApprovalDuration(
  request: { machineHostname: string | null },
  targetGroupId: string,
  duration: ApprovalDurationValue,
  now: Date
): Promise<ResolveApprovalDurationResult> {
  const timeZone = getConfiguredScheduleTimeZone();
  const classContext = duration === 'class' ? await resolveRequestClassContext(request, now) : null;
  const boundsResult = resolveTemporaryApprovalBounds({
    duration,
    now,
    targetGroupId,
    classContext,
    timeZone,
  });
  if (!boundsResult.ok) {
    return {
      ok: false,
      error: {
        code: 'BAD_REQUEST',
        message: 'Class duration is not available for this request',
        reason: 'class_duration_unavailable',
      },
    };
  }
  const bounds = boundsResult.bounds;
  let temporaryNote: string | undefined;
  if (bounds !== null) {
    temporaryNote =
      bounds.boundGroupSource !== null && classContext !== null
        ? `Temporary until the class in ${classContext.classroomDisplayName} ends`
        : `Temporary until ${getScheduleClock(bounds.expiresAt, timeZone).timeHHMM}`;
  }

  return { ok: true, bounds, temporaryNote };
}

export async function approveRequest(
  id: string,
  groupId: string | undefined,
  user: JWTPayload,
  options: ApproveRequestOptions
): Promise<RequestResult<StoredDomainRequest>> {
  const request = await getStoredRequestById(id);
  if (!request) {
    return {
      ok: false,
      error: { code: 'NOT_FOUND', message: 'Request not found', reason: 'request_not_found' },
    };
  }

  if (request.status !== 'pending') {
    return {
      ok: false,
      error: {
        code: 'BAD_REQUEST',
        message: `Request is already ${request.status}`,
        reason: 'request_not_pending',
      },
    };
  }

  return applyRequestApproval(request, groupId, user, options);
}

/**
 * Grant the access a request asks for. The decision is written only if the
 * request still has the status it was read with.
 */
export async function applyRequestApproval(
  request: StoredDomainRequest,
  groupId: string | undefined,
  user: JWTPayload,
  options: ApproveRequestOptions
): Promise<RequestResult<StoredDomainRequest>> {
  const rawTargetGroup = groupId ?? request.groupId;
  const hasRawPermission = auth.canApproveGroup(user, rawTargetGroup);
  const resolvedTarget = await resolveGroupTarget(rawTargetGroup);

  const hasGroupPermission =
    hasRawPermission ||
    (resolvedTarget !== null && canApproveResolvedTarget(user, rawTargetGroup, resolvedTarget));
  if (!hasGroupPermission || !(await canReachRequestClassroom(user, request))) {
    return {
      ok: false,
      error: {
        code: 'FORBIDDEN',
        message: 'You do not have permission to approve for this group',
        reason: hasGroupPermission ? 'classroom_exclusive' : 'group_permission_denied',
      },
    };
  }

  if (!resolvedTarget) {
    return {
      ok: false,
      error: {
        code: 'BAD_REQUEST',
        message: 'Target group does not exist',
        reason: 'group_not_found',
      },
    };
  }

  annotateAccessRequest({ id: request.id, groupId: resolvedTarget.id });

  if (options.unblock && options.duration !== 'permanent') {
    return {
      ok: false,
      error: {
        code: 'BAD_REQUEST',
        message: 'Temporary approval is not available when unblocking blocked rules',
        reason: 'temporary_with_unblock',
      },
    };
  }

  const resolved = await resolveApprovalDuration(
    request,
    resolvedTarget.id,
    options.duration,
    new Date()
  );
  if (!resolved.ok) {
    return resolved;
  }
  const { bounds, temporaryNote } = resolved;

  const blockCause = await getRequestBlockCause(resolvedTarget.id, request.domain);

  if (blockCause.kind === 'blocked_by_rule' && !options.unblock) {
    return {
      ok: false,
      error: {
        code: 'BAD_REQUEST',
        message: `Blocked by rule ${blockCause.matchedRule}; approve with unblock to remove it`,
        reason: 'blocked_by_rule',
      },
    };
  }

  const host = normalizeRequestHost(request.domain);
  const ruleValue = ruleValueForApprovalScope(host, options.scope);
  // Every blocking rule that reaches the host is removed (a wildcard and an exact
  // rule can overlap); sibling blocks stay. A whitelist rule is created only when
  // nothing enabled already covers the chosen scope (host or whole family).
  const blockedRules =
    blockCause.kind === 'blocked_by_rule' ? await findBlockingRules(resolvedTarget.id, host) : [];
  const blockedList = blockedRules.join(', ');
  const allowedBy = await findAllowingRule(resolvedTarget.id, ruleValue);

  let resolutionNote: string | undefined;
  if (blockedList && allowedBy) {
    resolutionNote = `Removed blocking rule ${blockedList}; already allowed by ${allowedBy}`;
  } else if (allowedBy) {
    resolutionNote = `Already allowed by ${allowedBy}`;
  }

  try {
    const approval = await approveWhitelistRequest({
      bounds,
      domain: ruleValue,
      requestId: request.id,
      resolvedBy: user.name,
      targetGroup: resolvedTarget,
      expectedStatus: request.status,
      ...(resolutionNote ? { resolutionNote } : {}),
      // Nothing temporary is written when a permanent rule already covers it.
      ...(temporaryNote && !allowedBy ? { temporaryNote } : {}),
      ...(blockedRules.length > 0 ? { removeBlockedRules: blockedRules } : {}),
      ...(allowedBy ? { skipRuleCreation: true } : {}),
    });

    return { ok: true, data: approval.updated };
  } catch (error) {
    return {
      ok: false,
      error: { code: 'BAD_REQUEST', message: toErrorMessage(error) },
    };
  }
}

export async function rejectRequest(
  id: string,
  reason: string | undefined,
  user: JWTPayload
): Promise<RequestResult<StoredDomainRequest>> {
  const request = await getStoredRequestById(id);
  if (!request) {
    return {
      ok: false,
      error: { code: 'NOT_FOUND', message: 'Request not found', reason: 'request_not_found' },
    };
  }

  if (request.status !== 'pending') {
    return {
      ok: false,
      error: {
        code: 'BAD_REQUEST',
        message: `Request is already ${request.status}`,
        reason: 'request_not_pending',
      },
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
  const updated = await updateStoredRequestStatus(request.id, 'rejected', user.name, reason);
  if (!updated) {
    return {
      ok: false,
      error: {
        code: 'NOT_FOUND',
        message: 'Failed to update request status',
        reason: 'request_not_found',
      },
    };
  }

  return { ok: true, data: updated };
}
