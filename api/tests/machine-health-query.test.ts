import assert from 'node:assert/strict';
import { after, before, beforeEach, describe, test } from 'node:test';

import { sql } from 'drizzle-orm';

process.env.NODE_ENV = 'test';

const { db, healthReports } = await import('../src/db/index.js');
const { listMachineHealthSnapshots } = await import('@openpath/domain-db/machine-health');
const { resetDb } = await import('./test-utils.js');

type NewReport = typeof healthReports.$inferInsert;

const NOW = new Date('2026-12-11T12:00:00.000Z');

function at(offsetMs: number): Date {
  return new Date(NOW.getTime() + offsetMs);
}

function report(overrides: Partial<NewReport> & { hostname: string }): NewReport {
  return {
    status: 'HEALTHY',
    actions: 'watchdog_ok',
    reasonCodes: [],
    firewallActive: 1,
    dnsResolving: 1,
    reportedAt: NOW,
    ...overrides,
  };
}

async function insertReports(rows: NewReport[]): Promise<void> {
  await db.insert(healthReports).values(rows);
}

function countingExecutor(): {
  execute: (...args: Parameters<typeof db.execute>) => ReturnType<typeof db.execute>;
  count: () => number;
} {
  let calls = 0;
  return {
    execute: (...args: Parameters<typeof db.execute>): ReturnType<typeof db.execute> => {
      calls += 1;
      return db.execute(...args);
    },
    count: () => calls,
  };
}

async function clearHealthReports(): Promise<void> {
  await db.execute(sql`TRUNCATE TABLE health_reports`);
}

await describe('machine health query', async () => {
  before(async () => {
    await resetDb();
  });

  beforeEach(async () => {
    await clearHealthReports();
  });

  after(async () => {
    await clearHealthReports();
    await resetDb();
  });

  await test('skips update-only HEALTHY reports and keeps the last watchdog report', async () => {
    await insertReports([
      report({
        hostname: 'pc-a',
        status: 'DEGRADED',
        actions: 'watchdog_ok',
        reasonCodes: ['dns_failed'],
        reportedAt: at(-10 * 60 * 1000),
      }),
      report({
        hostname: 'pc-a',
        status: 'HEALTHY',
        actions: 'not_modified',
        reportedAt: at(-9 * 60 * 1000),
      }),
    ]);

    const snapshots = await listMachineHealthSnapshots(
      { execute: db.execute.bind(db) },
      {
        hostnames: ['pc-a'],
        now: NOW,
      }
    );

    const snapshot = snapshots.get('pc-a');
    assert.ok(snapshot);
    assert.equal(snapshot.status, 'DEGRADED');
    assert.deepEqual(snapshot.reasonCodes, ['dns_failed']);
    assert.equal(snapshot.reportedAt.getTime(), at(-10 * 60 * 1000).getTime());
  });

  await test('omits machines with only HEALTHY update reports', async () => {
    await insertReports([
      report({ hostname: 'pc-update', actions: 'update' }),
      report({ hostname: 'pc-not-modified', actions: 'not_modified' }),
      report({ hostname: 'pc-update-suffix', actions: 'update; files' }),
      report({ hostname: 'pc-not-modified-suffix', actions: 'not_modified; x' }),
    ]);

    const snapshots = await listMachineHealthSnapshots(
      { execute: db.execute.bind(db) },
      {
        hostnames: ['pc-update', 'pc-not-modified', 'pc-update-suffix', 'pc-not-modified-suffix'],
        now: NOW,
      }
    );

    assert.equal(snapshots.size, 0);
  });

  await test('keeps HEALTHY watchdog reports and drops lookalike actions', async () => {
    await insertReports([
      report({ hostname: 'pc-watchdog', actions: 'watchdog_ok' }),
      report({ hostname: 'pc-watchdog-suffix', actions: 'watchdog_ok; extra' }),
      report({ hostname: 'pc-empty', actions: '' }),
      report({ hostname: 'pc-null', actions: null }),
      report({ hostname: 'pc-watchdog-x', actions: 'watchdog_ok_x' }),
      report({ hostname: 'pc-watchdogX', actions: 'watchdogXok; extra' }),
    ]);

    const snapshots = await listMachineHealthSnapshots(
      { execute: db.execute.bind(db) },
      {
        hostnames: [
          'pc-watchdog',
          'pc-watchdog-suffix',
          'pc-empty',
          'pc-null',
          'pc-watchdog-x',
          'pc-watchdogX',
        ],
        now: NOW,
      }
    );

    assert.deepEqual([...snapshots.keys()].sort(), [
      'pc-empty',
      'pc-null',
      'pc-watchdog',
      'pc-watchdog-suffix',
    ]);
    assert.equal(snapshots.get('pc-watchdog')?.status, 'HEALTHY');
  });

  await test('maps firewall and DNS flags to true, false and null', async () => {
    await insertReports([
      report({ hostname: 'pc-true', firewallActive: 1, dnsResolving: 1 }),
      report({ hostname: 'pc-false', firewallActive: 0, dnsResolving: 0 }),
      report({ hostname: 'pc-null', firewallActive: null, dnsResolving: null }),
    ]);

    const snapshots = await listMachineHealthSnapshots(
      { execute: db.execute.bind(db) },
      {
        hostnames: ['pc-true', 'pc-false', 'pc-null'],
        now: NOW,
      }
    );

    assert.equal(snapshots.get('pc-true')?.firewallActive, true);
    assert.equal(snapshots.get('pc-true')?.dnsResolving, true);
    assert.equal(snapshots.get('pc-false')?.firewallActive, false);
    assert.equal(snapshots.get('pc-false')?.dnsResolving, false);
    assert.equal(snapshots.get('pc-null')?.firewallActive, null);
    assert.equal(snapshots.get('pc-null')?.dnsResolving, null);
  });

  await test('picks the newest useful report in either order', async () => {
    await insertReports([
      report({
        hostname: 'pc-older-degraded',
        status: 'DEGRADED',
        actions: 'watchdog_ok',
        reportedAt: at(-10 * 60 * 1000),
      }),
      report({
        hostname: 'pc-older-degraded',
        status: 'HEALTHY',
        actions: 'watchdog_ok',
        reportedAt: at(-9 * 60 * 1000),
      }),
      report({
        hostname: 'pc-older-watchdog',
        status: 'HEALTHY',
        actions: 'watchdog_ok',
        reportedAt: at(-10 * 60 * 1000),
      }),
      report({
        hostname: 'pc-older-watchdog',
        status: 'DEGRADED',
        actions: 'watchdog_ok',
        reportedAt: at(-9 * 60 * 1000),
      }),
    ]);

    const snapshots = await listMachineHealthSnapshots(
      { execute: db.execute.bind(db) },
      {
        hostnames: ['pc-older-degraded', 'pc-older-watchdog'],
        now: NOW,
      }
    );

    assert.equal(snapshots.get('pc-older-degraded')?.status, 'HEALTHY');
    assert.equal(
      snapshots.get('pc-older-degraded')?.reportedAt.getTime(),
      at(-9 * 60 * 1000).getTime()
    );
    assert.equal(snapshots.get('pc-older-watchdog')?.status, 'DEGRADED');
    assert.equal(
      snapshots.get('pc-older-watchdog')?.reportedAt.getTime(),
      at(-9 * 60 * 1000).getTime()
    );
  });

  await test('limits reports to the last 15 minutes', async () => {
    await insertReports([
      report({
        hostname: 'pc-too-old',
        status: 'DEGRADED',
        reportedAt: at(-15 * 60 * 1000 - 1000),
      }),
      report({
        hostname: 'pc-recent',
        status: 'DEGRADED',
        reportedAt: at(-14 * 60 * 1000 - 59 * 1000),
      }),
    ]);

    const snapshots = await listMachineHealthSnapshots(
      { execute: db.execute.bind(db) },
      {
        hostnames: ['pc-too-old', 'pc-recent'],
        now: NOW,
      }
    );

    assert.equal(snapshots.has('pc-too-old'), false);
    assert.equal(snapshots.has('pc-recent'), true);
  });

  await test('reads null reason codes as an empty list', async () => {
    await insertReports([
      report({ hostname: 'pc-null-codes', status: 'DEGRADED', reasonCodes: null }),
    ]);

    const snapshots = await listMachineHealthSnapshots(
      { execute: db.execute.bind(db) },
      {
        hostnames: ['pc-null-codes'],
        now: NOW,
      }
    );

    assert.deepEqual(snapshots.get('pc-null-codes')?.reasonCodes, []);
  });

  await test('fetches 60 machines in one query and ignores unlisted machines', async () => {
    const hostnames = Array.from({ length: 60 }, (_, index) => `pc-${String(index)}`);
    await insertReports([
      ...hostnames.map((hostname) =>
        report({ hostname, status: 'DEGRADED', actions: 'watchdog_ok' })
      ),
      report({ hostname: 'pc-foreign', status: 'DEGRADED', actions: 'watchdog_ok' }),
    ]);

    const executor = countingExecutor();
    const snapshots = await listMachineHealthSnapshots(executor, {
      hostnames: [...hostnames, '', hostnames[0] ?? ''],
      now: NOW,
    });

    assert.equal(executor.count(), 1);
    assert.equal(snapshots.size, 60);
    assert.equal(snapshots.has('pc-foreign'), false);
  });
});
