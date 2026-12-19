import { resolveScheduleWallTime } from './schedule-clock.js';

export type ApprovalDurationValue = 'permanent' | 'class' | '1h' | '2h' | 'end_of_day';

export type TemporaryGroupSource = 'manual' | 'schedule' | 'default';

export interface TemporaryApprovalBounds {
  expiresAt: Date;
  boundClassroomId: string | null;
  boundGroupSource: TemporaryGroupSource | null;
}

export interface ApprovalClassContext {
  classroomId: string;
  groupId: string;
  source: TemporaryGroupSource;
  scheduleEndsAt: Date | null;
}

export type ResolveTemporaryApprovalBoundsResult =
  | { ok: true; bounds: TemporaryApprovalBounds | null }
  | { ok: false; code: 'CLASS_DURATION_UNAVAILABLE' };

const HOUR_MS = 3_600_000;

/**
 * Next midnight in the schedule timezone (00:00 of the following
 * schedule-timezone calendar day).
 */
export function endOfScheduleDay(now: Date, timeZone?: string): Date {
  return resolveScheduleWallTime(now, 24, 0, timeZone);
}

export function resolveTemporaryApprovalBounds(input: {
  duration: ApprovalDurationValue;
  now: Date;
  targetGroupId: string;
  classContext: ApprovalClassContext | null;
  timeZone?: string | undefined;
}): ResolveTemporaryApprovalBoundsResult {
  const { duration, now, targetGroupId, classContext, timeZone } = input;

  if (duration === 'permanent') {
    return { ok: true, bounds: null };
  }

  if (duration === '1h' || duration === '2h') {
    const hours = duration === '1h' ? 1 : 2;
    return {
      ok: true,
      bounds: {
        expiresAt: new Date(now.getTime() + hours * HOUR_MS),
        boundClassroomId: null,
        boundGroupSource: null,
      },
    };
  }

  if (duration === 'end_of_day') {
    return {
      ok: true,
      bounds: {
        expiresAt: endOfScheduleDay(now, timeZone),
        boundClassroomId: null,
        boundGroupSource: null,
      },
    };
  }

  if (classContext?.groupId !== targetGroupId) {
    return { ok: false, code: 'CLASS_DURATION_UNAVAILABLE' };
  }

  const dayEnd = endOfScheduleDay(now, timeZone);
  let expiresAt = dayEnd;
  if (classContext.source === 'schedule') {
    if (
      classContext.scheduleEndsAt === null ||
      classContext.scheduleEndsAt.getTime() <= now.getTime()
    ) {
      return { ok: false, code: 'CLASS_DURATION_UNAVAILABLE' };
    }
    expiresAt =
      classContext.scheduleEndsAt.getTime() < dayEnd.getTime()
        ? classContext.scheduleEndsAt
        : dayEnd;
  }

  return {
    ok: true,
    bounds: {
      expiresAt,
      boundClassroomId: classContext.classroomId,
      boundGroupSource: classContext.source,
    },
  };
}
