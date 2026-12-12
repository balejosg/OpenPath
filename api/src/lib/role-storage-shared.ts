/**
 * OpenPath - Strict Internet Access Control
 * Copyright (C) 2025 OpenPath Authors
 */

import { asc, eq, gt, inArray, isNull, or, type SQL } from 'drizzle-orm';
import { db, roleGroups, roles, whitelistGroups, withTransaction } from '../db/index.js';
import type { DbExecutor } from '../db/index.js';
import { logger } from './logger.js';
import type { Role } from '../types/storage.js';
import { normalizeUserRoleString } from '@openpath/shared/roles';

export type DBRole = typeof roles.$inferSelect;

export interface RoleStats {
  total: number;
  active: number;
  admins: number;
  teachers: number;
  students: number;
}

export interface TeacherInfo {
  userId: string;
  groupIds: string[];
  createdAt: string;
  createdBy: string;
}

export function isRoleActive(role: Pick<DBRole, 'expiresAt'>, now: Date = new Date()): boolean {
  return role.expiresAt === null || role.expiresAt.getTime() > now.getTime();
}

export function activeRoleCondition(now: Date = new Date()): SQL | undefined {
  return or(isNull(roles.expiresAt), gt(roles.expiresAt, now));
}

export function parseRoleExpiresAt(value: string | Date | null | undefined): Date | null {
  if (value === undefined || value === null) {
    return null;
  }

  const parsed = value instanceof Date ? new Date(value.getTime()) : new Date(value);
  if (!Number.isFinite(parsed.getTime())) {
    throw new Error('Invalid expiresAt timestamp');
  }

  return parsed;
}

export function toRoleType(dbRole: DBRole): Role {
  const role = normalizeUserRoleString(dbRole.role);
  if (!role) {
    logger.warn('Unknown role value in DB; defaulting to student', {
      userId: dbRole.userId,
      role: dbRole.role,
    });
  }

  return {
    id: dbRole.id,
    userId: dbRole.userId,
    role: role ?? 'student',
    groupIds: dbRole.groupIds ?? [],
    createdAt: dbRole.createdAt?.toISOString() ?? new Date().toISOString(),
    expiresAt: dbRole.expiresAt?.toISOString() ?? null,
  };
}

export async function runInExecutor<T>(
  executor: DbExecutor,
  fn: (tx: DbExecutor) => Promise<T>
): Promise<T> {
  if (executor !== db) {
    return fn(executor);
  }
  return withTransaction(fn);
}

export async function normalizeAndValidateRoleGroupIds(
  groupIds: string[],
  executor: DbExecutor = db
): Promise<string[]> {
  const normalizedGroupIds = [
    ...new Set(groupIds.map((groupId) => groupId.trim()).filter(Boolean)),
  ];

  if (normalizedGroupIds.length === 0) {
    return [];
  }

  const existingGroups = await executor
    .select({ id: whitelistGroups.id })
    .from(whitelistGroups)
    .where(inArray(whitelistGroups.id, normalizedGroupIds));
  const existingIds = new Set(existingGroups.map((group) => group.id));
  const missingIds = normalizedGroupIds.filter((groupId) => !existingIds.has(groupId));

  if (missingIds.length > 0) {
    throw new Error(`Unknown group IDs: ${missingIds.join(', ')}`);
  }

  return normalizedGroupIds;
}

export async function syncRoleGroups(
  roleId: string,
  validatedGroupIds: string[],
  executor: DbExecutor = db
): Promise<void> {
  await executor.delete(roleGroups).where(eq(roleGroups.roleId, roleId));

  if (validatedGroupIds.length === 0) {
    return;
  }

  await executor
    .insert(roleGroups)
    .values(validatedGroupIds.map((groupId) => ({ roleId, groupId })))
    .onConflictDoNothing();
}

export async function hydrateRolesWithGroups(
  roleRows: DBRole[],
  executor: DbExecutor = db
): Promise<DBRole[]> {
  if (roleRows.length === 0) {
    return [];
  }

  const roleIds = roleRows.map((row) => row.id);
  const memberships = await executor
    .select({
      roleId: roleGroups.roleId,
      groupId: roleGroups.groupId,
    })
    .from(roleGroups)
    .where(inArray(roleGroups.roleId, roleIds))
    .orderBy(asc(roleGroups.createdAt), asc(roleGroups.groupId));

  const groupsByRoleId = new Map<string, string[]>();
  for (const membership of memberships) {
    const existing = groupsByRoleId.get(membership.roleId);
    if (existing) {
      existing.push(membership.groupId);
    } else {
      groupsByRoleId.set(membership.roleId, [membership.groupId]);
    }
  }

  return roleRows.map((row) => ({
    ...row,
    groupIds: groupsByRoleId.get(row.id) ?? [],
  }));
}
