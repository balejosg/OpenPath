import { randomUUID } from 'node:crypto';
import { and, eq, inArray, isNull, lte, or, sql } from 'drizzle-orm';
import { v4 as uuidv4 } from 'uuid';
import type { MachineDecommissionAckInput } from '@openpath/shared';
import { db, machines } from '../db/index.js';
import { getRowCount } from './utils.js';
import type { DBMachine } from './classroom-storage-shared.js';

const CLEARED_DECOMMISSION_COLUMNS = {
  decommissionCommandId: null,
  decommissionRequestedAt: null,
  decommissionRequestedBy: null,
  decommissionStartedAt: null,
  decommissionAttempt: null,
  decommissionFailedAt: null,
  decommissionLastError: null,
} as const;

export async function getAllMachines(classroomId?: string): Promise<DBMachine[]> {
  if (classroomId) {
    return await db
      .select()
      .from(machines)
      .where(eq(machines.classroomId, classroomId))
      .orderBy(sql`${machines.createdAt} DESC`);
  }

  return await db
    .select()
    .from(machines)
    .orderBy(sql`${machines.createdAt} DESC`);
}

export async function getMachineById(id: string): Promise<DBMachine | null> {
  const result = await db.select().from(machines).where(eq(machines.id, id)).limit(1);
  return result[0] ?? null;
}

export async function getMachinesByClassroom(classroomId: string): Promise<DBMachine[]> {
  return await db.select().from(machines).where(eq(machines.classroomId, classroomId));
}

export async function getMachinesByClassroomIds(
  classroomIds: string[]
): Promise<Map<string, DBMachine[]>> {
  const normalizedClassroomIds = [...new Set(classroomIds.filter((id) => id.length > 0))];
  const machinesByClassroomId = new Map<string, DBMachine[]>(
    normalizedClassroomIds.map((id) => [id, []])
  );

  if (normalizedClassroomIds.length === 0) {
    return machinesByClassroomId;
  }

  const result = await db
    .select()
    .from(machines)
    .where(inArray(machines.classroomId, normalizedClassroomIds))
    .orderBy(sql`${machines.createdAt} DESC`);

  for (const machine of result) {
    if (!machine.classroomId) {
      continue;
    }

    const machineList = machinesByClassroomId.get(machine.classroomId);
    if (machineList) {
      machineList.push(machine);
    } else {
      machinesByClassroomId.set(machine.classroomId, [machine]);
    }
  }

  return machinesByClassroomId;
}

export async function getMachineByHostname(hostname: string): Promise<DBMachine | null> {
  const normalizedHostname = hostname.toLowerCase().trim();
  const result = await db
    .select()
    .from(machines)
    .where(eq(machines.hostname, normalizedHostname))
    .limit(1);

  return result[0] ?? null;
}

export async function registerMachine(machineData: {
  hostname: string;
  reportedHostname?: string;
  classroomId: string;
  version?: string;
}): Promise<DBMachine> {
  const { hostname, reportedHostname, classroomId, version } = machineData;
  const normalizedHostname = hostname.toLowerCase();
  const normalizedReportedHostname = reportedHostname?.trim() ?? normalizedHostname;

  const existing = await getMachineByHostname(normalizedHostname);
  if (existing) {
    const [result] = await db
      .update(machines)
      .set({
        classroomId,
        reportedHostname: normalizedReportedHostname,
        version: version ?? existing.version,
        lastSeen: new Date(),
        ...CLEARED_DECOMMISSION_COLUMNS,
      })
      .where(eq(machines.id, existing.id))
      .returning();

    if (!result) {
      throw new Error(`Failed to update machine "${hostname}"`);
    }
    return result;
  }

  const id = `machine_${uuidv4().slice(0, 8)}`;
  const [result] = await db
    .insert(machines)
    .values({
      id,
      hostname: normalizedHostname,
      reportedHostname: normalizedReportedHostname,
      classroomId,
      version: version ?? 'unknown',
    })
    .returning();

  if (!result) {
    throw new Error('Failed to register machine');
  }

  return result;
}

export async function updateMachineLastSeen(hostname: string): Promise<DBMachine | null> {
  const machine = await getMachineByHostname(hostname);
  if (!machine) return null;

  const [result] = await db
    .update(machines)
    .set({ lastSeen: new Date() })
    .where(eq(machines.id, machine.id))
    .returning();

  return result ?? null;
}

/**
 * Minimum age of `last_seen` before a delivery request writes it again.
 * Health reports already refresh it every minute, and the online threshold is
 * five minutes, so a one-minute refresh keeps the status accurate while
 * removing almost every write from the whitelist delivery path.
 */
export const MACHINE_LAST_SEEN_REFRESH_MS = 60_000;

function isLastSeenFresh(lastSeen: Date | null, now: Date): boolean {
  return lastSeen !== null && now.getTime() - lastSeen.getTime() < MACHINE_LAST_SEEN_REFRESH_MS;
}

function lastSeenRefreshCutoff(now: Date): Date {
  return new Date(now.getTime() - MACHINE_LAST_SEEN_REFRESH_MS);
}

function staleLastSeenPredicate(now: Date): ReturnType<typeof or> {
  return or(isNull(machines.lastSeen), lte(machines.lastSeen, lastSeenRefreshCutoff(now)));
}

/**
 * Records `last_seen` at most once per refresh interval. The caller already
 * has the machine row, so a fresh value needs no query at all. Stale values use
 * one conditional UPDATE that also avoids overwriting a newer write from
 * another API instance.
 */
export async function touchMachineLastSeen(
  machine: { id: string; lastSeen: Date | null },
  now: Date = new Date()
): Promise<boolean> {
  if (isLastSeenFresh(machine.lastSeen, now)) {
    return false;
  }

  const updated = await db
    .update(machines)
    .set({ lastSeen: now })
    .where(and(eq(machines.id, machine.id), staleLastSeenPredicate(now)))
    .returning({ id: machines.id });

  return updated.length > 0;
}

/**
 * Hostname variant for callers that only have the normalized agent hostname.
 * It uses the same conditional UPDATE, so it never overwrites a newer value
 * written by another instance.
 */
export async function touchMachineLastSeenByHostname(
  hostname: string,
  now: Date = new Date()
): Promise<boolean> {
  const normalizedHostname = hostname.toLowerCase().trim();
  const updated = await db
    .update(machines)
    .set({ lastSeen: now })
    .where(and(eq(machines.hostname, normalizedHostname), staleLastSeenPredicate(now)))
    .returning({ id: machines.id });

  return updated.length > 0;
}

export async function getMachineOnlyByHostname(hostname: string): Promise<DBMachine | null> {
  const normalizedHostname = hostname.toLowerCase().trim();
  const result = await db
    .select()
    .from(machines)
    .where(eq(machines.hostname, normalizedHostname))
    .limit(1);

  return result[0] ?? null;
}

export async function deleteMachine(hostname: string): Promise<boolean> {
  const machine = await getMachineByHostname(hostname);
  if (!machine) return false;

  return getRowCount(await db.delete(machines).where(eq(machines.id, machine.id))) > 0;
}

export async function removeMachinesByClassroom(classroomId: string): Promise<number> {
  return getRowCount(await db.delete(machines).where(eq(machines.classroomId, classroomId)));
}

export async function getMachineByDownloadTokenHash(tokenHash: string): Promise<DBMachine | null> {
  const result = await db
    .select()
    .from(machines)
    .where(eq(machines.downloadTokenHash, tokenHash))
    .limit(1);

  return result[0] ?? null;
}

export async function setMachineDownloadTokenHash(
  machineId: string,
  tokenHash: string
): Promise<DBMachine | null> {
  const [result] = await db
    .update(machines)
    .set({
      downloadTokenHash: tokenHash,
      downloadTokenLastRotatedAt: new Date(),
      updatedAt: new Date(),
    })
    .where(eq(machines.id, machineId))
    .returning();

  return result ?? null;
}

export async function getMachineTokenStatus(machineId: string): Promise<{
  hasToken: boolean;
  lastRotatedAt: Date | null;
} | null> {
  const result = await db
    .select({
      downloadTokenHash: machines.downloadTokenHash,
      downloadTokenLastRotatedAt: machines.downloadTokenLastRotatedAt,
    })
    .from(machines)
    .where(eq(machines.id, machineId))
    .limit(1);

  if (!result[0]) return null;

  return {
    hasToken: result[0].downloadTokenHash !== null,
    lastRotatedAt: result[0].downloadTokenLastRotatedAt,
  };
}

export async function deleteMachineInClassroom(
  machineId: string,
  classroomId: string
): Promise<boolean> {
  const deleted = await db
    .delete(machines)
    .where(and(eq(machines.id, machineId), eq(machines.classroomId, classroomId)))
    .returning({ id: machines.id });
  return deleted.length > 0;
}

/**
 * Marks a machine for remote decommission. Idempotent: a pending/started request
 * keeps its original commandId; a finally failed one reports 'already_failed'.
 */
export async function requestMachineDecommission(
  machineId: string,
  classroomId: string,
  userId: string
): Promise<{ commandId: string } | 'not_found' | 'already_failed'> {
  const scope = and(eq(machines.id, machineId), eq(machines.classroomId, classroomId));
  await db
    .update(machines)
    .set({
      decommissionCommandId: randomUUID(),
      decommissionRequestedAt: new Date(),
      decommissionRequestedBy: userId,
    })
    .where(and(scope, isNull(machines.decommissionCommandId)));

  const [row] = await db
    .select({
      commandId: machines.decommissionCommandId,
      failedAt: machines.decommissionFailedAt,
    })
    .from(machines)
    .where(scope)
    .limit(1);

  if (!row) return 'not_found';
  if (row.failedAt !== null) return 'already_failed';
  return row.commandId === null ? 'not_found' : { commandId: row.commandId };
}

/**
 * Marks every machine of the classroom that has no decommission yet. Idempotent
 * per machine: pending, started and finally failed rows keep their original
 * state and are counted as skipped.
 */
export async function requestClassroomMachinesDecommission(
  classroomId: string,
  userId: string
): Promise<{ requested: number; skipped: number; hostnames: string[] }> {
  const updated = await db
    .update(machines)
    .set({
      decommissionCommandId: sql`gen_random_uuid()::text`,
      decommissionRequestedAt: new Date(),
      decommissionRequestedBy: userId,
    })
    .where(and(eq(machines.classroomId, classroomId), isNull(machines.decommissionCommandId)))
    .returning({ hostname: machines.hostname });

  const [row] = await db
    .select({ count: sql<number>`COUNT(*)::int` })
    .from(machines)
    .where(eq(machines.classroomId, classroomId));

  return {
    requested: updated.length,
    skipped: Math.max(0, (row?.count ?? 0) - updated.length),
    hostnames: updated.map((machine) => machine.hostname),
  };
}

/** Removes every machine row of the classroom without uninstalling the agent. */
export async function forgetClassroomMachines(
  classroomId: string
): Promise<{ removed: number; hostnames: string[] }> {
  const removed = await db
    .delete(machines)
    .where(eq(machines.classroomId, classroomId))
    .returning({ hostname: machines.hostname });

  return {
    removed: removed.length,
    hostnames: removed.map((machine) => machine.hostname),
  };
}

/** Cancels a decommission that the agent has not started yet. */
export async function cancelMachineDecommission(
  machineId: string,
  classroomId: string
): Promise<'cancelled' | 'not_pending' | 'not_found'> {
  const scope = and(eq(machines.id, machineId), eq(machines.classroomId, classroomId));
  const cancelled = await db
    .update(machines)
    .set({ ...CLEARED_DECOMMISSION_COLUMNS })
    .where(
      and(
        scope,
        sql`${machines.decommissionCommandId} IS NOT NULL`,
        isNull(machines.decommissionStartedAt),
        isNull(machines.decommissionFailedAt)
      )
    )
    .returning({ id: machines.id });
  if (cancelled.length > 0) return 'cancelled';

  const [row] = await db.select({ id: machines.id }).from(machines).where(scope).limit(1);
  return row ? 'not_pending' : 'not_found';
}

/** Applies an agent ack as a single statement conditioned on the commandId. */
export async function acknowledgeMachineDecommission(
  machineId: string,
  ack: MachineDecommissionAckInput
): Promise<'ok' | 'stale_command'> {
  const matchesCommand = and(
    eq(machines.id, machineId),
    eq(machines.decommissionCommandId, ack.commandId)
  );

  let affected: number;
  if (ack.phase === 'completed') {
    const deleted = await db.delete(machines).where(matchesCommand).returning({ id: machines.id });
    affected = deleted.length;
  } else if (ack.phase === 'started') {
    const updated = await db
      .update(machines)
      .set({
        decommissionStartedAt: sql`COALESCE(${machines.decommissionStartedAt}, now())`,
      })
      .where(matchesCommand)
      .returning({ id: machines.id });
    affected = updated.length;
  } else {
    const updated = await db
      .update(machines)
      .set({
        decommissionAttempt: ack.attempt ?? null,
        decommissionLastError: ack.error ?? null,
        ...(ack.final === true ? { decommissionFailedAt: new Date() } : {}),
      })
      .where(and(matchesCommand, isNull(machines.decommissionFailedAt)))
      .returning({ id: machines.id });
    affected = updated.length;
  }

  return affected > 0 ? 'ok' : 'stale_command';
}
