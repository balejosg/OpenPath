import assert from 'node:assert/strict';
import { describe, test } from 'node:test';

import type { SQL } from 'drizzle-orm';
import { PgDialect } from 'drizzle-orm/pg-core';

import type { DbExecutor } from '../src/executor.js';
import { MACHINE_HEALTH_WINDOW_MS, listMachineHealthSnapshots } from '../src/machine-health.js';

function capturingExecutor(result: unknown): {
  executor: Pick<DbExecutor, 'execute'>;
  queries: SQL[];
} {
  const queries: SQL[] = [];
  const executor = {
    execute: (query: SQL): Promise<unknown> => {
      queries.push(query);
      return Promise.resolve(result);
    },
  } as unknown as Pick<DbExecutor, 'execute'>;
  return { executor, queries };
}

void describe('machine health snapshots', () => {
  void test('uses a 15 minute window', () => {
    assert.equal(MACHINE_HEALTH_WINDOW_MS, 15 * 60 * 1000);
  });

  void test('does not query when there are no hostnames', async () => {
    const { executor, queries } = capturingExecutor({ rows: [] });

    assert.deepEqual(
      await listMachineHealthSnapshots(executor, {
        hostnames: [],
        now: new Date('2026-12-11T12:00:00Z'),
      }),
      new Map()
    );
    assert.deepEqual(
      await listMachineHealthSnapshots(executor, {
        hostnames: ['', ''],
        now: new Date('2026-12-11T12:00:00Z'),
      }),
      new Map()
    );
    assert.equal(queries.length, 0);
  });

  void test('queries the latest useful report with a single array parameter', async () => {
    const { executor, queries } = capturingExecutor({ rows: [] });
    const now = new Date('2026-12-11T12:00:00.000Z');

    await listMachineHealthSnapshots(executor, {
      hostnames: ['pc-b', '', 'pc-a', 'pc-b'],
      now,
    });

    assert.equal(queries.length, 1);
    const [query] = queries;
    assert.ok(query);
    const { sql: statement, params } = new PgDialect().sqlToQuery(query);
    const normalized = statement.replace(/\s+/g, ' ');
    assert.match(normalized, /SELECT DISTINCT ON \(hostname\)/);
    assert.match(normalized, /FROM health_reports/);
    assert.match(normalized, /hostname = ANY\(\$1::text\[\]\)/);
    assert.match(normalized, /reported_at > \$2/);
    assert.match(normalized, /status <> 'HEALTHY'/);
    assert.match(normalized, /actions IS NULL/);
    assert.match(normalized, /actions = ''/);
    assert.match(normalized, /actions = 'watchdog_ok'/);
    assert.match(normalized, /actions LIKE 'watchdog!_ok;%' ESCAPE '!'/);
    assert.match(normalized, /ORDER BY hostname DESC, reported_at DESC/);
    assert.deepEqual(params, [
      ['pc-b', 'pc-a'],
      new Date(now.getTime() - MACHINE_HEALTH_WINDOW_MS),
    ]);
  });

  void test('maps rows for both driver result shapes and normalizes columns', async () => {
    const rows = [
      {
        hostname: 'pc-a',
        status: 'HEALTHY',
        reason_codes: null,
        firewall_active: 1,
        dns_resolving: 0,
        reported_at: '2026-12-11T11:58:00.000Z',
      },
      {
        hostname: 'pc-b',
        status: 'DEGRADED',
        reason_codes: ['watchdog_stale'],
        firewall_active: null,
        dns_resolving: 1,
        reported_at: new Date('2026-12-11T11:57:00.000Z'),
      },
      {
        hostname: 'pc-c',
        status: 'TAMPERED',
        reason_codes: [],
        firewall_active: 2,
        dns_resolving: null,
        reported_at: '2026-12-11T11:56:00.000Z',
      },
    ];

    for (const result of [rows, { rows }]) {
      const { executor } = capturingExecutor(result);
      const snapshots = await listMachineHealthSnapshots(executor, {
        hostnames: ['pc-a', 'pc-b', 'pc-c'],
        now: new Date('2026-12-11T12:00:00Z'),
      });

      assert.equal(snapshots.size, 3);
      assert.deepEqual(snapshots.get('pc-a'), {
        status: 'HEALTHY',
        reasonCodes: [],
        firewallActive: true,
        dnsResolving: false,
        reportedAt: new Date('2026-12-11T11:58:00.000Z'),
      });
      assert.deepEqual(snapshots.get('pc-b'), {
        status: 'DEGRADED',
        reasonCodes: ['watchdog_stale'],
        firewallActive: null,
        dnsResolving: true,
        reportedAt: new Date('2026-12-11T11:57:00.000Z'),
      });
      assert.deepEqual(snapshots.get('pc-c'), {
        status: 'TAMPERED',
        reasonCodes: [],
        firewallActive: null,
        dnsResolving: null,
        reportedAt: new Date('2026-12-11T11:56:00.000Z'),
      });
    }
  });
});
