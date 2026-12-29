import { sql } from 'drizzle-orm';

import type { DbExecutor } from './executor.js';

export const MACHINE_HEALTH_WINDOW_MS = 15 * 60 * 1000;

export interface MachineHealthSnapshot {
  status: string;
  reasonCodes: string[];
  firewallActive: boolean | null;
  dnsResolving: boolean | null;
  reportedAt: Date;
}

export interface ListMachineHealthSnapshotsInput {
  hostnames: string[];
  now: Date;
}

interface MachineHealthRow {
  hostname: string | null;
  status: string | null;
  reason_codes: string[] | null;
  firewall_active: number | string | null;
  dns_resolving: number | string | null;
  reported_at: Date | string | null;
}

function toNullableBoolean(value: number | string | null | undefined): boolean | null {
  if (value === 1 || value === '1') return true;
  if (value === 0 || value === '0') return false;
  return null;
}

/**
 * Latest useful health report per hostname within the freshness window.
 * Reports whose actions are an update-only HEALTHY are skipped; a report is
 * useful when it is not HEALTHY or when it came from the watchdog (actions
 * empty, null or starting with watchdog_ok).
 */
export async function listMachineHealthSnapshots(
  executor: Pick<DbExecutor, 'execute'>,
  input: ListMachineHealthSnapshotsInput
): Promise<Map<string, MachineHealthSnapshot>> {
  const hostnames = [...new Set(input.hostnames.filter((hostname) => hostname.length > 0))];
  const result = new Map<string, MachineHealthSnapshot>();
  if (hostnames.length === 0) {
    return result;
  }

  const since = new Date(input.now.getTime() - MACHINE_HEALTH_WINDOW_MS);
  const raw = (await executor.execute(sql`
    SELECT DISTINCT ON (hostname)
      hostname,
      status,
      reason_codes,
      firewall_active,
      dns_resolving,
      reported_at
    FROM health_reports
    WHERE hostname = ANY(${sql.param(hostnames)}::text[])
      AND reported_at > ${since}
      AND (
        status <> 'HEALTHY'
        OR actions IS NULL
        OR actions = ''
        OR actions = 'watchdog_ok'
        OR actions LIKE 'watchdog!_ok;%' ESCAPE '!'
      )
    ORDER BY hostname DESC, reported_at DESC
  `)) as MachineHealthRow[] | { rows: MachineHealthRow[] };

  const rows = Array.isArray(raw) ? raw : raw.rows;
  for (const row of rows) {
    if (typeof row.hostname !== 'string' || row.hostname.length === 0) continue;
    if (typeof row.status !== 'string') continue;
    const reportedAt =
      row.reported_at instanceof Date ? row.reported_at : new Date(String(row.reported_at));
    if (!Number.isFinite(reportedAt.getTime())) continue;
    result.set(row.hostname, {
      status: row.status,
      reasonCodes: Array.isArray(row.reason_codes) ? row.reason_codes.map(String) : [],
      firewallActive: toNullableBoolean(row.firewall_active),
      dnsResolving: toNullableBoolean(row.dns_resolving),
      reportedAt,
    });
  }

  return result;
}
