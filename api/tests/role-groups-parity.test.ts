import assert from 'node:assert/strict';
import { describe, test } from 'node:test';

import { evaluateRoleGroupsParity } from '../src/lib/role-groups-parity.js';

void describe('evaluateRoleGroupsParity (unit, DB-free)', () => {
  void test('returns ok=true when roles.group_ids and role_groups match and admins have null/empty arrays', () => {
    const report = evaluateRoleGroupsParity({
      roles: [
        { id: 'role_admin_1', userId: 'u_admin_1', role: 'admin', groupIds: null },
        { id: 'role_admin_2', userId: 'u_admin_2', role: 'admin', groupIds: [] },
        { id: 'role_teacher_1', userId: 'u_teacher_1', role: 'teacher', groupIds: ['g1', 'g2'] },
      ],
      roleGroups: [
        { roleId: 'role_teacher_1', groupId: 'g1' },
        { roleId: 'role_teacher_1', groupId: 'g2' },
      ],
      validGroupIds: ['g1', 'g2'],
    });

    assert.strictEqual(report.ok, true);
    assert.strictEqual(report.totalRoles, 3);
    assert.strictEqual(report.totalRoleGroupRows, 2);
    assert.deepStrictEqual(report.missingInRoleGroups, []);
    assert.deepStrictEqual(report.extraInRoleGroups, []);
    assert.deepStrictEqual(report.orphanedArrayEntries, []);
    assert.deepStrictEqual(report.blankOrDuplicateArrayEntries, []);
  });

  void test('reports missingInRoleGroups, extraInRoleGroups, orphanedArrayEntries, and blank/duplicate entries', () => {
    const report = evaluateRoleGroupsParity({
      roles: [
        {
          id: 'role_teacher_drift',
          userId: 'u_teacher_drift',
          role: 'teacher',
          groupIds: ['g1', 'g2', 'g2', '   ', 'orphan-group'],
        },
      ],
      roleGroups: [
        { roleId: 'role_teacher_drift', groupId: 'g1' },
        { roleId: 'role_teacher_drift', groupId: 'g3' },
        { roleId: 'role_unknown', groupId: 'g1' },
      ],
      validGroupIds: ['g1', 'g2', 'g3'],
    });

    assert.strictEqual(report.ok, false);
    assert.deepStrictEqual(report.missingInRoleGroups, [
      { roleId: 'role_teacher_drift', groupId: 'g2' },
    ]);
    assert.deepStrictEqual(report.extraInRoleGroups, [
      { roleId: 'role_teacher_drift', groupId: 'g3' },
      { roleId: 'role_unknown', groupId: 'g1' },
    ]);
    assert.deepStrictEqual(report.orphanedArrayEntries, [
      { roleId: 'role_teacher_drift', groupId: 'orphan-group' },
    ]);
    assert.deepStrictEqual(report.blankOrDuplicateArrayEntries, [
      { roleId: 'role_teacher_drift', rawValue: 'g2', reason: 'duplicate' },
      { roleId: 'role_teacher_drift', rawValue: '   ', reason: 'blank' },
    ]);
  });
});
