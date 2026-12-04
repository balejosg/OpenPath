import { after, before, describe, test } from 'node:test';
import assert from 'node:assert';
import { randomUUID } from 'node:crypto';

import {
  type ClassroomsTestHarness,
  startClassroomsTestHarness,
} from './classrooms-test-harness.js';
import { assertStatus, bearerAuth, parseTRPC } from './test-utils.js';

let harness: ClassroomsTestHarness | undefined;
let teacherToken = '';

function getHarness(): ClassroomsTestHarness {
  assert.ok(harness, 'Classrooms harness should be initialized');
  return harness;
}

async function createTeacherToken(groupIds: string[]): Promise<string> {
  const h = getHarness();
  const email = `favorites-teacher-${randomUUID()}@test.local`;
  const password = 'TeacherPassword123!';

  const created = await h.trpcMutate(
    'users.create',
    { email, password, name: 'Favorites Teacher' },
    bearerAuth(h.adminToken)
  );
  assertStatus(created, 200);
  const userId = ((await parseTRPC(created)) as { data?: { id?: string } }).data?.id ?? '';
  assert.ok(userId, 'Expected teacher id');

  const assigned = await h.trpcMutate(
    'users.assignRole',
    { userId, role: 'teacher', groupIds },
    bearerAuth(h.adminToken)
  );
  assertStatus(assigned, 200);

  const login = await h.trpcMutate('auth.login', { email, password });
  assertStatus(login, 200);
  const token =
    ((await parseTRPC(login)) as { data?: { accessToken?: string } }).data?.accessToken ?? '';
  assert.ok(token, 'Expected teacher access token');
  return token;
}

async function listFavorites(token: string): Promise<string[]> {
  const response = await getHarness().trpcQuery(
    'classrooms.listFavorites',
    undefined,
    bearerAuth(token)
  );
  assertStatus(response, 200);
  const payload = (await parseTRPC(response)) as { data?: { classroomIds?: string[] } };
  return payload.data?.classroomIds ?? [];
}

function setFavorite(token: string, classroomId: string, favorite: boolean): Promise<Response> {
  return getHarness().trpcMutate(
    'classrooms.setFavorite',
    { classroomId, favorite },
    bearerAuth(token)
  );
}

void describe('Classroom favorites', () => {
  before(async () => {
    harness = await startClassroomsTestHarness();
    teacherToken = await createTeacherToken([harness.cienciasGroupId]);
  });

  after(async () => {
    await harness?.close();
    harness = undefined;
  });

  void test('admin marks and unmarks a favorite idempotently', async (): Promise<void> => {
    const { adminToken } = getHarness();
    const classroom = await getHarness().createClassroom();

    assertStatus(await setFavorite(adminToken, classroom.id, true), 200);
    assertStatus(await setFavorite(adminToken, classroom.id, true), 200);
    assert.deepStrictEqual(
      (await listFavorites(adminToken)).filter((id) => id === classroom.id),
      [classroom.id]
    );

    const removed = await setFavorite(adminToken, classroom.id, false);
    assertStatus(removed, 200);
    const payload = (await parseTRPC(removed)) as { data?: { classroomIds?: string[] } };
    assert.ok(!(payload.data?.classroomIds ?? []).includes(classroom.id));
    assert.ok(!(await listFavorites(adminToken)).includes(classroom.id));
  });

  void test('favorites are per user', async (): Promise<void> => {
    const { adminToken } = getHarness();
    const classroom = await getHarness().createClassroom();

    assertStatus(await setFavorite(adminToken, classroom.id, true), 200);
    assert.ok((await listFavorites(adminToken)).includes(classroom.id));
    assert.ok(!(await listFavorites(teacherToken)).includes(classroom.id));
  });

  void test('teacher may favorite only classrooms they can access', async (): Promise<void> => {
    const own = await getHarness().createClassroom({
      defaultGroupId: getHarness().cienciasGroupId,
    });
    const foreign = await getHarness().createClassroom({
      defaultGroupId: getHarness().lenguaGroupId,
    });

    assertStatus(await setFavorite(teacherToken, own.id, true), 200);
    const denied = await setFavorite(teacherToken, foreign.id, true);
    assert.strictEqual(denied.status, 403);

    const favorites = await listFavorites(teacherToken);
    assert.ok(favorites.includes(own.id));
    assert.ok(!favorites.includes(foreign.id));
  });

  void test('unknown classroom returns not found', async (): Promise<void> => {
    const response = await setFavorite(getHarness().adminToken, `missing-${randomUUID()}`, true);
    assert.strictEqual(response.status, 404);
  });

  void test('deleting a classroom removes it from favorites', async (): Promise<void> => {
    const { adminToken } = getHarness();
    const classroom = await getHarness().createClassroom();
    assertStatus(await setFavorite(adminToken, classroom.id, true), 200);

    const deleted = await getHarness().trpcMutate(
      'classrooms.delete',
      { id: classroom.id },
      bearerAuth(adminToken)
    );
    assertStatus(deleted, 200);
    assert.ok(!(await listFavorites(adminToken)).includes(classroom.id));
  });

  void test('requires authentication', async (): Promise<void> => {
    const list = await getHarness().trpcQuery('classrooms.listFavorites');
    assert.strictEqual(list.status, 401);
    const set = await getHarness().trpcMutate('classrooms.setFavorite', {
      classroomId: 'any',
      favorite: true,
    });
    assert.strictEqual(set.status, 401);
  });
});
