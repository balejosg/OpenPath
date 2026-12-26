import {
  WhitelistRuleError,
  bulkInsertWhitelistRules,
  deleteBlockedRulesByValue,
  deleteWhitelistRule as deleteWhitelistRulePrimitive,
  deleteWhitelistRulesByIds,
  enableWhitelistRuleByValue,
  insertWhitelistRuleIfAbsent,
  setWhitelistRuleEnabled,
  setWhitelistRulesEnabledByIds,
  touchWhitelistGroupsUpdatedAt,
  updateWhitelistRule,
} from '@openpath/domain-db/whitelist-rules';
import type { DeletedRule } from '@openpath/shared/schemas';
import { db } from '../db/index.js';
import type { DbExecutor } from '../db/index.js';
import { logger } from './logger.js';
import {
  dbRuleToApi,
  type CreateRuleResult,
  type Rule,
  type RuleType,
  type UpdateRuleInput,
} from './groups-storage-shared.js';
import { touchGroupUpdatedAt } from './groups-storage-groups.js';

export async function updateRule(
  input: UpdateRuleInput,
  executor: DbExecutor = db
): Promise<Rule | null> {
  try {
    const result = await updateWhitelistRule(executor, {
      id: input.id,
      value: input.value,
      comment: input.comment,
    });

    if (result.valueChanged) {
      await touchGroupUpdatedAt(result.row.groupId, executor);
    }

    logger.debug('Updated rule', { id: input.id, value: input.value, comment: input.comment });
    return dbRuleToApi(result.row);
  } catch (error) {
    if (
      error instanceof WhitelistRuleError &&
      (error.code === 'NOT_FOUND' || error.code === 'CONFLICT')
    ) {
      return null;
    }
    throw error;
  }
}

export async function createRule(
  groupId: string,
  type: RuleType,
  value: string,
  comment: string | null = null,
  executor: DbExecutor = db
): Promise<CreateRuleResult> {
  try {
    const result = await insertWhitelistRuleIfAbsent(executor, {
      groupId,
      type,
      value,
      comment,
    });

    if (!result.created) {
      return { success: false, error: 'Rule already exists' };
    }

    const id = result.row?.id;
    if (!id) {
      return { success: false, error: 'Failed to create rule' };
    }

    await touchGroupUpdatedAt(groupId, executor);
    logger.debug('Created rule', { id, groupId, type, value: result.row?.value });
    return { success: true, id };
  } catch (error) {
    if (error instanceof WhitelistRuleError) {
      return { success: false, error: error.message };
    }
    throw error;
  }
}

export async function deleteRuleReturningGroup(
  id: string,
  executor: DbExecutor = db
): Promise<{ deleted: boolean; groupId: string | null; deletedRules: DeletedRule[] }> {
  const result = await deleteWhitelistRulePrimitive(executor, { id });

  if (result.deleted && result.groupId) {
    await touchGroupUpdatedAt(result.groupId, executor);
    logger.debug('Deleted rule', { id, groupId: result.groupId });
  }

  return result;
}

export async function deleteRule(id: string, executor: DbExecutor = db): Promise<boolean> {
  const result = await deleteRuleReturningGroup(id, executor);
  return result.deleted;
}

export async function deleteBlockedRule(
  groupId: string,
  value: string,
  executor: DbExecutor = db
): Promise<boolean> {
  const deletedCount = await deleteBlockedRulesByValue(executor, {
    groupId,
    values: [value],
  });

  if (deletedCount > 0) {
    await touchGroupUpdatedAt(groupId, executor);
    logger.debug('Deleted blocked rule', { groupId, value });
  }

  return deletedCount > 0;
}

/**
 * Re-enable a disabled rule identified by group, type and value.
 * Returns true only when a disabled rule was actually switched on.
 */
export async function enableRuleByValue(
  groupId: string,
  type: RuleType,
  value: string,
  executor: DbExecutor = db
): Promise<boolean> {
  let enabled: boolean;
  try {
    enabled = await enableWhitelistRuleByValue(executor, { groupId, type, value });
  } catch (error) {
    if (error instanceof WhitelistRuleError && error.code === 'BAD_REQUEST') {
      return false;
    }
    throw error;
  }

  if (enabled) {
    await touchGroupUpdatedAt(groupId, executor);
    logger.debug('Re-enabled rule', { groupId, type, value });
  }

  return enabled;
}

export async function bulkDeleteRules(
  ids: string[],
  executor: DbExecutor = db
): Promise<DeletedRule[]> {
  if (ids.length === 0) return [];

  const { deletedRules, affectedGroupIds } = await deleteWhitelistRulesByIds(executor, ids);

  if (deletedRules.length > 0) {
    await touchWhitelistGroupsUpdatedAt(executor, affectedGroupIds);
  }

  logger.debug('Bulk deleted rules', { count: deletedRules.length, requested: ids.length });
  return deletedRules;
}

export async function setRuleEnabled(
  id: string,
  enabled: boolean,
  executor: DbExecutor = db
): Promise<Rule | null> {
  try {
    const result = await setWhitelistRuleEnabled(executor, { id, enabled });

    if (result.changed) {
      await touchGroupUpdatedAt(result.row.groupId, executor);
    }

    logger.debug('Set rule enabled', { id, enabled });
    return dbRuleToApi(result.row);
  } catch (error) {
    if (error instanceof WhitelistRuleError && error.code === 'NOT_FOUND') {
      return null;
    }
    throw error;
  }
}

export async function bulkSetRulesEnabled(
  ids: string[],
  enabled: boolean,
  executor: DbExecutor = db
): Promise<number> {
  if (ids.length === 0) return 0;

  const { updatedCount, affectedGroupIds } = await setWhitelistRulesEnabledByIds(executor, {
    ids,
    enabled,
  });

  if (updatedCount > 0) {
    await touchWhitelistGroupsUpdatedAt(executor, affectedGroupIds);
  }

  logger.debug('Bulk set rules enabled', { count: updatedCount, requested: ids.length, enabled });
  return updatedCount;
}

export async function bulkCreateRules(
  groupId: string,
  type: RuleType,
  values: string[],
  executor: DbExecutor = db
): Promise<number> {
  const inserted = await bulkInsertWhitelistRules(executor, { groupId, type, values });

  if (inserted.length > 0) {
    await touchGroupUpdatedAt(groupId, executor);
  }

  logger.debug('Bulk created rules', { count: inserted.length, groupId, type });
  return inserted.length;
}
