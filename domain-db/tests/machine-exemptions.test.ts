import assert from 'node:assert/strict';
import { describe, test } from 'node:test';

import type { DbExecutor } from '../src/executor.js';
import {
  MachineExemptionError,
  UNRESTRICTED_GROUP_ID,
  buildExpiresAtForScheduleEnd,
  createOperationalMachineExemption,
  createScheduleMachineExemption,
  deleteMachineExemption,
  getActiveExemptHostnamesByClassroom,
  getActiveMachineExemption,
  getActiveMachineExemptionsByClassroom,
  getMachineExemptionById,
  isMachineExempt,
  parseTimeHHMM,
  upsertMachineExemption,
  type MachineExemptionRow,
} from '../src/machine-exemptions.js';

type Response = unknown[];

class FakeExecutor {
  public readonly responses: Response[];
  public readonly operations: Array<{ kind: string; values?: unknown }> = [];

  public constructor(responses: Response[]) {
    this.responses = responses;
  }

  public select(_fields?: unknown): FakeQuery {
    return new FakeQuery(this, 'select');
  }

  public insert(_table: unknown): FakeQuery {
    return new FakeQuery(this, 'insert');
  }

  public update(_table: unknown): FakeQuery {
    return new FakeQuery(this, 'update');
  }

  public delete(_table: unknown): FakeQuery {
    return new FakeQuery(this, 'delete');
  }

  public execute(): Promise<unknown> {
    return Promise.resolve([]);
  }

  public next(kind: string): Response {
    const response = this.responses.shift();
    if (response === undefined) {
      throw new Error(`No fake response queued for ${kind}`);
    }
    return response;
  }
}

class FakeQuery implements PromiseLike<unknown[]> {
  private readonly executor: FakeExecutor;
  private readonly kind: string;

  public constructor(executor: FakeExecutor, kind: string) {
    this.executor = executor;
    this.kind = kind;
  }

  public from(): this {
    return this;
  }

  public innerJoin(): this {
    return this;
  }

  public where(): this {
    return this;
  }

  public orderBy(): this {
    return this;
  }

  public limit(): this {
    return this;
  }

  public values(values: unknown): this {
    this.executor.operations.push({ kind: 'insert-values', values });
    return this;
  }

  public onConflictDoNothing(): this {
    return this;
  }

  public set(values: unknown): this {
    this.executor.operations.push({ kind: 'update-set', values });
    return this;
  }

  public returning(): this {
    return this;
  }

  public then<TResult1 = unknown[], TResult2 = never>(
    onfulfilled?: ((value: unknown[]) => TResult1 | PromiseLike<TResult1>) | null,
    onrejected?: ((reason: unknown) => TResult2 | PromiseLike<TResult2>) | null
  ): Promise<TResult1 | TResult2> {
    return Promise.resolve(this.executor.next(this.kind)).then(onfulfilled, onrejected);
  }
}

function fakeExecutor(responses: Response[]): { executor: DbExecutor; fake: FakeExecutor } {
  const fake = new FakeExecutor(responses);
  return { executor: fake as unknown as DbExecutor, fake };
}

function makeRow(overrides: Partial<MachineExemptionRow> = {}): MachineExemptionRow {
  const now = new Date('2026-12-04T08:42:00Z');
  return {
    id: 'exempt_existing',
    machineId: 'machine-1',
    classroomId: 'classroom-1',
    scheduleId: null,
    groupId: null,
    source: 'operational',
    reason: 'Maintenance',
    createdBy: 'admin-1',
    createdAt: now,
    expiresAt: new Date(now.getTime() + 60 * 60 * 1000),
    ...overrides,
  };
}

void describe('machine exemptions domain primitives', () => {
  void test('exports the unrestricted sentinel and error contract', () => {
    assert.equal(UNRESTRICTED_GROUP_ID, '__unrestricted__');
    const error = new MachineExemptionError('CONFLICT', 'duplicate');
    assert.equal(error.code, 'CONFLICT');
    assert.equal(error.message, 'duplicate');
  });

  void test('parses HH:MM and HH:MM:SS values', () => {
    assert.deepEqual(parseTimeHHMM('09:25'), { hours: 9, minutes: 25 });
    assert.deepEqual(parseTimeHHMM('23:59:58'), { hours: 23, minutes: 59 });
    assert.equal(parseTimeHHMM('24:00'), null);
    assert.equal(parseTimeHHMM('9:25'), null);
    assert.equal(parseTimeHHMM('12:60'), null);
    assert.equal(parseTimeHHMM('not-a-time'), null);
  });

  void test('builds schedule expiry in the supplied timezone and rejects invalid or elapsed end times', () => {
    assert.equal(
      buildExpiresAtForScheduleEnd(
        new Date('2026-12-04T07:42:00Z'),
        '09:25:00',
        'Europe/Madrid'
      ).toISOString(),
      '2026-12-04T08:25:00.000Z'
    );
    assert.throws(
      () =>
        buildExpiresAtForScheduleEnd(new Date('2026-12-04T08:30:00Z'), '09:25:00', 'Europe/Madrid'),
      /Schedule is not active/
    );
    assert.throws(
      () => buildExpiresAtForScheduleEnd(new Date('2026-12-04T07:42:00Z'), '25:00', 'UTC'),
      (error: unknown) =>
        error instanceof MachineExemptionError &&
        error.code === 'BAD_REQUEST' &&
        error.message === 'Invalid schedule endTime'
    );
  });

  void test('upsert inserts a new row and generates an id when none is supplied', async () => {
    const created = makeRow({ id: 'exempt_generated', groupId: null });
    const { executor, fake } = fakeExecutor([[created]]);

    const result = await upsertMachineExemption(executor, {
      machineId: 'machine-1',
      classroomId: 'classroom-1',
      scheduleId: null,
      source: 'operational',
      reason: 'Maintenance',
      createdBy: 'admin-1',
      groupId: undefined,
      expiresAt: created.expiresAt,
    });

    assert.equal(result, created);
    const inserted = fake.operations[0]?.values as { id: string; groupId: unknown };
    assert.match(inserted.id, /^exempt_[0-9a-f]{8}$/);
    assert.equal(inserted.groupId, null);
  });

  void test('upsert reuses a conflicting schedule row with the same group', async () => {
    const expiresAt = new Date('2026-12-04T09:00:00Z');
    const existing = makeRow({
      id: 'exempt_existing',
      scheduleId: 'schedule-1',
      source: 'schedule',
      groupId: 'group-1',
      expiresAt,
    });
    const { executor, fake } = fakeExecutor([[], [existing]]);

    const result = await upsertMachineExemption(executor, {
      machineId: 'machine-1',
      classroomId: 'classroom-1',
      scheduleId: 'schedule-1',
      source: 'schedule',
      reason: null,
      createdBy: 'admin-1',
      groupId: 'group-1',
      expiresAt,
      id: 'exempt_explicit',
    });

    assert.equal(result, existing);
    assert.equal(fake.operations.length, 1);
    const inserted = fake.operations[0]?.values as { id: string };
    assert.equal(inserted.id, 'exempt_explicit');
  });

  void test('upsert updates group_id on conflict when the requested group differs', async () => {
    const existing = makeRow({ groupId: null, source: 'operational' });
    const updated = makeRow({ groupId: 'group-2', source: 'operational' });
    const { executor, fake } = fakeExecutor([[], [existing], [updated]]);

    const result = await upsertMachineExemption(executor, {
      machineId: 'machine-1',
      classroomId: 'classroom-1',
      scheduleId: null,
      source: 'operational',
      reason: 'Maintenance',
      createdBy: 'admin-1',
      groupId: 'group-2',
      expiresAt: existing.expiresAt,
    });

    assert.equal(result, updated);
    assert.deepEqual(fake.operations[1], { kind: 'update-set', values: { groupId: 'group-2' } });
  });

  void test('upsert falls back to the selected row when the update returns no row', async () => {
    const existing = makeRow({ groupId: 'group-1', source: 'operational' });
    const { executor } = fakeExecutor([[], [existing], []]);

    const result = await upsertMachineExemption(executor, {
      machineId: 'machine-1',
      classroomId: 'classroom-1',
      scheduleId: null,
      source: 'operational',
      reason: 'Maintenance',
      createdBy: 'admin-1',
      groupId: null,
      expiresAt: existing.expiresAt,
    });

    assert.equal(result, existing);
  });

  void test('upsert throws CONFLICT when the conflicting row cannot be selected', async () => {
    const { executor } = fakeExecutor([[], []]);

    await assert.rejects(
      () =>
        upsertMachineExemption(executor, {
          machineId: 'machine-1',
          classroomId: 'classroom-1',
          scheduleId: null,
          source: 'operational',
          reason: 'Maintenance',
          createdBy: 'admin-1',
          expiresAt: new Date('2026-12-04T09:00:00Z'),
        }),
      (error: unknown) =>
        error instanceof MachineExemptionError &&
        error.code === 'CONFLICT' &&
        error.message === 'Could not create exemption'
    );
  });

  void test('active-exemption queries map rows and normalize sources', async () => {
    const createdAt = new Date('2026-12-04T08:00:00Z');
    const expiresAt = new Date('2026-12-04T10:00:00Z');
    const { executor } = fakeExecutor([[{ id: 'exempt_1' }], []]);

    assert.equal(await isMachineExempt(executor, 'machine-1', 'classroom-1'), true);
    assert.equal(await isMachineExempt(executor, 'machine-2', 'classroom-1', new Date()), false);

    const rows = [
      {
        id: 'exempt_1',
        machineId: 'machine-1',
        machineHostname: 'host-1',
        classroomId: 'classroom-1',
        scheduleId: null,
        source: 'operational',
        groupId: 'group-1',
        reason: null,
        createdBy: null,
        createdAt,
        expiresAt,
      },
      {
        id: 'exempt_2',
        machineId: 'machine-2',
        machineHostname: 'host-2',
        classroomId: 'classroom-1',
        scheduleId: 'schedule-1',
        source: 'schedule',
        groupId: null,
        reason: 'Scheduled',
        createdBy: 'admin-1',
        createdAt: null,
        expiresAt,
      },
    ];
    const { executor: queryExecutor } = fakeExecutor([rows]);

    const active = await getActiveMachineExemptionsByClassroom(queryExecutor, 'classroom-1');
    assert.deepEqual(active, [
      {
        id: 'exempt_1',
        machineId: 'machine-1',
        machineHostname: 'host-1',
        classroomId: 'classroom-1',
        scheduleId: null,
        source: 'operational',
        groupId: 'group-1',
        reason: null,
        createdBy: null,
        createdAt,
        expiresAt,
      },
      {
        id: 'exempt_2',
        machineId: 'machine-2',
        machineHostname: 'host-2',
        classroomId: 'classroom-1',
        scheduleId: 'schedule-1',
        source: 'schedule',
        groupId: null,
        reason: 'Scheduled',
        createdBy: 'admin-1',
        createdAt: null,
        expiresAt,
      },
    ]);
  });

  void test('hostname and single-machine exemption queries expose the chosen row', async () => {
    const expiresAt = new Date('2026-12-04T10:00:00Z');
    const { executor } = fakeExecutor([
      [{ hostname: 'host-1' }, { hostname: 'host-2' }],
      [
        { id: 'exempt_null_group', groupId: null, source: 'schedule' },
        { id: 'exempt_group', groupId: 'group-1', source: 'operational' },
      ],
      [{ id: 'exempt_schedule', groupId: null, source: 'schedule' }],
      [],
    ]);

    const hostnames = await getActiveExemptHostnamesByClassroom(executor, 'classroom-1', expiresAt);
    assert.deepEqual([...hostnames], ['host-1', 'host-2']);

    assert.deepEqual(await getActiveMachineExemption(executor, 'machine-1', 'classroom-1'), {
      id: 'exempt_group',
      groupId: 'group-1',
      source: 'operational',
    });
    assert.deepEqual(
      await getActiveMachineExemption(executor, 'machine-1', 'classroom-1', expiresAt),
      {
        id: 'exempt_schedule',
        groupId: null,
        source: 'schedule',
      }
    );
    assert.equal(await getActiveMachineExemption(executor, 'machine-1', 'classroom-1'), null);
  });

  void test('lookup and delete helpers return null when no row matches', async () => {
    const { executor } = fakeExecutor([
      [{ id: 'exempt_1', classroomId: 'classroom-1', source: 'operational', createdBy: null }],
      [],
      [{ classroomId: 'classroom-1' }],
      [],
    ]);

    assert.deepEqual(await getMachineExemptionById(executor, 'exempt_1'), {
      id: 'exempt_1',
      classroomId: 'classroom-1',
      source: 'operational',
      createdBy: null,
    });
    assert.equal(await getMachineExemptionById(executor, 'missing'), null);
    assert.deepEqual(await deleteMachineExemption(executor, 'exempt_1'), {
      classroomId: 'classroom-1',
    });
    assert.equal(await deleteMachineExemption(executor, 'missing'), null);
  });

  void test('schedule command validates machine ownership and one-off schedules', async () => {
    const created = makeRow({
      id: 'exempt_oneoff',
      scheduleId: 'schedule-1',
      source: 'schedule',
      reason: null,
      expiresAt: new Date('2026-12-04T10:00:00Z'),
    });
    const now = new Date('2026-12-04T09:15:00Z');
    const input = {
      machineId: 'machine-1',
      classroomId: 'classroom-1',
      scheduleId: 'schedule-1',
      createdBy: 'admin-1',
      now,
    };

    {
      const { executor } = fakeExecutor([[]]);
      await assert.rejects(
        () => createScheduleMachineExemption(executor, input),
        /Machine not found/
      );
    }
    {
      const { executor } = fakeExecutor([[{ id: 'machine-1', classroomId: 'other-classroom' }]]);
      await assert.rejects(
        () => createScheduleMachineExemption(executor, input),
        /Machine does not belong to classroom/
      );
    }
    {
      const { executor, fake } = fakeExecutor([
        [{ id: 'machine-1', classroomId: 'classroom-1' }],
        [{ id: 'schedule-1', endAt: new Date('2026-12-04T10:00:00Z') }],
        [created],
      ]);
      const result = await createScheduleMachineExemption(executor, input, {
        timeZone: 'Europe/Madrid',
        id: 'exempt_oneoff',
      });
      assert.equal(result, created);
      assert.equal((fake.operations[0]?.values as { source: string }).source, 'schedule');
    }
    {
      const { executor } = fakeExecutor([
        [{ id: 'machine-1', classroomId: 'classroom-1' }],
        [{ id: 'schedule-1', endAt: null }],
      ]);
      await assert.rejects(
        () => createScheduleMachineExemption(executor, input),
        /Invalid one-off schedule endAt/
      );
    }
    {
      const { executor } = fakeExecutor([
        [{ id: 'machine-1', classroomId: 'classroom-1' }],
        [{ id: 'schedule-1', endAt: new Date('2026-12-04T09:00:00Z') }],
      ]);
      await assert.rejects(
        () => createScheduleMachineExemption(executor, input),
        /Schedule is not active/
      );
    }
  });

  void test('schedule command validates weekly schedules and defaults now when omitted', async () => {
    const created = makeRow({
      id: 'exempt_weekly',
      scheduleId: 'schedule-1',
      source: 'schedule',
      reason: null,
    });
    const weekendInput = {
      machineId: 'machine-1',
      classroomId: 'classroom-1',
      scheduleId: 'schedule-1',
      createdBy: 'admin-1',
      now: new Date('2026-12-05T09:15:00Z'),
    };

    {
      const { executor } = fakeExecutor([[{ id: 'machine-1', classroomId: 'classroom-1' }], []]);
      await assert.rejects(
        () => createScheduleMachineExemption(executor, weekendInput),
        /Schedules are inactive on weekends/
      );
    }
    {
      const { executor } = fakeExecutor([
        [{ id: 'machine-1', classroomId: 'classroom-1' }],
        [],
        [],
      ]);
      await assert.rejects(
        () =>
          createScheduleMachineExemption(executor, {
            ...weekendInput,
            now: new Date('2026-12-04T07:42:00Z'),
          }),
        /Schedule is not active/
      );
    }
    {
      const { executor } = fakeExecutor([
        [{ id: 'machine-1', classroomId: 'classroom-1' }],
        [],
        [{ id: 'schedule-1', endTime: null }],
      ]);
      await assert.rejects(
        () =>
          createScheduleMachineExemption(executor, {
            ...weekendInput,
            now: new Date('2026-12-04T07:42:00Z'),
          }),
        /Invalid schedule endTime/
      );
    }
    {
      const { executor } = fakeExecutor([
        [{ id: 'machine-1', classroomId: 'classroom-1' }],
        [],
        [{ id: 'schedule-1', endTime: '09:25:00' }],
        [created],
      ]);
      const result = await createScheduleMachineExemption(
        executor,
        {
          machineId: 'machine-1',
          classroomId: 'classroom-1',
          scheduleId: 'schedule-1',
          createdBy: 'admin-1',
          now: new Date('2026-12-04T07:42:00Z'),
        },
        { timeZone: 'Europe/Madrid' }
      );
      assert.equal(result, created);
    }
    {
      const { executor, fake } = fakeExecutor([
        [{ id: 'machine-1', classroomId: 'classroom-1' }],
        [{ id: 'schedule-1', endAt: new Date('2099-01-01T00:00:00Z') }],
        [created],
      ]);
      const result = await createScheduleMachineExemption(executor, {
        machineId: 'machine-1',
        classroomId: 'classroom-1',
        scheduleId: 'schedule-1',
        createdBy: 'admin-1',
      });
      assert.equal(result, created);
      assert.equal(
        (fake.operations[0]?.values as { expiresAt: Date }).expiresAt.toISOString(),
        '2099-01-01T00:00:00.000Z'
      );
    }
  });

  void test('operational command validates duration, reason, and machine ownership', async () => {
    const now = new Date('2026-12-04T09:15:00Z');
    const baseInput = {
      machineId: 'machine-1',
      classroomId: 'classroom-1',
      durationHours: 2,
      reason: '  Maintenance  ',
      createdBy: 'admin-1',
      now,
    };

    for (const durationHours of [0, -1, 1.5, 25]) {
      const { executor } = fakeExecutor([]);
      await assert.rejects(
        () => createOperationalMachineExemption(executor, { ...baseInput, durationHours }),
        /Duration must be an integer/
      );
    }
    {
      const { executor } = fakeExecutor([]);
      await assert.rejects(
        () => createOperationalMachineExemption(executor, { ...baseInput, reason: '  ' }),
        /Reason is required/
      );
    }
    {
      const { executor } = fakeExecutor([[]]);
      await assert.rejects(
        () => createOperationalMachineExemption(executor, baseInput),
        /Machine not found/
      );
    }
    {
      const { executor } = fakeExecutor([[{ id: 'machine-1', classroomId: 'other-classroom' }]]);
      await assert.rejects(
        () => createOperationalMachineExemption(executor, baseInput),
        /Machine does not belong to classroom/
      );
    }
    {
      const created = makeRow({
        id: 'exempt_operational',
        source: 'operational',
        reason: 'Maintenance',
        expiresAt: new Date(now.getTime() + 2 * 60 * 60 * 1000),
      });
      const { executor, fake } = fakeExecutor([
        [{ id: 'machine-1', classroomId: 'classroom-1' }],
        [created],
      ]);
      const result = await createOperationalMachineExemption(executor, baseInput, {
        id: 'exempt_operational',
      });
      assert.equal(result, created);
      assert.deepEqual(fake.operations[0]?.values, {
        id: 'exempt_operational',
        machineId: 'machine-1',
        classroomId: 'classroom-1',
        scheduleId: null,
        source: 'operational',
        reason: 'Maintenance',
        createdBy: 'admin-1',
        groupId: null,
        expiresAt: created.expiresAt,
      });
    }
    {
      const created = makeRow({ source: 'operational' });
      const { executor } = fakeExecutor([
        [{ id: 'machine-1', classroomId: 'classroom-1' }],
        [created],
      ]);
      const result = await createOperationalMachineExemption(executor, {
        ...baseInput,
        now: undefined,
      });
      assert.equal(result, created);
    }
  });
});
