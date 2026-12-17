import { v4 as uuidv4 } from 'uuid';
import { and, eq, getTableColumns, gt, isNull, or } from 'drizzle-orm';
import { touchWhitelistGroupsUpdatedAt } from '@openpath/domain-db/whitelist-rules';
import { classrooms, db, schedules, users, whitelistGroups, whitelistRules } from '../db/index.js';
import type { DbExecutor } from '../db/index.js';
import { getRowCount } from './utils.js';
import { logger } from './logger.js';
import {
  dbGroupToApi,
  dbGroupToMeta,
  type GroupMeta,
  type GroupStats,
  type GroupUsage,
  type GroupUsageReason,
  type GroupVisibility,
  type GroupWithCounts,
  type SystemStatus,
} from './groups-storage-shared.js';

function groupWithCounts(
  group: typeof whitelistGroups.$inferSelect,
  ownerName: string | null,
  rules: (typeof whitelistRules.$inferSelect)[]
): GroupWithCounts {
  return {
    ...dbGroupToApi(group, ownerName),
    whitelistCount: rules.filter((rule) => rule.type === 'whitelist').length,
    blockedSubdomainCount: rules.filter((rule) => rule.type === 'blocked_subdomain').length,
    blockedPathCount: rules.filter((rule) => rule.type === 'blocked_path').length,
  };
}

export async function getAllGroups(): Promise<GroupWithCounts[]> {
  const groupRows = await db
    .select({ ...getTableColumns(whitelistGroups), ownerName: users.name })
    .from(whitelistGroups)
    .leftJoin(users, eq(whitelistGroups.ownerUserId, users.id));
  const rules = await db.select().from(whitelistRules);

  return groupRows.map(({ ownerName, ...group }) => {
    const groupRules = rules.filter((rule) => rule.groupId === group.id);
    return groupWithCounts(group, ownerName ?? null, groupRules);
  });
}

export async function getGroupById(id: string): Promise<GroupWithCounts | null> {
  const [row] = await db
    .select({ ...getTableColumns(whitelistGroups), ownerName: users.name })
    .from(whitelistGroups)
    .leftJoin(users, eq(whitelistGroups.ownerUserId, users.id))
    .where(eq(whitelistGroups.id, id));
  if (!row) return null;

  const { ownerName, ...group } = row;
  const rules = await db.select().from(whitelistRules).where(eq(whitelistRules.groupId, id));
  return groupWithCounts(group, ownerName ?? null, rules);
}

export async function getGroupMetaById(id: string): Promise<GroupMeta | null> {
  const [group] = await db
    .select()
    .from(whitelistGroups)
    .where(eq(whitelistGroups.id, id))
    .limit(1);
  if (!group) return null;
  return dbGroupToMeta(group);
}

export async function getGroupMetaByName(name: string): Promise<GroupMeta | null> {
  const [group] = await db
    .select()
    .from(whitelistGroups)
    .where(eq(whitelistGroups.name, name))
    .limit(1);
  if (!group) return null;
  return dbGroupToMeta(group);
}

export async function touchGroupUpdatedAt(id: string, executor: DbExecutor = db): Promise<void> {
  await touchWhitelistGroupsUpdatedAt(executor, [id]);
}

export async function getGroupByName(name: string): Promise<GroupWithCounts | null> {
  const [row] = await db
    .select({ ...getTableColumns(whitelistGroups), ownerName: users.name })
    .from(whitelistGroups)
    .leftJoin(users, eq(whitelistGroups.ownerUserId, users.id))
    .where(eq(whitelistGroups.name, name));
  if (!row) return null;

  const { ownerName, ...group } = row;
  const rules = await db.select().from(whitelistRules).where(eq(whitelistRules.groupId, group.id));
  return groupWithCounts(group, ownerName ?? null, rules);
}

export async function createGroup(
  name: string,
  displayName: string,
  opts?: {
    enabled?: boolean;
    visibility?: GroupVisibility;
    ownerUserId?: string | null;
  },
  executor: DbExecutor = db
): Promise<string> {
  const existing = await getGroupByName(name);
  if (existing) {
    throw new Error('UNIQUE_CONSTRAINT_VIOLATION');
  }

  const id = uuidv4();
  const enabled = opts?.enabled === false ? 0 : 1;
  const visibility = opts?.visibility ?? 'private';
  const ownerUserId = opts?.ownerUserId ?? null;

  await executor.insert(whitelistGroups).values({
    id,
    name,
    displayName,
    enabled,
    visibility,
    ownerUserId,
  });

  logger.debug('Created group', { id, name, visibility, ownerUserId });
  return id;
}

export async function updateGroup(
  id: string,
  displayName: string,
  enabled: boolean,
  visibility?: GroupVisibility
): Promise<void> {
  await db
    .update(whitelistGroups)
    .set({
      displayName,
      enabled: enabled ? 1 : 0,
      ...(visibility ? { visibility } : {}),
      updatedAt: new Date(),
    })
    .where(eq(whitelistGroups.id, id));

  logger.debug('Updated group', { id, displayName, enabled, visibility });
}

export async function deleteGroup(id: string): Promise<boolean> {
  const deleted =
    getRowCount(await db.delete(whitelistGroups).where(eq(whitelistGroups.id, id))) > 0;
  if (deleted) {
    logger.debug('Deleted group', { id });
  }
  return deleted;
}

/**
 * Classrooms that still depend on a group: as their default group, as the
 * manually applied (active) group, or through a weekly or not-yet-finished
 * one-off schedule. Finished one-off schedules do not count.
 */
export async function getGroupUsage(
  groupId: string,
  now: Date = new Date()
): Promise<GroupUsage[]> {
  const classroomRows = await db
    .select({
      id: classrooms.id,
      displayName: classrooms.displayName,
      name: classrooms.name,
      defaultGroupId: classrooms.defaultGroupId,
      activeGroupId: classrooms.activeGroupId,
    })
    .from(classrooms)
    .where(or(eq(classrooms.defaultGroupId, groupId), eq(classrooms.activeGroupId, groupId)));

  const scheduleRows = await db
    .select({
      id: classrooms.id,
      displayName: classrooms.displayName,
      name: classrooms.name,
    })
    .from(schedules)
    .innerJoin(classrooms, eq(schedules.classroomId, classrooms.id))
    .where(
      and(eq(schedules.groupId, groupId), or(isNull(schedules.endAt), gt(schedules.endAt, now)))
    );

  const byClassroom = new Map<string, GroupUsage>();
  const add = (
    row: { id: string; displayName: string; name: string },
    reason: GroupUsageReason
  ): void => {
    const existing = byClassroom.get(row.id);
    if (existing) {
      if (!existing.reasons.includes(reason)) existing.reasons.push(reason);
      return;
    }
    byClassroom.set(row.id, {
      classroomId: row.id,
      classroomName: row.displayName || row.name,
      reasons: [reason],
    });
  };

  for (const row of classroomRows) {
    if (row.defaultGroupId === groupId) add(row, 'default');
    if (row.activeGroupId === groupId) add(row, 'active');
  }
  for (const row of scheduleRows) {
    add(row, 'schedule');
  }

  return [...byClassroom.values()].sort((a, b) => a.classroomName.localeCompare(b.classroomName));
}

export async function getStats(): Promise<GroupStats> {
  const groups = await db.select().from(whitelistGroups);
  const rules = await db.select().from(whitelistRules);

  return {
    groupCount: groups.length,
    whitelistCount: rules.filter((rule) => rule.type === 'whitelist').length,
    blockedCount: rules.filter(
      (rule) => rule.type === 'blocked_subdomain' || rule.type === 'blocked_path'
    ).length,
  };
}

export async function getSystemStatus(): Promise<SystemStatus> {
  const groups = await db.select().from(whitelistGroups);
  const hasEnabledGroups = groups.some((group) => group.enabled === 1);

  return {
    enabled: hasEnabledGroups,
    totalGroups: groups.length,
    activeGroups: groups.filter((group) => group.enabled === 1).length,
    pausedGroups: groups.filter((group) => group.enabled === 0).length,
  };
}

export async function toggleSystemStatus(enable: boolean): Promise<SystemStatus> {
  const newStatus = enable ? 1 : 0;
  await db.update(whitelistGroups).set({ enabled: newStatus, updatedAt: new Date() });

  logger.info('System status toggled', { enabled: enable });
  return await getSystemStatus();
}
