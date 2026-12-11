import assert from 'node:assert/strict';
import { after, before, beforeEach, describe, test } from 'node:test';

process.env.NODE_ENV = 'test';
process.env.JWT_SECRET = 'test-jwt-secret';

const { db, machines } = await import('../src/db/index.js');
const { eq } = await import('drizzle-orm');
const { resetDb } = await import('./test-utils.js');
const { getWindowsAgentFile, getWindowsBootstrapFile } =
  await import('../src/services/machine-agent-delivery.service.js');

async function readLastSeen(machineId: string): Promise<Date | null> {
  const [row] = await db
    .select({ lastSeen: machines.lastSeen })
    .from(machines)
    .where(eq(machines.id, machineId));
  return row?.lastSeen ?? null;
}

await describe('machine agent delivery service', async () => {
  before(async () => {
    await resetDb();
  });

  beforeEach(async () => {
    await resetDb();
  });

  after(async () => {
    await resetDb();
  });

  await test('rejects empty bootstrap file paths', () => {
    const result = getWindowsBootstrapFile('');

    assert.deepEqual(result, {
      ok: false,
      error: { code: 'BAD_REQUEST', message: 'file path required' },
    });
  });

  await test('file delivery skips a fresh last_seen', async () => {
    const fresh = new Date(Date.now() - 30_000);
    await db.insert(machines).values({
      id: 'machine-delivery-fresh',
      hostname: 'delivery-fresh-pc',
      lastSeen: fresh,
    });

    const result = await getWindowsAgentFile('delivery-fresh-pc', 'not-a-real-agent-file.ps1');

    assert.strictEqual(result.ok, false);
    assert.strictEqual((await readLastSeen('machine-delivery-fresh'))?.getTime(), fresh.getTime());
  });
});
