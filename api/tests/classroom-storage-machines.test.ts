import assert from 'node:assert/strict';
import { after, before, beforeEach, describe, test } from 'node:test';

import { eq } from 'drizzle-orm';

import { db, machines } from '../src/db/index.js';
import { CLASSROOM_MACHINE_ONLINE_THRESHOLD_MINUTES } from '@openpath/shared/classroom-status';
import { resetDb } from './test-utils.js';

process.env.NODE_ENV = 'test';

const ClassroomStorageMachines = await import('../src/lib/classroom-storage-machines.js');

async function insertMachine(params: {
  id: string;
  hostname: string;
  lastSeen: Date | null;
}): Promise<void> {
  await db.insert(machines).values({
    id: params.id,
    hostname: params.hostname,
    lastSeen: params.lastSeen,
  });
}

async function readLastSeen(id: string): Promise<Date | null> {
  const [row] = await db
    .select({ lastSeen: machines.lastSeen })
    .from(machines)
    .where(eq(machines.id, id));
  return row?.lastSeen ?? null;
}

await describe('classroom-storage machines last_seen refresh', async () => {
  before(async () => {
    await resetDb();
  });

  beforeEach(async () => {
    await resetDb();
  });

  after(async () => {
    await resetDb();
  });

  await test('does not write last_seen younger than the refresh interval', async () => {
    const now = new Date('2026-12-11T12:00:00.000Z');
    const lastSeen = new Date(now.getTime() - 30_000);
    await insertMachine({ id: 'machine-fresh', hostname: 'pc-fresh', lastSeen });

    const wrote = await ClassroomStorageMachines.touchMachineLastSeen(
      { id: 'machine-fresh', lastSeen },
      now
    );

    assert.strictEqual(wrote, false);
    const stored = await readLastSeen('machine-fresh');
    assert.ok(stored);
    assert.strictEqual(stored.getTime(), lastSeen.getTime());
  });

  await test('writes last_seen when it is older than the interval or null', async () => {
    const now = new Date('2026-12-11T12:00:00.000Z');
    const stale = new Date(now.getTime() - 61_000);
    await insertMachine({ id: 'machine-stale', hostname: 'pc-stale', lastSeen: stale });
    await insertMachine({ id: 'machine-null', hostname: 'pc-null', lastSeen: null });

    const wroteStale = await ClassroomStorageMachines.touchMachineLastSeen(
      { id: 'machine-stale', lastSeen: stale },
      now
    );
    const wroteNull = await ClassroomStorageMachines.touchMachineLastSeen(
      { id: 'machine-null', lastSeen: null },
      now
    );

    assert.strictEqual(wroteStale, true);
    assert.strictEqual(wroteNull, true);
    assert.strictEqual((await readLastSeen('machine-stale'))?.getTime(), now.getTime());
    assert.strictEqual((await readLastSeen('machine-null'))?.getTime(), now.getTime());
  });

  await test('writes when last_seen is exactly at the refresh boundary', async () => {
    const now = new Date('2026-12-11T12:00:00.000Z');
    const lastSeen = new Date(
      now.getTime() - ClassroomStorageMachines.MACHINE_LAST_SEEN_REFRESH_MS
    );
    await insertMachine({ id: 'machine-boundary', hostname: 'pc-boundary', lastSeen });

    const wrote = await ClassroomStorageMachines.touchMachineLastSeen(
      { id: 'machine-boundary', lastSeen },
      now
    );

    assert.strictEqual(wrote, true);
    assert.strictEqual((await readLastSeen('machine-boundary'))?.getTime(), now.getTime());
  });

  await test('conditional update never overwrites a newer last_seen', async () => {
    const now = new Date('2026-12-11T12:00:00.000Z');
    const staleInMemory = new Date(now.getTime() - 5 * 60_000);
    const newerInDatabase = new Date(now.getTime() - 10_000);
    await insertMachine({
      id: 'machine-newer',
      hostname: 'pc-newer',
      lastSeen: newerInDatabase,
    });

    const wrote = await ClassroomStorageMachines.touchMachineLastSeen(
      { id: 'machine-newer', lastSeen: staleInMemory },
      now
    );

    assert.strictEqual(wrote, false);
    assert.strictEqual((await readLastSeen('machine-newer'))?.getTime(), newerInDatabase.getTime());
  });

  await test('hostname variant normalizes the hostname', async () => {
    const now = new Date('2026-12-11T12:00:00.000Z');
    const stale = new Date(now.getTime() - 90_000);
    await insertMachine({ id: 'machine-host', hostname: 'pc-01', lastSeen: stale });

    const wrote = await ClassroomStorageMachines.touchMachineLastSeenByHostname(' PC-01 ', now);

    assert.strictEqual(wrote, true);
    assert.strictEqual((await readLastSeen('machine-host'))?.getTime(), now.getTime());
  });

  await test('hostname variant skips a fresh last_seen and missing rows', async () => {
    const now = new Date('2026-12-11T12:00:00.000Z');
    const fresh = new Date(now.getTime() - 20_000);
    await insertMachine({ id: 'machine-host-fresh', hostname: 'pc-fresh-host', lastSeen: fresh });

    const wroteFresh = await ClassroomStorageMachines.touchMachineLastSeenByHostname(
      'pc-fresh-host',
      now
    );
    const wroteMissing = await ClassroomStorageMachines.touchMachineLastSeenByHostname(
      'missing-pc',
      now
    );

    assert.strictEqual(wroteFresh, false);
    assert.strictEqual(wroteMissing, false);
    assert.strictEqual((await readLastSeen('machine-host-fresh'))?.getTime(), fresh.getTime());
  });

  await test('refresh interval stays below the online threshold', () => {
    assert.ok(
      ClassroomStorageMachines.MACHINE_LAST_SEEN_REFRESH_MS <
        CLASSROOM_MACHINE_ONLINE_THRESHOLD_MINUTES * 60_000
    );
  });
});
