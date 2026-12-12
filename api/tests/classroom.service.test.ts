import { describe, it } from 'node:test';
import assert from 'node:assert/strict';

import * as classroomServiceModule from '../src/services/classroom.service.js';
import classroomServiceDefault from '../src/services/classroom.service.js';
import * as classroomAccess from '../src/services/classroom-access.service.js';
import * as classroomQuery from '../src/services/classroom-query.service.js';
import * as classroomFavorites from '../src/services/classroom-favorites.service.js';
import * as classroomMachineCommand from '../src/services/classroom-machine-command.service.js';
import * as classroomCommand from '../src/services/classroom-command.service.js';
import type { JWTPayload } from '../src/types/index.js';
import type { ClassroomAccessScope } from '../src/services/classroom-service-shared.js';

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

function makeScope(overrides: Partial<ClassroomAccessScope> = {}): ClassroomAccessScope {
  return {
    id: 'classroom-1',
    name: 'room-101',
    displayName: 'Room 101',
    defaultGroupId: null,
    activeGroupId: null,
    currentGroupId: null,
    currentGroupSource: 'none',
    ...overrides,
  };
}

void describe('classroom.service facade', () => {
  void it('re-exports the exact 24 named exports and default export with strict identity', () => {
    const expectedMap: Record<string, unknown> = {
      createClassroom: classroomCommand.createClassroom,
      updateClassroom: classroomCommand.updateClassroom,
      setClassroomActiveGroup: classroomCommand.setClassroomActiveGroup,
      createExemptionForClassroom: classroomCommand.createExemptionForClassroom,
      createOperationalExemptionForClassroom:
        classroomCommand.createOperationalExemptionForClassroom,
      deleteExemptionForClassroom: classroomCommand.deleteExemptionForClassroom,
      listExemptionsForClassroom: classroomCommand.listExemptionsForClassroom,
      deleteClassroom: classroomCommand.deleteClassroom,
      getStats: classroomQuery.getStats,
      deleteMachine: classroomCommand.deleteMachine,
      forgetClassroomMachines: classroomMachineCommand.forgetClassroomMachines,
      forgetMachine: classroomMachineCommand.forgetMachine,
      requestClassroomMachinesDecommission:
        classroomMachineCommand.requestClassroomMachinesDecommission,
      requestMachineDecommission: classroomMachineCommand.requestMachineDecommission,
      cancelMachineDecommission: classroomMachineCommand.cancelMachineDecommission,
      listMachines: classroomQuery.listMachines,
      rotateMachineToken: classroomCommand.rotateMachineToken,
      registerMachine: classroomCommand.registerMachine,
      listClassrooms: classroomQuery.listClassrooms,
      getClassroom: classroomQuery.getClassroom,
      listFavoriteClassrooms: classroomFavorites.listFavoriteClassrooms,
      setFavoriteClassroom: classroomFavorites.setFavoriteClassroom,
      ensureUserCanAccessClassroom: classroomAccess.ensureUserCanAccessClassroom,
      ensureUserCanEnrollClassroom: classroomAccess.ensureUserCanEnrollClassroom,
    };

    const expectedKeys = Object.keys(expectedMap).sort();
    assert.equal(expectedKeys.length, 24);
    assert.deepEqual(Object.keys(classroomServiceDefault).sort(), expectedKeys);

    const namedKeys = Object.keys(classroomServiceModule)
      .filter((key) => key !== 'default')
      .sort();
    assert.deepEqual(namedKeys, expectedKeys);

    for (const [key, expectedFn] of Object.entries(expectedMap)) {
      assert.equal(
        (classroomServiceDefault as Record<string, unknown>)[key],
        expectedFn,
        `default.${key} mismatch`
      );
      assert.equal(
        (classroomServiceModule as Record<string, unknown>)[key],
        expectedFn,
        `named.${key} mismatch`
      );
    }
  });
});

void describe('classroom-access.service scope helpers', () => {
  void it('allows admin users to access any classroom scope', () => {
    const admin = makeUser({ roles: [{ role: 'admin', groupIds: [] }] });
    const scope = makeScope({
      defaultGroupId: 'other-group',
      activeGroupId: null,
      currentGroupId: null,
    });
    assert.equal(classroomAccess.canAccessClassroomScope(admin, scope), true);
  });

  void it('allows teacher users matching activeGroupId, currentGroupId, or defaultGroupId', () => {
    const teacher = makeUser({ roles: [{ role: 'teacher', groupIds: ['group-1'] }] });

    assert.equal(
      classroomAccess.canAccessClassroomScope(teacher, makeScope({ activeGroupId: 'group-1' })),
      true
    );
    assert.equal(
      classroomAccess.canAccessClassroomScope(teacher, makeScope({ currentGroupId: 'group-1' })),
      true
    );
    assert.equal(
      classroomAccess.canAccessClassroomScope(teacher, makeScope({ defaultGroupId: 'group-1' })),
      true
    );
  });

  void it('denies teacher users when no candidate group matches', () => {
    const teacher = makeUser({ roles: [{ role: 'teacher', groupIds: ['group-1'] }] });
    const scope = makeScope({
      activeGroupId: 'group-2',
      currentGroupId: 'group-3',
      defaultGroupId: 'group-4',
    });
    assert.equal(classroomAccess.canAccessClassroomScope(teacher, scope), false);
  });

  void it('allows enroll when currentGroupSource is none, but denies view', () => {
    const teacher = makeUser({ roles: [{ role: 'teacher', groupIds: ['group-1'] }] });
    const unassignedScope = makeScope({ currentGroupSource: 'none' });

    assert.equal(classroomAccess.canUseClassroomScope(teacher, unassignedScope, 'enroll'), true);
    assert.equal(classroomAccess.canUseClassroomScope(teacher, unassignedScope, 'view'), false);
  });
});
