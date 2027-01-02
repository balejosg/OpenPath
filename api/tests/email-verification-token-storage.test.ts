import { beforeEach, describe, it } from 'node:test';
import assert from 'node:assert';
import { eq } from 'drizzle-orm';

import { db, emailVerificationTokens, users } from '../src/db/index.js';
import {
  consumeEmailVerificationToken,
  createEmailVerificationToken,
  deleteUserEmailVerificationTokens,
  findValidEmailVerificationTokenId,
} from '../src/lib/email-verification-token-storage.js';
import { resetDb, uniqueEmail } from './test-utils.js';

const TEST_USER_ID = 'verify-storage-user';

async function seedUser(): Promise<void> {
  await db.insert(users).values({
    id: TEST_USER_ID,
    email: uniqueEmail('verify-storage'),
    name: 'Verify Storage User',
    passwordHash: 'hashed-password',
    emailVerified: false,
  });
}

void describe('Email Verification Token Storage', () => {
  beforeEach(async () => {
    await resetDb();
    await seedUser();
  });

  void it('creates a single active token per user', async () => {
    const first = await createEmailVerificationToken(TEST_USER_ID);
    const second = await createEmailVerificationToken(TEST_USER_ID);

    const rows = await db
      .select()
      .from(emailVerificationTokens)
      .where(eq(emailVerificationTokens.userId, TEST_USER_ID));

    assert.strictEqual(rows.length, 1);
    assert.notStrictEqual(first.token, second.token);
    assert.ok(second.expiresAt > new Date());
  });

  void it('finds a valid token and consumes it only once', async () => {
    const { token } = await createEmailVerificationToken(TEST_USER_ID);

    const tokenId = await findValidEmailVerificationTokenId(TEST_USER_ID, token);
    assert.ok(tokenId);
    const firstConsumption = await consumeEmailVerificationToken(TEST_USER_ID, tokenId);
    const secondConsumption = await consumeEmailVerificationToken(TEST_USER_ID, tokenId);
    const rows = await db
      .select()
      .from(emailVerificationTokens)
      .where(eq(emailVerificationTokens.userId, TEST_USER_ID));

    assert.strictEqual(firstConsumption, true);
    assert.strictEqual(secondConsumption, false);
    assert.strictEqual(rows.length, 0);
  });

  void it('returns null for wrong tokens and explicit deletion clears all tokens', async () => {
    await createEmailVerificationToken(TEST_USER_ID);

    const tokenId = await findValidEmailVerificationTokenId(TEST_USER_ID, 'wrong-token');
    await deleteUserEmailVerificationTokens(TEST_USER_ID);

    const rows = await db
      .select()
      .from(emailVerificationTokens)
      .where(eq(emailVerificationTokens.userId, TEST_USER_ID));

    assert.strictEqual(tokenId, null);
    assert.strictEqual(rows.length, 0);
  });
});
