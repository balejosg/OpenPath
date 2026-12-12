/**
 * OpenPath - Strict Internet Access Control
 * Copyright (C) 2025 OpenPath Authors
 */

import { v4 as uuidv4 } from 'uuid';
import { and, eq, inArray, sql } from 'drizzle-orm';
import { db, roleGroups, roles } from '../db/index.js';
import type { DbExecutor } from '../db/index.js';
import { getRowCount } from './utils.js';
import type { AssignRoleData, Role } from '../types/storage.js';
import {
  activeRoleCondition,
  type DBRole,
  hydrateRolesWithGroups,
  normalizeAndValidateRoleGroupIds,
  parseRoleExpiresAt,
  runInExecutor,
  syncRoleGroups,
  toRoleType,
} from './role-storage-shared.js';

export async function assignRole(
  roleData: Omit<AssignRoleData, 'expiresAt'> & {
    createdBy?: string;
    expiresAt?: string | Date | null;
  },
  executor: DbExecutor = db
): Promise<DBRole> {
  const { userId, role, groupIds, createdBy } = roleData;
  const resolvedExpiresAt = parseRoleExpiresAt(roleData.expiresAt);

  return runInExecutor(executor, async (tx) => {
    const validatedGroupIds = await normalizeAndValidateRoleGroupIds(groupIds, tx);
    const existing = await tx.select().from(roles).where(eq(roles.userId, userId)).limit(1);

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

      const [updated] = await tx
        .update(roles)
        .set(updateValues)
        .where(eq(roles.id, existing[0].id))
        .returning();

      if (!updated) {
        throw new Error(`Failed to update role for user "${userId}"`);
      }

      await syncRoleGroups(updated.id, validatedGroupIds, tx);
      return { ...updated, groupIds: validatedGroupIds };
    }

    const id = `role_${uuidv4().slice(0, 8)}`;
    const [created] = await tx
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

    await syncRoleGroups(created.id, validatedGroupIds, tx);
    return { ...created, groupIds: validatedGroupIds };
  });
}

export async function updateRoleGroups(
  roleId: string,
  groupIds: string[],
  now: Date = new Date(),
  executor: DbExecutor = db
): Promise<DBRole | null> {
  return runInExecutor(executor, async (tx) => {
    const validatedGroupIds = await normalizeAndValidateRoleGroupIds(groupIds, tx);
    const [result] = await tx
      .update(roles)
      .set({ groupIds: validatedGroupIds, updatedAt: new Date() })
      .where(and(eq(roles.id, roleId), activeRoleCondition(now)))
      .returning();

    if (!result) {
      return null;
    }

    await syncRoleGroups(result.id, validatedGroupIds, tx);
    return { ...result, groupIds: validatedGroupIds };
  });
}

export async function addGroupsToRole(
  roleId: string,
  groupIds: string[],
  now: Date = new Date(),
  executor: DbExecutor = db
): Promise<DBRole | null> {
  return runInExecutor(executor, async (tx) => {
    const existingRows = await tx
      .select()
      .from(roles)
      .where(and(eq(roles.id, roleId), activeRoleCondition(now)))
      .limit(1);
    const [existing] = await hydrateRolesWithGroups(existingRows, tx);
    if (!existing) return null;

    const existingGroups = existing.groupIds ?? [];
    const nextGroupIds = [...new Set([...existingGroups, ...groupIds])];
    return await updateRoleGroups(roleId, nextGroupIds, now, tx);
  });
}

export async function removeGroupsFromRole(
  roleId: string,
  groupIds: string[],
  now: Date = new Date(),
  executor: DbExecutor = db
): Promise<DBRole | null> {
  return runInExecutor(executor, async (tx) => {
    const existingRows = await tx
      .select()
      .from(roles)
      .where(and(eq(roles.id, roleId), activeRoleCondition(now)))
      .limit(1);
    const [existing] = await hydrateRolesWithGroups(existingRows, tx);
    if (!existing) return null;

    const existingGroups = existing.groupIds ?? [];
    const nextGroupIds = existingGroups.filter((groupId) => !groupIds.includes(groupId));
    return await updateRoleGroups(roleId, nextGroupIds, now, tx);
  });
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

export async function removeGroupFromAllRoles(
  groupId: string,
  executor: DbExecutor = db
): Promise<number> {
  return runInExecutor(executor, async (tx) => {
    const [joinMatches, arrayMatches] = await Promise.all([
      tx
        .select({ roleId: roleGroups.roleId })
        .from(roleGroups)
        .where(eq(roleGroups.groupId, groupId)),
      tx
        .select({ id: roles.id })
        .from(roles)
        .where(sql`${roles.groupIds} @> ARRAY[${groupId}]::text[]`),
    ]);

    const affectedRoleIds = [
      ...new Set([...joinMatches.map((row) => row.roleId), ...arrayMatches.map((row) => row.id)]),
    ];

    if (affectedRoleIds.length === 0) {
      return 0;
    }

    await tx.delete(roleGroups).where(eq(roleGroups.groupId, groupId));

    const affectedRoles = await tx.select().from(roles).where(inArray(roles.id, affectedRoleIds));

    let updatedCount = 0;
    for (const role of affectedRoles) {
      const nextGroups = (role.groupIds ?? []).filter((candidate: string) => candidate !== groupId);
      await tx.update(roles).set({ groupIds: nextGroups }).where(eq(roles.id, role.id));
      updatedCount++;
    }

    return updatedCount;
  });
}

export async function updateRole(
  roleId: string,
  data: Partial<Role>,
  now: Date = new Date(),
  executor: DbExecutor = db
): Promise<Role | null> {
  return runInExecutor(executor, async (tx) => {
    const updateValues: Partial<typeof roles.$inferInsert> = {};
    let validatedGroupIds: string[] | undefined;

    if (data.groupIds !== undefined) {
      validatedGroupIds = await normalizeAndValidateRoleGroupIds(data.groupIds, tx);
      updateValues.groupIds = validatedGroupIds;
    }

    const updatingExpiresAt = data.expiresAt !== undefined;
    if (updatingExpiresAt) {
      updateValues.expiresAt = parseRoleExpiresAt(data.expiresAt);
    }

    if (Object.keys(updateValues).length === 0) {
      const existingRows = await tx
        .select()
        .from(roles)
        .where(and(eq(roles.id, roleId), activeRoleCondition(now)))
        .limit(1);
      const [existing] = await hydrateRolesWithGroups(existingRows, tx);
      return existing ? toRoleType(existing) : null;
    }

    updateValues.updatedAt = new Date();

    const whereClause = updatingExpiresAt
      ? eq(roles.id, roleId)
      : and(eq(roles.id, roleId), activeRoleCondition(now));

    const [result] = await tx.update(roles).set(updateValues).where(whereClause).returning();
    if (!result) {
      return null;
    }

    if (validatedGroupIds !== undefined) {
      await syncRoleGroups(result.id, validatedGroupIds, tx);
      return toRoleType({ ...result, groupIds: validatedGroupIds });
    }

    const [hydrated] = await hydrateRolesWithGroups([result], tx);
    return hydrated ? toRoleType(hydrated) : null;
  });
}
