import { randomUUID } from 'node:crypto';
import { and, eq, inArray, ne, sql } from 'drizzle-orm';
import { getLocalAccessRule, normalizeRequestHost } from '@openpath/shared/domain';
import type { RequestAccess, RequestAccessUndo, RevokeAccessMode } from '@openpath/shared/schemas';
import type { DbExecutor } from './executor.js';
import { requests, whitelistRules } from './schema.js';
import type { TemporaryApprovalBounds } from './temporary-approval.js';
import {
  deleteBlockedRulesByValue,
  enableWhitelistRuleByValue,
  expireWhitelistRules,
  getWhitelistRulesByGroup,
  insertWhitelistRuleIfAbsent,
  removedRuleColumns,
  toRemovedRule,
  WhitelistRuleError,
  type WhitelistRuleRow,
} from './whitelist-rules.js';
import { withReason } from '@openpath/shared/request-log';

// Actions on requests that were already reviewed. The request row records the last
// decision; whether the domain is open right now only follows from the group's rules,
// because approvals expire and rules are edited outside the request.

export type AccessRuleRow = Pick<
  WhitelistRuleRow,
  'type' | 'value' | 'enabled' | 'expiresAt' | 'boundGroupSource'
>;

interface ReviewedRequestInput {
  requestId: string;
  groupId: string;
  domain: string;
  resolvedBy: string;
  now: Date;
}

/** Whether a rule reaches `host`: the rule's own domain and everything below it. */
export function ruleReachesHost(host: string, rule: string): boolean {
  const base = ruleBase(rule.toLowerCase());
  return host === base || host.endsWith(`.${base}`);
}

function ruleBase(rule: string): string {
  return rule.startsWith('*.') ? rule.slice(2) : rule;
}

function broadestFirst(left: { value: string }, right: { value: string }): number {
  const byBase = ruleBase(left.value).length - ruleBase(right.value).length;
  if (byBase !== 0) return byBase;
  return Number(right.value.startsWith('*.')) - Number(left.value.startsWith('*.'));
}

function isInForce(rule: Pick<AccessRuleRow, 'enabled' | 'expiresAt'>, now: Date): boolean {
  return rule.enabled === 1 && (rule.expiresAt === null || rule.expiresAt > now);
}

function selectRulesInForce<T extends AccessRuleRow>(
  rules: readonly T[],
  type: 'whitelist' | 'blocked_subdomain',
  host: string,
  now: Date
): T[] {
  return rules
    .filter(
      (rule) => rule.type === type && isInForce(rule, now) && ruleReachesHost(host, rule.value)
    )
    .sort(broadestFirst);
}

export function evaluateRequestAccess(
  domain: string,
  rules: readonly AccessRuleRow[],
  now: Date
): RequestAccess {
  const host = normalizeRequestHost(domain);

  const blocking = selectRulesInForce(rules, 'blocked_subdomain', host, now);
  if (blocking.length > 0) {
    return {
      state: 'blocked',
      rules: blocking.map((rule) => rule.value),
      expiresAt: null,
      untilClassEnds: false,
    };
  }

  const allowing = selectRulesInForce(rules, 'whitelist', host, now);
  if (allowing.length === 0) {
    return { state: 'none', rules: [], expiresAt: null, untilClassEnds: false };
  }

  // The access lasts as long as the rule that lasts longest.
  let last: AccessRuleRow | null = null;
  for (const rule of allowing) {
    if (rule.expiresAt === null) {
      last = null;
      break;
    }
    if (last?.expiresAt == null || rule.expiresAt > last.expiresAt) {
      last = rule;
    }
  }

  return {
    state: 'allowed',
    rules: allowing.map((rule) => rule.value),
    expiresAt: last?.expiresAt?.toISOString() ?? null,
    untilClassEnds: last !== null && last.boundGroupSource !== null,
  };
}

/** Current access of many requests, reading each group's rules once. */
export async function getRequestAccesses(
  executor: DbExecutor,
  reviewed: readonly { id: string; groupId: string; domain: string }[],
  now: Date
): Promise<Map<string, RequestAccess>> {
  const rulesByGroup = new Map<string, WhitelistRuleRow[]>();
  const accesses = new Map<string, RequestAccess>();

  for (const request of reviewed) {
    let rules = rulesByGroup.get(request.groupId);
    if (!rules) {
      rules = await getWhitelistRulesByGroup(executor, request.groupId, { enabled: true });
      rulesByGroup.set(request.groupId, rules);
    }
    accesses.set(request.id, evaluateRequestAccess(request.domain, rules, now));
  }

  return accesses;
}

/**
 * Rules that open the domain now, locked so that the expiry sweep or another
 * reviewer cannot change them halfway through.
 */
async function lockAllowingRules(
  executor: DbExecutor,
  input: ReviewedRequestInput
): Promise<WhitelistRuleRow[]> {
  const rules = await executor
    .select()
    .from(whitelistRules)
    .where(and(eq(whitelistRules.groupId, input.groupId), eq(whitelistRules.enabled, 1)))
    .for('update');

  const access = evaluateRequestAccess(input.domain, rules, input.now);
  if (access.state !== 'allowed') {
    throw withReason(
      new WhitelistRuleError('CONFLICT', 'The domain is no longer allowed'),
      'access_no_longer_allowed'
    );
  }

  return selectRulesInForce(rules, 'whitelist', normalizeRequestHost(input.domain), input.now);
}

/** Record a new decision on a reviewed request. Pending requests go through the review flow. */
async function recordDecision(
  executor: DbExecutor,
  input: ReviewedRequestInput,
  status: 'approved' | 'rejected',
  note: string
): Promise<void> {
  const updated = await executor
    .update(requests)
    .set({
      status,
      resolvedBy: input.resolvedBy,
      resolvedAt: input.now,
      updatedAt: input.now,
      resolutionNote: note,
    })
    .where(and(eq(requests.id, input.requestId), ne(requests.status, 'pending')))
    .returning({ id: requests.id });

  if (updated.length === 0) {
    throw withReason(
      new WhitelistRuleError('CONFLICT', 'The request has not been reviewed'),
      'request_still_pending'
    );
  }
}

/**
 * Close a domain that the group's rules allow. `remove_rules` ends every rule that opens
 * it, which also closes whatever else those rules opened; `block_host` keeps them and
 * blocks only this host.
 */
export async function revokeRequestAccess(
  executor: DbExecutor,
  input: ReviewedRequestInput & { mode: RevokeAccessMode }
): Promise<RequestAccessUndo> {
  const allowing = await lockAllowingRules(executor, input);

  if (input.mode === 'block_host') {
    const host = normalizeRequestHost(input.domain);
    if (getLocalAccessRule(host) !== null) {
      throw withReason(
        new WhitelistRuleError('BAD_REQUEST', 'Local access can only be removed'),
        'local_access_only_removable'
      );
    }

    const blocked = await insertWhitelistRuleIfAbsent(executor, {
      groupId: input.groupId,
      type: 'blocked_subdomain',
      value: host,
    });
    const blockWasDisabled =
      !blocked.created &&
      (await enableWhitelistRuleByValue(executor, {
        groupId: input.groupId,
        type: 'blocked_subdomain',
        value: host,
      }));
    await recordDecision(executor, input, 'rejected', `Blocked only ${host}`);
    return { removedRules: [], blockedHost: host, blockWasDisabled };
  }

  // A rule that was disabled before its temporary approval goes back to being disabled.
  const toDisable = allowing.flatMap((rule) =>
    rule.restoreDisabled && rule.expiresAt !== null ? [{ ...rule, expiresAt: rule.expiresAt }] : []
  );
  await expireWhitelistRules(executor, toDisable);
  const toDelete = allowing.filter((rule) => !rule.restoreDisabled);
  if (toDelete.length > 0) {
    await executor.delete(whitelistRules).where(
      inArray(
        whitelistRules.id,
        toDelete.map((rule) => rule.id)
      )
    );
  }
  await recordDecision(
    executor,
    input,
    'rejected',
    `Access removed (${allowing.map((rule) => rule.value).join(', ')})`
  );

  return {
    removedRules: allowing.map(toRemovedRule),
    blockedHost: null,
    blockWasDisabled: false,
  };
}

async function disableBlockingRule(
  executor: DbExecutor,
  groupId: string,
  host: string
): Promise<boolean> {
  const disabled = await executor
    .update(whitelistRules)
    .set({ enabled: 0 })
    .where(
      and(
        eq(whitelistRules.groupId, groupId),
        eq(whitelistRules.type, 'blocked_subdomain'),
        eq(whitelistRules.value, host),
        eq(whitelistRules.enabled, 1)
      )
    )
    .returning({ id: whitelistRules.id });
  return disabled.length > 0;
}

/**
 * Put back what `revokeRequestAccess` changed. The undo data comes back from the client,
 * so only rules that reach this request's domain are accepted. A temporary rule that has
 * expired meanwhile stays out.
 */
export async function restoreRequestAccess(
  executor: DbExecutor,
  input: ReviewedRequestInput & { undo: RequestAccessUndo }
): Promise<{ restored: boolean }> {
  const host = normalizeRequestHost(input.domain);
  const { blockedHost, blockWasDisabled, removedRules } = input.undo;
  if (
    (blockedHost !== null && blockedHost !== host) ||
    removedRules.some((rule) => !ruleReachesHost(host, rule.value))
  ) {
    throw withReason(
      new WhitelistRuleError('BAD_REQUEST', 'The undo data does not match the request'),
      'undo_data_mismatch'
    );
  }

  let restored = false;
  if (blockedHost !== null) {
    restored = blockWasDisabled
      ? await disableBlockingRule(executor, input.groupId, blockedHost)
      : (await deleteBlockedRulesByValue(executor, {
          groupId: input.groupId,
          values: [blockedHost],
        })) > 0;
  }

  const inForce = removedRules.filter(
    (rule) => rule.expiresAt === null || new Date(rule.expiresAt) > input.now
  );
  if (inForce.length > 0) {
    const inserted = await executor
      .insert(whitelistRules)
      .values(
        inForce.map((rule) => ({
          id: randomUUID(),
          groupId: input.groupId,
          type: 'whitelist',
          ...removedRuleColumns('whitelist', rule),
        }))
      )
      // Revoking disabled this rule instead of deleting it; one that is enabled again stays.
      .onConflictDoUpdate({
        target: [whitelistRules.groupId, whitelistRules.type, whitelistRules.value],
        set: {
          enabled: 1,
          expiresAt: sql`excluded.expires_at`,
          boundClassroomId: sql`excluded.bound_classroom_id`,
          boundGroupSource: sql`excluded.bound_group_source`,
          restoreDisabled: sql`excluded.restore_disabled`,
        },
        setWhere: eq(whitelistRules.enabled, 0),
      })
      .returning({ id: whitelistRules.id });
    restored = restored || inserted.length > 0;
  }

  if (restored) {
    await recordDecision(executor, input, 'approved', 'Access restored');
  }
  return { restored };
}

/** Change how long the domain stays open, on every rule that opens it now. */
export async function setRequestAccessDuration(
  executor: DbExecutor,
  input: ReviewedRequestInput & { bounds: TemporaryApprovalBounds | null; note: string }
): Promise<void> {
  const allowing = await lockAllowingRules(executor, input);

  await executor
    .update(whitelistRules)
    .set({
      expiresAt: input.bounds?.expiresAt ?? null,
      boundClassroomId: input.bounds?.boundClassroomId ?? null,
      boundGroupSource: input.bounds?.boundGroupSource ?? null,
      // A permanent rule has nothing to go back to when it ends.
      ...(input.bounds === null ? { restoreDisabled: false } : {}),
    })
    .where(
      inArray(
        whitelistRules.id,
        allowing.map((rule) => rule.id)
      )
    );
  await recordDecision(executor, input, 'approved', input.note);
}

export interface RequestOrigin {
  groupId: string;
  machineHostname: string | null;
}

/** What decides who may manage each of these requests. Unknown ids are left out. */
export async function getRequestOrigins(
  executor: DbExecutor,
  ids: readonly string[]
): Promise<RequestOrigin[]> {
  if (ids.length === 0) return [];

  return executor
    .select({ groupId: requests.groupId, machineHostname: requests.machineHostname })
    .from(requests)
    .where(inArray(requests.id, [...new Set(ids)]));
}

/** Delete reviewed requests from the history. Pending ones are left alone; no rule changes. */
export async function deleteReviewedRequests(
  executor: DbExecutor,
  ids: readonly string[]
): Promise<number> {
  if (ids.length === 0) return 0;

  const deleted = await executor
    .delete(requests)
    .where(
      and(
        inArray(requests.id, [...new Set(ids)]),
        inArray(requests.status, ['approved', 'rejected'])
      )
    )
    .returning({ id: requests.id });
  return deleted.length;
}
