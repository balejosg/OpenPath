/**
 * Reset Token Storage - Logic for managing password reset tokens
 */

import { v4 as uuidv4 } from 'uuid';
import { eq, and, gt } from 'drizzle-orm';
import { db, passwordResetTokens } from '../db/index.js';
import type { DbExecutor } from '../db/index.js';
import bcrypt from 'bcrypt';
import { config } from '../config.js';

export async function createResetToken(userId: string, executor: DbExecutor = db): Promise<string> {
  const token = uuidv4().replace(/-/g, '').slice(0, 12); // Short, human-readable-ish token
  const tokenHash = await bcrypt.hash(token, config.bcryptRounds);
  const id = `reset_${uuidv4().slice(0, 8)}`;

  // Tokens expire in 1 hour
  const expiresAt = new Date();
  expiresAt.setHours(expiresAt.getHours() + 1);

  await executor.insert(passwordResetTokens).values({
    id,
    userId,
    tokenHash,
    expiresAt,
  });

  return token;
}

export async function findValidResetTokenId(
  userId: string,
  token: string,
  executor: DbExecutor = db
): Promise<string | null> {
  const rows = await executor
    .select()
    .from(passwordResetTokens)
    .where(
      and(eq(passwordResetTokens.userId, userId), gt(passwordResetTokens.expiresAt, new Date()))
    );

  for (const row of rows) {
    if (await bcrypt.compare(token, row.tokenHash)) {
      return row.id;
    }
  }

  return null;
}

export async function consumeResetToken(
  userId: string,
  tokenId: string,
  executor: DbExecutor = db,
  now: Date = new Date()
): Promise<boolean> {
  const deleted = await executor
    .delete(passwordResetTokens)
    .where(
      and(
        eq(passwordResetTokens.id, tokenId),
        eq(passwordResetTokens.userId, userId),
        gt(passwordResetTokens.expiresAt, now)
      )
    )
    .returning({ id: passwordResetTokens.id });

  if (deleted.length === 0) {
    return false;
  }

  await executor.delete(passwordResetTokens).where(eq(passwordResetTokens.userId, userId));
  return true;
}

export async function deleteUserTokens(userId: string, executor: DbExecutor = db): Promise<void> {
  await executor.delete(passwordResetTokens).where(eq(passwordResetTokens.userId, userId));
}
