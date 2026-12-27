import { filterRequestsByExclusiveAccess } from '@openpath/domain-db/classroom-exclusive-access';
import { getRequestAccesses } from '@openpath/domain-db/request-access';
import { db } from '../db/index.js';
import * as storage from '../lib/storage.js';
import * as groupsStorage from '../lib/groups-storage.js';
import * as auth from '../lib/auth.js';
import { getRequestBlockCauses, requestBlockCauseKey } from '../lib/request-block-cause.js';
import { resolveTemporaryApprovalBounds } from '@openpath/domain-db/temporary-approval';
import { getConfiguredScheduleTimeZone } from '../lib/schedule-clock.js';
import { resolveRequestClassContextsByHostname } from './request-approval-class-context.service.js';
import type { JWTPayload } from '../lib/auth.js';
import type { RequestStats } from '../types/storage.js';
import type { DomainRequest, RequestStatus } from '../types/index.js';
import type { RequestResult } from './request-service-shared.js';
import { annotateAccessRequest } from './request-command-shared.js';

export async function getRequestStatus(
  id: string
): Promise<RequestResult<Pick<DomainRequest, 'id' | 'domain' | 'status'>>> {
  const request = await storage.getRequestById(id);
  if (!request) {
    return {
      ok: false,
      error: { code: 'NOT_FOUND', message: 'Request not found', reason: 'request_not_found' },
    };
  }

  return {
    ok: true,
    data: {
      id: request.id,
      domain: request.domain,
      status: request.status,
    },
  };
}

async function attachBlockCauses(requests: DomainRequest[]): Promise<DomainRequest[]> {
  const pending = requests.filter((request) => request.status === 'pending');
  if (pending.length === 0) {
    return requests;
  }

  const causes = await getRequestBlockCauses(pending);

  return requests.map((request) => {
    if (request.status !== 'pending') {
      return request;
    }

    return {
      ...request,
      blockCause: causes.get(requestBlockCauseKey(request.groupId, request.domain)),
    };
  });
}

async function attachAccess(
  requests: DomainRequest[],
  now: Date = new Date()
): Promise<DomainRequest[]> {
  const reviewed = requests.filter((request) => request.status !== 'pending');
  if (reviewed.length === 0) {
    return requests;
  }

  const accesses = await getRequestAccesses(db, reviewed, now);

  return requests.map((request) => {
    const access = accesses.get(request.id);
    return access ? { ...request, access } : request;
  });
}

async function attachClassDurationAvailability(
  requests: DomainRequest[],
  now: Date = new Date()
): Promise<DomainRequest[]> {
  if (requests.length === 0) {
    return requests;
  }

  const contexts = await resolveRequestClassContextsByHostname(
    requests.map((request) => request.machineHostname),
    now
  );
  const timeZone = getConfiguredScheduleTimeZone();

  return requests.map((request) => {
    const hostname = request.machineHostname?.trim().toLowerCase();
    const classContext = hostname ? contexts.get(hostname) : undefined;
    const available =
      classContext !== undefined &&
      resolveTemporaryApprovalBounds({
        duration: 'class',
        now,
        targetGroupId: request.groupId,
        classContext,
        timeZone,
      }).ok;
    return {
      ...request,
      classDurationAvailable: available,
    };
  });
}

/** False when the request comes from a classroom that is exclusive to someone else. */
export async function canReachRequestClassroom(
  user: JWTPayload,
  request: { machineHostname?: string | null | undefined }
): Promise<boolean> {
  const viewer = { userId: user.sub, admin: auth.isAdminToken(user) };
  return (await filterRequestsByExclusiveAccess(db, [request], viewer)).length > 0;
}

export async function listRequests(
  status: RequestStatus | null,
  user: JWTPayload,
  scope?: 'own' | 'all'
): Promise<DomainRequest[]> {
  let requests = await storage.getAllRequests(status);

  const groups = auth.getApprovalGroups(user);
  if (groups !== 'all') {
    requests = await filterRequestsByExclusiveAccess(
      db,
      requests.filter((request) => groups.includes(request.groupId)),
      { userId: user.sub, admin: false }
    );
  } else if (scope === 'own') {
    const ownedGroups = await groupsStorage.getAllGroups();
    const ownedGroupIds = new Set(
      ownedGroups.filter((group) => group.ownerUserId === user.sub).map((group) => group.id)
    );
    requests = requests.filter((request) => ownedGroupIds.has(request.groupId));
  }

  const withCauses = await attachAccess(await attachBlockCauses(requests));
  return await attachClassDurationAvailability(withCauses);
}

export async function getRequest(
  id: string,
  user: JWTPayload
): Promise<RequestResult<DomainRequest>> {
  const request = await storage.getRequestById(id);
  if (!request) {
    return {
      ok: false,
      error: { code: 'NOT_FOUND', message: 'Request not found', reason: 'request_not_found' },
    };
  }

  const groups = auth.getApprovalGroups(user);
  const hasGroupPermission = groups === 'all' || groups.includes(request.groupId);
  if (!hasGroupPermission || !(await canReachRequestClassroom(user, request))) {
    return {
      ok: false,
      error: {
        code: 'FORBIDDEN',
        message: 'You do not have access to this request',
        reason: hasGroupPermission ? 'classroom_exclusive' : 'group_permission_denied',
      },
    };
  }

  annotateAccessRequest(request);
  const [requestWithCause] = await attachAccess(await attachBlockCauses([request]));
  return { ok: true, data: requestWithCause ?? request };
}

export async function getStats(): Promise<RequestStats> {
  return storage.getStats();
}

export async function listGroupsForUser(user: JWTPayload): Promise<
  {
    id: string;
    name: string;
    path: string;
    ownerUserId: string | null;
    ownerName: string | null;
  }[]
> {
  const allGroups = await groupsStorage.getAllGroups();
  const userGroups = auth.getApprovalGroups(user);
  const filteredGroups =
    userGroups === 'all'
      ? allGroups
      : allGroups.filter(
          (group) => userGroups.includes(group.name) || userGroups.includes(group.id)
        );

  return filteredGroups.map((group) => ({
    id: group.id,
    name: group.name,
    path: group.id,
    ownerUserId: group.ownerUserId,
    ownerName: group.ownerName,
  }));
}

export async function listBlockedDomains(groupId: string): Promise<string[]> {
  return groupsStorage.getBlockedSubdomains(groupId);
}

export async function checkDomainBlocked(
  groupId: string,
  domain: string
): Promise<{ blocked: boolean; matchedRule: string | null }> {
  return groupsStorage.isDomainBlocked(groupId, domain);
}

export function getApprovalGroupsForUser(user: JWTPayload): string[] | 'all' {
  return auth.getApprovalGroups(user);
}

export const RequestQueryService = {
  getRequestStatus,
  listRequests,
  getRequest,
  getStats,
  listGroupsForUser,
  listBlockedDomains,
  checkDomainBlocked,
  getApprovalGroupsForUser,
};

export default RequestQueryService;
