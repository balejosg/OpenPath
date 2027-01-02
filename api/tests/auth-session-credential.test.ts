import { describe, test } from 'node:test';
import assert from 'node:assert/strict';

import { eq } from 'drizzle-orm';
import jwt from 'jsonwebtoken';

import { config } from '../src/config.js';
import {
  db,
  emailVerificationTokens,
  passwordResetTokens,
  pushSubscriptions,
  roleGroups,
  roles,
  schedules,
  users,
} from '../src/db/index.js';
import { createFixtureClassroom } from './fixtures.js';
import {
  type AuthResult,
  createLegacyAdminAccessToken,
  createVerifiedUser,
  parseTRPC,
  registerAuthHttpLifecycle,
  stubGooglePayload,
  trpcMutate,
  trpcQuery,
  uniqueAuthEmail,
  userStorage,
} from './auth-test-harness.js';

registerAuthHttpLifecycle();

interface ChangePasswordResult extends AuthResult {
  success?: boolean;
}

interface SessionTokens {
  accessToken: string;
  refreshToken: string;
}

function requireToken(value: string | undefined, label: string): string {
  assert.ok(typeof value === 'string' && value.length > 0, `${label} is required`);
  return value;
}

async function loginUser(email: string, password: string): Promise<SessionTokens> {
  const response = await trpcMutate('auth.login', { email, password });
  assert.equal(response.status, 200);
  const { data } = (await parseTRPC(response)) as { data?: AuthResult };
  return {
    accessToken: requireToken(data?.accessToken, 'accessToken'),
    refreshToken: requireToken(data?.refreshToken, 'refreshToken'),
  };
}

async function meStatus(accessToken: string): Promise<number> {
  const response = await trpcQuery('auth.me', undefined, {
    Authorization: `Bearer ${accessToken}`,
  });
  return response.status;
}

async function refreshStatus(refreshToken: string): Promise<{
  status: number;
  data: AuthResult | undefined;
}> {
  const response = await trpcMutate('auth.refresh', { refreshToken });
  const parsed = (await parseTRPC(response)) as { data?: AuthResult };
  return { status: response.status, data: parsed.data };
}

async function googleLogin(payload: {
  email: string;
  sub: string;
  name?: string;
  email_verified?: boolean;
}): Promise<Response> {
  stubGooglePayload(payload);
  return trpcMutate('auth.googleLogin', { idToken: 'fake-google-token' });
}

void describe('session credentials', async () => {
  await test('sessions carry cred and reject missing, changed, deleted, and inactive accounts', async () => {
    const email = uniqueAuthEmail('cred-basic');
    const password = 'SecurePassword123!';
    await createVerifiedUser({ email, name: 'Credential User', password });

    const session = await loginUser(email, password);
    const decoded = jwt.decode(session.accessToken) as jwt.JwtPayload;
    assert.equal(typeof decoded.cred, 'string');
    assert.ok(String(decoded.cred).length > 0);

    const refreshDecoded = jwt.decode(session.refreshToken) as jwt.JwtPayload;
    assert.equal(typeof refreshDecoded.cred, 'string');
    assert.ok(String(refreshDecoded.cred).length > 0);

    assert.equal(await meStatus(session.accessToken), 200);

    const user = await userStorage.getUserByEmail(email);
    assert.ok(user);

    const withoutCred = jwt.sign(
      { sub: user.id, email, name: user.name, roles: [], type: 'access' },
      config.jwtSecret,
      { issuer: 'openpath-api', expiresIn: '1h' }
    );
    assert.equal(await meStatus(withoutCred), 401);

    const missingCredRefresh = jwt.sign({ sub: user.id, type: 'refresh' }, config.jwtSecret, {
      issuer: 'openpath-api',
      expiresIn: '1h',
    });
    assert.equal((await refreshStatus(missingCredRefresh)).status, 401);

    await userStorage.updateUser(user.id, { password: 'AnotherPassword123!' });
    assert.equal(await meStatus(session.accessToken), 401);
    assert.equal((await refreshStatus(session.refreshToken)).status, 401);

    const second = await loginUser(email, 'AnotherPassword123!');
    await db.update(users).set({ isActive: false }).where(eq(users.id, user.id));
    assert.equal(await meStatus(second.accessToken), 401);
    assert.equal((await refreshStatus(second.refreshToken)).status, 401);

    await db.update(users).set({ isActive: true }).where(eq(users.id, user.id));
    const third = await loginUser(email, 'AnotherPassword123!');
    await userStorage.deleteUser(user.id);
    assert.equal(await meStatus(third.accessToken), 401);
    assert.equal((await refreshStatus(third.refreshToken)).status, 401);
  });

  await test('first Google link clears the password, pending tokens, push alerts, and old sessions while preserving profile data', async () => {
    const email = uniqueAuthEmail('cred-google-link');
    const password = 'SecurePassword123!';
    await createVerifiedUser({ email, name: 'Original Name', password });
    const user = await userStorage.getUserByEmail(email);
    assert.ok(user);

    await db.insert(roles).values({
      id: `role-${user.id}`,
      userId: user.id,
      role: 'teacher',
      groupIds: ['group-a'],
      createdBy: user.id,
    });
    await db.insert(roleGroups).values({ roleId: `role-${user.id}`, groupId: 'group-a' });
    const classroomId = await createFixtureClassroom({ name: 'cred-room', groupId: 'group-a' });
    const [schedule] = await db
      .insert(schedules)
      .values({
        classroomId,
        teacherId: user.id,
        groupId: 'group-a',
        dayOfWeek: 1,
        startTime: '08:00',
        endTime: '09:00',
        recurrence: 'weekly',
      })
      .returning({ id: schedules.id });
    assert.ok(schedule);

    await db.insert(pushSubscriptions).values({
      id: `push-${user.id}`,
      userId: user.id,
      groupIds: ['group-a'],
      scope: 'groups',
      endpoint: `https://push.example/${user.id}`,
      p256dh: 'key',
      auth: 'auth',
    });
    await db.insert(passwordResetTokens).values({
      id: `reset-${user.id}`,
      userId: user.id,
      tokenHash: 'reset-hash',
      expiresAt: new Date(Date.now() + 60_000),
    });
    await db.insert(emailVerificationTokens).values({
      id: `verify-${user.id}`,
      userId: user.id,
      tokenHash: 'verify-hash',
      expiresAt: new Date(Date.now() + 60_000),
    });

    const oldSession = await loginUser(email, password);

    const googleResponse = await googleLogin({
      email,
      sub: `google-${user.id}`,
      name: 'New Google Name',
      email_verified: true,
    });
    assert.equal(googleResponse.status, 200);
    const { data: googleSession } = (await parseTRPC(googleResponse)) as { data?: AuthResult };
    const linkedAccess = requireToken(googleSession?.accessToken, 'linked accessToken');

    const linked = await userStorage.getUserById(user.id);
    assert.ok(linked);
    assert.equal(linked.name, 'Original Name');
    assert.equal(linked.googleId, `google-${user.id}`);
    assert.equal(linked.emailVerified, true);
    assert.equal(linked.passwordHash, undefined);

    const storedRoleRows = await db.select().from(roles).where(eq(roles.userId, user.id));
    assert.equal(storedRoleRows.length, 1);
    const [storedRole] = storedRoleRows;
    assert.ok(storedRole);
    assert.equal(storedRole.role, 'teacher');
    assert.deepEqual(storedRole.groupIds, ['group-a']);
    const storedRoleGroups = await db
      .select()
      .from(roleGroups)
      .where(eq(roleGroups.roleId, `role-${user.id}`));
    assert.equal(storedRoleGroups.length, 1);
    const [storedRoleGroup] = storedRoleGroups;
    assert.ok(storedRoleGroup);
    assert.equal(storedRoleGroup.groupId, 'group-a');
    const storedSchedules = await db
      .select()
      .from(schedules)
      .where(eq(schedules.teacherId, user.id));
    assert.equal(storedSchedules.length, 1);
    const [storedSchedule] = storedSchedules;
    assert.ok(storedSchedule);
    assert.equal(storedSchedule.id, schedule.id);

    assert.equal(
      (await db.select().from(pushSubscriptions).where(eq(pushSubscriptions.userId, user.id)))
        .length,
      0
    );
    assert.equal(
      (await db.select().from(passwordResetTokens).where(eq(passwordResetTokens.userId, user.id)))
        .length,
      0
    );
    assert.equal(
      (
        await db
          .select()
          .from(emailVerificationTokens)
          .where(eq(emailVerificationTokens.userId, user.id))
      ).length,
      0
    );

    assert.equal(await meStatus(oldSession.accessToken), 401);
    assert.equal((await refreshStatus(oldSession.refreshToken)).status, 401);

    const oldPasswordLogin = await trpcMutate('auth.login', { email, password });
    assert.equal(oldPasswordLogin.status, 401);

    const changeWithoutPassword = await trpcMutate(
      'auth.changePassword',
      { currentPassword: password, newPassword: 'NewPassword123!' },
      { Authorization: `Bearer ${linkedAccess}` }
    );
    assert.equal(changeWithoutPassword.status, 400);
    const { error: changeError } = (await parseTRPC(changeWithoutPassword)) as {
      error?: string;
    };
    assert.match(changeError ?? '', /password/i);

    const adminToken = createLegacyAdminAccessToken();
    const resetTokenResponse = await trpcMutate(
      'auth.generateResetToken',
      { email },
      { Authorization: `Bearer ${adminToken}` }
    );
    assert.equal(resetTokenResponse.status, 200);
    const { data: resetData } = (await parseTRPC(resetTokenResponse)) as {
      data?: { token?: string };
    };
    const resetToken = requireToken(resetData?.token, 'reset token');
    const resetResponse = await trpcMutate('auth.resetPassword', {
      email,
      token: resetToken,
      newPassword: 'RecoveredPassword123!',
    });
    assert.equal(resetResponse.status, 200);
    await loginUser(email, 'RecoveredPassword123!');
  });

  await test('Google link by email needs email_verified true and already linked accounts keep their password', async () => {
    for (const claim of [undefined, false] as const) {
      const email = uniqueAuthEmail(`cred-google-unverified-${String(claim)}`);
      const password = 'SecurePassword123!';
      await createVerifiedUser({ email, name: 'Unverified Google Claim', password });
      const user = await userStorage.getUserByEmail(email);
      assert.ok(user);

      const response = await googleLogin({
        email,
        sub: `google-unverified-${String(claim)}-${user.id}`,
        name: 'Google User',
        ...(claim === undefined ? {} : { email_verified: claim }),
      });
      assert.equal(response.status, 403);
      const { error } = (await parseTRPC(response)) as { error?: string };
      assert.match(error ?? '', /existing|preapproved/i);

      const stored = await userStorage.getUserById(user.id);
      assert.ok(stored);
      assert.equal(stored.googleId, undefined);
      assert.ok(stored.passwordHash);
      assert.equal(stored.emailVerified, true);
      await loginUser(email, password);
    }

    const linkedEmail = uniqueAuthEmail('cred-google-already-linked');
    const linkedPassword = 'SecurePassword123!';
    await createVerifiedUser({
      email: linkedEmail,
      name: 'Already Linked',
      password: linkedPassword,
    });
    const linkedUser = await userStorage.getUserByEmail(linkedEmail);
    assert.ok(linkedUser);
    const linkedGoogleId = `google-already-${linkedUser.id}`;
    await db.update(users).set({ googleId: linkedGoogleId }).where(eq(users.id, linkedUser.id));

    const response = await googleLogin({
      email: linkedEmail,
      sub: linkedGoogleId,
      name: 'Already Linked',
    });
    assert.equal(response.status, 200);
    const stored = await userStorage.getUserById(linkedUser.id);
    assert.ok(stored);
    assert.equal(stored.googleId, linkedGoogleId);
    assert.ok(stored.passwordHash);
    await loginUser(linkedEmail, linkedPassword);
  });

  await test('a refresh requested at the same time as the Google link cannot survive the link', async () => {
    const email = uniqueAuthEmail('cred-google-race');
    const password = 'SecurePassword123!';
    await createVerifiedUser({ email, name: 'Race User', password });
    const user = await userStorage.getUserByEmail(email);
    assert.ok(user);
    const session = await loginUser(email, password);

    stubGooglePayload({
      email,
      sub: `google-race-${user.id}`,
      name: 'Race User',
      email_verified: true,
    });

    const [refreshResponse, linkResponse] = await Promise.all([
      trpcMutate('auth.refresh', { refreshToken: session.refreshToken }),
      trpcMutate('auth.googleLogin', { idToken: 'fake-google-token' }),
    ]);

    assert.equal(linkResponse.status, 200);
    if (refreshResponse.status === 200) {
      const { data } = (await parseTRPC(refreshResponse)) as { data?: AuthResult };
      const refreshedAccess = requireToken(data?.accessToken, 'refreshed accessToken');
      assert.equal(await meStatus(refreshedAccess), 401);
      if (data?.refreshToken) {
        assert.equal((await refreshStatus(data.refreshToken)).status, 401);
      }
    } else {
      assert.equal(refreshResponse.status, 401);
    }
  });

  await test('changing the password keeps the current device with a new session and rejects other sessions', async () => {
    const email = uniqueAuthEmail('cred-change');
    const password = 'SecurePassword123!';
    await createVerifiedUser({ email, name: 'Change Session User', password });
    const deviceA = await loginUser(email, password);
    const deviceB = await loginUser(email, password);

    const changeResponse = await trpcMutate(
      'auth.changePassword',
      { currentPassword: password, newPassword: 'NewPassword456!' },
      { Authorization: `Bearer ${deviceA.accessToken}` }
    );
    assert.equal(changeResponse.status, 200);
    const { data: changed } = (await parseTRPC(changeResponse)) as {
      data?: ChangePasswordResult;
    };
    assert.ok(changed);
    assert.equal(changed.success, true);
    const changedAccess = requireToken(changed.accessToken, 'changed accessToken');
    const changedRefresh = requireToken(changed.refreshToken, 'changed refreshToken');
    assert.notEqual(changedAccess, deviceA.accessToken);
    assert.equal(changed.user?.email, email);

    assert.equal(await meStatus(changedAccess), 200);
    const renewed = await refreshStatus(changedRefresh);
    assert.equal(renewed.status, 200);
    assert.ok(renewed.data?.accessToken);

    assert.equal(await meStatus(deviceA.accessToken), 401);
    assert.equal(await meStatus(deviceB.accessToken), 401);
    assert.equal((await refreshStatus(deviceA.refreshToken)).status, 401);
    assert.equal((await refreshStatus(deviceB.refreshToken)).status, 401);

    assert.equal((await trpcMutate('auth.login', { email, password })).status, 401);
    await loginUser(email, 'NewPassword456!');
  });

  await test('administrator password changes and password resets invalidate existing sessions', async () => {
    const adminToken = createLegacyAdminAccessToken();

    const resetEmail = uniqueAuthEmail('cred-reset');
    const resetPassword = 'SecurePassword123!';
    await createVerifiedUser({
      email: resetEmail,
      name: 'Reset Session User',
      password: resetPassword,
    });
    const resetSession = await loginUser(resetEmail, resetPassword);
    const resetTokenResponse = await trpcMutate(
      'auth.generateResetToken',
      { email: resetEmail },
      { Authorization: `Bearer ${adminToken}` }
    );
    assert.equal(resetTokenResponse.status, 200);
    const { data: resetData } = (await parseTRPC(resetTokenResponse)) as {
      data?: { token?: string };
    };
    const resetToken = requireToken(resetData?.token, 'reset token');
    const resetResponse = await trpcMutate('auth.resetPassword', {
      email: resetEmail,
      token: resetToken,
      newPassword: 'ResetPassword456!',
    });
    assert.equal(resetResponse.status, 200);
    assert.equal(await meStatus(resetSession.accessToken), 401);
    assert.equal((await refreshStatus(resetSession.refreshToken)).status, 401);
    await loginUser(resetEmail, 'ResetPassword456!');

    const adminEmail = uniqueAuthEmail('cred-admin-change');
    const adminPassword = 'SecurePassword123!';
    await createVerifiedUser({
      email: adminEmail,
      name: 'Admin Change User',
      password: adminPassword,
    });
    const adminSession = await loginUser(adminEmail, adminPassword);
    const target = await userStorage.getUserByEmail(adminEmail);
    assert.ok(target);
    const updateResponse = await trpcMutate(
      'users.update',
      { id: target.id, password: 'AdminChanged456!' },
      { Authorization: `Bearer ${adminToken}` }
    );
    assert.equal(updateResponse.status, 200);
    assert.equal(await meStatus(adminSession.accessToken), 401);
    assert.equal((await refreshStatus(adminSession.refreshToken)).status, 401);
    await loginUser(adminEmail, 'AdminChanged456!');
  });

  await test('logout with an invalid session succeeds', async () => {
    const email = uniqueAuthEmail('cred-logout');
    const password = 'SecurePassword123!';
    await createVerifiedUser({ email, name: 'Logout User', password });
    const session = await loginUser(email, password);
    const changeResponse = await trpcMutate(
      'auth.changePassword',
      { currentPassword: password, newPassword: 'NewPassword456!' },
      { Authorization: `Bearer ${session.accessToken}` }
    );
    assert.equal(changeResponse.status, 200);

    const logoutResponse = await trpcMutate(
      'auth.logout',
      { refreshToken: session.refreshToken },
      { Authorization: `Bearer ${session.accessToken}` }
    );
    assert.equal(logoutResponse.status, 200);

    const noAuthLogout = await trpcMutate('auth.logout', {});
    assert.equal(noAuthLogout.status, 200);

    const garbageLogout = await trpcMutate(
      'auth.logout',
      { refreshToken: 'not-a-token' },
      { Authorization: 'Bearer not-a-token' }
    );
    assert.equal(garbageLogout.status, 200);

    const deletedEmail = uniqueAuthEmail('cred-logout-deleted');
    await createVerifiedUser({
      email: deletedEmail,
      name: 'Deleted Logout User',
      password,
    });
    const deletedSession = await loginUser(deletedEmail, password);
    const deletedUser = await userStorage.getUserByEmail(deletedEmail);
    assert.ok(deletedUser);
    await userStorage.deleteUser(deletedUser.id);
    const deletedLogout = await trpcMutate(
      'auth.logout',
      { refreshToken: deletedSession.refreshToken },
      { Authorization: `Bearer ${deletedSession.accessToken}` }
    );
    assert.equal(deletedLogout.status, 200);
  });
});
