import { randomUUID } from 'node:crypto';
import { and, eq, inArray, isNotNull, or, sql, type SQL } from 'drizzle-orm';
import {
  cleanRuleValueForType,
  validateRuleValue,
  type RuleType,
} from '@openpath/shared/rules-validation';
import type { DeletedRule, RemovedRule } from '@openpath/shared/schemas';
import type { DbExecutor } from './executor.js';
import { whitelistGroups, whitelistRules } from './schema.js';
import type { TemporaryApprovalBounds } from './temporary-approval.js';

export type WhitelistRuleRow = typeof whitelistRules.$inferSelect;
export type WhitelistRuleType = RuleType;
export type WhitelistRuleErrorCode = 'BAD_REQUEST' | 'NOT_FOUND' | 'CONFLICT';

export class WhitelistRuleError extends Error {
  public readonly code: WhitelistRuleErrorCode;

  public constructor(code: WhitelistRuleErrorCode, message: string) {
    super(message);
    this.code = code;
  }
}

export interface InsertWhitelistRuleInput {
  id?: string | undefined;
  groupId: string;
  type: WhitelistRuleType;
  value: string;
  comment?: string | null | undefined;
}

export interface BulkInsertWhitelistRulesInput {
  groupId: string;
  type: WhitelistRuleType;
  values: readonly string[];
  createId?: (() => string) | undefined;
}

export interface UpdateWhitelistRuleInput {
  id: string;
  groupId?: string | undefined;
  value?: string | undefined;
  comment?: string | null | undefined;
}

export interface SetWhitelistRuleEnabledInput {
  id: string;
  groupId?: string | undefined;
  enabled: boolean;
}

export interface SetWhitelistRulesEnabledByIdsInput {
  ids: readonly string[];
  enabled: boolean;
}

export interface DeleteWhitelistRuleInput {
  id: string;
  groupId?: string | undefined;
}

export interface WhitelistRuleGroupFilter {
  type?: WhitelistRuleType | undefined;
  enabled?: boolean | undefined;
}

export function normalizeWhitelistRuleValue(type: WhitelistRuleType, raw: string): string {
  const cleaned = cleanRuleValueForType(raw, type);
  if (!cleaned) {
    throw new WhitelistRuleError('BAD_REQUEST', 'Value cannot be empty');
  }

  const validation = validateRuleValue(cleaned, type);
  if (!validation.valid) {
    throw new WhitelistRuleError('BAD_REQUEST', validation.error ?? 'Invalid rule value format');
  }

  return cleaned;
}

function isUniqueViolationError(error: unknown): boolean {
  if (typeof error !== 'object' || error === null) {
    return false;
  }
  const pgError = error as { code?: unknown; cause?: unknown };
  if (pgError.code === '23505') {
    return true;
  }
  if (typeof pgError.cause === 'object' && pgError.cause !== null) {
    return (pgError.cause as { code?: unknown }).code === '23505';
  }
  return false;
}

export async function insertWhitelistRuleIfAbsent(
  executor: DbExecutor,
  input: InsertWhitelistRuleInput
): Promise<{ row: WhitelistRuleRow | undefined; created: boolean }> {
  const normalizedValue = normalizeWhitelistRuleValue(input.type, input.value);
  const inserted = await executor
    .insert(whitelistRules)
    .values({
      id: input.id ?? randomUUID(),
      groupId: input.groupId,
      type: input.type,
      value: normalizedValue,
      comment: input.comment ?? null,
    })
    .onConflictDoNothing({
      target: [whitelistRules.groupId, whitelistRules.type, whitelistRules.value],
    })
    .returning();

  if (inserted[0]) {
    return { row: inserted[0], created: true };
  }

  const existing = await executor
    .select()
    .from(whitelistRules)
    .where(
      and(
        eq(whitelistRules.groupId, input.groupId),
        eq(whitelistRules.type, input.type),
        eq(whitelistRules.value, normalizedValue)
      )
    )
    .limit(1);

  return { row: existing[0], created: false };
}

export async function bulkInsertWhitelistRules(
  executor: DbExecutor,
  input: BulkInsertWhitelistRulesInput
): Promise<WhitelistRuleRow[]> {
  if (input.values.length === 0) {
    return [];
  }

  const normalizedValues = input.values.map((value) =>
    normalizeWhitelistRuleValue(input.type, value)
  );
  const uniqueValues = [...new Set(normalizedValues)];
  const createId = input.createId ?? randomUUID;

  return executor
    .insert(whitelistRules)
    .values(
      uniqueValues.map((value) => ({
        id: createId(),
        groupId: input.groupId,
        type: input.type,
        value,
        comment: null,
      }))
    )
    .onConflictDoNothing({
      target: [whitelistRules.groupId, whitelistRules.type, whitelistRules.value],
    })
    .returning();
}

export async function updateWhitelistRule(
  executor: DbExecutor,
  input: UpdateWhitelistRuleInput
): Promise<{ row: WhitelistRuleRow; valueChanged: boolean }> {
  const existingRows = await executor
    .select()
    .from(whitelistRules)
    .where(eq(whitelistRules.id, input.id))
    .limit(1);
  const existing = existingRows[0];
  if (!existing || (input.groupId !== undefined && existing.groupId !== input.groupId)) {
    throw new WhitelistRuleError('NOT_FOUND', 'Rule not found');
  }

  const updates: Partial<{ value: string; comment: string | null }> = {};
  let valueChanged = false;

  if (input.value !== undefined) {
    const type = existing.type as WhitelistRuleType;
    const normalizedValue = normalizeWhitelistRuleValue(type, input.value);

    if (normalizedValue !== existing.value) {
      const duplicate = await executor
        .select()
        .from(whitelistRules)
        .where(
          and(
            eq(whitelistRules.groupId, existing.groupId),
            eq(whitelistRules.type, existing.type),
            eq(whitelistRules.value, normalizedValue)
          )
        )
        .limit(1);

      if (duplicate[0] && duplicate[0].id !== input.id) {
        throw new WhitelistRuleError('CONFLICT', 'A rule with this value already exists');
      }

      updates.value = normalizedValue;
      valueChanged = true;
    }
  }

  if (input.comment !== undefined) {
    updates.comment = input.comment;
  }

  if (Object.keys(updates).length === 0) {
    return { row: existing, valueChanged };
  }

  try {
    const updatedRows = await executor
      .update(whitelistRules)
      .set(updates)
      .where(eq(whitelistRules.id, input.id))
      .returning();
    return { row: updatedRows[0] ?? { ...existing, ...updates }, valueChanged };
  } catch (error) {
    if (isUniqueViolationError(error)) {
      throw new WhitelistRuleError('CONFLICT', 'A rule with this value already exists');
    }
    throw error;
  }
}

export async function setWhitelistRuleEnabled(
  executor: DbExecutor,
  input: SetWhitelistRuleEnabledInput
): Promise<{ row: WhitelistRuleRow; changed: boolean }> {
  const existingRows = await executor
    .select()
    .from(whitelistRules)
    .where(eq(whitelistRules.id, input.id))
    .limit(1);
  const existing = existingRows[0];
  if (!existing || (input.groupId !== undefined && existing.groupId !== input.groupId)) {
    throw new WhitelistRuleError('NOT_FOUND', 'Rule not found');
  }

  const nextEnabled = input.enabled ? 1 : 0;
  if (existing.enabled === nextEnabled) {
    return { row: existing, changed: false };
  }

  const updated = await executor
    .update(whitelistRules)
    .set({ enabled: nextEnabled })
    .where(eq(whitelistRules.id, input.id))
    .returning();

  return { row: updated[0] ?? { ...existing, enabled: nextEnabled }, changed: true };
}

export async function setWhitelistRulesEnabledByIds(
  executor: DbExecutor,
  input: SetWhitelistRulesEnabledByIdsInput
): Promise<{ updatedCount: number; affectedGroupIds: string[] }> {
  if (input.ids.length === 0) {
    return { updatedCount: 0, affectedGroupIds: [] };
  }

  const uniqueIds = [...new Set(input.ids)];
  const rows = await executor
    .update(whitelistRules)
    .set({ enabled: input.enabled ? 1 : 0 })
    .where(inArray(whitelistRules.id, uniqueIds))
    .returning({ groupId: whitelistRules.groupId });

  return {
    updatedCount: rows.length,
    affectedGroupIds: [...new Set(rows.map((row) => row.groupId))],
  };
}

/** The part of a removed rule that has to survive until its removal is undone. */
export function toRemovedRule(row: WhitelistRuleRow): RemovedRule {
  return {
    value: row.value,
    comment: row.comment,
    expiresAt: row.expiresAt?.toISOString() ?? null,
    boundClassroomId: row.boundClassroomId,
    boundGroupSource: row.boundGroupSource as RemovedRule['boundGroupSource'],
    restoreDisabled: row.restoreDisabled,
  };
}

export function toDeletedRule(row: WhitelistRuleRow): DeletedRule {
  return {
    ...toRemovedRule(row),
    groupId: row.groupId,
    type: row.type as DeletedRule['type'],
    enabled: row.enabled === 1,
  };
}

/** Columns that put a removed rule back. The rule comes from the client, so it is validated. */
export function removedRuleColumns(
  type: WhitelistRuleType,
  rule: RemovedRule
): Pick<
  WhitelistRuleRow,
  'value' | 'comment' | 'expiresAt' | 'boundClassroomId' | 'boundGroupSource' | 'restoreDisabled'
> {
  const temporary = rule.expiresAt !== null;
  return {
    value: normalizeWhitelistRuleValue(type, rule.value),
    comment: rule.comment,
    expiresAt: rule.expiresAt === null ? null : new Date(rule.expiresAt),
    // Class binding and restore flag only make sense on a rule that expires.
    boundClassroomId: temporary ? rule.boundClassroomId : null,
    boundGroupSource: temporary ? rule.boundGroupSource : null,
    restoreDisabled: temporary && rule.restoreDisabled,
  };
}

/**
 * Undo a deletion. A temporary rule that has expired meanwhile ends as the expiry sweep
 * would have left it: gone, or disabled if it was disabled before it became temporary. A
 * rule that is in the group again stays as it is.
 */
export async function restoreDeletedRules(
  executor: DbExecutor,
  rules: readonly DeletedRule[],
  now: Date
): Promise<{ restored: number; groupIds: string[] }> {
  const rows = rules.flatMap((rule) => {
    const expired = rule.expiresAt !== null && new Date(rule.expiresAt) <= now;
    if (expired && !rule.restoreDisabled) return [];
    return [
      {
        id: randomUUID(),
        groupId: rule.groupId,
        type: rule.type,
        enabled: rule.enabled && !expired ? 1 : 0,
        ...removedRuleColumns(rule.type, expired ? { ...rule, expiresAt: null } : rule),
      },
    ];
  });
  if (rows.length === 0) {
    return { restored: 0, groupIds: [] };
  }

  const inserted = await executor
    .insert(whitelistRules)
    .values(rows)
    .onConflictDoNothing({
      target: [whitelistRules.groupId, whitelistRules.type, whitelistRules.value],
    })
    .returning({ groupId: whitelistRules.groupId });

  return {
    restored: inserted.length,
    groupIds: [...new Set(inserted.map((row) => row.groupId))],
  };
}

export async function deleteWhitelistRule(
  executor: DbExecutor,
  input: DeleteWhitelistRuleInput
): Promise<{ deleted: boolean; groupId: string | null; deletedRules: DeletedRule[] }> {
  const conditions =
    input.groupId === undefined
      ? eq(whitelistRules.id, input.id)
      : and(eq(whitelistRules.id, input.id), eq(whitelistRules.groupId, input.groupId));

  const deleted = await executor.delete(whitelistRules).where(conditions).returning();

  const row = deleted[0];
  if (!row) {
    if (input.groupId !== undefined) {
      throw new WhitelistRuleError('NOT_FOUND', 'Rule not found');
    }
    return { deleted: false, groupId: null, deletedRules: [] };
  }

  return { deleted: true, groupId: row.groupId, deletedRules: [toDeletedRule(row)] };
}

export async function deleteWhitelistRulesByIds(
  executor: DbExecutor,
  ids: readonly string[]
): Promise<{ deletedRules: DeletedRule[]; affectedGroupIds: string[] }> {
  if (ids.length === 0) {
    return { deletedRules: [], affectedGroupIds: [] };
  }

  const uniqueIds = [...new Set(ids)];
  const deleted = await executor
    .delete(whitelistRules)
    .where(inArray(whitelistRules.id, uniqueIds))
    .returning();

  return {
    deletedRules: deleted.map(toDeletedRule),
    affectedGroupIds: [...new Set(deleted.map((row) => row.groupId))],
  };
}

export async function deleteBlockedRulesByValue(
  executor: DbExecutor,
  input: { groupId: string; values: readonly string[] }
): Promise<number> {
  if (input.values.length === 0) {
    return 0;
  }

  const valueSet = new Set<string>();
  for (const value of input.values) {
    if (value.trim().length === 0) continue;
    valueSet.add(value);
    const cleaned = cleanRuleValueForType(value, 'blocked_subdomain');
    if (cleaned.length > 0) {
      valueSet.add(cleaned);
    }
  }

  if (valueSet.size === 0) {
    return 0;
  }

  const deleted = await executor
    .delete(whitelistRules)
    .where(
      and(
        eq(whitelistRules.groupId, input.groupId),
        eq(whitelistRules.type, 'blocked_subdomain'),
        inArray(whitelistRules.value, [...valueSet])
      )
    )
    .returning({ id: whitelistRules.id });

  return deleted.length;
}

export async function enableWhitelistRuleByValue(
  executor: DbExecutor,
  input: { groupId: string; type: WhitelistRuleType; value: string }
): Promise<boolean> {
  const normalizedValue = normalizeWhitelistRuleValue(input.type, input.value);
  const enabled = await executor
    .update(whitelistRules)
    .set({ enabled: 1 })
    .where(
      and(
        eq(whitelistRules.groupId, input.groupId),
        eq(whitelistRules.type, input.type),
        eq(whitelistRules.value, normalizedValue),
        eq(whitelistRules.enabled, 0)
      )
    )
    .returning({ id: whitelistRules.id });

  return enabled.length > 0;
}

export async function getWhitelistRuleById(
  executor: DbExecutor,
  id: string
): Promise<WhitelistRuleRow | null> {
  const rows = await executor
    .select()
    .from(whitelistRules)
    .where(eq(whitelistRules.id, id))
    .limit(1);

  return rows[0] ?? null;
}

export async function getWhitelistRulesByIds(
  executor: DbExecutor,
  ids: readonly string[]
): Promise<WhitelistRuleRow[]> {
  if (ids.length === 0) {
    return [];
  }

  return executor
    .select()
    .from(whitelistRules)
    .where(inArray(whitelistRules.id, [...new Set(ids)]));
}

export async function getWhitelistRulesByGroup(
  executor: DbExecutor,
  groupId: string,
  filter: WhitelistRuleGroupFilter = {}
): Promise<WhitelistRuleRow[]> {
  const conditions = [eq(whitelistRules.groupId, groupId)];
  if (filter.type !== undefined) {
    conditions.push(eq(whitelistRules.type, filter.type));
  }
  if (filter.enabled !== undefined) {
    conditions.push(eq(whitelistRules.enabled, filter.enabled ? 1 : 0));
  }

  return executor
    .select()
    .from(whitelistRules)
    .where(and(...conditions));
}

export type WhitelistApprovalOutcome =
  | 'created'
  | 'reenabled'
  | 'made_permanent'
  | 'duration_replaced'
  | 'already_allowed';

export interface ApplyWhitelistApprovalInput {
  id: string;
  groupId: string;
  value: string;
  bounds: TemporaryApprovalBounds | null;
}

export interface ApplyWhitelistApprovalResult {
  outcome: WhitelistApprovalOutcome;
  changed: boolean;
}

export interface TemporaryWhitelistRule {
  id: string;
  groupId: string;
  expiresAt: Date;
  boundClassroomId: string | null;
  boundGroupSource: string | null;
  restoreDisabled: boolean;
}

export async function applyWhitelistApproval(
  executor: DbExecutor,
  input: ApplyWhitelistApprovalInput
): Promise<ApplyWhitelistApprovalResult> {
  const normalizedValue = normalizeWhitelistRuleValue('whitelist', input.value);
  const bounds = input.bounds;
  const temporaryColumns = {
    expiresAt: bounds?.expiresAt ?? null,
    boundClassroomId: bounds?.boundClassroomId ?? null,
    boundGroupSource: bounds?.boundGroupSource ?? null,
  };

  const existingRows = await executor
    .select()
    .from(whitelistRules)
    .where(
      and(
        eq(whitelistRules.groupId, input.groupId),
        eq(whitelistRules.type, 'whitelist'),
        eq(whitelistRules.value, normalizedValue)
      )
    )
    .limit(1)
    // Lock the row so a concurrent expiry sweep waits for this approval and then
    // sees the new expiry instead of deleting the rule just approved.
    .for('update');
  const existing = existingRows[0];

  if (!existing) {
    await executor.insert(whitelistRules).values({
      id: input.id,
      groupId: input.groupId,
      type: 'whitelist',
      value: normalizedValue,
      enabled: 1,
      comment: null,
      ...temporaryColumns,
      restoreDisabled: false,
    });
    return { outcome: 'created', changed: true };
  }

  if (existing.enabled === 1) {
    if (existing.expiresAt === null) {
      return { outcome: 'already_allowed', changed: false };
    }

    if (bounds === null) {
      await executor
        .update(whitelistRules)
        .set({ ...temporaryColumns, restoreDisabled: false })
        .where(eq(whitelistRules.id, existing.id));
      return { outcome: 'made_permanent', changed: true };
    }

    await executor
      .update(whitelistRules)
      .set(temporaryColumns)
      .where(eq(whitelistRules.id, existing.id));
    return { outcome: 'duration_replaced', changed: true };
  }

  await executor
    .update(whitelistRules)
    .set({
      enabled: 1,
      ...temporaryColumns,
      restoreDisabled: bounds !== null,
    })
    .where(eq(whitelistRules.id, existing.id));
  return { outcome: 'reenabled', changed: true };
}

export async function listTemporaryWhitelistRules(
  executor: DbExecutor
): Promise<TemporaryWhitelistRule[]> {
  const rows = await executor
    .select({
      id: whitelistRules.id,
      groupId: whitelistRules.groupId,
      expiresAt: whitelistRules.expiresAt,
      boundClassroomId: whitelistRules.boundClassroomId,
      boundGroupSource: whitelistRules.boundGroupSource,
      restoreDisabled: whitelistRules.restoreDisabled,
    })
    .from(whitelistRules)
    .where(isNotNull(whitelistRules.expiresAt));

  return rows
    .filter((row): row is typeof row & { expiresAt: Date } => row.expiresAt !== null)
    .map((row) => ({
      id: row.id,
      groupId: row.groupId,
      expiresAt: row.expiresAt,
      boundClassroomId: row.boundClassroomId,
      boundGroupSource: row.boundGroupSource,
      restoreDisabled: row.restoreDisabled,
    }));
}

export type ExpiringWhitelistRule = Pick<
  TemporaryWhitelistRule,
  'id' | 'expiresAt' | 'boundClassroomId' | 'boundGroupSource'
>;

/**
 * Matches a rule only while it still has the expiry and class binding it had
 * when the sweep listed it: an approval that extended it, made it permanent or
 * rebound it in the meantime keeps it. Expiry is compared to the millisecond
 * because that is what the listing read back.
 */
function stillAsListed(rule: ExpiringWhitelistRule): SQL | undefined {
  return and(
    eq(whitelistRules.id, rule.id),
    sql`date_trunc('milliseconds', ${whitelistRules.expiresAt}) = ${rule.expiresAt.toISOString()}::timestamptz`,
    sql`${whitelistRules.boundClassroomId} IS NOT DISTINCT FROM ${rule.boundClassroomId}`,
    sql`${whitelistRules.boundGroupSource} IS NOT DISTINCT FROM ${rule.boundGroupSource}`
  );
}

export async function expireWhitelistRules(
  executor: DbExecutor,
  rules: readonly ExpiringWhitelistRule[]
): Promise<{ groupIds: string[] }> {
  if (rules.length === 0) {
    return { groupIds: [] };
  }

  const uniqueRules = [...new Map(rules.map((rule) => [rule.id, rule])).values()];
  const asListed = or(...uniqueRules.map(stillAsListed));
  const groupIds = new Set<string>();

  const deleted = await executor
    .delete(whitelistRules)
    .where(and(asListed, eq(whitelistRules.restoreDisabled, false)))
    .returning({ groupId: whitelistRules.groupId });
  for (const row of deleted) {
    groupIds.add(row.groupId);
  }

  const updated = await executor
    .update(whitelistRules)
    .set({
      enabled: 0,
      expiresAt: null,
      boundClassroomId: null,
      boundGroupSource: null,
      restoreDisabled: false,
    })
    .where(and(asListed, eq(whitelistRules.restoreDisabled, true)))
    .returning({ groupId: whitelistRules.groupId });
  for (const row of updated) {
    groupIds.add(row.groupId);
  }

  return { groupIds: [...groupIds] };
}

export async function touchWhitelistGroupsUpdatedAt(
  executor: DbExecutor,
  groupIds: readonly string[]
): Promise<void> {
  if (groupIds.length === 0) {
    return;
  }

  const uniqueGroupIds = [...new Set(groupIds)];
  await executor
    .update(whitelistGroups)
    .set({ updatedAt: new Date() })
    .where(inArray(whitelistGroups.id, uniqueGroupIds));
}
