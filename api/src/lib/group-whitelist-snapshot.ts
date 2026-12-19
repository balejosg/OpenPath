import { sql } from 'drizzle-orm';

import { db } from '../db/index.js';
import type { RuleType } from './groups-storage-shared.js';
import { buildWhitelistEtag } from './server-assets.js';
import { getRows } from './utils.js';

export interface GroupWhitelistVersion {
  groupId: string;
  updatedAt: Date;
  enabled: boolean;
  rulesFingerprint: string;
}

export interface GroupWhitelistSnapshot {
  groupId: string;
  updatedAt: Date;
  enabled: boolean;
  content: string;
  etag: string;
}

export interface GroupWhitelistCacheStats {
  hits: number;
  misses: number;
  fills: number;
  entries: number;
}

const GROUP_WHITELIST_CACHE_MAX = ((): number => {
  const raw = process.env.OPENPATH_EXPORT_CACHE_MAX;
  if (!raw) return 5000;
  const parsed = Number.parseInt(raw, 10);
  return Number.isFinite(parsed) && parsed > 0 ? parsed : 5000;
})();

/**
 * Unordered fingerprint of the enabled rules of the group: rule count plus two
 * seeded sums of per-rule hashes. Sorting inside string_agg cost 4.2-5.4 ms
 * per query for 2,000 rules with the en_US collation; this form measured
 * 0.7-0.8 ms. It hashes each (type, value) pair independently, so row order
 * cannot change the result.
 *
 * `type` is a fixed enum whose values never contain chr(31), so it needs no
 * length prefix before the separator; the first chr(31) always ends the type.
 * A hash-sum collision can only be produced by someone who already edits that
 * group's rules, and it only affects that group.
 *
 * This same fragment is used by the version read and the fill read; if they
 * diverged, the cache would never hit.
 */
const rulesFingerprintSql = sql`(
  SELECT
    COALESCE(count(*), 0)::text || ':' ||
    COALESCE(sum(hashtextextended(r.type || chr(31) || r.value, 0)), 0)::text || ':' ||
    COALESCE(sum(hashtextextended(r.type || chr(31) || r.value, 1)), 0)::text
  FROM whitelist_rules r
  WHERE r.group_id = g.id AND r.enabled = 1
    AND (r.expires_at IS NULL OR r.expires_at > now())
)`;

interface VersionRow extends Record<string, unknown> {
  group_id: unknown;
  updated_at: unknown;
  enabled: unknown;
  rules_fingerprint: unknown;
}

interface FillRow extends VersionRow {
  type: unknown;
  value: unknown;
}

interface CacheEntry {
  key: string;
  snapshot: GroupWhitelistSnapshot;
}

const snapshotCache = new Map<string, CacheEntry>();
const inFlightFills = new Map<string, Promise<unknown>>();

let cacheHits = 0;
let cacheMisses = 0;
let cacheFills = 0;

function toDate(value: unknown): Date {
  if (value instanceof Date) return value;
  if (typeof value === 'string') return new Date(value);
  return new Date(0);
}

function toNumber(value: unknown): number {
  if (typeof value === 'number') return value;
  if (typeof value === 'string') return Number.parseInt(value, 10);
  return 0;
}

function toStringValue(value: unknown): string {
  return typeof value === 'string' ? value : '';
}

function buildCacheKey(version: GroupWhitelistVersion): string {
  return [
    version.groupId,
    version.updatedAt.toISOString(),
    version.enabled ? '1' : '0',
    version.rulesFingerprint,
  ].join('\u0000');
}

function storeSnapshot(version: GroupWhitelistVersion, snapshot: GroupWhitelistSnapshot): void {
  const key = buildCacheKey(version);
  snapshotCache.delete(version.groupId);
  snapshotCache.set(version.groupId, { key, snapshot });

  while (snapshotCache.size > GROUP_WHITELIST_CACHE_MAX) {
    const oldestKey = snapshotCache.keys().next().value;
    if (oldestKey === undefined) break;
    snapshotCache.delete(oldestKey);
  }
}

function readVersionRow(row: VersionRow): GroupWhitelistVersion {
  return {
    groupId: toStringValue(row.group_id),
    updatedAt: toDate(row.updated_at),
    enabled: toNumber(row.enabled) === 1,
    rulesFingerprint: toStringValue(row.rules_fingerprint),
  };
}

/**
 * Code shared with exportGroup. Sorting by value keeps the output independent
 * of the input order, matching getRulesByGroup.
 */
export function renderGroupWhitelist(input: {
  enabled: boolean;
  rules: readonly { type: RuleType; value: string; enabled: boolean }[];
}): string {
  if (!input.enabled) {
    return '#DESACTIVADO\n';
  }

  const rules = [...input.rules].sort((left, right) => left.value.localeCompare(right.value));
  let content = '';

  const sections: readonly { type: RuleType; header: string }[] = [
    { type: 'whitelist', header: '## WHITELIST' },
    { type: 'blocked_subdomain', header: '## BLOCKED-SUBDOMAINS' },
    { type: 'blocked_path', header: '## BLOCKED-PATHS' },
    { type: 'allowed_path', header: '## ALLOWED-PATHS' },
  ];

  for (const section of sections) {
    const values = rules.filter((rule) => rule.type === section.type && rule.enabled);
    if (values.length === 0) continue;

    content += `${section.header}\n`;
    for (const rule of values) {
      content += `${rule.value}\n`;
    }
    content += '\n';
  }

  return `${content.trim()}\n`;
}

export async function readGroupWhitelistVersion(
  groupId: string
): Promise<GroupWhitelistVersion | null> {
  const rows = getRows<VersionRow>(
    await db.execute(sql`
    SELECT
      g.id AS group_id,
      g.updated_at,
      g.enabled,
      ${rulesFingerprintSql} AS rules_fingerprint
    FROM whitelist_groups g
    WHERE g.id = ${groupId}
    LIMIT 1
  `)
  );

  const row = rows[0];
  return row === undefined ? null : readVersionRow(row);
}

/**
 * Fills the cache with one statement that returns the group version and its
 * enabled rules. The snapshot is stored with the version read by that same
 * statement, so stale content can never be filed under a newer key.
 */
async function fillGroupWhitelistSnapshot(groupId: string): Promise<GroupWhitelistSnapshot | null> {
  const rows = getRows<FillRow>(
    await db.execute(sql`
    WITH version AS MATERIALIZED (
      SELECT
        g.id AS group_id,
        g.updated_at,
        g.enabled,
        ${rulesFingerprintSql} AS rules_fingerprint
      FROM whitelist_groups g
      WHERE g.id = ${groupId}
    )
    SELECT
      version.group_id,
      version.updated_at,
      version.enabled,
      version.rules_fingerprint,
      r.type,
      r.value
    FROM version
    LEFT JOIN whitelist_rules r
      ON r.group_id = version.group_id AND r.enabled = 1
      AND (r.expires_at IS NULL OR r.expires_at > now())
    ORDER BY r.type, r.value
  `)
  );

  const first = rows[0];
  if (first === undefined) {
    snapshotCache.delete(groupId);
    return null;
  }

  const version = readVersionRow(first);
  const rules: { type: RuleType; value: string; enabled: boolean }[] = [];
  for (const row of rows) {
    if (typeof row.type !== 'string' || typeof row.value !== 'string') continue;
    rules.push({ type: row.type as RuleType, value: row.value, enabled: true });
  }

  const content = renderGroupWhitelist({ enabled: version.enabled, rules });
  const etag = buildWhitelistEtag({
    groupId: version.groupId,
    updatedAt: version.updatedAt,
    enabled: version.enabled,
    content,
  });
  const snapshot: GroupWhitelistSnapshot = {
    groupId: version.groupId,
    updatedAt: version.updatedAt,
    enabled: version.enabled,
    content,
    etag,
  };

  storeSnapshot(version, snapshot);
  cacheFills += 1;
  return snapshot;
}

/**
 * Deduplicates concurrent fills for the same cache key. The promise is
 * forgotten when the task finishes, whether it succeeds or fails, so a failed
 * fill leaves no poisoned entry behind.
 */
export function runSingleFlight<T>(key: string, task: () => Promise<T>): Promise<T> {
  const existing = inFlightFills.get(key);
  if (existing) {
    return existing as Promise<T>;
  }

  const promise = task().finally(() => {
    if (inFlightFills.get(key) === promise) {
      inFlightFills.delete(key);
    }
  });
  inFlightFills.set(key, promise);
  return promise;
}

export async function getGroupWhitelistSnapshot(
  groupId: string
): Promise<GroupWhitelistSnapshot | null> {
  const version = await readGroupWhitelistVersion(groupId);
  if (!version) {
    snapshotCache.delete(groupId);
    return null;
  }

  const key = buildCacheKey(version);
  const cached = snapshotCache.get(groupId);
  if (cached?.key === key) {
    cacheHits += 1;
    snapshotCache.delete(groupId);
    snapshotCache.set(groupId, cached);
    return cached.snapshot;
  }

  cacheMisses += 1;
  return runSingleFlight(key, () => fillGroupWhitelistSnapshot(groupId));
}

export function getGroupWhitelistCacheStats(): GroupWhitelistCacheStats {
  return {
    hits: cacheHits,
    misses: cacheMisses,
    fills: cacheFills,
    entries: snapshotCache.size,
  };
}

export function resetGroupWhitelistCacheForTests(): void {
  snapshotCache.clear();
  inFlightFills.clear();
  cacheHits = 0;
  cacheMisses = 0;
  cacheFills = 0;
}
