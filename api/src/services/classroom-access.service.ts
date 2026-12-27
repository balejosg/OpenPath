import { exclusiveAccessAllows } from '@openpath/domain-db/classroom-exclusive-access';
import * as auth from '../lib/auth.js';
import * as classroomStorage from '../lib/classroom-storage.js';
import type {
  ClassroomAccessResult,
  ClassroomAccessScope,
  ClassroomUser,
} from './classroom-service-shared.js';
import { normalizeCurrentGroupSource } from './classroom-service-shared.js';
import type { Reason } from '../lib/reasons.js';

type ClassroomExclusivityScope = Pick<
  ClassroomAccessScope,
  'exclusiveAccess' | 'exclusiveTeacherId'
>;

/**
 * Decides an exclusive classroom on its own: its teacher and administrators get
 * in, whatever group applies, and nobody else does. Null when it is shared.
 */
function resolveExclusiveAccess(
  user: ClassroomUser,
  scope: ClassroomExclusivityScope
): boolean | null {
  if (!scope.exclusiveAccess) {
    return null;
  }

  const admin = auth.isAdminToken(user);
  const teacher = user.roles.some((role) => role.role === 'teacher');
  return (admin || teacher) && exclusiveAccessAllows(scope, { userId: user.sub, admin });
}

function canAccessClassroomScope(
  user: ClassroomUser,
  scope: ClassroomExclusivityScope &
    Pick<ClassroomAccessScope, 'defaultGroupId' | 'activeGroupId' | 'currentGroupId'>
): boolean {
  if (auth.isAdminToken(user)) {
    return true;
  }

  const exclusive = resolveExclusiveAccess(user, scope);
  if (exclusive !== null) {
    return exclusive;
  }

  const candidateGroupIds = [
    scope.activeGroupId,
    scope.currentGroupId,
    scope.defaultGroupId,
  ].filter((groupId): groupId is string => typeof groupId === 'string' && groupId.length > 0);

  return candidateGroupIds.some((groupId) => auth.canApproveGroup(user, groupId));
}

/** Why a teacher was kept out of a classroom. */
export function accessRefusalReason(scope: ClassroomExclusivityScope): Reason {
  return scope.exclusiveAccess ? 'classroom_exclusive' : 'classroom_access_denied';
}

type ClassroomAccessPurpose = 'view' | 'enroll';

async function resolveClassroomAccessScope(
  classroomId: string
): Promise<ClassroomAccessScope | null> {
  const scope = await classroomStorage.resolveClassroomPolicyScope(classroomId);
  if (!scope) {
    return null;
  }

  return {
    id: scope.classroomId,
    name: scope.classroomName,
    displayName: scope.classroomDisplayName,
    defaultGroupId: scope.defaultGroupId,
    activeGroupId: scope.activeGroupId,
    currentGroupId: scope.currentGroupId,
    currentGroupSource: normalizeCurrentGroupSource(scope.currentGroupSource),
    exclusiveAccess: scope.exclusiveAccess,
    exclusiveTeacherId: scope.exclusiveTeacherId,
  };
}

function canUseClassroomScope(
  user: ClassroomUser,
  scope: ClassroomAccessScope,
  purpose: ClassroomAccessPurpose
): boolean {
  const exclusive = resolveExclusiveAccess(user, scope);
  if (exclusive !== null) {
    return exclusive;
  }

  if (purpose === 'enroll' && scope.currentGroupSource === 'none') {
    return true;
  }

  return canAccessClassroomScope(user, scope);
}

async function ensureUserCanUseClassroom(
  user: ClassroomUser,
  classroomId: string,
  purpose: ClassroomAccessPurpose
): Promise<ClassroomAccessResult> {
  const scope = await resolveClassroomAccessScope(classroomId);
  if (!scope) {
    return {
      ok: false,
      error: { code: 'NOT_FOUND', message: 'Classroom not found', reason: 'classroom_not_found' },
    };
  }

  if (!canUseClassroomScope(user, scope, purpose)) {
    return {
      ok: false,
      error: {
        code: 'FORBIDDEN',
        message: 'You do not have access to this classroom',
        reason: accessRefusalReason(scope),
      },
    };
  }

  return { ok: true, data: scope };
}

export async function ensureUserCanAccessClassroom(
  user: ClassroomUser,
  classroomId: string
): Promise<ClassroomAccessResult> {
  return ensureUserCanUseClassroom(user, classroomId, 'view');
}

export async function ensureUserCanEnrollClassroom(
  user: ClassroomUser,
  classroomId: string
): Promise<ClassroomAccessResult> {
  return ensureUserCanUseClassroom(user, classroomId, 'enroll');
}

export {
  canAccessClassroomScope,
  canUseClassroomScope,
  resolveClassroomAccessScope,
  ensureUserCanUseClassroom,
};
