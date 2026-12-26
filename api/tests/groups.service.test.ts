import { describe, it } from 'node:test';
import assert from 'node:assert/strict';

import groupsServiceDefault, { GroupsService } from '../src/services/groups.service.js';
import * as groupsAccess from '../src/services/groups-access.service.js';
import * as groupsManagement from '../src/services/groups-management.service.js';
import * as groupsRules from '../src/services/groups-rules.service.js';
import type { JWTPayload } from '../src/lib/auth.js';

function makeUser(overrides: Partial<JWTPayload> = {}): JWTPayload {
  return {
    sub: 'user-1',
    email: 'teacher@example.com',
    name: 'Teacher',
    roles: [{ role: 'teacher', groupIds: ['group-1'] }],
    type: 'access',
    iat: 1,
    exp: 9999999999,
    ...overrides,
  };
}

void describe('groups.service facade', () => {
  void it('exposes the exact 33 keys on GroupsService and default export with strict identity', () => {
    const expectedMap: Record<string, unknown> = {
      listGroups: groupsAccess.listGroups,
      listGroupsVisibleToUser: groupsAccess.listGroupsVisibleToUser,
      listLibraryGroups: groupsAccess.listLibraryGroups,
      canUserAccessGroup: groupsAccess.canUserAccessGroup,
      canUserDeleteGroup: groupsAccess.canUserDeleteGroup,
      canUserViewGroup: groupsAccess.canUserViewGroup,
      getGroupDeletionStatus: groupsAccess.getGroupDeletionStatus,
      ensureUserCanAccessGroupId: groupsAccess.ensureUserCanAccessGroupId,
      ensureUserCanViewGroupId: groupsAccess.ensureUserCanViewGroupId,
      getGroupById: groupsAccess.getGroupById,
      getGroupByName: groupsAccess.getGroupByName,
      createGroup: groupsManagement.createGroup,
      cloneGroup: groupsManagement.cloneGroup,
      updateGroup: groupsManagement.updateGroup,
      deleteGroup: groupsManagement.deleteGroup,
      listRules: groupsRules.listRules,
      listRulesPaginated: groupsRules.listRulesPaginated,
      listRulesGrouped: groupsRules.listRulesGrouped,
      getRuleById: groupsRules.getRuleById,
      getRulesByIds: groupsRules.getRulesByIds,
      createRule: groupsRules.createRule,
      updateRule: groupsRules.updateRule,
      deleteRule: groupsRules.deleteRule,
      bulkCreateRules: groupsRules.bulkCreateRules,
      bulkDeleteRules: groupsRules.bulkDeleteRules,
      restoreRules: groupsRules.restoreRules,
      setRuleEnabled: groupsRules.setRuleEnabled,
      bulkSetRulesEnabled: groupsRules.bulkSetRulesEnabled,
      getStats: groupsManagement.getStats,
      getSystemStatus: groupsManagement.getSystemStatus,
      toggleSystemStatus: groupsManagement.toggleSystemStatus,
      exportGroup: groupsManagement.exportGroup,
      exportAllGroups: groupsManagement.exportAllGroups,
    };

    const expectedKeys = Object.keys(expectedMap).sort();
    assert.equal(expectedKeys.length, 33);
    assert.equal(groupsServiceDefault, GroupsService);
    assert.deepEqual(Object.keys(GroupsService).sort(), expectedKeys);

    for (const [key, expectedFn] of Object.entries(expectedMap)) {
      assert.equal(
        (GroupsService as Record<string, unknown>)[key],
        expectedFn,
        `GroupsService.${key} mismatch`
      );
    }
  });

  void it('evaluates group access, view, and delete helpers through GroupsService', () => {
    const teacher = makeUser({ sub: 'teacher-1', roles: [{ role: 'teacher', groupIds: ['g-1'] }] });
    const admin = makeUser({ sub: 'admin-1', roles: [{ role: 'admin', groupIds: [] }] });

    assert.equal(
      GroupsService.canUserAccessGroup(teacher, {
        id: 'g-owned',
        name: 'owned-group',
        ownerUserId: 'teacher-1',
      }),
      true
    );
    assert.equal(
      GroupsService.canUserAccessGroup(teacher, {
        id: 'g-1',
        name: 'assigned-group',
        ownerUserId: null,
      }),
      true
    );
    assert.equal(
      GroupsService.canUserAccessGroup(teacher, {
        id: 'g-other',
        name: 'other-group',
        ownerUserId: 'someone-else',
      }),
      false
    );

    assert.equal(
      GroupsService.canUserViewGroup(teacher, {
        id: 'g-pub',
        name: 'public-group',
        ownerUserId: 'someone-else',
        visibility: 'instance_public',
      }),
      true
    );
    assert.equal(
      GroupsService.canUserViewGroup(teacher, {
        id: 'g-priv',
        name: 'private-group',
        ownerUserId: 'someone-else',
        visibility: 'private',
      }),
      false
    );

    assert.equal(GroupsService.canUserDeleteGroup(admin, { ownerUserId: 'someone-else' }), true);
    assert.equal(GroupsService.canUserDeleteGroup(teacher, { ownerUserId: 'teacher-1' }), true);
    assert.equal(GroupsService.canUserDeleteGroup(teacher, { ownerUserId: 'someone-else' }), false);
  });

  void it('creates a group via GroupsService.createGroup with DI stub', async () => {
    const calls: { name: string; displayName: string }[] = [];
    const result = await GroupsService.createGroup(
      { name: 'Math 101', displayName: 'Math 101' },
      {
        createGroup: (name, displayName) => {
          calls.push({ name, displayName });
          return Promise.resolve('grp-created-1');
        },
      }
    );

    assert.deepEqual(result, {
      ok: true,
      data: { id: 'grp-created-1', name: 'math-101' },
    });
    assert.deepEqual(calls, [{ name: 'math-101', displayName: 'Math 101' }]);
  });

  void it('toggles system status via GroupsService.toggleSystemStatus with DI stub', async () => {
    let published = 0;
    const status = await GroupsService.toggleSystemStatus(false, {
      toggleSystemStatus: (enable) =>
        Promise.resolve({
          enabled: enable,
          totalGroups: 2,
          activeGroups: 0,
          pausedGroups: 2,
          totalActiveRules: 10,
        }),
      publishAllWhitelistsChanged: () => {
        published += 1;
      },
    });

    assert.deepEqual(status, {
      enabled: false,
      totalGroups: 2,
      activeGroups: 0,
      pausedGroups: 2,
      totalActiveRules: 10,
    });
    assert.equal(published, 1);
  });
});
