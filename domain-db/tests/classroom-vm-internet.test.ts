import assert from 'node:assert/strict';
import { describe, test } from 'node:test';

import {
  clearClassroomVmInternetAllowance,
  getClassroomVmInternet,
  resolveVmInternetAllowance,
  resolveVmInternetState,
  setClassroomVmInternetAllowance,
  setClassroomVmInternetDefault,
  summarizeVmInternetPostures,
} from '../src/classroom-vm-internet.js';
import { classrooms } from '../src/schema.js';
import type { ApprovalClassContext } from '../src/temporary-approval.js';
import { fakeExecutor } from './helpers/fake-executor.js';

const NOW = new Date('2026-12-24T09:15:00Z');
const TZ = 'Europe/Madrid';
const DAY_END = new Date('2026-12-24T23:00:00Z');
const CLASS_END = new Date('2026-12-24T10:00:00Z');

function context(overrides: Partial<ApprovalClassContext> = {}): ApprovalClassContext {
  return {
    classroomId: 'classroom-1',
    groupId: 'group-1',
    source: 'schedule',
    scheduleEndsAt: CLASS_END,
    ...overrides,
  };
}

function row(
  overrides: Partial<Parameters<typeof resolveVmInternetState>[0]> = {}
): Parameters<typeof resolveVmInternetState>[0] {
  return {
    vmInternetBlocked: true,
    vmInternetAllowedUntil: null,
    vmInternetBoundGroupId: null,
    vmInternetBoundGroupSource: null,
    ...overrides,
  };
}

function allow(
  duration: 'class' | '1h' | '2h' | 'end_of_day',
  classContext: ApprovalClassContext | null
): ReturnType<typeof resolveVmInternetAllowance> {
  return resolveVmInternetAllowance({ duration, now: NOW, classContext, timeZone: TZ });
}

void describe('classroom VM internet allowance', () => {
  void test('timed durations are not bound to a class', () => {
    for (const [duration, allowedUntil] of [
      ['1h', new Date('2026-12-24T10:15:00Z')],
      ['2h', new Date('2026-12-24T11:15:00Z')],
      ['end_of_day', DAY_END],
    ] as const) {
      for (const classContext of [null, context()]) {
        assert.deepEqual(allow(duration, classContext), {
          ok: true,
          allowance: { allowedUntil, boundGroupId: null, boundGroupSource: null },
        });
      }
    }
  });

  void test('class duration ends with the schedule and binds group and source', () => {
    assert.deepEqual(allow('class', context()), {
      ok: true,
      allowance: { allowedUntil: CLASS_END, boundGroupId: 'group-1', boundGroupSource: 'schedule' },
    });
  });

  void test('class duration on a manual group lasts until the end of the day', () => {
    assert.deepEqual(allow('class', context({ source: 'manual', scheduleEndsAt: null })), {
      ok: true,
      allowance: { allowedUntil: DAY_END, boundGroupId: 'group-1', boundGroupSource: 'manual' },
    });
  });

  void test('class duration is rejected without a class', () => {
    assert.deepEqual(allow('class', null), { ok: false, code: 'CLASS_DURATION_UNAVAILABLE' });
    assert.deepEqual(allow('class', context({ scheduleEndsAt: null })), {
      ok: false,
      code: 'CLASS_DURATION_UNAVAILABLE',
    });
  });
});

void describe('classroom VM internet state', () => {
  const later = new Date('2026-12-24T10:00:00Z');
  const resolve = (
    input: Parameters<typeof resolveVmInternetState>[0],
    classContext: ApprovalClassContext | null = null
  ): ReturnType<typeof resolveVmInternetState> =>
    resolveVmInternetState(input, { now: NOW, classContext });

  void test('the column defaults to blocked for rows inserted without it', () => {
    assert.equal(classrooms.vmInternetBlocked.notNull, true);
    assert.equal(classrooms.vmInternetBlocked.default, true);
    assert.equal(classrooms.vmInternetAllowedUntil.notNull, false);
  });

  void test('blocked without a permission, allowed when the default is open', () => {
    assert.deepEqual(resolve(row()), {
      blockedByDefault: true,
      allowedUntil: null,
      effective: 'blocked',
    });
    assert.deepEqual(resolve(row({ vmInternetBlocked: false })), {
      blockedByDefault: false,
      allowedUntil: null,
      effective: 'allowed',
    });
  });

  void test('an unexpired unbound permission allows', () => {
    assert.deepEqual(resolve(row({ vmInternetAllowedUntil: later })), {
      blockedByDefault: true,
      allowedUntil: later,
      effective: 'allowed',
    });
  });

  void test('an expired permission is ignored', () => {
    for (const expired of [NOW, new Date(NOW.getTime() - 1)]) {
      assert.deepEqual(resolve(row({ vmInternetAllowedUntil: expired })), {
        blockedByDefault: true,
        allowedUntil: null,
        effective: 'blocked',
      });
    }
  });

  void test('a bound permission stops when the group or source changes', () => {
    const bound = row({
      vmInternetAllowedUntil: later,
      vmInternetBoundGroupId: 'group-1',
      vmInternetBoundGroupSource: 'schedule',
    });
    assert.equal(resolve(bound, context()).effective, 'allowed');
    for (const other of [null, context({ groupId: 'group-2' }), context({ source: 'manual' })]) {
      assert.deepEqual(resolve(bound, other), {
        blockedByDefault: true,
        allowedUntil: null,
        effective: 'blocked',
      });
    }
  });
});

void describe('classroom VM internet persistence', () => {
  void test('reads the stored columns, or null for a missing classroom', async () => {
    const stored = row({ vmInternetBlocked: false });
    const { executor } = fakeExecutor([[stored], []]);
    assert.deepEqual(await getClassroomVmInternet(executor, 'classroom-1'), stored);
    assert.equal(await getClassroomVmInternet(executor, 'missing'), null);
  });

  void test('writes touch updatedAt and report whether the classroom exists', async () => {
    const { executor, fake } = fakeExecutor([[{ id: 'classroom-1' }], [], [{ id: 'classroom-1' }]]);
    const until = new Date('2026-12-24T10:00:00Z');

    assert.equal(
      await setClassroomVmInternetAllowance(executor, {
        classroomId: 'classroom-1',
        allowance: { allowedUntil: until, boundGroupId: 'group-1', boundGroupSource: 'manual' },
      }),
      true
    );
    assert.equal(
      await clearClassroomVmInternetAllowance(executor, { classroomId: 'missing' }),
      false
    );
    assert.equal(
      await setClassroomVmInternetDefault(executor, {
        classroomId: 'classroom-1',
        blocked: false,
      }),
      true
    );

    const values = fake.trace
      .filter((entry) => entry.kind === 'update')
      .map((entry) => entry.set as Record<string, unknown>);
    assert.equal(values.length, 3);
    for (const set of values) assert.ok(set.updatedAt instanceof Date);
    const [allowed, cleared, defaults] = values.map(({ updatedAt: _updatedAt, ...rest }) => rest);
    assert.deepEqual(allowed, {
      vmInternetAllowedUntil: until,
      vmInternetBoundGroupId: 'group-1',
      vmInternetBoundGroupSource: 'manual',
    });
    assert.deepEqual(cleared, {
      vmInternetAllowedUntil: null,
      vmInternetBoundGroupId: null,
      vmInternetBoundGroupSource: null,
    });
    assert.deepEqual(defaults, { vmInternetBlocked: false });
  });
});

void describe('VM internet posture summary', () => {
  void test('puts every machine in exactly one bucket', () => {
    const machine = (
      hostname: string,
      vmInternet?: string
    ): { hostname: string; configPosture: Record<string, string> | null } => ({
      hostname,
      configPosture: vmInternet === undefined ? null : { vmInternet },
    });
    const summary = summarizeVmInternetPostures([
      machine('pc-b', 'blocked'),
      machine('pc-a', 'allowed'),
      machine('pc-n', 'none'),
      machine('pc-p2', 'pending'),
      machine('pc-p1', 'pending'),
      machine('pc-f', 'failed'),
      machine('pc-u1'),
      machine('pc-u2', 'something-else'),
      { hostname: 'pc-u3', configPosture: {} },
    ]);
    assert.deepEqual(summary, {
      total: 9,
      blocked: 1,
      allowed: 1,
      withoutVirtualBox: 1,
      pending: ['pc-p1', 'pc-p2'],
      failed: ['pc-f'],
      unconfirmed: 3,
    });
  });
});
