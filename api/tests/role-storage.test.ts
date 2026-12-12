import assert from 'node:assert';
import { after, beforeEach, describe, test } from 'node:test';
import { eq } from 'drizzle-orm';

import { closeConnection, db, roleGroups, roles, users, whitelistGroups } from '../src/db/index.js';
import * as roleStorage from '../src/lib/role-storage.js';
import UserManagementService from '../src/services/user-management.service.js';
import { resetDb } from './test-utils.js';

async function seedUser(id: string, email: string, name: string): Promise<void> {
  await db.insert(users).values({
    id,
    email,
    name,
    passwordHash: 'test-hash',
    isActive: true,
    emailVerified: true,
  });
}

async function seedGroup(id: string, name: string): Promise<void> {
  await db.insert(whitelistGroups).values({
    id,
    name,
    displayName: name,
    enabled: 1,
  });
}

void describe('role-storage expiresAt enforcement', () => {
  beforeEach(async () => {
    await resetDb();
  });

  after(async () => {
    await closeConnection();
  });

  void test('isRoleActive and parseRoleExpiresAt enforce exact boundary and validation', () => {
    const now = new Date('2026-06-01T12:00:00.000Z');
    const future = new Date('2026-06-01T12:00:01.000Z');
    const past = new Date('2026-06-01T11:59:59.000Z');

    assert.strictEqual(roleStorage.isRoleActive({ expiresAt: null }, now), true);
    assert.strictEqual(roleStorage.isRoleActive({ expiresAt: future }, now), true);
    assert.strictEqual(roleStorage.isRoleActive({ expiresAt: now }, now), false);
    assert.strictEqual(roleStorage.isRoleActive({ expiresAt: past }, now), false);

    assert.strictEqual(roleStorage.parseRoleExpiresAt(undefined), null);
    assert.strictEqual(roleStorage.parseRoleExpiresAt(null), null);
    assert.strictEqual(
      roleStorage.parseRoleExpiresAt('2026-06-01T12:00:01.000Z')?.toISOString(),
      '2026-06-01T12:00:01.000Z'
    );
    assert.strictEqual(
      roleStorage.parseRoleExpiresAt(future)?.toISOString(),
      '2026-06-01T12:00:01.000Z'
    );
    assert.throws(
      () => roleStorage.parseRoleExpiresAt('not-a-date'),
      /Invalid expiresAt timestamp/
    );
    assert.throws(
      () => roleStorage.parseRoleExpiresAt(new Date('invalid')),
      /Invalid expiresAt timestamp/
    );
  });

  void test('query functions filter expired roles, expose stored/expired helpers, and preserve expiresAt', async () => {
    const now = new Date('2026-06-01T12:00:00.000Z');
    const future = new Date('2026-06-01T13:00:00.000Z');
    const past = new Date('2026-06-01T11:00:00.000Z');

    await seedGroup('grp-1', 'group-one');
    await seedGroup('grp-2', 'group-two');

    await seedUser('u-admin-active', 'admin-active@example.com', 'Active Admin');
    await seedUser('u-admin-expired', 'admin-expired@example.com', 'Expired Admin');
    await seedUser('u-teacher-future', 'teacher-future@example.com', 'Future Teacher');
    await seedUser('u-teacher-eq', 'teacher-eq@example.com', 'Equal Boundary Teacher');
    await seedUser('u-student-active', 'student-active@example.com', 'Active Student');

    const activeAdmin = await roleStorage.assignRole({
      userId: 'u-admin-active',
      role: 'admin',
      groupIds: [],
      expiresAt: null,
    });
    const expiredAdmin = await roleStorage.assignRole({
      userId: 'u-admin-expired',
      role: 'admin',
      groupIds: [],
      expiresAt: past,
    });
    const futureTeacher = await roleStorage.assignRole({
      userId: 'u-teacher-future',
      role: 'teacher',
      groupIds: ['grp-1'],
      expiresAt: future,
    });
    const equalTeacher = await roleStorage.assignRole({
      userId: 'u-teacher-eq',
      role: 'teacher',
      groupIds: ['grp-2'],
      expiresAt: now,
    });
    await roleStorage.assignRole({
      userId: 'u-student-active',
      role: 'student',
      groupIds: [],
      expiresAt: null,
    });

    assert.strictEqual((await roleStorage.getUserRoles('u-admin-active', now)).length, 1);
    assert.strictEqual((await roleStorage.getUserRoles('u-admin-expired', now)).length, 0);
    assert.strictEqual((await roleStorage.getUserRoles('u-teacher-future', now)).length, 1);
    assert.strictEqual((await roleStorage.getUserRoles('u-teacher-eq', now)).length, 0);

    const mappedFuture = await roleStorage.getRolesByUser('u-teacher-future', now);
    assert.strictEqual(mappedFuture.length, 1);
    assert.strictEqual(mappedFuture[0]?.expiresAt, future.toISOString());
    assert.strictEqual(roleStorage.toRoleType(activeAdmin).expiresAt, null);

    assert.deepStrictEqual(await roleStorage.getUsersWithRole('admin', now), ['u-admin-active']);
    assert.deepStrictEqual(await roleStorage.getUsersWithRole('teacher', now), [
      'u-teacher-future',
    ]);
    assert.strictEqual((await roleStorage.getAllAdmins(now)).length, 1);
    assert.strictEqual((await roleStorage.getAllTeachers(now)).length, 1);
    assert.strictEqual(await roleStorage.hasAnyAdmins(now), true);

    assert.strictEqual(await roleStorage.hasRole('u-admin-active', 'admin', now), true);
    assert.strictEqual(await roleStorage.hasRole('u-admin-expired', 'admin', now), false);
    assert.strictEqual(await roleStorage.isAdmin('u-admin-expired', now), false);
    assert.strictEqual(
      await roleStorage.canApproveForGroup('u-teacher-future', 'grp-1', now),
      true
    );
    assert.strictEqual(await roleStorage.canApproveForGroup('u-teacher-eq', 'grp-2', now), false);
    assert.deepStrictEqual(await roleStorage.getApprovalGroups('u-teacher-future', now), ['grp-1']);
    assert.deepStrictEqual(await roleStorage.getApprovalGroups('u-teacher-eq', now), []);
    assert.strictEqual(await roleStorage.getApprovalGroups('u-admin-active', now), 'all');
    assert.deepStrictEqual(await roleStorage.getApprovalGroups('u-admin-expired', now), []);

    assert.ok(await roleStorage.getRoleById(futureTeacher.id, now));
    assert.strictEqual(await roleStorage.getRoleById(expiredAdmin.id, now), null);
    assert.strictEqual(await roleStorage.getRoleById(equalTeacher.id, now), null);
    assert.ok(await roleStorage.getStoredRoleById(expiredAdmin.id));
    assert.ok(await roleStorage.getStoredRoleByUserId('u-admin-expired'));

    assert.strictEqual(await roleStorage.hasExpiredRoleForUser('u-admin-expired', now), true);
    assert.strictEqual(await roleStorage.hasExpiredRoleForUser('u-teacher-eq', now), true);
    assert.strictEqual(await roleStorage.hasExpiredRoleForUser('u-teacher-future', now), false);
    assert.strictEqual(await roleStorage.hasExpiredRoleForUser('u-admin-active', now), false);

    const stats = await roleStorage.getStats(now);
    assert.strictEqual(stats.total, 5);
    assert.strictEqual(stats.active, 3);
    assert.strictEqual(stats.admins, 1);
    assert.strictEqual(stats.teachers, 1);
    assert.strictEqual(stats.students, 1);
  });

  void test('command functions handle upsert over expired row, guard group mutations, updateRole, revoke, and teacher access', async () => {
    const now = new Date('2026-06-01T12:00:00.000Z');
    const past = new Date('2026-06-01T10:00:00.000Z');
    const future = new Date('2026-06-01T15:00:00.000Z');

    await seedGroup('grp-a', 'role-storage-group-a');
    await seedGroup('grp-b', 'role-storage-group-b');
    await seedUser('u-teacher', 'teacher@example.com', 'Teacher');

    const expiredRole = await roleStorage.assignRole({
      userId: 'u-teacher',
      role: 'teacher',
      groupIds: ['grp-a'],
      expiresAt: past,
    });

    // Group mutations must return null and not revive expired role
    assert.strictEqual(await roleStorage.updateRoleGroups(expiredRole.id, ['grp-b'], now), null);
    assert.strictEqual(await roleStorage.addGroupsToRole(expiredRole.id, ['grp-b'], now), null);
    assert.strictEqual(
      await roleStorage.removeGroupsFromRole(expiredRole.id, ['grp-a'], now),
      null
    );

    // updateRole without expiresAt returns null for expired role
    assert.strictEqual(
      await roleStorage.updateRole(expiredRole.id, { groupIds: ['grp-b'] }, now),
      null
    );
    assert.strictEqual(await roleStorage.updateRole(expiredRole.id, {}, now), null);

    // ensureTeacherRoleGroupAccess rejects expired role instead of reviving it
    await assert.rejects(
      () =>
        UserManagementService.ensureTeacherRoleGroupAccess({
          userId: 'u-teacher',
          groupId: 'grp-b',
          createdBy: 'admin-1',
        }),
      /Cannot grant group access to expired role/
    );

    // removeGroupFromAllRoles cleans expired rows without touching expiresAt
    const cleaned = await roleStorage.removeGroupFromAllRoles('grp-a');
    assert.strictEqual(cleaned, 1);
    const storedAfterClean = await roleStorage.getStoredRoleById(expiredRole.id);
    assert.ok(storedAfterClean);
    assert.deepStrictEqual(storedAfterClean.groupIds, []);
    assert.strictEqual(storedAfterClean.expiresAt?.toISOString(), past.toISOString());

    // updateRole with expiresAt can extend or clear expiration
    const extended = await roleStorage.updateRole(
      expiredRole.id,
      { expiresAt: future.toISOString() },
      now
    );
    assert.ok(extended);
    assert.strictEqual(extended.expiresAt, future.toISOString());

    // Re-expire and reassign via assignRole without hitting UNIQUE(user_id)
    await db.update(roles).set({ expiresAt: past }).where(eq(roles.id, expiredRole.id));
    await assert.rejects(
      () =>
        roleStorage.assignRole({
          userId: 'u-teacher',
          role: 'teacher',
          groupIds: ['grp-a'],
          expiresAt: 'invalid-iso',
        }),
      /Invalid expiresAt timestamp/
    );

    const reassigned = await roleStorage.assignRole({
      userId: 'u-teacher',
      role: 'teacher',
      groupIds: ['grp-b'],
    });
    assert.strictEqual(reassigned.id, expiredRole.id);
    assert.strictEqual(reassigned.expiresAt, null);
    assert.deepStrictEqual(reassigned.groupIds, ['grp-b']);

    // Expire again and verify revokeRole deletes expired row
    await db.update(roles).set({ expiresAt: past }).where(eq(roles.id, reassigned.id));
    const revoked = await roleStorage.revokeRole(reassigned.id);
    assert.strictEqual(revoked, true);
    assert.strictEqual(await roleStorage.getStoredRoleById(reassigned.id), null);
  });

  void test('dual-writes role_groups transactionally and cleans both stores in removeGroupFromAllRoles without altering expiresAt', async () => {
    const past = new Date('2026-06-01T11:00:00.000Z');
    await seedGroup('grp-x', 'group-x');
    await seedGroup('grp-y', 'group-y');
    await seedUser('u-dual-1', 'dual-1@example.com', 'Dual Teacher 1');
    await seedUser('u-dual-2', 'dual-2@example.com', 'Dual Teacher 2');

    const activeRole = await roleStorage.assignRole({
      userId: 'u-dual-1',
      role: 'teacher',
      groupIds: ['grp-x'],
    });
    const expiredRole = await roleStorage.assignRole({
      userId: 'u-dual-2',
      role: 'teacher',
      groupIds: ['grp-x', 'grp-y'],
      expiresAt: past,
    });

    await roleStorage.addGroupsToRole(activeRole.id, ['grp-y']);
    const afterAddRows = await db
      .select({ groupId: roleGroups.groupId })
      .from(roleGroups)
      .where(eq(roleGroups.roleId, activeRole.id));
    assert.deepStrictEqual(afterAddRows.map((row) => row.groupId).sort(), ['grp-x', 'grp-y']);

    await roleStorage.removeGroupsFromRole(activeRole.id, ['grp-y']);
    const afterRemoveRows = await db
      .select({ groupId: roleGroups.groupId })
      .from(roleGroups)
      .where(eq(roleGroups.roleId, activeRole.id));
    assert.deepStrictEqual(
      afterRemoveRows.map((row) => row.groupId),
      ['grp-x']
    );

    const updatedCount = await roleStorage.removeGroupFromAllRoles('grp-x');
    assert.strictEqual(updatedCount, 2);

    const remainingActive = await roleStorage.getStoredRoleById(activeRole.id);
    const remainingExpired = await roleStorage.getStoredRoleById(expiredRole.id);
    assert.ok(remainingActive);
    assert.ok(remainingExpired);
    assert.deepStrictEqual(remainingActive.groupIds, []);
    assert.deepStrictEqual(remainingExpired.groupIds, ['grp-y']);
    assert.strictEqual(remainingExpired.expiresAt?.toISOString(), past.toISOString());

    const rawExpiredRow = await db.select().from(roles).where(eq(roles.id, expiredRole.id));
    assert.deepStrictEqual(rawExpiredRow[0]?.groupIds, ['grp-y']);
  });
});
