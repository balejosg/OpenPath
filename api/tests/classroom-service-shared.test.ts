import assert from 'node:assert/strict';
import { describe, test } from 'node:test';

process.env.NODE_ENV = 'test';

await describe('classroom service shared helpers', async () => {
  const shared = await import('../src/services/classroom-service-shared.js');

  await test('normalizes unexpected group source values to none', () => {
    assert.equal(shared.normalizeCurrentGroupSource('unexpected'), 'none');
    assert.equal(shared.normalizeCurrentGroupSource('manual'), 'manual');
  });

  await test('maps machine state to dashboard shape', () => {
    const machine = shared.toMachineInfo({
      id: 'machine-1',
      hostname: 'lab-01',
      lastSeen: new Date(),
    });

    assert.equal(machine.id, 'machine-1');
    assert.equal(machine.hostname, 'lab-01');
    assert.ok(typeof machine.status === 'string');
  });

  await test('carries configPosture through toMachineInfo and defaults to null', () => {
    const withPosture = shared.toMachineInfo({
      id: 'machine-3',
      hostname: 'lab-03',
      lastSeen: new Date(),
      configPosture: { sinkholeFastFail: 'true', rfc1918EgressMode: 'restricted' },
    });
    assert.deepEqual(withPosture.configPosture, {
      sinkholeFastFail: 'true',
      rfc1918EgressMode: 'restricted',
    });

    const withoutPosture = shared.toMachineInfo({
      id: 'machine-4',
      hostname: 'lab-04',
      lastSeen: null,
    });
    assert.equal(withoutPosture.configPosture, null);
  });

  await test('carries firefoxRegistration through toMachineInfo and defaults to null', () => {
    const withState = shared.toMachineInfo({
      id: 'machine-1',
      hostname: 'lab-01',
      lastSeen: new Date(),
      firefoxRegistration: { registered: 2, targetCount: 3, lastCheckedAt: '2026-07-02T10:00:00Z' },
    });
    assert.deepEqual(withState.firefoxRegistration, {
      registered: 2,
      targetCount: 3,
      lastCheckedAt: '2026-07-02T10:00:00Z',
    });

    const withoutState = shared.toMachineInfo({
      id: 'machine-2',
      hostname: 'lab-02',
      lastSeen: null,
    });
    assert.equal(withoutState.firefoxRegistration, null);
  });

  await test('formats machine health and omits it when not supplied', () => {
    const now = new Date('2026-12-11T12:00:00.000Z');
    const machine = {
      id: 'machine-health',
      hostname: 'lab-health',
      lastSeen: new Date(now.getTime() - 4 * 60_000),
    };
    const reportedAt = new Date('2026-12-11T11:58:00.000Z');

    const withHealth = shared.toMachineInfo(machine, now, {
      status: 'DEGRADED',
      reasonCodes: ['watchdog_stale'],
      firewallActive: true,
      dnsResolving: null,
      reportedAt,
    });
    assert.equal(withHealth.status, 'online');
    assert.deepEqual(withHealth.health, {
      status: 'DEGRADED',
      reasonCodes: ['watchdog_stale'],
      firewallActive: true,
      dnsResolving: null,
      reportedAt: reportedAt.toISOString(),
    });

    const withNullHealth = shared.toMachineInfo(machine, now, null);
    assert.ok('health' in withNullHealth);
    assert.equal(withNullHealth.health, null);

    const withoutHealth = shared.toMachineInfo(machine, now);
    assert.equal('health' in withoutHealth, false);
  });

  await test('buildClassroomWithMachines adds list extras only when provided', () => {
    const now = new Date('2026-12-11T12:00:00.000Z');
    const classroom = {
      id: 'room-1',
      name: 'room-1',
      displayName: 'Room 1',
      defaultGroupId: 'group-1',
      activeGroupId: null,
      captivePortalDomains: [],
      exclusiveAccess: false,
      exclusiveTeacherId: null,
      createdAt: new Date(),
      updatedAt: new Date(),
    };
    const online = {
      id: 'machine-online',
      hostname: 'lab-online',
      lastSeen: new Date(now.getTime() - 60_000),
    };
    const offline = {
      id: 'machine-offline',
      hostname: 'lab-offline',
      lastSeen: new Date(now.getTime() - 10 * 60_000),
    };

    const plain = shared.buildClassroomWithMachines(
      classroom,
      [online, offline],
      { currentGroupId: 'group-1', currentGroupSource: 'default' },
      now
    );
    assert.equal('currentClass' in plain, false);
    assert.equal('health' in (plain.machines[0] ?? {}), false);
    assert.equal(plain.machines[0]?.status, 'online');

    const withExtras = shared.buildClassroomWithMachines(
      classroom,
      [online, offline],
      { currentGroupId: 'group-1', currentGroupSource: 'default' },
      now,
      {
        currentClass: { teacherName: 'Ana', endsAt: '2026-12-11T13:00:00.000Z' },
        healthByHostname: new Map([
          [
            'lab-online',
            {
              status: 'HEALTHY',
              reasonCodes: [],
              firewallActive: true,
              dnsResolving: true,
              reportedAt: new Date('2026-12-11T11:59:00.000Z'),
            },
          ],
          [
            'lab-offline',
            {
              status: 'HEALTHY',
              reasonCodes: [],
              firewallActive: true,
              dnsResolving: true,
              reportedAt: new Date('2026-12-11T11:59:00.000Z'),
            },
          ],
        ]),
      }
    );
    assert.deepEqual(withExtras.currentClass, {
      teacherName: 'Ana',
      endsAt: '2026-12-11T13:00:00.000Z',
    });
    assert.equal(withExtras.machines[0]?.health?.status, 'HEALTHY');
    assert.equal(withExtras.machines[1]?.health, null);
  });
});
