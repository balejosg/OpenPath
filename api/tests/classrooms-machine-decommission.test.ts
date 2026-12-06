import assert from 'node:assert/strict';
import { after, before, describe, test } from 'node:test';
import { eq } from 'drizzle-orm';

import { closeConnection, db, machines } from '../src/db/index.js';
import type { DBMachine } from '../src/lib/classroom-storage.js';
import * as classroomStorage from '../src/lib/classroom-storage.js';
import * as classroomService from '../src/services/classroom.service.js';
import * as machineCommands from '../src/services/classroom-machine-command.service.js';
import { resetDb } from './test-utils.js';

const UUID_RE = /^[0-9a-f]{8}-[0-9a-f]{4}-4[0-9a-f]{3}-[89ab][0-9a-f]{3}-[0-9a-f]{12}$/;

async function readRow(id: string): Promise<DBMachine | undefined> {
  const rows: DBMachine[] = await db.select().from(machines).where(eq(machines.id, id));
  return rows.at(0);
}

let counter = 0;
async function setup(): Promise<{
  classroom: Awaited<ReturnType<typeof classroomStorage.createClassroom>>;
  machine: DBMachine;
}> {
  counter += 1;
  const classroom = await classroomStorage.createClassroom({
    name: `decom-room-${Date.now().toString()}-${String(counter)}`,
    displayName: 'Decom Room',
  });
  const machine = await classroomStorage.registerMachine({
    hostname: classroomStorage.buildMachineKey(classroom.id, `pc-${String(counter)}`),
    reportedHostname: `pc-${String(counter)}`,
    classroomId: classroom.id,
  });
  return { classroom, machine };
}

await describe('machine decommission storage and service', async () => {
  before(async () => {
    await resetDb();
  });

  after(async () => {
    await resetDb();
    await closeConnection();
  });

  await test('request returns a uuid and marks pending with requestedBy', async () => {
    const { classroom, machine } = await setup();
    const result = await machineCommands.requestMachineDecommission(
      machine.id,
      classroom.id,
      'user-1'
    );
    assert.ok(result.ok);
    assert.match(result.data.commandId, UUID_RE);
    const row = await readRow(machine.id);
    assert.ok(row);
    assert.equal(row.decommissionCommandId, result.data.commandId);
    assert.equal(row.decommissionRequestedBy, 'user-1');
    assert.ok(row.decommissionRequestedAt);
    assert.equal(row.decommissionStartedAt, null);
  });

  await test('request twice returns the same commandId', async () => {
    const { classroom, machine } = await setup();
    const first = await machineCommands.requestMachineDecommission(machine.id, classroom.id, 'u');
    const second = await machineCommands.requestMachineDecommission(machine.id, classroom.id, 'u2');
    assert.ok(first.ok && second.ok);
    assert.equal(second.data.commandId, first.data.commandId);
    assert.equal((await readRow(machine.id))?.decommissionRequestedBy, 'u');
  });

  await test('request for a machine in another classroom returns NOT_FOUND and leaves the row untouched', async () => {
    const { machine } = await setup();
    const other = await setup();
    const result = await machineCommands.requestMachineDecommission(
      machine.id,
      other.classroom.id,
      'u'
    );
    assert.ok(!result.ok);
    assert.equal(result.error.code, 'NOT_FOUND');
    assert.equal((await readRow(machine.id))?.decommissionCommandId, null);
  });

  await test('request after final failure returns CONFLICT', async () => {
    const { classroom, machine } = await setup();
    const req = await machineCommands.requestMachineDecommission(machine.id, classroom.id, 'u');
    assert.ok(req.ok);
    const commandId = req.data.commandId;
    await machineCommands.acknowledgeMachineDecommission(machine, { commandId, phase: 'started' });
    await machineCommands.acknowledgeMachineDecommission(machine, {
      commandId,
      phase: 'failed',
      attempt: 5,
      final: true,
      error: 'boom',
    });
    const again = await machineCommands.requestMachineDecommission(machine.id, classroom.id, 'u');
    assert.ok(!again.ok);
    assert.equal(again.error.code, 'CONFLICT');
  });

  await test('cancel before started clears all decommission columns', async () => {
    const { classroom, machine } = await setup();
    const req = await machineCommands.requestMachineDecommission(machine.id, classroom.id, 'u');
    assert.ok(req.ok);
    const result = await machineCommands.cancelMachineDecommission(machine.id, classroom.id);
    assert.ok(result.ok);
    const row = await readRow(machine.id);
    assert.ok(row);
    assert.equal(row.decommissionCommandId, null);
    assert.equal(row.decommissionRequestedAt, null);
    assert.equal(row.decommissionRequestedBy, null);
    assert.equal(row.decommissionStartedAt, null);
    assert.equal(row.decommissionAttempt, null);
    assert.equal(row.decommissionFailedAt, null);
    assert.equal(row.decommissionLastError, null);
  });

  await test('cancel after started returns CONFLICT', async () => {
    const { classroom, machine } = await setup();
    const req = await machineCommands.requestMachineDecommission(machine.id, classroom.id, 'u');
    assert.ok(req.ok);
    await machineCommands.acknowledgeMachineDecommission(machine, {
      commandId: req.data.commandId,
      phase: 'started',
    });
    const result = await machineCommands.cancelMachineDecommission(machine.id, classroom.id);
    assert.ok(!result.ok);
    assert.equal(result.error.code, 'CONFLICT');
    assert.ok((await readRow(machine.id))?.decommissionCommandId);
  });

  await test('cancel without a request or in another classroom returns CONFLICT/NOT_FOUND', async () => {
    const { classroom, machine } = await setup();
    const none = await machineCommands.cancelMachineDecommission(machine.id, classroom.id);
    assert.ok(!none.ok);
    assert.equal(none.error.code, 'CONFLICT');
    const other = await setup();
    const wrong = await machineCommands.cancelMachineDecommission(machine.id, other.classroom.id);
    assert.ok(!wrong.ok);
    assert.equal(wrong.error.code, 'NOT_FOUND');
  });

  await test('ack with a stale commandId returns BAD_REQUEST and changes nothing', async () => {
    const { classroom, machine } = await setup();
    const req = await machineCommands.requestMachineDecommission(machine.id, classroom.id, 'u');
    assert.ok(req.ok);
    const before = await readRow(machine.id);
    const result = await machineCommands.acknowledgeMachineDecommission(machine, {
      commandId: '00000000-0000-4000-8000-000000000000',
      phase: 'started',
    });
    assert.ok(!result.ok);
    assert.equal(result.error.code, 'BAD_REQUEST');
    assert.deepEqual(await readRow(machine.id), before);
  });

  await test('ack started twice keeps the original startedAt', async () => {
    const { classroom, machine } = await setup();
    const req = await machineCommands.requestMachineDecommission(machine.id, classroom.id, 'u');
    assert.ok(req.ok);
    const ack = { commandId: req.data.commandId, phase: 'started' as const };
    assert.ok((await machineCommands.acknowledgeMachineDecommission(machine, ack)).ok);
    const first = (await readRow(machine.id))?.decommissionStartedAt;
    assert.ok(first);
    await new Promise((resolve) => setTimeout(resolve, 15));
    assert.ok((await machineCommands.acknowledgeMachineDecommission(machine, ack)).ok);
    assert.equal((await readRow(machine.id))?.decommissionStartedAt?.getTime(), first.getTime());
  });

  await test('ack failed non-final keeps state started with attempt and lastError', async () => {
    const { classroom, machine } = await setup();
    const req = await machineCommands.requestMachineDecommission(machine.id, classroom.id, 'u');
    assert.ok(req.ok);
    const commandId = req.data.commandId;
    await machineCommands.acknowledgeMachineDecommission(machine, { commandId, phase: 'started' });
    const result = await machineCommands.acknowledgeMachineDecommission(machine, {
      commandId,
      phase: 'failed',
      attempt: 2,
      final: false,
      error: 'locked',
    });
    assert.ok(result.ok);
    const row = await readRow(machine.id);
    assert.ok(row);
    assert.ok(row.decommissionStartedAt);
    assert.equal(row.decommissionFailedAt, null);
    assert.equal(row.decommissionAttempt, 2);
    assert.equal(row.decommissionLastError, 'locked');
  });

  await test('ack failed final sets state failed', async () => {
    const { classroom, machine } = await setup();
    const req = await machineCommands.requestMachineDecommission(machine.id, classroom.id, 'u');
    assert.ok(req.ok);
    const commandId = req.data.commandId;
    await machineCommands.acknowledgeMachineDecommission(machine, { commandId, phase: 'started' });
    const result = await machineCommands.acknowledgeMachineDecommission(machine, {
      commandId,
      phase: 'failed',
      attempt: 5,
      final: true,
      error: 'gave up',
    });
    assert.ok(result.ok);
    const row = await readRow(machine.id);
    assert.ok(row);
    assert.ok(row.decommissionFailedAt);
    assert.ok(row.decommissionStartedAt);
    assert.equal(row.decommissionAttempt, 5);
  });

  await test('late failed acknowledgements cannot overwrite a final failure', async () => {
    const { classroom, machine } = await setup();
    const req = await machineCommands.requestMachineDecommission(machine.id, classroom.id, 'u');
    assert.ok(req.ok);
    const commandId = req.data.commandId;
    assert.ok(
      (
        await machineCommands.acknowledgeMachineDecommission(machine, {
          commandId,
          phase: 'failed',
          attempt: 5,
          final: true,
          error: 'final failure',
        })
      ).ok
    );
    const finalRow = await readRow(machine.id);
    for (const final of [false, true]) {
      const late = await machineCommands.acknowledgeMachineDecommission(machine, {
        commandId,
        phase: 'failed',
        attempt: 2,
        final,
        error: 'late failure',
      });
      assert.ok(!late.ok);
      assert.equal(late.error.code, 'BAD_REQUEST');
      assert.deepEqual(await readRow(machine.id), finalRow);
    }
  });

  await test('ack completed deletes the row', async () => {
    const { classroom, machine } = await setup();
    const req = await machineCommands.requestMachineDecommission(machine.id, classroom.id, 'u');
    assert.ok(req.ok);
    const commandId = req.data.commandId;
    await machineCommands.acknowledgeMachineDecommission(machine, { commandId, phase: 'started' });
    const result = await machineCommands.acknowledgeMachineDecommission(machine, {
      commandId,
      phase: 'completed',
    });
    assert.ok(result.ok);
    assert.equal(await readRow(machine.id), undefined);
  });

  await test('pending survives with no ack', async () => {
    const { classroom, machine } = await setup();
    const req = await machineCommands.requestMachineDecommission(machine.id, classroom.id, 'u');
    assert.ok(req.ok);
    await db
      .update(machines)
      .set({ lastSeen: new Date(Date.now() - 10 * 24 * 3600 * 1000) })
      .where(eq(machines.id, machine.id));
    const row = await readRow(machine.id);
    assert.ok(row);
    assert.equal(row.decommissionCommandId, req.data.commandId);
    assert.equal(row.decommissionStartedAt, null);
  });

  await test('registerMachine on an existing hostname clears a pending decommission in the same update', async () => {
    const { classroom, machine } = await setup();
    const req = await machineCommands.requestMachineDecommission(machine.id, classroom.id, 'u');
    assert.ok(req.ok);
    await classroomStorage.registerMachine({
      hostname: machine.hostname,
      reportedHostname: machine.reportedHostname ?? 'x',
      classroomId: classroom.id,
    });
    const row = await readRow(machine.id);
    assert.ok(row);
    assert.equal(row.decommissionCommandId, null);
    assert.equal(row.decommissionRequestedAt, null);
    assert.equal(row.decommissionRequestedBy, null);
    assert.equal(row.decommissionStartedAt, null);
    assert.equal(row.decommissionAttempt, null);
    assert.equal(row.decommissionFailedAt, null);
    assert.equal(row.decommissionLastError, null);
  });

  await test('forgetMachine deletes by id within the classroom only', async () => {
    const { classroom, machine } = await setup();
    const other = await setup();
    const wrong = await machineCommands.forgetMachine(machine.id, other.classroom.id);
    assert.ok(!wrong.ok);
    assert.equal(wrong.error.code, 'NOT_FOUND');
    assert.ok(await readRow(machine.id));
    const ok = await machineCommands.forgetMachine(machine.id, classroom.id);
    assert.ok(ok.ok);
    assert.equal(await readRow(machine.id), undefined);
  });

  await test('MachineInfo exposes decommission status', async () => {
    const { classroom, machine } = await setup();
    let listed = await classroomService.getClassroom(classroom.id);
    assert.ok(listed.ok);
    assert.equal(listed.data.machines[0]?.decommission, null);

    const req = await machineCommands.requestMachineDecommission(machine.id, classroom.id, 'u');
    assert.ok(req.ok);
    await machineCommands.acknowledgeMachineDecommission(machine, {
      commandId: req.data.commandId,
      phase: 'started',
    });
    await machineCommands.acknowledgeMachineDecommission(machine, {
      commandId: req.data.commandId,
      phase: 'failed',
      attempt: 1,
      final: false,
      error: 'nope',
    });
    listed = await classroomService.getClassroom(classroom.id);
    assert.ok(listed.ok);
    const status = listed.data.machines[0]?.decommission;
    assert.ok(status);
    assert.equal(status.state, 'started');
    assert.equal(status.attempt, 1);
    assert.equal(status.lastError, 'nope');
    assert.equal(status.failedAt, null);
    assert.match(status.requestedAt, /^\d{4}-\d\d-\d\dT/);
    assert.match(status.startedAt ?? '', /^\d{4}-\d\d-\d\dT/);
  });
});
