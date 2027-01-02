/**
 * OpenPath - Strict Internet Access Control
 * Copyright (C) 2025 OpenPath Authors
 */

import { and, asc, count, eq, inArray, isNotNull, lte } from 'drizzle-orm';
import { db, roleGroups, roles } from '../db/index.js';
import type { DbExecutor } from '../db/index.js';
import type { Role } from '../types/storage.js';
import type { UserRole } from '../types/index.js';
import {
  activeRoleCondition,
  type DBRole,
  hydrateRolesWithGroups,
  type RoleStats,
  type TeacherInfo,
  toRoleType,
} from './role-storage-shared.js';
import { getDbRoleValues } from './role-storage-legacy.js';
import { normalizeUserRoleString } from '@openpath/shared/roles';

export async function getUserRoles(
  userId: string,
  now: Date = new Date(),
  executor: DbExecutor = db
): Promise<DBRole[]> {
  const rows = await executor
    .select()
    .from(roles)
    .where(and(eq(roles.userId, userId), activeRoleCondition(now)));
  return hydrateRolesWithGroups(rows, executor);
}

export async function getUsersByRole(role: UserRole, now: Date = new Date()): Promise<DBRole[]> {
  const rows = await db
    .select()
    .from(roles)
    .where(and(inArray(roles.role, getDbRoleValues(role)), activeRoleCondition(now)));
  return hydrateRolesWithGroups(rows);
}

export async function getAllTeachers(now: Date = new Date()): Promise<TeacherInfo[]> {
  const result = await getUsersByRole('teacher', now);

  return result.map((role) => ({
    userId: role.userId,
    groupIds: role.groupIds ?? [],
    createdAt: role.createdAt?.toISOString() ?? new Date().toISOString(),
    createdBy: role.createdBy ?? 'unknown',
  }));
}

export async function getAllAdmins(now: Date = new Date()): Promise<DBRole[]> {
  return await getUsersByRole('admin', now);
}

export async function hasAnyAdmins(now: Date = new Date()): Promise<boolean> {
  const result = await db
    .select({ id: roles.id })
    .from(roles)
    .where(and(inArray(roles.role, getDbRoleValues('admin')), activeRoleCondition(now)))
    .limit(1);

  return result.length > 0;
}

export async function hasRole(
  userId: string,
  role: UserRole,
  now: Date = new Date()
): Promise<boolean> {
  const result = await db
    .select({ id: roles.id })
    .from(roles)
    .where(
      and(
        eq(roles.userId, userId),
        inArray(roles.role, getDbRoleValues(role)),
        activeRoleCondition(now)
      )
    )
    .limit(1);

  return result.length > 0;
}

export async function isAdmin(userId: string, now: Date = new Date()): Promise<boolean> {
  return await hasRole(userId, 'admin', now);
}

export async function canApproveForGroup(
  userId: string,
  groupId: string,
  now: Date = new Date()
): Promise<boolean> {
  if (await isAdmin(userId, now)) {
    return true;
  }

  const result = await db
    .select({ groupId: roleGroups.groupId })
    .from(roles)
    .innerJoin(roleGroups, eq(roleGroups.roleId, roles.id))
    .where(
      and(
        eq(roles.userId, userId),
        eq(roles.role, 'teacher'),
        eq(roleGroups.groupId, groupId),
        activeRoleCondition(now)
      )
    )
    .limit(1);

  return result.length > 0;
}

export async function getApprovalGroups(
  userId: string,
  now: Date = new Date()
): Promise<string[] | 'all'> {
  if (await isAdmin(userId, now)) {
    return 'all';
  }

  const result = await db
    .select({ groupId: roleGroups.groupId })
    .from(roles)
    .innerJoin(roleGroups, eq(roleGroups.roleId, roles.id))
    .where(and(eq(roles.userId, userId), eq(roles.role, 'teacher'), activeRoleCondition(now)))
    .orderBy(asc(roleGroups.createdAt), asc(roleGroups.groupId));

  return result.map((row) => row.groupId);
}

export async function getRoleById(roleId: string, now: Date = new Date()): Promise<DBRole | null> {
  const rows = await db
    .select()
    .from(roles)
    .where(and(eq(roles.id, roleId), activeRoleCondition(now)))
    .limit(1);
  const [hydrated] = await hydrateRolesWithGroups(rows);
  return hydrated ?? null;
}

export async function getStoredRoleById(roleId: string): Promise<DBRole | null> {
  const rows = await db.select().from(roles).where(eq(roles.id, roleId)).limit(1);
  const [hydrated] = await hydrateRolesWithGroups(rows);
  return hydrated ?? null;
}

export async function getStoredRoleByUserId(userId: string): Promise<DBRole | null> {
  const rows = await db.select().from(roles).where(eq(roles.userId, userId)).limit(1);
  const [hydrated] = await hydrateRolesWithGroups(rows);
  return hydrated ?? null;
}

export async function hasExpiredRoleForUser(
  userId: string,
  now: Date = new Date()
): Promise<boolean> {
  const result = await db
    .select({ id: roles.id })
    .from(roles)
    .where(and(eq(roles.userId, userId), isNotNull(roles.expiresAt), lte(roles.expiresAt, now)))
    .limit(1);
  return result.length > 0;
}

export async function getRolesByUser(userId: string, now: Date = new Date()): Promise<Role[]> {
  const result = await getUserRoles(userId, now);
  return result.map(toRoleType);
}

export async function getUsersWithRole(role: UserRole, now: Date = new Date()): Promise<string[]> {
  const result = await getUsersByRole(role, now);
  return result.map((dbRole) => dbRole.userId);
}

export async function getStats(now: Date = new Date()): Promise<RoleStats> {
  const [totalResult, activeResult] = await Promise.all([
    db.select({ count: count() }).from(roles),
    db
      .select({
        role: roles.role,
        count: count(),
      })
      .from(roles)
      .where(activeRoleCondition(now))
      .groupBy(roles.role),
  ]);

  const stats: RoleStats = {
    total: totalResult[0]?.count ?? 0,
    active: 0,
    admins: 0,
    teachers: 0,
    students: 0,
  };

  activeResult.forEach((row) => {
    const countValue = row.count;
    stats.active += countValue;

    const normalizedRole = normalizeUserRoleString(row.role);
    if (normalizedRole === 'admin') stats.admins += countValue;
    if (normalizedRole === 'teacher') stats.teachers += countValue;
    if (normalizedRole === 'student') stats.students += countValue;
  });

  return stats;
}
