/**
 * Email Verification Token Storage - Logic for managing email verification tokens
 */

import { v4 as uuidv4 } from 'uuid';
import { and, eq, gt } from 'drizzle-orm';
import bcrypt from 'bcrypt';

import { config } from '../config.js';
import { db, emailVerificationTokens } from '../db/index.js';
import type { DbExecutor } from '../db/index.js';

const EMAIL_VERIFICATION_TTL_HOURS = 24;

export async function createEmailVerificationToken(
  userId: string,
  executor: DbExecutor = db
): Promise<{ token: string; expiresAt: Date }> {
  const token = uuidv4().replace(/-/g, '').slice(0, 12);
  const tokenHash = await bcrypt.hash(token, config.bcryptRounds);
  const id = `verify_${uuidv4().slice(0, 8)}`;
  const expiresAt = new Date();
  expiresAt.setHours(expiresAt.getHours() + EMAIL_VERIFICATION_TTL_HOURS);

  await deleteUserEmailVerificationTokens(userId, executor);

  await executor.insert(emailVerificationTokens).values({
    id,
    userId,
    tokenHash,
    expiresAt,
  });

  return { token, expiresAt };
}

export async function findValidEmailVerificationTokenId(
  userId: string,
  token: string,
  executor: DbExecutor = db
): Promise<string | null> {
  const rows = await executor
    .select()
    .from(emailVerificationTokens)
    .where(
      and(
        eq(emailVerificationTokens.userId, userId),
        gt(emailVerificationTokens.expiresAt, new Date())
      )
    );

  for (const row of rows) {
    if (await bcrypt.compare(token, row.tokenHash)) {
      return row.id;
    }
  }

  return null;
}

export async function consumeEmailVerificationToken(
  userId: string,
  tokenId: string,
  executor: DbExecutor = db,
  now: Date = new Date()
): Promise<boolean> {
  const deleted = await executor
    .delete(emailVerificationTokens)
    .where(
      and(
        eq(emailVerificationTokens.id, tokenId),
        eq(emailVerificationTokens.userId, userId),
        gt(emailVerificationTokens.expiresAt, now)
      )
    )
    .returning({ id: emailVerificationTokens.id });

  if (deleted.length === 0) {
    return false;
  }

  await deleteUserEmailVerificationTokens(userId, executor);
  return true;
}

export async function deleteUserEmailVerificationTokens(
  userId: string,
  executor: DbExecutor = db
): Promise<void> {
  await executor.delete(emailVerificationTokens).where(eq(emailVerificationTokens.userId, userId));
}
