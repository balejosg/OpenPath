import { describe, test } from 'node:test';
import assert from 'node:assert';
import { createSseHub } from '../src/lib/sse-hub.js';
import { CANONICAL_GROUP_IDS } from './fixtures.js';
import { firstSseDataPayload } from './sse-test-utils.js';

await describe('SSE Hub', async () => {
  await test('publishGroupChangedLocal targets only matching group', () => {
    const writesA: string[] = [];
    const writesB: string[] = [];

    const hub = createSseHub({
      resolveClassroomGroupContext: () => Promise.resolve(null),
    });

    const unsubA = hub.registerSseClient({
      hostname: 'host-a',
      classroomId: 'room-a',
      groupId: CANONICAL_GROUP_IDS.groupA,
      stream: {
        write: (chunk: string) => {
          writesA.push(chunk);
          return true;
        },
      },
    });

    const unsubB = hub.registerSseClient({
      hostname: 'host-b',
      classroomId: 'room-b',
      groupId: CANONICAL_GROUP_IDS.groupB,
      stream: {
        write: (chunk: string) => {
          writesB.push(chunk);
          return true;
        },
      },
    });

    hub.publishGroupChangedLocal(CANONICAL_GROUP_IDS.groupA);

    assert.ok(writesA.length > 0);
    assert.strictEqual(writesB.length, 0);

    const parsed = JSON.parse(firstSseDataPayload(writesA)) as { event?: string; groupId?: string };
    assert.strictEqual(parsed.event, 'whitelist-changed');
    assert.strictEqual(parsed.groupId, CANONICAL_GROUP_IDS.groupA);

    unsubA();
    unsubB();
  });

  await test('publishClassroomChangedLocal updates group index and emits new groupId', async () => {
    const writes: string[] = [];
    const hub = createSseHub({
      resolveClassroomGroupContext: () =>
        Promise.resolve({ mode: 'grouped', groupId: 'new-group' }),
    });

    const unsub = hub.registerSseClient({
      hostname: 'host-c',
      classroomId: 'room-c',
      groupId: 'old-group',
      stream: {
        write: (chunk: string) => {
          writes.push(chunk);
          return true;
        },
      },
    });

    await hub.publishClassroomChangedLocal('room-c', new Date(2026, 1, 23, 9, 0, 0));

    const change = JSON.parse(firstSseDataPayload(writes)) as { event?: string; groupId?: string };
    assert.strictEqual(change.event, 'whitelist-changed');
    assert.strictEqual(change.groupId, 'new-group');

    writes.length = 0;
    hub.publishGroupChangedLocal('new-group');
    assert.ok(writes.join('').includes('"new-group"'));

    unsub();
  });

  await test('publishClassroomChangedLocal assigns unrestricted group for exempt hostnames', async () => {
    const writesA: string[] = [];
    const writesB: string[] = [];

    const hub = createSseHub({
      resolveClassroomGroupContext: () =>
        Promise.resolve({ mode: 'grouped', groupId: 'base-group' }),
      resolveExemptGroupIdsByClassroom: () => Promise.resolve(new Map([['host-a', null]])),
      unrestrictedGroupId: '__unrestricted__',
    });

    const unsubA = hub.registerSseClient({
      hostname: 'host-a',
      classroomId: 'room-1',
      groupId: 'base-group',
      stream: {
        write: (chunk: string) => {
          writesA.push(chunk);
          return true;
        },
      },
    });

    const unsubB = hub.registerSseClient({
      hostname: 'host-b',
      classroomId: 'room-1',
      groupId: 'base-group',
      stream: {
        write: (chunk: string) => {
          writesB.push(chunk);
          return true;
        },
      },
    });

    await hub.publishClassroomChangedLocal('room-1', new Date(2026, 1, 23, 9, 0, 0));

    const change = JSON.parse(firstSseDataPayload(writesA)) as { event?: string; groupId?: string };
    assert.strictEqual(change.event, 'whitelist-changed');
    assert.strictEqual(change.groupId, '__unrestricted__');

    assert.strictEqual(writesB.length, 0);

    writesA.length = 0;
    hub.publishGroupChangedLocal('__unrestricted__');
    assert.ok(writesA.join('').includes('"__unrestricted__"'));

    unsubA();
    unsubB();
  });

  await test('publishClassroomChangedLocal moves an exempt machine to its exemption group in an unrestricted classroom', async () => {
    const writesExempt: string[] = [];
    const writesOther: string[] = [];
    const exemptGroups = new Map<string, string | null>();

    const hub = createSseHub({
      resolveClassroomGroupContext: () => Promise.resolve({ mode: 'unrestricted', groupId: null }),
      resolveExemptGroupIdsByClassroom: () => Promise.resolve(exemptGroups),
      unrestrictedGroupId: '__unrestricted__',
    });

    const register = (hostname: string, writes: string[]): (() => void) =>
      hub.registerSseClient({
        hostname,
        classroomId: 'room-1',
        groupId: '__unrestricted__',
        stream: {
          write: (chunk: string) => {
            writes.push(chunk);
            return true;
          },
        },
      });
    const unsubExempt = register('host-exempt', writesExempt);
    const unsubOther = register('host-other', writesOther);

    // The exemption starts: the machine is told to run a cycle.
    exemptGroups.set('host-exempt', 'exemption-group');
    await hub.publishClassroomChangedLocal('room-1');
    const started = JSON.parse(firstSseDataPayload(writesExempt)) as { groupId?: string };
    assert.strictEqual(started.groupId, 'exemption-group');

    // Rules added to that group reach the machine.
    writesExempt.length = 0;
    hub.publishGroupChangedLocal('exemption-group');
    assert.ok(writesExempt.join('').includes('"exemption-group"'));

    // The exemption ends: the machine goes back to the classroom policy.
    writesExempt.length = 0;
    exemptGroups.clear();
    await hub.publishClassroomChangedLocal('room-1');
    const ended = JSON.parse(firstSseDataPayload(writesExempt)) as { groupId?: string };
    assert.strictEqual(ended.groupId, '__unrestricted__');

    assert.strictEqual(writesOther.length, 0);

    unsubExempt();
    unsubOther();
  });

  await test('publishAgentUpdateAvailableLocal targets only the named hostnames', () => {
    const writesCanary: string[] = [];
    const writesStable: string[] = [];

    const hub = createSseHub({
      resolveClassroomGroupContext: () => Promise.resolve(null),
    });

    const unsubCanary = hub.registerSseClient({
      hostname: 'Host-Canary',
      classroomId: 'room-a',
      groupId: CANONICAL_GROUP_IDS.groupA,
      stream: {
        write: (chunk: string) => {
          writesCanary.push(chunk);
          return true;
        },
      },
    });

    const unsubStable = hub.registerSseClient({
      hostname: 'host-stable',
      classroomId: 'room-b',
      groupId: CANONICAL_GROUP_IDS.groupB,
      stream: {
        write: (chunk: string) => {
          writesStable.push(chunk);
          return true;
        },
      },
    });

    hub.publishAgentUpdateAvailableLocal(new Set(['host-canary']), 'a'.repeat(64));

    assert.ok(writesCanary.length > 0);
    assert.strictEqual(writesStable.length, 0);

    const parsed = JSON.parse(firstSseDataPayload(writesCanary)) as {
      event?: string;
      build?: string;
    };
    assert.strictEqual(parsed.event, 'agent-update-available');
    assert.strictEqual(parsed.build, 'a'.repeat(64));

    unsubCanary();
    unsubStable();
  });

  await test('the agent update targets are resolved at emit time, not at registration', () => {
    const writes: string[] = [];
    const hub = createSseHub({
      resolveClassroomGroupContext: () => Promise.resolve(null),
    });

    // Registered while the machine was on the stable ring.
    const unsubscribe = hub.registerSseClient({
      hostname: 'pc-17',
      classroomId: 'room-a',
      groupId: CANONICAL_GROUP_IDS.groupA,
      stream: {
        write: (chunk: string) => {
          writes.push(chunk);
          return true;
        },
      },
    });

    hub.publishAgentUpdateAvailableLocal(new Set(), 'b'.repeat(64));
    assert.strictEqual(writes.length, 0);

    // The ring changed to canary later; the next emit resolves it as a target.
    hub.publishAgentUpdateAvailableLocal(new Set(['pc-17']), 'c'.repeat(64));
    assert.strictEqual(writes.length, 1);

    // A retire or a return to stable carries no build.
    hub.publishAgentUpdateAvailableLocal(new Set(['pc-17']));
    const parsed = JSON.parse(firstSseDataPayload(writes.slice(1))) as {
      event?: string;
      build?: string;
    };
    assert.strictEqual(parsed.event, 'agent-update-available');
    assert.strictEqual(parsed.build, undefined);

    unsubscribe();
  });
  function registerRecorder(
    hub: ReturnType<typeof createSseHub>,
    hostname: string,
    groupId: string
  ): { writes: string[]; unsubscribe: () => void } {
    const writes: string[] = [];
    const unsubscribe = hub.registerSseClient({
      hostname,
      classroomId: 'room-a',
      groupId,
      stream: {
        write: (chunk: string) => {
          writes.push(chunk);
          return true;
        },
      },
    });
    return { writes, unsubscribe };
  }

  await test('machine-refresh writes whitelist-changed to the listed hostname even when its groupId is unchanged', () => {
    const hub = createSseHub({ resolveClassroomGroupContext: () => Promise.resolve(null) });
    const target = registerRecorder(hub, 'PC-17 ', CANONICAL_GROUP_IDS.groupA);

    hub.publishMachinesRefreshLocal(new Set(['pc-17']));

    assert.strictEqual(target.writes.length, 1);
    const parsed = JSON.parse(firstSseDataPayload(target.writes)) as {
      event?: string;
      groupId?: string;
    };
    assert.strictEqual(parsed.event, 'whitelist-changed');
    assert.strictEqual(parsed.groupId, CANONICAL_GROUP_IDS.groupA);
    target.unsubscribe();
  });

  await test('machine-refresh does not write to other clients of the same classroom', () => {
    const hub = createSseHub({ resolveClassroomGroupContext: () => Promise.resolve(null) });
    const target = registerRecorder(hub, 'pc-17', CANONICAL_GROUP_IDS.groupA);
    const other = registerRecorder(hub, 'pc-18', CANONICAL_GROUP_IDS.groupA);

    hub.publishMachinesRefreshLocal(new Set(['pc-17']));
    hub.publishMachinesRefreshLocal(new Set());

    assert.strictEqual(target.writes.length, 1);
    assert.strictEqual(other.writes.length, 0);
    target.unsubscribe();
    other.unsubscribe();
  });
});
