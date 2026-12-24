import assert from 'node:assert/strict';
import { describe, test } from 'node:test';

import { eq, type SQL } from 'drizzle-orm';
import { PgDialect } from 'drizzle-orm/pg-core';

import type { DbExecutor } from '../src/executor.js';
import { removeMachines } from '../src/removed-machine-tokens.js';
import { machines } from '../src/schema.js';

function capturingExecutor(result: unknown): { executor: DbExecutor; queries: SQL[] } {
  const queries: SQL[] = [];
  const executor = {
    execute: (query: SQL): Promise<unknown> => {
      queries.push(query);
      return Promise.resolve(result);
    },
  } as unknown as DbExecutor;
  return { executor, queries };
}

void describe('removed machine tokens', () => {
  void test('deletes the machines and records their hashes in a single statement', async () => {
    const { executor, queries } = capturingExecutor({ rows: [] });

    await removeMachines(executor, eq(machines.classroomId, 'classroom-1'));

    assert.equal(queries.length, 1);
    const [query] = queries;
    assert.ok(query);
    const { sql, params } = new PgDialect().sqlToQuery(query);
    const statement = sql.replace(/\s+/g, ' ');
    assert.match(statement, /^ ?WITH removed AS \( ?DELETE FROM "machines" WHERE/);
    assert.match(statement, /INSERT INTO "removed_machine_tokens" \(token_hash\)/);
    assert.match(statement, /WHERE download_token_hash IS NOT NULL/);
    assert.match(statement, /ON CONFLICT \(token_hash\) DO NOTHING/);
    assert.deepEqual(params, ['classroom-1']);
  });

  void test('returns the removed machines for either driver result shape', async () => {
    const rows = [{ id: 'machine-1', hostname: 'pc-1' }];

    for (const result of [rows, { rows }]) {
      const { executor } = capturingExecutor(result);
      assert.deepEqual(await removeMachines(executor, eq(machines.id, 'machine-1')), rows);
    }
  });
});
