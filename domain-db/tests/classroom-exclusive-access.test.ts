import assert from 'node:assert/strict';
import { describe, test } from 'node:test';

import {
  clearClassroomExclusiveAccess,
  detachExclusiveTeacher,
  exclusiveAccessAllows,
  filterByClassroomExclusiveAccess,
  filterRequestsByExclusiveAccess,
  filterUserIdsByExclusiveAccess,
  hasRequestWithSameAudience,
  listDisplacedReservations,
  listExclusiveAccessByHostname,
  setClassroomExclusiveTeacher,
} from '../src/classroom-exclusive-access.js';
import { classrooms } from '../src/schema.js';
import { fakeExecutor } from './helpers/fake-executor.js';

const NOW = new Date('2026-12-26T09:00:00Z');
const EXCLUSIVE_PC = { hostname: 'PC-1', exclusiveAccess: true, exclusiveTeacherId: 'owner' };

const teacher = (userId: string): { userId: string; admin: boolean } => ({ userId, admin: false });

void describe('classroom exclusive access rule', () => {
  void test('classrooms default to shared', () => {
    assert.equal(classrooms.exclusiveAccess.notNull, true);
    assert.equal(classrooms.exclusiveAccess.default, false);
  });

  void test('closes an exclusive classroom to everyone but its teacher and administrators', () => {
    const shared = { exclusiveAccess: false, exclusiveTeacherId: null };
    const exclusive = { exclusiveAccess: true, exclusiveTeacherId: 'owner' };
    const orphan = { exclusiveAccess: true, exclusiveTeacherId: null };

    assert.equal(exclusiveAccessAllows(shared, teacher('other')), true);
    assert.equal(exclusiveAccessAllows(exclusive, teacher('owner')), true);
    assert.equal(exclusiveAccessAllows(exclusive, teacher('other')), false);
    assert.equal(exclusiveAccessAllows(orphan, teacher('owner')), false);
    assert.equal(exclusiveAccessAllows(orphan, { userId: 'boss', admin: true }), true);
  });
});

void describe('classroom exclusive access persistence', () => {
  const input = { classroomId: 'room', teacherId: 'owner', now: NOW };

  void test('locks the classroom, deletes confirmed reservations and assigns', async () => {
    const { executor, fake } = fakeExecutor([[{ id: 'room' }], [{ id: 's1' }], [], []]);
    assert.deepEqual(
      await setClassroomExclusiveTeacher(executor, {
        ...input,
        confirmedReservationIds: ['s1', 'already-gone'],
      }),
      { status: 'updated', removedReservations: 1 }
    );
    assert.deepEqual(
      fake.trace.filter((entry) => entry.fields === undefined).map((entry) => entry.kind),
      ['delete', 'update']
    );
    assert.equal(fake.trace[0]?.lockStrength, 'update');
    const { updatedAt, ...set } = fake.trace.at(-1)?.set as Record<string, unknown>;
    assert.ok(updatedAt instanceof Date);
    assert.deepEqual(set, { exclusiveAccess: true, exclusiveTeacherId: 'owner' });
  });

  void test('writes nothing for a missing classroom or an unconfirmed reservation', async () => {
    for (const [responses, status] of [
      [[[]], 'not_found'],
      [[[{ id: 'room' }], [{ id: 's1' }, { id: 's2' }]], 'unconfirmed_reservations'],
    ] as const) {
      const { executor, fake } = fakeExecutor([...responses] as unknown[][]);
      assert.deepEqual(
        await setClassroomExclusiveTeacher(executor, { ...input, confirmedReservationIds: ['s1'] }),
        { status }
      );
      assert.ok(fake.trace.every((entry) => entry.kind === 'select'));
    }
  });

  void test('clears and detaches', async () => {
    const { executor, fake } = fakeExecutor([[{ id: 'room' }], [], [{ id: 'a' }, { id: 'b' }]]);
    assert.equal(await clearClassroomExclusiveAccess(executor, 'room'), true);
    assert.equal(await clearClassroomExclusiveAccess(executor, 'missing'), false);
    assert.equal(await detachExclusiveTeacher(executor, 'owner'), 2);
    const detached = fake.trace.at(-1)?.set as Record<string, unknown>;
    assert.equal(detached.exclusiveTeacherId, null);
    assert.equal('exclusiveAccess' in detached, false);
  });

  void test('reports reservations without a recurrence as weekly', async () => {
    const { executor } = fakeExecutor([
      [
        { id: 's1', recurrence: null },
        { id: 's2', recurrence: 'one_off' },
      ],
    ]);
    assert.deepEqual(
      (await listDisplacedReservations(executor, input)).map((row) => row.recurrence),
      ['weekly', 'one_off']
    );
  });
});

void describe('classroom exclusive access filters', () => {
  void test('matches machines by normalized hostname and skips empty lookups', async () => {
    const { executor } = fakeExecutor([[EXCLUSIVE_PC]]);
    assert.equal((await listExclusiveAccessByHostname(executor, [null, ' '])).size, 0);
    assert.deepEqual(
      [...(await listExclusiveAccessByHostname(executor, ['pc-1'])).keys()],
      ['pc-1']
    );
  });

  void test('drops requests from classrooms exclusive to someone else', async () => {
    const list = [{ machineHostname: ' pc-1 ' }, { machineHostname: 'pc-2' }, {}];
    const { executor } = fakeExecutor([[EXCLUSIVE_PC], [EXCLUSIVE_PC], []]);
    assert.deepEqual(
      await filterRequestsByExclusiveAccess(executor, list, teacher('other')),
      list.slice(1)
    );
    assert.deepEqual(await filterRequestsByExclusiveAccess(executor, list, teacher('owner')), list);
    assert.deepEqual(await filterRequestsByExclusiveAccess(executor, list, teacher('other')), list);
    const boss = { userId: 'boss', admin: true };
    assert.deepEqual(await filterRequestsByExclusiveAccess(executor, list, boss), list);
  });

  void test('drops items of classrooms exclusive to someone else', async () => {
    const items = [{ classroomId: 'room' }, { classroomId: 'open' }];
    const closed = [{ id: 'room', exclusiveAccess: true, exclusiveTeacherId: 'owner' }];
    const { executor } = fakeExecutor([closed, closed]);
    assert.deepEqual(await filterByClassroomExclusiveAccess(executor, items, teacher('other')), [
      { classroomId: 'open' },
    ]);
    assert.deepEqual(
      await filterByClassroomExclusiveAccess(executor, items, teacher('owner')),
      items
    );
    const boss = { userId: 'boss', admin: true };
    assert.deepEqual(await filterByClassroomExclusiveAccess(executor, items, boss), items);
  });

  void test('compares the audience of pending requests', async () => {
    const same = async (pending: string | null, next: string | null): Promise<boolean> =>
      hasRequestWithSameAudience(
        fakeExecutor([[EXCLUSIVE_PC]]).executor,
        [{ machineHostname: pending }],
        next
      );
    assert.equal(await same('pc-1', 'pc-1'), true);
    assert.equal(await same('pc-1', 'pc-2'), false);
    assert.equal(await same('pc-2', 'pc-1'), false);
    assert.equal(await same('pc-2', null), true);
    assert.equal(await hasRequestWithSameAudience(fakeExecutor([]).executor, [], 'pc-1'), false);
  });

  void test('notifies only the teacher and administrators', async () => {
    const { executor } = fakeExecutor([[EXCLUSIVE_PC], [{ userId: 'boss' }], []]);
    const ids = ['owner', 'other', 'boss'];
    assert.deepEqual(
      [...(await filterUserIdsByExclusiveAccess(executor, 'pc-1', ids))],
      ['owner', 'boss']
    );
    assert.deepEqual([...(await filterUserIdsByExclusiveAccess(executor, 'pc-2', ids))], ids);
    assert.equal((await filterUserIdsByExclusiveAccess(executor, 'pc-1', [])).size, 0);
  });
});
