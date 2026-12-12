/**
 * OpenPath - Strict Internet Access Control
 * Copyright (C) 2025 OpenPath Authors
 */

import { v4 as uuidv4 } from 'uuid';
import { and, eq, sql } from 'drizzle-orm';
import { db, roles } from '../db/index.js';
import type { DbExecutor } from '../db/index.js';
import { getRowCount } from './utils.js';
import type { AssignRoleData, Role } from '../types/storage.js';
import {
  activeRoleCondition,
  type DBRole,
  normalizeAndValidateRoleGroupIds,
  parseRoleExpiresAt,
  toRoleType,
} from './role-storage-shared.js';
import { getRoleById } from './role-storage-query.js';

export async function assignRole(
  roleData: Omit<AssignRoleData, 'expiresAt'> & {
    createdBy?: string;
    expiresAt?: string | Date | null;
  },
  executor: DbExecutor = db
): Promise<DBRole> {
  const { userId, role, groupIds, createdBy } = roleData;
  const resolvedExpiresAt = parseRoleExpiresAt(roleData.expiresAt);
  const validatedGroupIds = await normalizeAndValidateRoleGroupIds(groupIds);

  const existing = await executor.select().from(roles).where(eq(roles.userId, userId)).limit(1);

  if (existing[0]) {
    const updateValues: Partial<typeof roles.$inferInsert> = {
      role,
      groupIds: validatedGroupIds,
      expiresAt: resolvedExpiresAt,
      updatedAt: new Date(),
    };

    if (createdBy !== undefined) {
      updateValues.createdBy = createdBy;
    }

    const [updated] = await executor
      .update(roles)
      .set(updateValues)
      .where(eq(roles.id, existing[0].id))
      .returning();

    if (!updated) {
      throw new Error(`Failed to update role for user "${userId}"`);
    }

    return updated;
  }

  const id = `role_${uuidv4().slice(0, 8)}`;
  const [created] = await executor
    .insert(roles)
    .values({
      id,
      userId,
      role,
      groupIds: validatedGroupIds,
      createdBy: createdBy ?? null,
      expiresAt: resolvedExpiresAt,
    })
    .returning();

  if (!created) {
    throw new Error(`Failed to create role for user "${userId}"`);
  }

  return created;
}

export async function updateRoleGroups(
  roleId: string,
  groupIds: string[],
  now: Date = new Date()
): Promise<DBRole | null> {
  const validatedGroupIds = await normalizeAndValidateRoleGroupIds(groupIds);
  const [result] = await db
    .update(roles)
    .set({ groupIds: validatedGroupIds, updatedAt: new Date() })
    .where(and(eq(roles.id, roleId), activeRoleCondition(now)))
    .returning();

  return result ?? null;
}

export async function addGroupsToRole(
  roleId: string,
  groupIds: string[],
  now: Date = new Date()
): Promise<DBRole | null> {
  const existing = await getRoleById(roleId, now);
  if (!existing) return null;

  const existingGroups = existing.groupIds ?? [];
  return await updateRoleGroups(roleId, [...new Set([...existingGroups, ...groupIds])], now);
}

export async function removeGroupsFromRole(
  roleId: string,
  groupIds: string[],
  now: Date = new Date()
): Promise<DBRole | null> {
  const existing = await getRoleById(roleId, now);
  if (!existing) return null;

  const existingGroups = existing.groupIds ?? [];
  return await updateRoleGroups(
    roleId,
    existingGroups.filter((groupId) => !groupIds.includes(groupId)),
    now
  );
}

export async function revokeRole(roleId: string, _revokedBy?: string): Promise<boolean> {
  return getRowCount(await db.delete(roles).where(eq(roles.id, roleId))) > 0;
}

export async function revokeAllUserRoles(
  userId: string,
  _revokedBy?: string,
  executor: DbExecutor = db
): Promise<number> {
  return getRowCount(await executor.delete(roles).where(eq(roles.userId, userId)));
}

export async function removeGroupFromAllRoles(groupId: string): Promise<number> {
  const rolesWithGroup = await db
    .select()
    .from(roles)
    .where(sql`${roles.groupIds} @> ARRAY[${groupId}]::text[]`);

  let updatedCount = 0;
  for (const role of rolesWithGroup) {
    const nextGroups = (role.groupIds ?? []).filter((candidate: string) => candidate !== groupId);
    await db.update(roles).set({ groupIds: nextGroups }).where(eq(roles.id, role.id));
    updatedCount++;
  }

  return updatedCount;
}

export async function updateRole(
  roleId: string,
  data: Partial<Role>,
  now: Date = new Date()
): Promise<Role | null> {
  const updateValues: Partial<typeof roles.$inferInsert> = {};

  if (data.groupIds !== undefined) {
    updateValues.groupIds = await normalizeAndValidateRoleGroupIds(data.groupIds);
  }

  const updatingExpiresAt = data.expiresAt !== undefined;
  if (updatingExpiresAt) {
    updateValues.expiresAt = parseRoleExpiresAt(data.expiresAt);
  }

  if (Object.keys(updateValues).length === 0) {
    const existing = await getRoleById(roleId, now);
    return existing ? toRoleType(existing) : null;
  }

  updateValues.updatedAt = new Date();

  const whereClause = updatingExpiresAt
    ? eq(roles.id, roleId)
    : and(eq(roles.id, roleId), activeRoleCondition(now));

  const [result] = await db.update(roles).set(updateValues).where(whereClause).returning();
  return result ? toRoleType(result) : null;
}
