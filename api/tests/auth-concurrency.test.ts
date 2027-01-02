import { after, before, describe, test } from 'node:test';
import assert from 'node:assert/strict';
import crypto from 'node:crypto';

import bcrypt from 'bcrypt';
import { eq, sql } from 'drizzle-orm';
import { OAuth2Client, type LoginTicket } from 'google-auth-library';

import {
  closeConnection,
  db,
  emailVerificationTokens,
  passwordResetTokens,
  pool,
  pushSubscriptions,
  users,
  withTransaction,
} from '../src/db/index.js';
import { config } from '../src/config.js';
import * as auth from '../src/lib/auth.js';
import * as userStorage from '../src/lib/user-storage.js';
import * as authService from '../src/services/auth.service.js';
import { resetDb, uniqueEmail } from './test-utils.js';

const OLD_PASSWORD = 'SecurePassword123!';
const FIRST_PASSWORD = 'FirstPassword456!';
const SECOND_PASSWORD = 'SecondPassword789!';
const RESET_CODE = 'reset-code-123';
const VERIFICATION_CODE = 'verify-code-123';

const originalGoogleClientId = config.googleClientId;
const originalVerifyIdToken = Reflect.get(OAuth2Client.prototype, 'verifyIdToken');
let cachedPasswordHash: string | undefined;
const codeHashMap = new Map<string, string>();

function setGoogleClientId(value: string): void {
  Object.defineProperty(config, 'googleClientId', {
    configurable: true,
    enumerable: true,
    value,
    writable: true,
  });
}

function stubGooglePayload(payload: {
  email: string;
  sub: string;
  name: string;
  email_verified?: boolean;
}): void {
  const ticket = {
    getPayload: () => payload,
  } as unknown as LoginTicket;
  OAuth2Client.prototype.verifyIdToken = (() =>
    Promise.resolve(ticket)) as unknown as OAuth2Client['verifyIdToken'];
}

function delay(ms: number): Promise<void> {
  return new Promise((resolve) => setTimeout(resolve, ms));
}

async function getPasswordHash(): Promise<string> {
  cachedPasswordHash ??= await bcrypt.hash(OLD_PASSWORD, config.bcryptRounds);
  return cachedPasswordHash;
}

async function getCodeHash(code: string): Promise<string> {
  const cached = codeHashMap.get(code);
  if (cached) return cached;
  const hash = await bcrypt.hash(code, config.bcryptRounds);
  codeHashMap.set(code, hash);
  return hash;
}

async function insertTestUser(
  label: string,
  options: { emailVerified?: boolean; googleId?: string | null } = {}
): Promise<{ id: string; email: string; passwordHash: string }> {
  const id = `user_${crypto.randomUUID().slice(0, 8)}`;
  const email = uniqueEmail(`${label}-${crypto.randomUUID().slice(0, 6)}`);
  const passwordHash = await getPasswordHash();
  await db.insert(users).values({
    id,
    email,
    name: label,
    passwordHash,
    googleId: options.googleId ?? null,
    isActive: true,
    emailVerified: options.emailVerified ?? true,
  });
  return { id, email, passwordHash };
}

async function insertResetToken(userId: string, code: string): Promise<string> {
  const id = `reset_${crypto.randomUUID().slice(0, 8)}`;
  await db.insert(passwordResetTokens).values({
    id,
    userId,
    tokenHash: await getCodeHash(code),
    expiresAt: new Date(Date.now() + 60 * 60 * 1000),
  });
  return id;
}

async function insertVerificationToken(userId: string, code: string): Promise<string> {
  const id = `verify_${crypto.randomUUID().slice(0, 8)}`;
  await db.insert(emailVerificationTokens).values({
    id,
    userId,
    tokenHash: await getCodeHash(code),
    expiresAt: new Date(Date.now() + 60 * 60 * 1000),
  });
  return id;
}

async function insertPushSubscription(userId: string): Promise<void> {
  await db.insert(pushSubscriptions).values({
    id: `push_${crypto.randomUUID().slice(0, 8)}`,
    userId,
    groupIds: ['group-a'],
    scope: 'groups',
    endpoint: `https://push.example/${userId}`,
    p256dh: 'key',
    auth: 'auth',
  });
}

async function holdUserLock(userId: string): Promise<{ release: () => Promise<void> }> {
  let acquiredResolve: (() => void) | undefined;
  let releaseResolve: (() => void) | undefined;
  const acquired = new Promise<void>((resolve) => {
    acquiredResolve = resolve;
  });
  const released = new Promise<void>((resolve) => {
    releaseResolve = resolve;
  });
  const holder = withTransaction(async (tx) => {
    const locked = await userStorage.getUserByIdForUpdate(userId, tx);
    assert.ok(locked);
    acquiredResolve?.();
    await released;
  });
  await acquired;

  return {
    async release(): Promise<void> {
      releaseResolve?.();
      await holder;
    },
  };
}

async function waitForBlockedQueries(fragment: string, expected: number): Promise<void> {
  const deadline = Date.now() + 15000;
  while (Date.now() < deadline) {
    const result = await pool.query<{ count: number }>(
      `SELECT count(*)::int AS count
         FROM pg_stat_activity
        WHERE datname = current_database()
          AND pid <> pg_backend_pid()
          AND state = 'active'
          AND wait_event_type = 'Lock'
          AND query ILIKE $1`,
      [`%${fragment}%`]
    );
    if ((result.rows[0]?.count ?? 0) >= expected) return;
    await delay(25);
  }
  throw new Error(
    `timed out waiting for ${String(expected)} blocked queries containing ${fragment}`
  );
}

function assertNoDeadlockResults(results: PromiseSettledResult<unknown>[], label: string): void {
  for (const result of results) {
    if (result.status === 'rejected') {
      const reason = result.reason instanceof Error ? result.reason.message : String(result.reason);
      assert.fail(`${label}: rejected with ${reason}`);
    }
  }
}

async function insertSessionUsers(count: number): Promise<{ id: string; email: string }[]> {
  const rows = Array.from({ length: count }, (_, index) => {
    const suffix = String(index);
    return {
      id: `user_${crypto.randomUUID().slice(0, 8)}`,
      email: uniqueEmail(`concurrent-${suffix}-${crypto.randomUUID().slice(0, 8)}`),
      name: `Concurrent ${suffix}`,
      passwordHash: `stored-hash-${suffix}`,
      emailVerified: true,
      isActive: true,
    };
  });
  await db.insert(users).values(rows);
  return rows.map((row) => ({ id: row.id, email: row.email }));
}

before(async () => {
  await resetDb();
  setGoogleClientId('test-google-client-id');
});

after(async () => {
  OAuth2Client.prototype.verifyIdToken = originalVerifyIdToken;
  setGoogleClientId(originalGoogleClientId);
  await closeConnection();
});

void describe('auth concurrency', () => {
  void test('refreshes 40 sessions concurrently with the default 20-connection pool', async () => {
    assert.equal(config.database.poolMax, 20);

    const created = await insertSessionUsers(40);
    const sessions = await Promise.all(
      created.map(async (row) => {
        const user = await userStorage.getUserById(row.id);
        assert.ok(user);
        return auth.generateTokens(user, []).refreshToken;
      })
    );

    const results = await Promise.allSettled(sessions.map((token) => authService.refresh(token)));
    const failures = results.filter((result) => {
      if (result.status === 'rejected') return true;
      return !result.value.ok;
    });

    assert.equal(
      failures.length,
      0,
      `expected all refreshes to succeed, got ${String(failures.length)} failures: ${failures
        .slice(0, 2)
        .map((failure) =>
          failure.status === 'rejected'
            ? String(failure.reason)
            : failure.value.ok
              ? ''
              : failure.value.error.message
        )
        .join('; ')}`
    );
  });

  void test('password change racing with Google link leaves the password empty and returns no session', async () => {
    const email = uniqueEmail('change-race-link');
    const created = await userStorage.createUser(
      { email, name: 'Change Link Race', password: OLD_PASSWORD },
      { emailVerified: true }
    );
    const googleId = `google-${created.id}`;

    let lockAcquiredResolve: (() => void) | undefined;
    let releaseLock: (() => void) | undefined;
    const lockAcquired = new Promise<void>((resolve) => {
      lockAcquiredResolve = resolve;
    });
    const lockReleased = new Promise<void>((resolve) => {
      releaseLock = resolve;
    });

    const linkTransaction = withTransaction(async (tx) => {
      const locked = await userStorage.getUserByIdForUpdate(created.id, tx);
      assert.ok(locked);
      lockAcquiredResolve?.();
      await lockReleased;
      await userStorage.linkGoogleAccountAndClearPassword(created.id, googleId, tx);
    });

    await lockAcquired;
    const change = authService.changePassword(created.id, OLD_PASSWORD, FIRST_PASSWORD);
    await delay(1400);
    releaseLock?.();
    await linkTransaction;

    const result = await change;
    const stored = await db.select().from(users).where(eq(users.id, created.id)).limit(1);
    const row = stored[0];
    assert.ok(row);
    assert.equal(row.googleId, googleId);
    assert.equal(row.passwordHash, null);
    assert.ok(!result.ok);
    assert.equal(result.error.code, 'UNAUTHORIZED');
    assert.match(result.error.message, /sign in again/i);
    assert.equal('accessToken' in result, false);
  });

  void test('only one of two simultaneous password changes succeeds', async () => {
    const email = uniqueEmail('change-race-two');
    const created = await userStorage.createUser(
      { email, name: 'Two Changes Race', password: OLD_PASSWORD },
      { emailVerified: true }
    );

    let lockAcquiredResolve: (() => void) | undefined;
    let releaseLock: (() => void) | undefined;
    const lockAcquired = new Promise<void>((resolve) => {
      lockAcquiredResolve = resolve;
    });
    const lockReleased = new Promise<void>((resolve) => {
      releaseLock = resolve;
    });

    const lockTransaction = withTransaction(async (tx) => {
      const locked = await userStorage.getUserByIdForUpdate(created.id, tx);
      assert.ok(locked);
      lockAcquiredResolve?.();
      await lockReleased;
    });

    await lockAcquired;
    const firstChange = authService.changePassword(created.id, OLD_PASSWORD, FIRST_PASSWORD);
    const secondChange = authService.changePassword(created.id, OLD_PASSWORD, SECOND_PASSWORD);
    await delay(1400);
    releaseLock?.();
    await lockTransaction;

    const results = await Promise.all([firstChange, secondChange]);
    const successes = results.filter((result) => result.ok);
    const rejections = results.filter((result) => !result.ok);

    assert.equal(successes.length, 1);
    assert.equal(rejections.length, 1);
    const rejection = rejections[0];
    assert.ok(rejection && !rejection.ok);
    assert.equal(rejection.error.code, 'UNAUTHORIZED');

    const stored = await userStorage.getUserById(created.id);
    assert.ok(stored?.passwordHash);
    const matchesFirst = await userStorage.verifyPassword(stored, FIRST_PASSWORD);
    const matchesSecond = await userStorage.verifyPassword(stored, SECOND_PASSWORD);
    assert.equal(matchesFirst !== matchesSecond, true);
  });
  void test('valid reset token while Google link leaves account linked without password', async () => {
    const user = await insertTestUser('reset-google-link');
    await insertResetToken(user.id, RESET_CODE);
    const googleId = `google-reset-${user.id}`;
    stubGooglePayload({
      email: user.email,
      sub: googleId,
      name: 'Reset Google Link',
      email_verified: true,
    });

    const holder = await holdUserLock(user.id);
    const link = authService.loginWithGoogle('fake-google-token');
    const reset = authService.resetPassword(user.email, RESET_CODE, FIRST_PASSWORD);
    try {
      await waitForBlockedQueries('"users"', 2);
    } finally {
      await holder.release();
    }
    const [linkResult, resetResult] = await Promise.all([link, reset]);
    assert.equal(linkResult.ok, true);
    if (!resetResult.ok) {
      assert.equal(resetResult.error.code, 'UNAUTHORIZED');
      assert.match(resetResult.error.message, /Invalid or expired token/i);
    }

    const [stored] = await db.select().from(users).where(eq(users.id, user.id)).limit(1);
    assert.ok(stored);
    assert.equal(stored.googleId, googleId);
    assert.equal(stored.passwordHash, null);
    assert.equal(stored.emailVerified, true);
  });

  void test('same reset token used twice at once is accepted only once', async () => {
    const user = await insertTestUser('reset-twice');
    await insertResetToken(user.id, RESET_CODE);

    const [first, second] = await Promise.all([
      authService.resetPassword(user.email, RESET_CODE, FIRST_PASSWORD),
      authService.resetPassword(user.email, RESET_CODE, SECOND_PASSWORD),
    ]);
    const successes = [first, second].filter((result) => result.ok);
    const failures = [first, second].filter((result) => !result.ok);

    assert.equal(successes.length, 1);
    assert.equal(failures.length, 1);
    const failure = failures[0];
    assert.ok(failure && !failure.ok);
    assert.equal(failure.error.code, 'UNAUTHORIZED');
    assert.match(failure.error.message, /Invalid or expired token/i);
  });

  void test('valid verification token while Google link leaves account linked without password', async () => {
    const user = await insertTestUser('verify-google-link', { emailVerified: false });
    await insertVerificationToken(user.id, VERIFICATION_CODE);
    const googleId = `google-verify-${user.id}`;
    stubGooglePayload({
      email: user.email,
      sub: googleId,
      name: 'Verify Google Link',
      email_verified: true,
    });

    const holder = await holdUserLock(user.id);
    const link = authService.loginWithGoogle('fake-google-token');
    const verify = authService.verifyEmail(user.email, VERIFICATION_CODE);
    try {
      await waitForBlockedQueries('"users"', 2);
    } finally {
      await holder.release();
    }
    const [linkResult, verifyResult] = await Promise.all([link, verify]);
    assert.equal(linkResult.ok, true);
    assert.equal(verifyResult.ok, true);

    const [stored] = await db.select().from(users).where(eq(users.id, user.id)).limit(1);
    assert.ok(stored);
    assert.equal(stored.googleId, googleId);
    assert.equal(stored.passwordHash, null);
    assert.equal(stored.emailVerified, true);
  });

  void test('password changed just before a Google link cannot keep a valid session', async () => {
    const user = await insertTestUser('change-before-link');
    const googleId = `google-change-${user.id}`;
    stubGooglePayload({
      email: user.email,
      sub: googleId,
      name: 'Change Then Link',
      email_verified: true,
    });

    const holder = await holdUserLock(user.id);
    const change = authService.changePassword(user.id, OLD_PASSWORD, FIRST_PASSWORD);
    await waitForBlockedQueries('"users"', 1);

    const link = withTransaction(async (tx) => {
      await tx.execute(sql`LOCK TABLE "users" IN ACCESS EXCLUSIVE MODE`);
      return await userStorage.linkGoogleAccountAndClearPassword(user.id, googleId, tx);
    });
    await waitForBlockedQueries('LOCK TABLE "users"', 1);
    await holder.release();

    const [changeResult] = await Promise.all([change, link]);
    if (!changeResult.ok) {
      assert.fail('expected password change to succeed');
    }
    const accessToken = changeResult.data.accessToken;
    assert.equal(typeof accessToken, 'string');

    const [stored] = await db.select().from(users).where(eq(users.id, user.id)).limit(1);
    assert.ok(stored);
    assert.equal(stored.googleId, googleId);
    assert.equal(stored.passwordHash, null);
    assert.equal(await auth.verifyAccessToken(accessToken), null);
  });

  void test('crossed account transactions do not deadlock', async () => {
    for (let round = 0; round < 30; round += 1) {
      const resetUser = await insertTestUser(`deadlock-reset-${String(round)}`);
      await insertResetToken(resetUser.id, RESET_CODE);
      const resetGoogleId = `google-deadlock-reset-${String(round)}-${resetUser.id}`;
      stubGooglePayload({
        email: resetUser.email,
        sub: resetGoogleId,
        name: 'Deadlock Reset',
        email_verified: true,
      });
      const resetHolder = await holdUserLock(resetUser.id);
      const resetLink = authService.loginWithGoogle('fake-google-token');
      const reset = authService.resetPassword(resetUser.email, RESET_CODE, FIRST_PASSWORD);
      try {
        await waitForBlockedQueries('"users"', 2);
      } finally {
        await resetHolder.release();
      }
      assertNoDeadlockResults(
        await Promise.allSettled([resetLink, reset]),
        `reset vs Google link round ${String(round)}`
      );

      const verifyUser = await insertTestUser(`deadlock-verify-${String(round)}`, {
        emailVerified: false,
      });
      await insertVerificationToken(verifyUser.id, VERIFICATION_CODE);
      const verifyGoogleId = `google-deadlock-verify-${String(round)}-${verifyUser.id}`;
      stubGooglePayload({
        email: verifyUser.email,
        sub: verifyGoogleId,
        name: 'Deadlock Verify',
        email_verified: true,
      });
      const verifyHolder = await holdUserLock(verifyUser.id);
      const verifyLink = authService.loginWithGoogle('fake-google-token');
      const verify = authService.verifyEmail(verifyUser.email, VERIFICATION_CODE);
      try {
        await waitForBlockedQueries('"users"', 2);
      } finally {
        await verifyHolder.release();
      }
      assertNoDeadlockResults(
        await Promise.allSettled([verifyLink, verify]),
        `verify vs Google link round ${String(round)}`
      );

      const sessionUser = await userStorage.getUserById(resetUser.id);
      assert.ok(sessionUser);
      const tokens = auth.generateTokens(sessionUser, []);
      assertNoDeadlockResults(
        await Promise.allSettled([
          authService.refresh(tokens.refreshToken),
          authService.logout(undefined, tokens.refreshToken),
        ]),
        `refresh vs logout round ${String(round)}`
      );
    }
  });

  void test('Google login with another googleId for the same email is rejected without changes', async () => {
    const existingGoogleId = 'google-existing';
    const user = await insertTestUser('google-conflict', { googleId: existingGoogleId });
    await insertPushSubscription(user.id);
    await insertResetToken(user.id, RESET_CODE);
    await insertVerificationToken(user.id, VERIFICATION_CODE);
    stubGooglePayload({
      email: user.email,
      sub: 'google-other',
      name: 'Other Google',
      email_verified: true,
    });

    const result = await authService.loginWithGoogle('fake-google-token');
    if (result.ok) {
      assert.fail('expected Google login to be rejected');
    }
    assert.equal(result.error.code, 'FORBIDDEN');
    assert.equal(
      result.error.message,
      'Google sign-in is only available for existing or preapproved accounts'
    );

    const [stored] = await db.select().from(users).where(eq(users.id, user.id)).limit(1);
    assert.ok(stored);
    assert.equal(stored.googleId, existingGoogleId);
    assert.equal(stored.passwordHash, user.passwordHash);
    assert.equal(stored.emailVerified, true);
    const subscriptions = await db
      .select()
      .from(pushSubscriptions)
      .where(eq(pushSubscriptions.userId, user.id));
    assert.equal(subscriptions.length, 1);
    const resetTokens = await db
      .select()
      .from(passwordResetTokens)
      .where(eq(passwordResetTokens.userId, user.id));
    assert.equal(resetTokens.length, 1);
    const verificationTokens = await db
      .select()
      .from(emailVerificationTokens)
      .where(eq(emailVerificationTokens.userId, user.id));
    assert.equal(verificationTokens.length, 1);
  });

  void test('reset removes push subscriptions while password change keeps them and removes reset codes', async () => {
    const resetUser = await insertTestUser('reset-subscriptions');
    await insertPushSubscription(resetUser.id);
    await insertResetToken(resetUser.id, RESET_CODE);
    const reset = await authService.resetPassword(resetUser.email, RESET_CODE, FIRST_PASSWORD);
    assert.equal(reset.ok, true);
    const resetSubscriptions = await db
      .select()
      .from(pushSubscriptions)
      .where(eq(pushSubscriptions.userId, resetUser.id));
    assert.equal(resetSubscriptions.length, 0);

    const changeUser = await insertTestUser('change-subscriptions');
    await insertPushSubscription(changeUser.id);
    await insertResetToken(changeUser.id, RESET_CODE);
    const change = await authService.changePassword(changeUser.id, OLD_PASSWORD, FIRST_PASSWORD);
    assert.equal(change.ok, true);
    const changeSubscriptions = await db
      .select()
      .from(pushSubscriptions)
      .where(eq(pushSubscriptions.userId, changeUser.id));
    assert.equal(changeSubscriptions.length, 1);
    const pendingResetTokens = await db
      .select()
      .from(passwordResetTokens)
      .where(eq(passwordResetTokens.userId, changeUser.id));
    assert.equal(pendingResetTokens.length, 0);
  });
});
