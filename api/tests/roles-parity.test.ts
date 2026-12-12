import assert from 'node:assert/strict';
import { readFileSync } from 'node:fs';
import { after, beforeEach, describe, test } from 'node:test';
import { eq, sql } from 'drizzle-orm';

import { closeConnection, db, roleGroups, roles, users, whitelistGroups } from '../src/db/index.js';
import * as roleStorage from '../src/lib/role-storage.js';
import {
  reconcileRoleGroupsFromArray,
  verifyRoleGroupsParity,
} from '../src/lib/role-groups-parity.js';
import { resetDb } from './test-utils.js';

async function seedUser(id: string, email: string): Promise<void> {
  await db.insert(users).values({
    id,
    email,
    name: id,
    passwordHash: 'test-hash',
    isActive: true,
    emailVerified: true,
  });
}

async function seedGroup(id: string): Promise<void> {
  await db.insert(whitelistGroups).values({
    id,
    name: `name-${id}`,
    displayName: `Group ${id}`,
    enabled: 1,
  });
}

void describe('role_groups migration backfill, parity verifier, and repair (PostgreSQL)', () => {
  beforeEach(async () => {
    await resetDb();
  });

  after(async () => {
    await closeConnection();
  });

  void test('0032_role_groups.sql backfill is idempotent and skips duplicates, blanks, orphans, and >50-char values', async () => {
    await seedGroup('grp-valid-1');
    await seedGroup('grp-valid-2');
    await seedUser('u-backfill-teacher', 'backfill-teacher@example.com');
    await seedUser('u-backfill-admin', 'backfill-admin@example.com');

    const overFiftyChars = 'g'.repeat(65);

    await db.insert(roles).values([
      {
        id: 'role_bf_teacher',
        userId: 'u-backfill-teacher',
        role: 'teacher',
        groupIds: [
          'grp-valid-1',
          ' grp-valid-2 ',
          'grp-valid-1',
          '',
          '   ',
          'orphan-id',
          overFiftyChars,
        ],
      },
      {
        id: 'role_bf_admin',
        userId: 'u-backfill-admin',
        role: 'admin',
        groupIds: null,
      },
    ]);

    const migrationSql = readFileSync(
      new URL('../drizzle/0032_role_groups.sql', import.meta.url),
      'utf-8'
    );

    const runMigration = async (): Promise<void> => {
      for (const stmt of migrationSql.split('--> statement-breakpoint')) {
        if (stmt.trim()) {
          await db.execute(sql.raw(stmt));
        }
      }
    };

    await runMigration();
    await runMigration();

    const rows = await db
      .select({ groupId: roleGroups.groupId })
      .from(roleGroups)
      .where(eq(roleGroups.roleId, 'role_bf_teacher'));

    assert.deepStrictEqual(rows.map((row) => row.groupId).sort(), ['grp-valid-1', 'grp-valid-2']);

    const beforeRepair = await verifyRoleGroupsParity();
    assert.strictEqual(beforeRepair.ok, false);
    assert.strictEqual(beforeRepair.orphanedArrayEntries.length, 2);
    assert.strictEqual(beforeRepair.blankOrDuplicateArrayEntries.length, 3);

    const repairResult = await reconcileRoleGroupsFromArray();
    assert.strictEqual(repairResult.repairedRoles, 1);
    assert.strictEqual(repairResult.cleanedArrayRoles, 1);
    assert.strictEqual(repairResult.after.ok, true);

    const secondRepair = await reconcileRoleGroupsFromArray();
    assert.strictEqual(secondRepair.repairedRoles, 0);
    assert.strictEqual(secondRepair.after.ok, true);
  });

  void test('dual-write keeps parity clean and detects/repairs manual drift', async () => {
    await seedGroup('grp-p1');
    await seedGroup('grp-p2');
    await seedUser('u-parity-1', 'parity-1@example.com');

    const created = await roleStorage.assignRole({
      userId: 'u-parity-1',
      role: 'teacher',
      groupIds: ['grp-p1'],
    });

    assert.strictEqual((await verifyRoleGroupsParity()).ok, true);
    assert.strictEqual(await roleStorage.canApproveForGroup('u-parity-1', 'grp-p1'), true);
    assert.deepStrictEqual(await roleStorage.getApprovalGroups('u-parity-1'), ['grp-p1']);

    // Simulate drift: missing grp-p1 in role_groups and extra grp-p2 in role_groups
    await db.delete(roleGroups).where(eq(roleGroups.roleId, created.id));
    await db.insert(roleGroups).values({ roleId: created.id, groupId: 'grp-p2' });

    const drift = await verifyRoleGroupsParity();
    assert.strictEqual(drift.ok, false);
    assert.deepStrictEqual(drift.missingInRoleGroups, [{ roleId: created.id, groupId: 'grp-p1' }]);
    assert.deepStrictEqual(drift.extraInRoleGroups, [{ roleId: created.id, groupId: 'grp-p2' }]);

    const repaired = await reconcileRoleGroupsFromArray();
    assert.strictEqual(repaired.after.ok, true);
    assert.strictEqual(repaired.insertedRows, 1);
    assert.strictEqual(repaired.removedRows, 1);
    assert.deepStrictEqual(await roleStorage.getApprovalGroups('u-parity-1'), ['grp-p1']);
  });
});
