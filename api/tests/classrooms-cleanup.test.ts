import { after, before, describe, test } from 'node:test';
import assert from 'node:assert';

import {
  type ClassroomsTestHarness,
  startClassroomsTestHarness,
  uniqueClassroomName,
} from './classrooms-test-harness.js';
import { assertStatus, bearerAuth } from './test-utils.js';
import { db, classroomAppRequests, classroomApprovedApps } from '../src/db/index.js';
import { eq } from 'drizzle-orm';

let harness: ClassroomsTestHarness | undefined;

function getHarness(): ClassroomsTestHarness {
  assert.ok(harness, 'Classrooms harness should be initialized');
  return harness;
}

void describe('Classroom management - cleanup', () => {
  before(async () => {
    harness = await startClassroomsTestHarness();
  });

  after(async () => {
    await harness?.close();
    harness = undefined;
  });

  void test('classrooms.delete removes a classroom', async (): Promise<void> => {
    const classroom = await getHarness().createClassroom({
      name: uniqueClassroomName('cleanup-room'),
    });

    const response = await getHarness().trpcMutate(
      'classrooms.delete',
      { id: classroom.id },
      bearerAuth(getHarness().adminToken)
    );
    assertStatus(response, 200);

    const classrooms = await getHarness().getClassrooms();
    assert.strictEqual(
      classrooms.some((entry) => entry.id === classroom.id),
      false
    );
  });

  void test('classrooms.delete cascades approved apps and app requests', async (): Promise<void> => {
    const harness = getHarness();
    const classroom = await harness.createClassroom({
      name: uniqueClassroomName('cleanup-apps-room'),
    });

    await db.insert(classroomAppRequests).values({
      id: 'appreq-cleanup-1',
      classroomId: classroom.id,
      publisherName: 'O=MICROSOFT CORPORATION, L=REDMOND, S=WASHINGTON, C=US',
      productName: 'VISUAL STUDIO CODE',
      displayName: 'Visual Studio Code',
      sampleBinary: 'Code.exe',
      status: 'pending',
      machineHostnames: ['pc01'],
    });
    await db.insert(classroomApprovedApps).values({
      id: 'app-cleanup-1',
      classroomId: classroom.id,
      publisherName: 'O=MICROSOFT CORPORATION, L=REDMOND, S=WASHINGTON, C=US',
      productName: 'VISUAL STUDIO CODE',
      approvedBy: 'teacher@example.com',
      sourceRequestId: 'appreq-cleanup-1',
    });

    const response = await harness.trpcMutate(
      'classrooms.delete',
      { id: classroom.id },
      bearerAuth(harness.adminToken)
    );
    assertStatus(response, 200);

    const requests = await db
      .select()
      .from(classroomAppRequests)
      .where(eq(classroomAppRequests.id, 'appreq-cleanup-1'));
    const apps = await db
      .select()
      .from(classroomApprovedApps)
      .where(eq(classroomApprovedApps.id, 'app-cleanup-1'));
    assert.strictEqual(requests.length, 0);
    assert.strictEqual(apps.length, 0);
  });
});
