import { and, asc, eq, gt, inArray, isNull, ne, notExists, or, sql, type SQL } from 'drizzle-orm';
import { getStoredRoleAliases } from '@openpath/shared/roles';
import type { DbExecutor } from './executor.js';
import { classrooms, machines, roles, schedules, users } from './schema.js';

export interface ClassroomExclusiveAccess {
  exclusiveAccess: boolean;
  exclusiveTeacherId: string | null;
}

export interface ClassroomViewer {
  userId: string;
  admin: boolean;
}

/** A reservation whose owner loses the classroom when it becomes exclusive. */
export interface DisplacedReservation {
  id: string;
  teacherId: string;
  teacherName: string;
  recurrence: 'weekly' | 'one_off';
  dayOfWeek: number | null;
  startTime: string | null;
  endTime: string | null;
  startAt: Date | null;
  endAt: Date | null;
}

export type SetClassroomExclusiveTeacherResult =
  | { status: 'updated'; removedReservations: number }
  | { status: 'not_found' }
  | { status: 'unconfirmed_reservations' };

type TransactionCapableExecutor = DbExecutor & {
  transaction: <T>(operation: (transaction: DbExecutor) => Promise<T>) => Promise<T>;
};

/**
 * Whether exclusivity lets this user reach the classroom. It only ever closes
 * the door: callers still apply their own organization, role and group rules.
 */
export function exclusiveAccessAllows(
  classroom: ClassroomExclusiveAccess,
  viewer: ClassroomViewer
): boolean {
  if (!classroom.exclusiveAccess || viewer.admin) return true;
  return classroom.exclusiveTeacherId === viewer.userId;
}

function activeAdminRoleCondition(): SQL | undefined {
  return and(
    inArray(roles.role, [...getStoredRoleAliases('admin')]),
    or(isNull(roles.expiresAt), gt(roles.expiresAt, sql`now()`))
  );
}

function displacedReservationsCondition(
  executor: DbExecutor,
  input: { classroomId: string; teacherId: string; now: Date }
): SQL | undefined {
  return and(
    eq(schedules.classroomId, input.classroomId),
    ne(schedules.teacherId, input.teacherId),
    notExists(
      executor
        .select({ one: sql`1` })
        .from(roles)
        .where(and(eq(roles.userId, schedules.teacherId), activeAdminRoleCondition()))
    ),
    // Finished one-off reservations are history and no longer change the group.
    or(
      isNull(schedules.recurrence),
      ne(schedules.recurrence, 'one_off'),
      gt(schedules.endAt, input.now)
    )
  );
}

/**
 * Current reservations that belong to neither the teacher nor an administrator.
 * They would keep applying their group in a classroom their owner cannot see.
 */
export async function listDisplacedReservations(
  executor: DbExecutor,
  input: { classroomId: string; teacherId: string; now: Date }
): Promise<DisplacedReservation[]> {
  const rows = await executor
    .select({
      id: schedules.id,
      teacherId: schedules.teacherId,
      teacherName: users.name,
      recurrence: schedules.recurrence,
      dayOfWeek: schedules.dayOfWeek,
      startTime: schedules.startTime,
      endTime: schedules.endTime,
      startAt: schedules.startAt,
      endAt: schedules.endAt,
    })
    .from(schedules)
    .innerJoin(users, eq(users.id, schedules.teacherId))
    .where(displacedReservationsCondition(executor, input))
    .orderBy(
      asc(users.name),
      asc(schedules.dayOfWeek),
      asc(schedules.startTime),
      asc(schedules.startAt)
    );

  return rows.map((row) => ({
    ...row,
    recurrence: row.recurrence === 'one_off' ? 'one_off' : 'weekly',
  }));
}

/**
 * Gives the classroom to one teacher and deletes the reservations it displaces.
 * Nothing changes if a reservation exists that the administrator did not
 * confirm, so one created while the dialog was open is never deleted unseen.
 */
export async function setClassroomExclusiveTeacher(
  executor: DbExecutor,
  input: {
    classroomId: string;
    teacherId: string;
    confirmedReservationIds: readonly string[];
    now: Date;
  }
): Promise<SetClassroomExclusiveTeacherResult> {
  return (executor as TransactionCapableExecutor).transaction(async (transaction) => {
    const [locked] = await transaction
      .select({ id: classrooms.id })
      .from(classrooms)
      .where(eq(classrooms.id, input.classroomId))
      .for('update');
    if (!locked) return { status: 'not_found' };

    const displaced = await transaction
      .select({ id: schedules.id })
      .from(schedules)
      .where(displacedReservationsCondition(transaction, input));
    const confirmed = new Set(input.confirmedReservationIds);
    if (displaced.some((row) => !confirmed.has(row.id))) {
      return { status: 'unconfirmed_reservations' };
    }

    if (displaced.length > 0) {
      await transaction.delete(schedules).where(
        inArray(
          schedules.id,
          displaced.map((row) => row.id)
        )
      );
    }
    await transaction
      .update(classrooms)
      .set({ exclusiveAccess: true, exclusiveTeacherId: input.teacherId, updatedAt: new Date() })
      .where(eq(classrooms.id, input.classroomId));
    return { status: 'updated', removedReservations: displaced.length };
  });
}

/** Shares the classroom again. Returns false when the classroom is missing. */
export async function clearClassroomExclusiveAccess(
  executor: DbExecutor,
  classroomId: string
): Promise<boolean> {
  const updated = await executor
    .update(classrooms)
    .set({ exclusiveAccess: false, exclusiveTeacherId: null, updatedAt: new Date() })
    .where(eq(classrooms.id, classroomId))
    .returning({ id: classrooms.id });
  return updated.length > 0;
}

/**
 * Detaches a teacher who leaves. Their classrooms stay closed, reachable only by
 * administrators, until one is reassigned or shared again.
 */
export async function detachExclusiveTeacher(
  executor: DbExecutor,
  teacherId: string
): Promise<number> {
  const updated = await executor
    .update(classrooms)
    .set({ exclusiveTeacherId: null, updatedAt: new Date() })
    .where(eq(classrooms.exclusiveTeacherId, teacherId))
    .returning({ id: classrooms.id });
  return updated.length;
}

function normalizeHostname(hostname: string | null | undefined): string {
  return hostname?.trim().toLowerCase() ?? '';
}

/** Exclusivity of the classrooms where these machines are, by machine hostname. */
export async function listExclusiveAccessByHostname(
  executor: DbExecutor,
  hostnames: readonly (string | null | undefined)[]
): Promise<Map<string, ClassroomExclusiveAccess>> {
  const normalized = [...new Set(hostnames.map(normalizeHostname).filter(Boolean))];
  if (normalized.length === 0) return new Map();

  const rows = await executor
    .select({
      hostname: machines.hostname,
      exclusiveAccess: classrooms.exclusiveAccess,
      exclusiveTeacherId: classrooms.exclusiveTeacherId,
    })
    .from(machines)
    .innerJoin(classrooms, eq(classrooms.id, machines.classroomId))
    .where(
      and(
        eq(classrooms.exclusiveAccess, true),
        inArray(sql<string>`lower(${machines.hostname})`, normalized)
      )
    );

  return new Map(
    rows.map(({ hostname, ...access }) => [normalizeHostname(hostname), access] as const)
  );
}

/** Drops the items of classrooms that are exclusive to someone else. */
export async function filterByClassroomExclusiveAccess<T extends { classroomId: string }>(
  executor: DbExecutor,
  items: T[],
  viewer: ClassroomViewer
): Promise<T[]> {
  if (viewer.admin || items.length === 0) return items;
  const closed = await executor
    .select({
      id: classrooms.id,
      exclusiveAccess: classrooms.exclusiveAccess,
      exclusiveTeacherId: classrooms.exclusiveTeacherId,
    })
    .from(classrooms)
    .where(
      and(
        eq(classrooms.exclusiveAccess, true),
        inArray(classrooms.id, [...new Set(items.map((item) => item.classroomId))])
      )
    );
  const hidden = new Set(
    closed.filter((row) => !exclusiveAccessAllows(row, viewer)).map((row) => row.id)
  );
  return items.filter((item) => !hidden.has(item.classroomId));
}

/** Drops the requests sent from classrooms that are exclusive to someone else. */
export async function filterRequestsByExclusiveAccess<
  T extends { machineHostname?: string | null | undefined },
>(executor: DbExecutor, requests: T[], viewer: ClassroomViewer): Promise<T[]> {
  if (viewer.admin || requests.length === 0) return requests;
  const accessByHostname = await listExclusiveAccessByHostname(
    executor,
    requests.map((request) => request.machineHostname)
  );
  if (accessByHostname.size === 0) return requests;
  return requests.filter((request) => {
    const access = accessByHostname.get(normalizeHostname(request.machineHostname));
    return access === undefined || exclusiveAccessAllows(access, viewer);
  });
}

/**
 * Whether one of these pending requests reaches the same people as a new one from
 * `machineHostname`. A request from an exclusive classroom must not swallow the
 * same request from a shared one: the other teachers would never see it.
 */
export async function hasRequestWithSameAudience(
  executor: DbExecutor,
  pending: readonly { machineHostname: string | null }[],
  machineHostname: string | null | undefined
): Promise<boolean> {
  if (pending.length === 0) return false;
  const accessByHostname = await listExclusiveAccessByHostname(executor, [
    machineHostname,
    ...pending.map((request) => request.machineHostname),
  ]);
  const audience = (hostname: string | null | undefined): string => {
    const access = accessByHostname.get(normalizeHostname(hostname));
    return access === undefined ? 'shared' : `exclusive:${access.exclusiveTeacherId ?? ''}`;
  };
  const target = audience(machineHostname);
  return pending.some((request) => audience(request.machineHostname) === target);
}

/** Keeps the users who may hear about a request from this machine. */
export async function filterUserIdsByExclusiveAccess(
  executor: DbExecutor,
  machineHostname: string | null | undefined,
  userIds: readonly string[]
): Promise<Set<string>> {
  const all = new Set(userIds);
  if (all.size === 0) return all;
  const accessByHostname = await listExclusiveAccessByHostname(executor, [machineHostname]);
  const access = accessByHostname.get(normalizeHostname(machineHostname));
  if (access === undefined) return all;

  const adminRows = await executor
    .select({ userId: roles.userId })
    .from(roles)
    .where(and(inArray(roles.userId, [...all]), activeAdminRoleCondition()));
  const admins = new Set(adminRows.map((row) => row.userId));
  return new Set(
    [...all].filter((userId) =>
      exclusiveAccessAllows(access, { userId, admin: admins.has(userId) })
    )
  );
}
