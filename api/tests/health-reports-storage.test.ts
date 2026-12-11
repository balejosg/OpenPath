import assert from 'node:assert/strict';
import { after, before, beforeEach, describe, test } from 'node:test';

import { asc, eq, sql } from 'drizzle-orm';

import { db, healthReports, machines } from '../src/db/index.js';
import { resetDb } from './test-utils.js';

process.env.NODE_ENV = 'test';

const HealthReports = await import('../src/lib/health-reports.js');

type Report = Parameters<typeof HealthReports.saveHealthReport>[1];
type MachineRow = typeof machines.$inferSelect;

const T0 = new Date('2026-12-11T12:00:00.000Z');
const UPDATED_AT = new Date('2026-12-11T08:00:00.000Z');

function at(offsetMs: number): Date {
  return new Date(T0.getTime() + offsetMs);
}

function baseReport(overrides: Partial<Report> = {}): Report {
  return {
    status: 'HEALTHY',
    dnsmasqRunning: true,
    dnsResolving: true,
    firewallActive: null,
    whitelistAgeHours: null,
    captivePortalMode: null,
    failCount: 0,
    actions: '',
    reasonCodes: [],
    version: '4.2.1',
    healthReportFailStreak: null,
    ...overrides,
  };
}

async function insertMachine(
  params: {
    id?: string;
    hostname?: string;
    lastSeen?: Date | null;
    version?: string;
    configPosture?: Record<string, string> | null;
    firefoxRegistration?: MachineRow['firefoxRegistration'];
  } = {}
): Promise<MachineRow> {
  const [row] = await db
    .insert(machines)
    .values({
      id: params.id ?? 'machine-a',
      hostname: params.hostname ?? 'pc-a',
      lastSeen: params.lastSeen === undefined ? at(-30_000) : params.lastSeen,
      version: params.version ?? '4.2.1',
      configPosture: params.configPosture ?? null,
      firefoxRegistration: params.firefoxRegistration ?? null,
      updatedAt: UPDATED_AT,
    })
    .returning();
  assert.ok(row);
  return row;
}

async function readMachine(id: string): Promise<MachineRow> {
  const [row] = await db.select().from(machines).where(eq(machines.id, id));
  assert.ok(row);
  return row;
}

async function storedReports(hostname: string): Promise<(typeof healthReports.$inferSelect)[]> {
  return db
    .select()
    .from(healthReports)
    .where(eq(healthReports.hostname, hostname))
    .orderBy(asc(healthReports.reportedAt));
}

async function resetStorage(): Promise<void> {
  await resetDb();
  // resetDb leaves health_reports alone; these tests count its rows.
  await db.execute(sql`TRUNCATE TABLE health_reports`);
}

await describe('health report storage', async () => {
  before(resetStorage);
  beforeEach(resetStorage);
  after(resetStorage);

  await describe('machine row', async () => {
    await test('does not rewrite an unchanged machine with a fresh last_seen', async () => {
      const machine = await insertMachine({
        configPosture: { a: '1' },
        firefoxRegistration: { registered: 1, targetCount: 1 },
      });

      const result = await HealthReports.saveHealthReport(
        machine,
        baseReport({
          configPosture: { a: '1' },
          firefoxRegistration: { registered: 1, targetCount: 1 },
        }),
        T0
      );

      assert.equal(result.machineWritten, false);
      const stored = await readMachine(machine.id);
      assert.equal(stored.lastSeen?.getTime(), at(-30_000).getTime());
      assert.equal(stored.updatedAt?.getTime(), UPDATED_AT.getTime());
    });

    await test('touches only last_seen when it is stale', async () => {
      const machine = await insertMachine({ lastSeen: at(-61_000) });

      const result = await HealthReports.saveHealthReport(machine, baseReport(), T0);

      assert.equal(result.machineWritten, true);
      const stored = await readMachine(machine.id);
      assert.equal(stored.lastSeen?.getTime(), T0.getTime());
      assert.equal(stored.updatedAt?.getTime(), UPDATED_AT.getTime());
    });

    await test('writes a changed version, posture or registration at once', async () => {
      const cases: { name: string; report: Partial<Report>; check: (row: MachineRow) => void }[] = [
        {
          name: 'version',
          report: { version: '4.3.0' },
          check: (row): void => {
            assert.equal(row.version, '4.3.0');
          },
        },
        {
          name: 'posture',
          report: { configPosture: { a: '2' } },
          check: (row): void => {
            assert.deepEqual(row.configPosture, { a: '2' });
          },
        },
        {
          name: 'registration',
          report: { firefoxRegistration: { registered: 0, targetCount: 1 } },
          check: (row): void => {
            assert.deepEqual(row.firefoxRegistration, { registered: 0, targetCount: 1 });
          },
        },
      ];

      for (const [index, testCase] of cases.entries()) {
        const machine = await insertMachine({
          id: `machine-${String(index)}`,
          hostname: `pc-${String(index)}`,
          configPosture: { a: '1' },
          firefoxRegistration: { registered: 1, targetCount: 1 },
        });

        const result = await HealthReports.saveHealthReport(
          machine,
          baseReport(testCase.report),
          T0
        );

        assert.equal(result.machineWritten, true, testCase.name);
        const stored = await readMachine(machine.id);
        testCase.check(stored);
        assert.equal(stored.lastSeen?.getTime(), T0.getTime(), testCase.name);
        assert.equal(stored.updatedAt?.getTime(), T0.getTime(), testCase.name);
      }
    });

    await test('a report without posture or registration keeps the stored values', async () => {
      const machine = await insertMachine({
        configPosture: { a: '1' },
        firefoxRegistration: { registered: 1, targetCount: 1 },
      });

      const result = await HealthReports.saveHealthReport(machine, baseReport(), T0);

      assert.equal(result.machineWritten, false);
      const stored = await readMachine(machine.id);
      assert.deepEqual(stored.configPosture, { a: '1' });
      assert.deepEqual(stored.firefoxRegistration, { registered: 1, targetCount: 1 });
    });

    await test('posture with the same entries in another key order is unchanged', async () => {
      const machine = await insertMachine({ configPosture: { a: '1', b: '2' } });

      const result = await HealthReports.saveHealthReport(
        machine,
        baseReport({ configPosture: { b: '2', a: '1' } }),
        T0
      );

      assert.equal(result.machineWritten, false);
    });
  });

  await describe('report heartbeat', async () => {
    await test('identical report inside the heartbeat window is not stored', async () => {
      const machine = await insertMachine();

      const first = await HealthReports.saveHealthReport(machine, baseReport(), T0);
      const second = await HealthReports.saveHealthReport(machine, baseReport(), at(60_000));

      assert.equal(first.reportStored, true);
      assert.equal(second.reportStored, false);
      assert.equal((await storedReports('pc-a')).length, 1);
    });

    await test('identical report at the heartbeat boundary is stored', async () => {
      const machine = await insertMachine();

      await HealthReports.saveHealthReport(machine, baseReport(), T0);
      const second = await HealthReports.saveHealthReport(
        machine,
        baseReport(),
        at(HealthReports.HEALTH_REPORT_HEARTBEAT_MS)
      );

      assert.equal(second.reportStored, true);
      assert.equal((await storedReports('pc-a')).length, 2);
    });

    await test('every stored field change is stored at once', async () => {
      const base = baseReport({
        reasonCodes: ['a', 'b'],
        healthReportFailStreak: 3,
        whitelistAgeHours: 1,
        captivePortalMode: false,
      });
      const changes: [string, Partial<Report>][] = [
        ['status', { status: 'DEGRADED' }],
        ['dnsmasqRunning', { dnsmasqRunning: false }],
        ['dnsResolving', { dnsResolving: null }],
        ['firewallActive', { firewallActive: true }],
        ['whitelistAgeHours', { whitelistAgeHours: 2 }],
        ['captivePortalMode', { captivePortalMode: true }],
        ['healthReportFailStreak', { healthReportFailStreak: null }],
        ['failCount', { failCount: 1 }],
        ['actions', { actions: 'restart_dnsmasq' }],
        ['reasonCodes', { reasonCodes: ['b', 'a'] }],
        ['version', { version: '4.3.0' }],
      ];

      for (const [index, [name, change]] of changes.entries()) {
        const machine = await insertMachine({
          id: `machine-${String(index)}`,
          hostname: `pc-${String(index)}`,
        });

        await HealthReports.saveHealthReport(machine, base, T0);
        const changed = await HealthReports.saveHealthReport(
          machine,
          { ...base, ...change },
          at(60_000)
        );

        assert.equal(changed.reportStored, true, name);
        assert.equal((await storedReports(machine.hostname)).length, 2, name);
      }
    });

    await test('a return to the previous state is stored', async () => {
      const machine = await insertMachine();

      await HealthReports.saveHealthReport(machine, baseReport(), T0);
      await HealthReports.saveHealthReport(machine, baseReport({ status: 'DEGRADED' }), at(60_000));
      await HealthReports.saveHealthReport(machine, baseReport(), at(120_000));

      const rows = await storedReports('pc-a');
      assert.deepEqual(
        rows.map((row) => row.status),
        ['HEALTHY', 'DEGRADED', 'HEALTHY']
      );
    });

    await test('other hosts are independent', async () => {
      const first = await insertMachine();
      const second = await insertMachine({ id: 'machine-b', hostname: 'pc-b' });

      await HealthReports.saveHealthReport(first, baseReport(), T0);
      const result = await HealthReports.saveHealthReport(second, baseReport(), at(60_000));

      assert.equal(result.reportStored, true);
      assert.equal((await storedReports('pc-b')).length, 1);
    });

    await test('pruning still keeps the last 100 reports', async () => {
      const machine = await insertMachine();

      for (let i = 0; i < 101; i += 1) {
        await HealthReports.saveHealthReport(machine, baseReport({ failCount: i }), at(i * 60_000));
      }

      const rows = await storedReports('pc-a');
      assert.equal(rows.length, 100);
      assert.equal(rows[0]?.failCount, 1);
      assert.equal(rows[99]?.failCount, 100);
    });

    await test('heartbeat keeps the latest report younger than the stale threshold', () => {
      const reportIntervalMs = 60_000;
      assert.ok(
        HealthReports.HEALTH_REPORT_HEARTBEAT_MS + reportIntervalMs <
          HealthReports.HEALTH_REPORT_STALE_THRESHOLD_MINUTES * 60_000
      );
    });
  });
});
