import { after, before, describe, test } from 'node:test';
import assert from 'node:assert';
import { eq } from 'drizzle-orm';

import { db, roles } from '../src/db/index.js';
import type { RolesTestHarness } from './roles-test-harness.js';
import { startRolesTestHarness } from './roles-test-harness.js';
import { assertStatus, bearerAuth, parseTRPC } from './test-utils.js';

let harness: RolesTestHarness | undefined;

function getHarness(): RolesTestHarness {
  assert.ok(harness, 'Roles harness should be initialized');
  return harness;
}

async function loginAs(
  email: string,
  password: string
): Promise<{
  accessToken: string;
  refreshToken: string;
  roles: { role: string; expiresAt?: string | null }[];
}> {
  const response = await getHarness().trpcMutate('auth.login', { email, password });
  assertStatus(response, 200);
  const payload = (await parseTRPC(response)) as {
    data?: {
      accessToken: string;
      refreshToken: string;
      user: { roles: { role: string; expiresAt?: string | null }[] };
    };
  };
  assert.ok(payload.data?.accessToken, 'Expected access token');
  return {
    accessToken: payload.data.accessToken,
    refreshToken: payload.data.refreshToken,
    roles: payload.data.user.roles,
  };
}

void describe('Role expiration end-to-end enforcement', () => {
  before(async () => {
    harness = await startRolesTestHarness();
  });

  after(async () => {
    await harness?.close();
    harness = undefined;
  });

  void test('already-issued JWT is blocked (403) across tRPC and Express routes once role expires', async () => {
    const h = getHarness();
    const past = new Date(Date.now() - 60_000);
    const futureIso = new Date(Date.now() + 3_600_000).toISOString();

    const tempAdmin = await h.createUser({
      email: 'expiring-admin@school.edu',
      password: 'AdminPassword123!',
      name: 'Expiring Admin',
    });
    const tempAdminRole = await h.assignRole({
      userId: tempAdmin.id,
      role: 'admin',
      groupIds: [],
    });

    const tempTeacher = await h.createUser({
      email: 'expiring-teacher@school.edu',
      password: 'TeacherPassword123!',
      name: 'Expiring Teacher',
    });
    const assignTeacherRes = await h.trpcMutate(
      'users.assignRole',
      {
        userId: tempTeacher.id,
        role: 'teacher',
        groupIds: [h.groupIds.ciencias],
        expiresAt: futureIso,
      },
      bearerAuth(h.adminToken)
    );
    assertStatus(assignTeacherRes, 200);
    const assignedTeacherPayload = (await parseTRPC(assignTeacherRes)) as {
      data?: { id: string; expiresAt: string | null };
    };
    assert.strictEqual(assignedTeacherPayload.data?.expiresAt, futureIso);
    assert.ok(assignedTeacherPayload.data.id);
    const tempTeacherRoleId = assignedTeacherPayload.data.id;

    // Create a classroom so we can test /api/enroll/:classroomId/ticket and schedules.create
    const classroomRes = await h.trpcMutate(
      'classrooms.create',
      { name: 'lab-exp-1', displayName: 'Lab Exp 1' },
      bearerAuth(h.adminToken)
    );
    assertStatus(classroomRes, 200);
    const classroomPayload = (await parseTRPC(classroomRes)) as { data?: { id: string } };
    const classroomId = classroomPayload.data?.id ?? '';
    assert.ok(classroomId);

    // Issue JWTs while roles are still active
    const adminSession = await loginAs('expiring-admin@school.edu', 'AdminPassword123!');
    const teacherSession = await loginAs('expiring-teacher@school.edu', 'TeacherPassword123!');
    assert.strictEqual(teacherSession.roles.length, 1);

    const activeTeacherUser = (await h.fetchUser(tempTeacher.id)) as {
      roles?: { expiresAt?: string | null }[];
    };
    assert.strictEqual(activeTeacherUser.roles?.[0]?.expiresAt, futureIso);

    // Expire both roles directly in DB
    await db.update(roles).set({ expiresAt: past }).where(eq(roles.id, tempAdminRole.id));
    await db.update(roles).set({ expiresAt: past }).where(eq(roles.id, tempTeacherRoleId));

    // tRPC adminProcedure & teacherProcedure endpoints must return 403
    assertStatus(
      await h.trpcQuery('users.list', undefined, bearerAuth(adminSession.accessToken)),
      403
    );
    assertStatus(
      await h.trpcQuery('groups.list', undefined, bearerAuth(teacherSession.accessToken)),
      403
    );
    assertStatus(
      await h.trpcMutate(
        'groups.create',
        { name: 'blocked-group', displayName: 'Blocked Group' },
        bearerAuth(teacherSession.accessToken)
      ),
      403
    );
    assertStatus(
      await h.trpcMutate(
        'requests.approve',
        { id: 'req-nonexistent' },
        bearerAuth(teacherSession.accessToken)
      ),
      403
    );
    assertStatus(
      await h.trpcMutate(
        'requests.check',
        { domain: 'example.com', groupId: h.groupIds.ciencias },
        bearerAuth(teacherSession.accessToken)
      ),
      403
    );
    assertStatus(
      await h.trpcMutate(
        'schedules.create',
        {
          classroomId,
          groupId: h.groupIds.ciencias,
          dayOfWeek: 1,
          startTime: '09:00',
          endTime: '10:00',
        },
        bearerAuth(teacherSession.accessToken)
      ),
      403
    );

    // Express routes must also return 403 for expired admin JWT
    assertStatus(
      await fetch(`${h.apiUrl}/api/setup/registration-token`, {
        method: 'GET',
        headers: bearerAuth(adminSession.accessToken),
      }),
      403
    );
    assertStatus(
      await fetch(`${h.apiUrl}/api/setup/regenerate-token`, {
        method: 'POST',
        headers: bearerAuth(adminSession.accessToken),
      }),
      403
    );
    assertStatus(
      await fetch(`${h.apiUrl}/api/enroll/${classroomId}/ticket`, {
        method: 'POST',
        headers: bearerAuth(adminSession.accessToken),
      }),
      403
    );

    // auth.login, auth.refresh, auth.me, users.list, users.get, users.listTeachers omit expired roles
    const refreshedLogin = await loginAs('expiring-teacher@school.edu', 'TeacherPassword123!');
    assert.deepStrictEqual(refreshedLogin.roles, []);

    const refreshRes = await h.trpcMutate('auth.refresh', {
      refreshToken: teacherSession.refreshToken,
    });
    assertStatus(refreshRes, 200);
    const refreshPayload = (await parseTRPC(refreshRes)) as {
      data?: { accessToken?: string };
    };
    assert.ok(refreshPayload.data?.accessToken, 'Expected refreshed accessToken');
    const refreshedMeRes = await h.trpcQuery(
      'auth.me',
      undefined,
      bearerAuth(refreshPayload.data.accessToken)
    );
    assertStatus(refreshedMeRes, 200);
    const refreshedMePayload = (await parseTRPC(refreshedMeRes)) as {
      data?: { user?: { roles?: unknown[] } };
    };
    assert.deepStrictEqual(refreshedMePayload.data?.user?.roles, []);

    const meRes = await h.trpcQuery('auth.me', undefined, bearerAuth(teacherSession.accessToken));
    assertStatus(meRes, 200);
    const mePayload = (await parseTRPC(meRes)) as { data?: { user?: { roles?: unknown[] } } };
    assert.deepStrictEqual(mePayload.data?.user?.roles, []);

    const fetchedTeacher = await h.fetchUser(tempTeacher.id);
    assert.deepStrictEqual(fetchedTeacher.roles, []);

    const teachersList = await h.listTeachers();
    assert.strictEqual(
      teachersList.some((t) => t.userId === tempTeacher.id),
      false
    );

    const listUsersRes = await h.trpcQuery('users.list', undefined, bearerAuth(h.adminToken));
    assertStatus(listUsersRes, 200);
    const listUsersPayload = (await parseTRPC(listUsersRes)) as {
      data?: { id: string; roles: unknown[] }[];
    };
    const listedTeacher = listUsersPayload.data?.find((u) => u.id === tempTeacher.id);
    assert.deepStrictEqual(listedTeacher?.roles, []);

    // users.assignRole reassigns over expired row and clears expiresAt
    const reassigned = await h.assignRole({
      userId: tempTeacher.id,
      role: 'teacher',
      groupIds: [h.groupIds.matematicas],
    });
    assert.strictEqual(reassigned.id, tempTeacherRoleId);

    // users.revokeRole deletes an expired role row
    const revokeRes = await h.revokeRole({ userId: tempAdmin.id, roleId: tempAdminRole.id });
    assertStatus(revokeRes, 200);
  });

  void test('setup.createFirstAdmin remains blocked if setup is already complete even when all admins expire', async () => {
    const h = getHarness();
    const past = new Date(Date.now() - 60_000);

    await db.update(roles).set({ expiresAt: past });

    const createAdminRes = await h.trpcMutate('setup.createFirstAdmin', {
      email: 'second-bootstrap@school.edu',
      name: 'Second Bootstrap',
      password: 'Password123!',
    });
    assert.notStrictEqual(createAdminRes.status, 200);
  });
});
