import { after, before, describe, test } from 'node:test';
import assert from 'node:assert';

import {
  type ClassroomsTestHarness,
  startClassroomsTestHarness,
  uniqueClassroomName,
} from './classrooms-test-harness.js';
import { randomUUID } from 'node:crypto';
import { eq } from 'drizzle-orm';

import { db, machines } from '../src/db/index.js';
import { assertStatus, bearerAuth, parseTRPC } from './test-utils.js';

let harness: ClassroomsTestHarness | undefined;

function getHarness(): ClassroomsTestHarness {
  assert.ok(harness, 'Classrooms harness should be initialized');
  return harness;
}

void describe('Classroom management - machine enrollment', () => {
  before(async () => {
    harness = await startClassroomsTestHarness();
  });

  after(async () => {
    await harness?.close();
    harness = undefined;
  });

  void test('classrooms.registerMachine registers a computer via enrollment token', async (): Promise<void> => {
    const classroom = await getHarness().createClassroom({
      name: uniqueClassroomName('machines-room'),
    });

    const enrollmentToken = await getHarness().createEnrollmentToken(classroom.id);
    const response = await getHarness().trpcMutate(
      'classrooms.registerMachine',
      {
        hostname: 'pc-01',
        classroomName: classroom.name,
      },
      bearerAuth(enrollmentToken)
    );

    assertStatus(response, 200);
    const payload = (await parseTRPC(response)) as { data?: { machine?: { hostname?: string } } };
    assert.strictEqual(payload.data?.machine?.hostname, 'pc-01');

    const getResponse = await getHarness().trpcQuery(
      'classrooms.get',
      { id: classroom.id },
      bearerAuth(getHarness().adminToken)
    );
    assertStatus(getResponse, 200);
    const classroomPayload = (await parseTRPC(getResponse)) as { data?: { machines?: unknown[] } };
    assert.strictEqual(classroomPayload.data?.machines?.length, 1);
  });
  void test('teacher calling requestMachineDecommission, cancelMachineDecommission or forgetMachine gets FORBIDDEN', async (): Promise<void> => {
    const h = getHarness();
    const email = `decom-teacher-${randomUUID()}@test.local`;
    const password = 'TeacherPassword123!';
    const created = await h.trpcMutate(
      'users.create',
      { email, password, name: 'Decom Teacher' },
      bearerAuth(h.adminToken)
    );
    assertStatus(created, 200);
    const teacherId = ((await parseTRPC(created)) as { data?: { id?: string } }).data?.id ?? '';
    assertStatus(
      await h.trpcMutate(
        'users.assignRole',
        { userId: teacherId, role: 'teacher', groupIds: [h.cienciasGroupId] },
        bearerAuth(h.adminToken)
      ),
      200
    );
    const login = await h.trpcMutate('auth.login', { email, password });
    assertStatus(login, 200);
    const teacherToken =
      ((await parseTRPC(login)) as { data?: { accessToken?: string } }).data?.accessToken ?? '';
    assert.ok(teacherToken);

    for (const procedure of [
      'classrooms.requestMachineDecommission',
      'classrooms.cancelMachineDecommission',
      'classrooms.forgetMachine',
      'classrooms.requestClassroomMachinesDecommission',
      'classrooms.forgetClassroomMachines',
    ]) {
      const response = await h.trpcMutate(
        procedure,
        { machineId: randomUUID(), classroomId: randomUUID() },
        bearerAuth(teacherToken)
      );
      assertStatus(response, 403);
      const payload = (await parseTRPC(response)) as { code?: string };
      assert.strictEqual(payload.code, 'FORBIDDEN', procedure);
    }
  });

  void test('admin can request, cancel and forget a machine; registerMachine clears a pending decommission', async (): Promise<void> => {
    const h = getHarness();
    const classroom = await h.createClassroom({ name: uniqueClassroomName('decom-admin') });
    const enrollmentToken = await h.createEnrollmentToken(classroom.id);
    const register = async (): Promise<Response> =>
      h.trpcMutate(
        'classrooms.registerMachine',
        { hostname: 'pc-decom', classroomName: classroom.name },
        bearerAuth(enrollmentToken)
      );
    assertStatus(await register(), 200);
    const readRow = async (): Promise<typeof machines.$inferSelect | undefined> =>
      (await db.select().from(machines).where(eq(machines.classroomId, classroom.id))).at(0);
    const row = await readRow();
    assert.ok(row);
    const input = { machineId: row.id, classroomId: classroom.id };
    const admin = bearerAuth(h.adminToken);

    const requested = await h.trpcMutate('classrooms.requestMachineDecommission', input, admin);
    assertStatus(requested, 200);
    const commandId = ((await parseTRPC(requested)) as { data?: { commandId?: string } }).data
      ?.commandId;
    assert.ok(commandId);
    assert.strictEqual((await readRow())?.decommissionCommandId, commandId);

    const cancelled = await h.trpcMutate('classrooms.cancelMachineDecommission', input, admin);
    assertStatus(cancelled, 200);
    assert.strictEqual((await readRow())?.decommissionCommandId, null);

    assertStatus(await h.trpcMutate('classrooms.requestMachineDecommission', input, admin), 200);
    assertStatus(await register(), 200);
    assert.strictEqual((await readRow())?.decommissionCommandId, null);

    assertStatus(await h.trpcMutate('classrooms.forgetMachine', input, admin), 200);
    assert.strictEqual(await readRow(), undefined);
  });

  void test('admin bulk-decommissions and forgets classroom machines; delete requires an empty classroom', async (): Promise<void> => {
    const h = getHarness();
    const classroom = await h.createClassroom({ name: uniqueClassroomName('bulk-removal') });
    const enrollmentToken = await h.createEnrollmentToken(classroom.id);
    const register = async (hostname: string): Promise<void> => {
      assertStatus(
        await h.trpcMutate(
          'classrooms.registerMachine',
          { hostname, classroomName: classroom.name },
          bearerAuth(enrollmentToken)
        ),
        200
      );
    };
    await register('pc-bulk-01');
    await register('pc-bulk-02');
    const admin = bearerAuth(h.adminToken);

    const blockedDelete = await h.trpcMutate('classrooms.delete', { id: classroom.id }, admin);
    assertStatus(blockedDelete, 409);
    const blockedPayload = (await parseTRPC(blockedDelete)) as { code?: string };
    assert.strictEqual(blockedPayload.code, 'CONFLICT');

    const rows = await db.select().from(machines).where(eq(machines.classroomId, classroom.id));
    assert.strictEqual(rows.length, 2);

    const bulk = await h.trpcMutate(
      'classrooms.requestClassroomMachinesDecommission',
      { classroomId: classroom.id },
      admin
    );
    assertStatus(bulk, 200);
    const bulkPayload = (await parseTRPC(bulk)) as {
      data?: { requested?: number; skipped?: number };
    };
    assert.deepStrictEqual(bulkPayload.data, { requested: 2, skipped: 0 });

    const repeated = await h.trpcMutate(
      'classrooms.requestClassroomMachinesDecommission',
      { classroomId: classroom.id },
      admin
    );
    assertStatus(repeated, 200);
    assert.deepStrictEqual(((await parseTRPC(repeated)) as { data?: unknown }).data, {
      requested: 0,
      skipped: 2,
    });

    const forgotten = await h.trpcMutate(
      'classrooms.forgetClassroomMachines',
      { classroomId: classroom.id },
      admin
    );
    assertStatus(forgotten, 200);
    assert.deepStrictEqual(((await parseTRPC(forgotten)) as { data?: unknown }).data, {
      removed: 2,
    });
    assert.strictEqual(
      (await db.select().from(machines).where(eq(machines.classroomId, classroom.id))).length,
      0
    );

    assertStatus(await h.trpcMutate('classrooms.delete', { id: classroom.id }, admin), 200);
  });
});
