import assert from 'node:assert/strict';
import { randomUUID } from 'node:crypto';
import { after, before, describe, test } from 'node:test';
import { eq } from 'drizzle-orm';

import { db, machines } from '../src/db/index.js';
import {
  type ClassroomsTestHarness,
  startClassroomsTestHarness,
  uniqueClassroomName,
} from './classrooms-test-harness.js';
import { assertStatus, bearerAuth, parseTRPC } from './test-utils.js';

let harness: ClassroomsTestHarness | undefined;

function getHarness(): ClassroomsTestHarness {
  assert.ok(harness, 'harness should be initialized');
  return harness;
}

interface EnrolledMachine {
  classroomId: string;
  machineId: string;
  token: string;
}

async function enrollMachine(name: string): Promise<EnrolledMachine> {
  const h = getHarness();
  const classroom = await h.createClassroom({ name: uniqueClassroomName('decom-routes') });
  const enrollmentToken = await h.createEnrollmentToken(classroom.id);
  const registered = await h.trpcMutate(
    'classrooms.registerMachine',
    { hostname: name, classroomName: classroom.name },
    bearerAuth(enrollmentToken)
  );
  assertStatus(registered, 200);

  const rows = await db.select().from(machines).where(eq(machines.classroomId, classroom.id));
  const row = rows.at(0);
  assert.ok(row, 'machine row should exist');

  const rotated = await h.trpcMutate(
    'classrooms.rotateMachineToken',
    { machineId: row.id },
    bearerAuth(h.adminToken)
  );
  assertStatus(rotated, 200);
  const payload = (await parseTRPC(rotated)) as { data?: { whitelistUrl?: string } };
  const token = /\/w\/([^/]+)\/whitelist\.txt/.exec(payload.data?.whitelistUrl ?? '')?.[1];
  assert.ok(token, 'machine token should be extractable');
  return { classroomId: classroom.id, machineId: row.id, token };
}

async function requestDecommission(machine: EnrolledMachine): Promise<string> {
  const h = getHarness();
  const response = await h.trpcMutate(
    'classrooms.requestMachineDecommission',
    { machineId: machine.machineId, classroomId: machine.classroomId },
    bearerAuth(h.adminToken)
  );
  assertStatus(response, 200);
  const payload = (await parseTRPC(response)) as { data?: { commandId?: string } };
  assert.ok(payload.data?.commandId);
  return payload.data.commandId;
}

function getClientConfig(token?: string): Promise<Response> {
  return fetch(`${getHarness().apiUrl}/api/machines/client-config`, {
    headers: token ? bearerAuth(token) : {},
  });
}

function postAck(body: unknown, token?: string): Promise<Response> {
  return fetch(`${getHarness().apiUrl}/api/machines/decommission/ack`, {
    method: 'POST',
    headers: { 'Content-Type': 'application/json', ...(token ? bearerAuth(token) : {}) },
    body: JSON.stringify(body),
  });
}

async function readConfig(token: string): Promise<{ decommission?: { commandId: string } }> {
  const response = await getClientConfig(token);
  assertStatus(response, 200);
  return (await response.json()) as { decommission?: { commandId: string } };
}

await describe('machine decommission routes', async () => {
  before(async () => {
    harness = await startClassroomsTestHarness();
  });

  after(async () => {
    await harness?.close();
    harness = undefined;
  });

  await test('client-config omits decommission when none requested', async () => {
    const machine = await enrollMachine('cfg-none');
    const config = await readConfig(machine.token);
    assert.equal('decommission' in config, false);
    assert.deepEqual((config as { vmInternet?: unknown }).vmInternet, {
      blocked: true,
      allowedUntil: null,
    });
  });

  await test('client-config includes decommission when pending and started, not when failed', async () => {
    const machine = await enrollMachine('cfg-states');
    const commandId = await requestDecommission(machine);
    assert.deepEqual((await readConfig(machine.token)).decommission, { commandId });

    assertStatus(await postAck({ commandId, phase: 'started' }, machine.token), 200);
    assert.deepEqual((await readConfig(machine.token)).decommission, { commandId });

    const failed = await postAck(
      { commandId, phase: 'failed', attempt: 5, final: true, error: 'boom' },
      machine.token
    );
    assertStatus(failed, 200);
    assert.deepEqual(await failed.json(), { success: true });
    assert.equal('decommission' in (await readConfig(machine.token)), false);
  });

  await test('ack without Authorization returns 401', async () => {
    const response = await postAck({ commandId: randomUUID(), phase: 'started' });
    assertStatus(response, 401);
  });

  await test('ack with an unknown token returns 403', async () => {
    const response = await postAck({ commandId: randomUUID(), phase: 'started' }, 'nope-token');
    assertStatus(response, 403);
  });

  await test('ack with an invalid body returns 400', async () => {
    const machine = await enrollMachine('ack-invalid');
    assertStatus(await postAck({ commandId: 'not-a-uuid', phase: 'started' }, machine.token), 400);
    assertStatus(await postAck({ commandId: randomUUID(), phase: 'failed' }, machine.token), 400);
  });

  await test("ack with another machine's token and this commandId returns 400 and leaves both rows unchanged", async () => {
    const victim = await enrollMachine('ack-victim');
    const attacker = await enrollMachine('ack-attacker');
    const commandId = await requestDecommission(victim);

    const response = await postAck({ commandId, phase: 'completed' }, attacker.token);
    assertStatus(response, 400);

    const victimRow = (
      await db.select().from(machines).where(eq(machines.id, victim.machineId))
    ).at(0);
    const attackerRow = (
      await db.select().from(machines).where(eq(machines.id, attacker.machineId))
    ).at(0);
    assert.ok(victimRow && attackerRow);
    assert.equal(victimRow.decommissionCommandId, commandId);
    assert.equal(victimRow.decommissionStartedAt, null);
    assert.equal(attackerRow.decommissionCommandId, null);
  });

  await test('ack completed then client-config with the same token returns 403', async () => {
    const machine = await enrollMachine('ack-completed');
    const commandId = await requestDecommission(machine);
    assertStatus(await postAck({ commandId, phase: 'started' }, machine.token), 200);
    assertStatus(await postAck({ commandId, phase: 'completed' }, machine.token), 200);
    assertStatus(await getClientConfig(machine.token), 403);
  });
});
