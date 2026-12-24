import { eq, sql, type SQL } from 'drizzle-orm';

import type { DbExecutor } from './executor.js';
import { machines, removedMachineTokens } from './schema.js';

export interface RemovedMachine {
  id: string;
  hostname: string;
}

/**
 * Deletes the machines matching `condition` and records their token hashes, so
 * those agents still fail open when unknown tokens are rejected. This is the
 * only way an administrator removes machines. It is a single statement, so both
 * writes happen or neither does, inside or outside a caller's transaction.
 */
export async function removeMachines(
  executor: Pick<DbExecutor, 'execute'>,
  condition: SQL | undefined
): Promise<RemovedMachine[]> {
  if (!condition) {
    throw new Error('removeMachines needs a condition');
  }

  const result = (await executor.execute(sql`
    WITH removed AS (
      DELETE FROM ${machines} WHERE ${condition}
      RETURNING ${machines.id}, ${machines.hostname}, ${machines.downloadTokenHash}
    ), recorded AS (
      INSERT INTO ${removedMachineTokens} (token_hash)
      SELECT download_token_hash FROM removed WHERE download_token_hash IS NOT NULL
      ON CONFLICT (token_hash) DO NOTHING
    )
    SELECT id, hostname FROM removed
  `)) as RemovedMachine[] | { rows: RemovedMachine[] };

  return Array.isArray(result) ? result : result.rows;
}

export async function isRemovedMachineTokenHash(
  executor: Pick<DbExecutor, 'select'>,
  tokenHash: string
): Promise<boolean> {
  const rows = await executor
    .select({ tokenHash: removedMachineTokens.tokenHash })
    .from(removedMachineTokens)
    .where(eq(removedMachineTokens.tokenHash, tokenHash))
    .limit(1);
  return rows.length > 0;
}
