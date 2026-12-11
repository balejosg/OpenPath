import assert from 'node:assert/strict';
import { after, before, beforeEach, describe, test } from 'node:test';

process.env.NODE_ENV = 'test';

const { db, machineExemptions } = await import('../src/db/index.js');
const { resetDb } = await import('./test-utils.js');
const { createFixtureClassroom, ensureWhitelistGroup } = await import('./fixtures.js');
const classroomStorage = await import('../src/lib/classroom-storage.js');
const scheduleStorage = await import('../src/lib/schedule-storage.js');
const ClassroomStoragePolicy = await import('../src/lib/classroom-storage-policy.js');

async function createMachine(params: {
  defaultGroupId: string;
  hostname: string;
  classroomName: string;
}): Promise<{
  classroomId: string;
  machine: Awaited<ReturnType<typeof classroomStorage.registerMachine>>;
}> {
  const classroomId = await createFixtureClassroom({
    name: params.classroomName,
    groupId: params.defaultGroupId,
  });
  await classroomStorage.setActiveGroup(classroomId, null);
  const machine = await classroomStorage.registerMachine({
    hostname: params.hostname,
    classroomId,
  });
  return { classroomId, machine };
}

await describe('classroom storage policy', async () => {
  before(async () => {
    await resetDb();
  });

  beforeEach(async () => {
    await resetDb();
  });

  after(async () => {
    await resetDb();
  });

  await test('classroom-storage policy module exposes policy resolution entrypoints', () => {
    assert.equal(typeof ClassroomStoragePolicy.resolveMachineGroupContext, 'function');
    assert.equal(typeof ClassroomStoragePolicy.resolveClassroomPolicyScope, 'function');
    assert.equal(
      typeof ClassroomStoragePolicy.resolveClassroomPolicyScopesForClassrooms,
      'function'
    );
    assert.equal(typeof ClassroomStoragePolicy.resolveEffectiveClassroomPolicyContext, 'function');
    assert.equal(typeof ClassroomStoragePolicy.resolveEffectiveMachinePolicyContext, 'function');
    assert.equal(typeof ClassroomStoragePolicy.resolveMachineEnforcementContext, 'function');
    assert.equal(
      typeof ClassroomStoragePolicy.resolveEffectiveMachineEnforcementPolicyContext,
      'function'
    );
    assert.equal(
      typeof ClassroomStoragePolicy.resolveEffectiveMachineEnforcementPolicyContextForMachine,
      'function'
    );
    assert.equal(typeof ClassroomStoragePolicy.getWhitelistUrlForMachine, 'function');
  });

  await test('for-machine context equals the hostname context for a group exemption', async () => {
    const { classroomId, machine } = await createMachine({
      defaultGroupId: 'policy-exempt-default',
      hostname: 'policy-exempt-pc',
      classroomName: 'Policy Exempt Classroom',
    });
    await ensureWhitelistGroup('policy-exempt-group');
    const now = new Date('2026-12-11T12:00:00Z');
    await db.insert(machineExemptions).values({
      id: 'policy-exempt-with-group',
      machineId: machine.id,
      classroomId,
      groupId: 'policy-exempt-group',
      source: 'operational',
      expiresAt: new Date(now.getTime() + 60_000),
    });

    const byHostname = await classroomStorage.resolveEffectiveMachineEnforcementPolicyContext(
      machine.hostname,
      now
    );
    const forMachine =
      await classroomStorage.resolveEffectiveMachineEnforcementPolicyContextForMachine(
        machine,
        now
      );

    assert.deepStrictEqual(forMachine, byHostname);
    assert.ok(forMachine);
    assert.strictEqual(forMachine.groupId, 'policy-exempt-group');
    assert.strictEqual(forMachine.mode, 'grouped');
    assert.strictEqual(forMachine.reason, 'exemption');
  });

  await test('for-machine context equals the hostname context for an unrestricted exemption', async () => {
    const { classroomId, machine } = await createMachine({
      defaultGroupId: 'policy-unrestricted-default',
      hostname: 'policy-unrestricted-pc',
      classroomName: 'Policy Unrestricted Classroom',
    });
    const now = new Date('2026-12-11T12:00:00Z');
    await db.insert(machineExemptions).values({
      id: 'policy-exempt-without-group',
      machineId: machine.id,
      classroomId,
      groupId: null,
      source: 'operational',
      expiresAt: new Date(now.getTime() + 60_000),
    });

    const byHostname = await classroomStorage.resolveEffectiveMachineEnforcementPolicyContext(
      machine.hostname,
      now
    );
    const forMachine =
      await classroomStorage.resolveEffectiveMachineEnforcementPolicyContextForMachine(
        machine,
        now
      );

    assert.deepStrictEqual(forMachine, byHostname);
    assert.ok(forMachine);
    assert.strictEqual(forMachine.groupId, null);
    assert.strictEqual(forMachine.mode, 'unrestricted');
    assert.strictEqual(forMachine.reason, 'exemption');
  });

  await test('for-machine context equals the hostname context for a schedule', async () => {
    const { classroomId, machine } = await createMachine({
      defaultGroupId: 'policy-schedule-default',
      hostname: 'policy-schedule-pc',
      classroomName: 'Policy Schedule Classroom',
    });
    await ensureWhitelistGroup('policy-schedule-group');
    await scheduleStorage.createSchedule({
      classroomId,
      teacherId: 'legacy_admin',
      groupId: 'policy-schedule-group',
      dayOfWeek: 1,
      startTime: '09:00',
      endTime: '10:00',
    });
    const now = new Date(2026, 1, 23, 9, 15, 0);

    const byHostname = await classroomStorage.resolveEffectiveMachineEnforcementPolicyContext(
      machine.hostname,
      now
    );
    const forMachine =
      await classroomStorage.resolveEffectiveMachineEnforcementPolicyContextForMachine(
        machine,
        now
      );

    assert.deepStrictEqual(forMachine, byHostname);
    assert.ok(forMachine);
    assert.strictEqual(forMachine.groupId, 'policy-schedule-group');
    assert.strictEqual(forMachine.reason, 'schedule');
  });

  await test('for-machine context equals the hostname context for the default group', async () => {
    const { machine } = await createMachine({
      defaultGroupId: 'policy-default-group',
      hostname: 'policy-default-pc',
      classroomName: 'Policy Default Classroom',
    });
    const now = new Date('2026-12-11T12:00:00Z');

    const byHostname = await classroomStorage.resolveEffectiveMachineEnforcementPolicyContext(
      machine.hostname,
      now
    );
    const forMachine =
      await classroomStorage.resolveEffectiveMachineEnforcementPolicyContextForMachine(
        machine,
        now
      );

    assert.deepStrictEqual(forMachine, byHostname);
    assert.ok(forMachine);
    assert.strictEqual(forMachine.groupId, 'policy-default-group');
    assert.strictEqual(forMachine.reason, 'default');
  });
});
