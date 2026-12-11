/**
 * OpenPath - Strict Internet Access Control
 * Copyright (C) 2025 OpenPath Authors
 *
 * Health Reports Module
 * Handles endpoint agent health status reporting
 * Storage: PostgreSQL via Drizzle ORM
 */

import { eq, desc, sql } from 'drizzle-orm';
import { db } from '../db/index.js';
import { healthReports, machines } from '../db/schema.js';
import { normalizeHealthActions, normalizeHealthStatus } from './health-status.js';
import { touchMachineLastSeen } from './classroom-storage-machines.js';
import type { DBMachine } from './classroom-storage-shared.js';
import { getRows } from './utils.js';

// =============================================================================
// Types
// =============================================================================

export interface HealthReport {
  timestamp: string;
  status: string;
  dnsmasqRunning: boolean | null;
  dnsResolving: boolean | null;
  firewallActive: boolean | null;
  whitelistAgeHours: number | null;
  captivePortalMode: boolean | null;
  failCount: number;
  actions: string;
  reasonCodes?: string[] | null;
  version: string;
  configPosture?: Record<string, string> | null;
  healthReportFailStreak?: number | null;
  firefoxRegistration?: { registered: number; targetCount: number; lastCheckedAt?: string } | null;
}

export interface HostData {
  reports: HealthReport[];
  lastSeen: string | null;
  currentStatus: string | null;
  version?: string;
}

export interface ReportsData {
  hosts: Record<string, HostData>;
  lastUpdated: string | null;
}

// =============================================================================
// Constants
// =============================================================================

const MAX_REPORTS_PER_HOST = 100;

/**
 * An unchanged report is stored again only once this much time has passed
 * since the host's latest stored report. Any change is stored at once.
 */
export const HEALTH_REPORT_HEARTBEAT_MS = 5 * 60_000;

/** Default age after which `getAlerts` reports a host as stale. */
export const HEALTH_REPORT_STALE_THRESHOLD_MINUTES = 10;

// =============================================================================
// Storage Functions (Postgres)
// =============================================================================

export type HealthReportMachine = Pick<
  DBMachine,
  'id' | 'hostname' | 'lastSeen' | 'version' | 'configPosture' | 'firefoxRegistration'
>;

export interface HealthReportWriteResult {
  reportStored: boolean;
  machineWritten: boolean;
}

function toFlag(value: boolean | null | undefined): number | null {
  if (value === null || value === undefined) return null;
  return value ? 1 : 0;
}

function samePosture(
  stored: Record<string, string> | null,
  reported: Record<string, string>
): boolean {
  if (!stored) return false;
  const storedKeys = Object.keys(stored);
  const reportedKeys = Object.keys(reported);
  return (
    storedKeys.length === reportedKeys.length &&
    reportedKeys.every((key) => Object.hasOwn(stored, key) && stored[key] === reported[key])
  );
}

function sameRegistration(
  stored: HealthReportMachine['firefoxRegistration'],
  reported: NonNullable<HealthReport['firefoxRegistration']>
): boolean {
  return (
    stored !== null &&
    stored.registered === reported.registered &&
    stored.targetCount === reported.targetCount &&
    stored.lastCheckedAt === reported.lastCheckedAt
  );
}

/**
 * Inserts the report unless the host's latest stored report has the same
 * stored values and is younger than the heartbeat. One statement, so the
 * decision and the insert see the same latest row.
 */
async function insertReportIfChanged(
  hostname: string,
  reportData: Omit<HealthReport, 'timestamp'>,
  now: Date
): Promise<boolean> {
  const normalized = normalizeHealthStatus(reportData.status);
  const actions = normalizeHealthActions(reportData.actions, normalized);
  const dnsmasqRunning = toFlag(reportData.dnsmasqRunning);
  const dnsResolving = toFlag(reportData.dnsResolving);
  const firewallActive = toFlag(reportData.firewallActive);
  const whitelistAgeHours = reportData.whitelistAgeHours ?? null;
  const captivePortalMode = toFlag(reportData.captivePortalMode);
  const failStreak = reportData.healthReportFailStreak ?? null;
  // One array parameter: a bare array would expand into a value list.
  const reasonCodesParam = sql.param(reportData.reasonCodes ?? []);
  const heartbeatCutoff = new Date(now.getTime() - HEALTH_REPORT_HEARTBEAT_MS);

  const inserted = getRows<{ id: string }>(
    await db.execute(sql`
    INSERT INTO health_reports (
      hostname, status, dnsmasq_running, dns_resolving, firewall_active,
      whitelist_age_hours, captive_portal_mode, health_report_fail_streak,
      fail_count, actions, reason_codes, version, reported_at
    )
    SELECT
      ${hostname}::varchar, ${normalized.status}::varchar, ${dnsmasqRunning}::integer,
      ${dnsResolving}::integer, ${firewallActive}::integer, ${whitelistAgeHours}::integer,
      ${captivePortalMode}::integer, ${failStreak}::integer, ${reportData.failCount}::integer,
      ${actions}::text, ${reasonCodesParam}::text[], ${reportData.version}::varchar,
      ${now}::timestamptz
    WHERE NOT EXISTS (
      SELECT 1
      FROM (
        SELECT *
        FROM health_reports
        WHERE hostname = ${hostname}
        ORDER BY reported_at DESC
        LIMIT 1
      ) latest
      WHERE latest.reported_at > ${heartbeatCutoff}::timestamptz
        AND latest.status IS NOT DISTINCT FROM ${normalized.status}::varchar
        AND latest.dnsmasq_running IS NOT DISTINCT FROM ${dnsmasqRunning}::integer
        AND latest.dns_resolving IS NOT DISTINCT FROM ${dnsResolving}::integer
        AND latest.firewall_active IS NOT DISTINCT FROM ${firewallActive}::integer
        AND latest.whitelist_age_hours IS NOT DISTINCT FROM ${whitelistAgeHours}::integer
        AND latest.captive_portal_mode IS NOT DISTINCT FROM ${captivePortalMode}::integer
        AND latest.health_report_fail_streak IS NOT DISTINCT FROM ${failStreak}::integer
        AND latest.fail_count IS NOT DISTINCT FROM ${reportData.failCount}::integer
        AND latest.actions IS NOT DISTINCT FROM ${actions}::text
        AND latest.reason_codes IS NOT DISTINCT FROM ${reasonCodesParam}::text[]
        AND latest.version IS NOT DISTINCT FROM ${reportData.version}::varchar
    )
    RETURNING id
  `)
  );

  return inserted.length > 0;
}

/**
 * Rewrites the machine row only when a reported value changed; otherwise only
 * refreshes `last_seen` under the shared refresh interval. Posture and
 * registration are latest-wins, but only when the agent reported them: an
 * old agent that omits them must not wipe the stored state.
 */
async function writeMachineIfChanged(
  machine: HealthReportMachine,
  reportData: Omit<HealthReport, 'timestamp'>,
  now: Date
): Promise<boolean> {
  const changes: Partial<Pick<DBMachine, 'version' | 'configPosture' | 'firefoxRegistration'>> = {};
  if (reportData.version && reportData.version !== machine.version) {
    changes.version = reportData.version;
  }
  if (reportData.configPosture && !samePosture(machine.configPosture, reportData.configPosture)) {
    changes.configPosture = reportData.configPosture;
  }
  if (
    reportData.firefoxRegistration &&
    !sameRegistration(machine.firefoxRegistration, reportData.firefoxRegistration)
  ) {
    changes.firefoxRegistration = reportData.firefoxRegistration;
  }

  if (Object.keys(changes).length === 0) {
    return touchMachineLastSeen(machine, now);
  }

  await db
    .update(machines)
    .set({ ...changes, lastSeen: now, updatedAt: now })
    .where(eq(machines.id, machine.id));
  return true;
}

async function pruneReports(hostname: string): Promise<void> {
  // Keep only MAX_REPORTS_PER_HOST per host: find the oldest reportedAt to
  // keep and delete anything older.
  const reportsToKeep = await db
    .select({ reportedAt: healthReports.reportedAt })
    .from(healthReports)
    .where(eq(healthReports.hostname, hostname))
    .orderBy(desc(healthReports.reportedAt))
    .limit(MAX_REPORTS_PER_HOST);

  if (reportsToKeep.length < MAX_REPORTS_PER_HOST) return;

  const oldestReportedAtToKeep = reportsToKeep[reportsToKeep.length - 1]?.reportedAt;
  if (oldestReportedAtToKeep) {
    await db
      .delete(healthReports)
      .where(
        sql`${healthReports.hostname} = ${hostname} AND ${healthReports.reportedAt} < ${oldestReportedAtToKeep}`
      );
  }
}

/**
 * Stores a health report from an authenticated machine. The latest stored
 * report of each host stays its current state: changes are stored at once,
 * an unchanged state at most once per heartbeat.
 */
export async function saveHealthReport(
  machine: HealthReportMachine,
  reportData: Omit<HealthReport, 'timestamp'>,
  now: Date = new Date()
): Promise<HealthReportWriteResult> {
  const reportStored = await insertReportIfChanged(machine.hostname, reportData, now);
  const machineWritten = await writeMachineIfChanged(machine, reportData, now);
  if (reportStored) {
    await pruneReports(machine.hostname);
  }
  return { reportStored, machineWritten };
}

export async function getAllReports(): Promise<ReportsData> {
  const reports = await db.select().from(healthReports).orderBy(desc(healthReports.reportedAt));

  // Group reports by hostname
  const hosts: Record<string, HostData> = {};
  let latestTimestamp: Date | null = null;

  for (const report of reports) {
    let host = hosts[report.hostname];
    if (!host) {
      host = {
        reports: [],
        lastSeen: null,
        currentStatus: null,
      };
      hosts[report.hostname] = host;
    }

    const timestamp = report.reportedAt?.toISOString() ?? new Date().toISOString();

    // First report for this host is the most recent (due to ordering)
    if (host.reports.length === 0) {
      host.lastSeen = timestamp;
      host.currentStatus = normalizeHealthStatus(report.status).status;
      if (report.version) {
        host.version = report.version;
      }
    }

    host.reports.push({
      timestamp,
      status: normalizeHealthStatus(report.status).status,
      dnsmasqRunning: report.dnsmasqRunning === null ? null : report.dnsmasqRunning === 1,
      dnsResolving: report.dnsResolving === null ? null : report.dnsResolving === 1,
      firewallActive: report.firewallActive === null ? null : report.firewallActive === 1,
      whitelistAgeHours: report.whitelistAgeHours ?? null,
      captivePortalMode: report.captivePortalMode === null ? null : report.captivePortalMode === 1,
      failCount: report.failCount ?? 0,
      healthReportFailStreak: report.healthReportFailStreak ?? null,
      actions: report.actions ?? '',
      reasonCodes: report.reasonCodes ?? [],
      version: report.version ?? '',
    });

    // Track overall latest timestamp
    if (report.reportedAt && (!latestTimestamp || report.reportedAt > latestTimestamp)) {
      latestTimestamp = report.reportedAt;
    }
  }

  return {
    hosts,
    lastUpdated: latestTimestamp?.toISOString() ?? null,
  };
}

export async function getHostReports(hostname: string): Promise<HostData | null> {
  const reports = await db
    .select()
    .from(healthReports)
    .where(eq(healthReports.hostname, hostname))
    .orderBy(desc(healthReports.reportedAt))
    .limit(MAX_REPORTS_PER_HOST);

  if (reports.length === 0) {
    return null;
  }

  const firstReport = reports[0];
  const currentStatus = firstReport ? normalizeHealthStatus(firstReport.status).status : null;
  const hostData: HostData = {
    reports: reports.map((report) => ({
      timestamp: report.reportedAt?.toISOString() ?? new Date().toISOString(),
      status: normalizeHealthStatus(report.status).status,
      dnsmasqRunning: report.dnsmasqRunning === null ? null : report.dnsmasqRunning === 1,
      dnsResolving: report.dnsResolving === null ? null : report.dnsResolving === 1,
      firewallActive: report.firewallActive === null ? null : report.firewallActive === 1,
      whitelistAgeHours: report.whitelistAgeHours ?? null,
      captivePortalMode: report.captivePortalMode === null ? null : report.captivePortalMode === 1,
      failCount: report.failCount ?? 0,
      healthReportFailStreak: report.healthReportFailStreak ?? null,
      actions: report.actions ?? '',
      reasonCodes: report.reasonCodes ?? [],
      version: report.version ?? '',
    })),
    lastSeen: firstReport?.reportedAt?.toISOString() ?? null,
    currentStatus,
  };

  if (firstReport?.version) {
    hostData.version = firstReport.version;
  }

  return hostData;
}
