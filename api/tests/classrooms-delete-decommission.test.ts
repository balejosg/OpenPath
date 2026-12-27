import assert from 'node:assert/strict';
import { after, before, describe, test } from 'node:test';

import pg from 'pg';
import { eq, inArray } from 'drizzle-orm';

import { closeConnection, db, machines } from '../src/db/index.js';
import * as classroomStorage from '../src/lib/classroom-storage.js';
import * as classroomService from '../src/services/classroom.service.js';
import * as machineCommands from '../src/services/classroom-machine-command.service.js';
import { resetDb } from './test-utils.js';

const DECOMMISSION_EVENTS_CHANNEL = (
  process.env.OPENPATH_DB_EVENTS_CHANNEL ?? 'openpath_events'
).replace(/[^a-zA-Z0-9_]/g, '_');

let counter = 0;

async function setup(machineCount = 1): Promise<{
  classroom: Awaited<ReturnType<typeof classroomStorage.createClassroom>>;
  machines: Awaited<ReturnType<typeof classroomStorage.registerMachine>>[];
}> {
  counter += 1;
  const classroom = await classroomStorage.createClassroom({
    name: `delete-decom-room-${Date.now().toString()}-${String(counter)}`,
    displayName: 'Delete Decom Room',
  });
  const created: Awaited<ReturnType<typeof classroomStorage.registerMachine>>[] = [];
  for (let index = 0; index < machineCount; index += 1) {
    created.push(
      await classroomStorage.registerMachine({
        hostname: classroomStorage.buildMachineKey(classroom.id, `pc-${String(index)}`),
        reportedHostname: `pc-${String(index)}`,
        classroomId: classroom.id,
      })
    );
  }
  return { classroom, machines: created };
}

async function readMachine(id: string): Promise<typeof machines.$inferSelect | undefined> {
  const [row] = await db.select().from(machines).where(eq(machines.id, id));
  return row;
}

interface CapturedEvent {
  type?: string;
  hostnames?: string[];
  classroomId?: string;
}

async function startNotifyCapture(): Promise<{
  events: CapturedEvent[];
  waitFor: (predicate: (event: CapturedEvent) => boolean, timeoutMs?: number) => Promise<void>;
  stop: () => Promise<void>;
}> {
  const client = new pg.Client({ connectionString: process.env.DATABASE_URL });
  await client.connect();
  const events: CapturedEvent[] = [];
  client.on('notification', (message) => {
    if (!message.payload) return;
    try {
      events.push(JSON.parse(message.payload) as CapturedEvent);
    } catch {
      // Ignore unrelated malformed payloads from other suites.
    }
  });
  await client.query(`LISTEN ${DECOMMISSION_EVENTS_CHANNEL}`);

  return {
    events,
    async waitFor(predicate: (event: CapturedEvent) => boolean, timeoutMs = 3000): Promise<void> {
      const deadline = Date.now() + timeoutMs;
      while (!events.some(predicate) && Date.now() < deadline) {
        await new Promise((resolve) => setTimeout(resolve, 25));
      }
    },
    async stop(): Promise<void> {
      await client.end();
    },
  };
}

await describe('classroom delete protection and bulk machine decommission', async () => {
  before(async () => {
    await resetDb();
  });

  after(async () => {
    await resetDb();
    await closeConnection();
  });

  await test('deleteClassroom conflicts while the classroom still has machines', async () => {
    const { classroom, machines: created } = await setup(2);

    const result = await classroomService.deleteClassroom(classroom.id);

    assert.equal(result.ok, false);
    assert.equal(result.error.code, 'CONFLICT');
    assert.match(result.error.message, /2 machines/i);
    assert.ok(await classroomStorage.getClassroomById(classroom.id));
    for (const machine of created) {
      assert.ok(await readMachine(machine.id));
    }
  });

  await test('deleteClassroom removes an empty classroom and reports a missing one', async () => {
    const { classroom, machines: created } = await setup(1);
    for (const machine of created) {
      assert.equal(await classroomStorage.deleteMachineInClassroom(machine.id, classroom.id), true);
    }

    const deleted = await classroomService.deleteClassroom(classroom.id);
    assert.deepEqual(deleted, { ok: true, data: { success: true } });
    assert.equal(await classroomStorage.getClassroomById(classroom.id), null);

    const missing = await classroomService.deleteClassroom(classroom.id);
    assert.deepEqual(missing, {
      ok: false,
      error: { code: 'NOT_FOUND', message: 'Classroom not found', reason: 'classroom_not_found' },
    });
  });

  await test('a concurrent machine enrollment wins the race against the conditional delete', async () => {
    const classroom = await classroomStorage.createClassroom({
      name: `delete-race-${Date.now().toString()}`,
      displayName: 'Delete Race',
    });

    let releaseInsert = (): void => undefined;
    let markInsertStarted = (): void => undefined;
    const insertStarted = new Promise<void>((resolve) => {
      markInsertStarted = resolve;
    });
    const insertMayCommit = new Promise<void>((resolve) => {
      releaseInsert = resolve;
    });

    const insertTransaction = db.transaction(async (tx) => {
      await tx.insert(machines).values({
        id: `machine_race_${Date.now().toString()}`,
        hostname: `race-${Date.now().toString()}`,
        classroomId: classroom.id,
      });
      markInsertStarted();
      await insertMayCommit;
    });

    await insertStarted;
    const deletePromise = classroomService.deleteClassroom(classroom.id);
    // Give the delete a chance to reach the classroom row lock before the insert commits.
    await new Promise((resolve) => setTimeout(resolve, 100));
    releaseInsert();
    await insertTransaction;

    const result = await deletePromise;
    assert.equal(result.ok, false);
    assert.equal(result.error.code, 'CONFLICT');
    assert.ok(await classroomStorage.getClassroomById(classroom.id));
    const rows = await db.select().from(machines).where(eq(machines.classroomId, classroom.id));
    assert.equal(rows.length, 1);
  });

  await test('acknowledging the last machine decommission leaves the classroom deletable', async () => {
    const { classroom, machines: created } = await setup(1);
    const machine = created[0];
    assert.ok(machine);

    const requested = await machineCommands.requestMachineDecommission(
      machine.id,
      classroom.id,
      'admin-1'
    );
    assert.ok(requested.ok);

    assert.ok(
      (
        await machineCommands.acknowledgeMachineDecommission(machine, {
          commandId: requested.data.commandId,
          phase: 'started',
        })
      ).ok
    );
    assert.ok(
      (
        await machineCommands.acknowledgeMachineDecommission(machine, {
          commandId: requested.data.commandId,
          phase: 'completed',
        })
      ).ok
    );

    const deleted = await classroomService.deleteClassroom(classroom.id);
    assert.deepEqual(deleted, { ok: true, data: { success: true } });
    assert.equal(await classroomStorage.getClassroomById(classroom.id), null);
  });

  await test('bulk decommission marks every eligible machine once with distinct commands', async () => {
    const { classroom, machines: created } = await setup(2);
    const capture = await startNotifyCapture();
    try {
      const first = await machineCommands.requestClassroomMachinesDecommission(
        classroom.id,
        'admin-1'
      );
      assert.ok(first.ok);
      assert.deepEqual(first.data, { requested: 2, skipped: 0 });

      const rows = await db.select().from(machines).where(eq(machines.classroomId, classroom.id));
      assert.equal(rows.length, 2);
      const commandIds = rows.map((row) => row.decommissionCommandId);
      assert.ok(commandIds.every((commandId) => typeof commandId === 'string'));
      assert.notEqual(commandIds[0], commandIds[1]);
      assert.ok(rows.every((row) => row.decommissionRequestedBy === 'admin-1'));

      await capture.waitFor(
        (event) =>
          event.type === 'machine-refresh' &&
          created.every((machine) => event.hostnames?.includes(machine.hostname))
      );
      const refreshEvents = capture.events.filter(
        (event) =>
          event.type === 'machine-refresh' &&
          created.every((machine) => event.hostnames?.includes(machine.hostname))
      );
      assert.equal(refreshEvents.length, 1);

      const second = await machineCommands.requestClassroomMachinesDecommission(
        classroom.id,
        'admin-2'
      );
      assert.ok(second.ok);
      assert.deepEqual(second.data, { requested: 0, skipped: 2 });
      const after = await db.select().from(machines).where(eq(machines.classroomId, classroom.id));
      assert.deepEqual(
        after.map((row) => row.decommissionCommandId),
        rows.map((row) => row.decommissionCommandId)
      );
      assert.ok(after.every((row) => row.decommissionRequestedBy === 'admin-1'));
    } finally {
      await capture.stop();
    }
  });

  await test('bulk decommission skips pending and finally failed machines', async () => {
    const { classroom, machines: created } = await setup(3);
    const [pending, failed, fresh] = created;
    assert.ok(pending && failed && fresh);

    const requested = await machineCommands.requestMachineDecommission(
      pending.id,
      classroom.id,
      'admin-1'
    );
    assert.ok(requested.ok);
    await db
      .update(machines)
      .set({
        decommissionCommandId: '11111111-1111-4111-8111-111111111111',
        decommissionRequestedAt: new Date(),
        decommissionFailedAt: new Date(),
      })
      .where(eq(machines.id, failed.id));

    const result = await machineCommands.requestClassroomMachinesDecommission(
      classroom.id,
      'admin-2'
    );
    assert.ok(result.ok);
    assert.deepEqual(result.data, { requested: 1, skipped: 2 });
    assert.equal((await readMachine(fresh.id))?.decommissionRequestedBy, 'admin-2');
    assert.equal((await readMachine(pending.id))?.decommissionCommandId, requested.data.commandId);
    assert.equal(
      (await readMachine(failed.id))?.decommissionCommandId,
      '11111111-1111-4111-8111-111111111111'
    );
  });

  await test('bulk forget removes every machine of the classroom only and is idempotent', async () => {
    const target = await setup(2);
    const other = await setup(1);

    const first = await machineCommands.forgetClassroomMachines(target.classroom.id);
    assert.ok(first.ok);
    assert.deepEqual(first.data, { removed: 2 });
    assert.equal(
      (await db.select().from(machines).where(eq(machines.classroomId, target.classroom.id)))
        .length,
      0
    );
    const otherRows = await db
      .select()
      .from(machines)
      .where(
        inArray(
          machines.id,
          other.machines.map((machine) => machine.id)
        )
      );
    assert.equal(otherRows.length, 1);

    const second = await machineCommands.forgetClassroomMachines(target.classroom.id);
    assert.ok(second.ok);
    assert.deepEqual(second.data, { removed: 0 });

    const deleted = await classroomService.deleteClassroom(target.classroom.id);
    assert.deepEqual(deleted, { ok: true, data: { success: true } });
  });

  await test('bulk machine operations report NOT_FOUND for a missing classroom', async () => {
    const decommission = await machineCommands.requestClassroomMachinesDecommission(
      'missing-classroom',
      'admin-1'
    );
    assert.deepEqual(decommission, {
      ok: false,
      error: { code: 'NOT_FOUND', message: 'Classroom not found', reason: 'classroom_not_found' },
    });

    const forget = await machineCommands.forgetClassroomMachines('missing-classroom');
    assert.deepEqual(forget, {
      ok: false,
      error: { code: 'NOT_FOUND', message: 'Classroom not found', reason: 'classroom_not_found' },
    });
  });
});
