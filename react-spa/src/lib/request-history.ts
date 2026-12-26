import type { DomainRequest } from '@openpath/api';
import { getBroaderBlockRuleBase } from '@openpath/shared/domain';
import type { ApprovalDuration, RequestAccess, RequestBlockCause } from '@openpath/shared/schemas';
import type { ProductT } from '../i18n/product-i18n';
import { formatMachineName } from './machine-name';
import { expiresAtMidnight, formatRuleExpiryTime } from './rules';
import { normalizeSearchTerm } from '../hooks/useNormalizedSearch';

export type HistoryAccessFilter = 'all' | 'with-access' | 'without-access';

/** Every reviewed request of one domain in one group. */
export interface HistoryRow {
  key: string;
  domain: string;
  groupId: string;
  /** The most recently resolved request; actions and the decision line come from it. */
  latest: DomainRequest;
  requests: DomainRequest[];
}

/** The server rejects more ids than this in one call. */
export const CLEAR_HISTORY_CHUNK_SIZE = 200;

export function getDecisionDate(request: DomainRequest): string {
  return request.resolvedAt ?? request.updatedAt;
}

const decisionTime = (request: DomainRequest) => new Date(getDecisionDate(request)).getTime();

export function buildHistoryRows(requests: readonly DomainRequest[]): HistoryRow[] {
  const rows = new Map<string, HistoryRow>();

  for (const request of requests) {
    if (request.status === 'pending') continue;

    const key = `${request.groupId}\n${request.domain.toLowerCase()}`;
    const row = rows.get(key);
    if (!row) {
      rows.set(key, {
        key,
        domain: request.domain,
        groupId: request.groupId,
        latest: request,
        requests: [request],
      });
      continue;
    }

    row.requests.push(request);
    if (decisionTime(request) > decisionTime(row.latest)) {
      row.latest = request;
      row.domain = request.domain;
    }
  }

  return [...rows.values()].sort((a, b) => decisionTime(b.latest) - decisionTime(a.latest));
}

export function getRequestIds(rows: readonly HistoryRow[]): string[] {
  return rows.flatMap((row) => row.requests.map((request) => request.id));
}

export function filterHistoryRows(
  rows: readonly HistoryRow[],
  search: string,
  access: HistoryAccessFilter
): HistoryRow[] {
  const term = normalizeSearchTerm(search);

  return rows.filter((row) => {
    if (access !== 'all') {
      // Without `access` (older API) nobody knows, so neither side claims the row.
      const state = row.latest.access?.state;
      if (state === undefined) return false;
      if ((state === 'allowed') !== (access === 'with-access')) return false;
    }

    return (
      !term ||
      normalizeSearchTerm(row.domain).includes(term) ||
      row.requests.some((request) =>
        normalizeSearchTerm(formatMachineName(request.machineHostname ?? '')).includes(term)
      )
    );
  });
}

/** Deciding rules that reach beyond the domain itself, broadest first. */
export function getBroaderRules(rules: readonly string[], domain: string): string[] {
  return rules.filter((rule) => getBroaderBlockRuleBase(rule, domain) !== null);
}

/** Other domains of the same group that are open thanks to any of `rules`. */
export function getRuleDependents(
  rows: readonly HistoryRow[],
  row: HistoryRow,
  rules: readonly string[]
): string[] {
  return rows
    .filter(
      (other) =>
        other.key !== row.key &&
        other.groupId === row.groupId &&
        other.latest.access?.state === 'allowed' &&
        other.latest.access.rules.some((rule) => rules.includes(rule))
    )
    .map((other) => other.domain);
}

/** Block cause the approve dialog needs, as things stand now rather than when requested. */
export function getAccessBlockCause(
  access: RequestAccess | undefined
): RequestBlockCause | undefined {
  const rule = access?.state === 'blocked' ? access.rules[0] : undefined;
  return rule === undefined ? undefined : { kind: 'blocked_by_rule', matchedRule: rule };
}

/** Duration option that matches the access in force, to preselect it. */
export function getCurrentDuration(
  access: RequestAccess,
  classDurationAvailable: boolean
): ApprovalDuration {
  if (access.untilClassEnds && classDurationAvailable) return 'class';
  if (access.expiresAt === null) return 'permanent';
  return expiresAtMidnight(access.expiresAt) ? 'end_of_day' : '1h';
}

export function getAccessLabel(access: RequestAccess, t: ProductT): string {
  switch (access.state) {
    case 'none':
      return t('domainRequests.history.access.none');
    case 'blocked':
      return t('domainRequests.cause.blockedByRule', { rule: access.rules[0] ?? '' });
    case 'allowed':
      if (access.untilClassEnds) return t('domainRequests.history.access.untilClass');
      if (access.expiresAt === null) return t('domainRequests.history.access.allowed');
      return expiresAtMidnight(access.expiresAt)
        ? t('domainRequests.history.access.todayOnly')
        : t('domainRequests.history.access.until', {
            time: formatRuleExpiryTime(access.expiresAt),
          });
  }
}

export function toChunks<T>(items: readonly T[], size: number): T[][] {
  const chunks: T[][] = [];
  for (let start = 0; start < items.length; start += size) {
    chunks.push(items.slice(start, start + size));
  }
  return chunks;
}
