import { describe, it } from 'node:test';
import assert from 'node:assert/strict';

import * as userServiceModule from '../src/services/user.service.js';
import userServiceDefault, { UserService } from '../src/services/user.service.js';
import * as userManagement from '../src/services/user-management.service.js';
import * as userQuery from '../src/services/user-query.service.js';

void describe('user.service facade', () => {
  void it('re-exports the exact 14 named exports, UserService, and default export', () => {
    const expectedMap: Record<string, unknown> = {
      listUsers: userQuery.listUsers,
      getUser: userQuery.getUser,
      getUserByEmail: userQuery.getUserByEmail,
      createManagedUser: userManagement.createManagedUser,
      updateManagedUser: userManagement.updateManagedUser,
      deleteManagedUser: userManagement.deleteManagedUser,
      register: userManagement.register,
      createUserWithRole: userManagement.createUserWithRole,
      updateUser: userManagement.updateUser,
      deleteUser: userManagement.deleteUser,
      assignRole: userManagement.assignRole,
      revokeRole: userManagement.revokeRole,
      listTeachers: userQuery.listTeachers,
      ensureTeacherRoleGroupAccess: userManagement.ensureTeacherRoleGroupAccess,
    };

    const expectedKeys = Object.keys(expectedMap).sort();
    assert.equal(expectedKeys.length, 14);
    assert.equal(userServiceDefault, UserService);
    assert.deepEqual(Object.keys(UserService).sort(), expectedKeys);

    const namedKeys = Object.keys(userServiceModule)
      .filter((key) => key !== 'default' && key !== 'UserService')
      .sort();
    assert.deepEqual(namedKeys, expectedKeys);

    for (const [key, expectedFn] of Object.entries(expectedMap)) {
      assert.equal(
        (UserService as Record<string, unknown>)[key],
        expectedFn,
        `UserService.${key} mismatch`
      );
      assert.equal(
        (userServiceModule as Record<string, unknown>)[key],
        expectedFn,
        `named.${key} mismatch`
      );
    }
  });

  void it('rejects self-deletion in deleteManagedUser before touching the database', async () => {
    const result = await UserService.deleteManagedUser('user-1', 'user-1');
    assert.deepEqual(result, {
      ok: false,
      error: { code: 'BAD_REQUEST', message: 'Cannot delete yourself' },
    });
  });
});
