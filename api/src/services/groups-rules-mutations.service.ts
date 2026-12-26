import * as groupsStorage from '../lib/groups-storage.js';
import { cleanRuleValueForType, validateRuleValue } from '@openpath/shared/rules-validation';
import {
  WhitelistRuleError,
  normalizeWhitelistRuleValue,
  restoreDeletedRules,
  touchWhitelistGroupsUpdatedAt,
} from '@openpath/domain-db/whitelist-rules';
import type { DeletedRule } from '@openpath/shared/schemas';
import type { Rule } from '../lib/groups-storage.js';

import DomainEventsService from './domain-events.service.js';
import type {
  BulkCreateRulesInput,
  CreateRuleInput,
  GroupsResult,
  UpdateRuleInput,
} from './groups-service-shared.js';
import {
  defaultRulesDependencies,
  ensureGroupExists,
  hasUnknownClassroom,
  type GroupsRulesDependencies,
} from './groups-rules-shared.js';
import {
  bulkDeleteWhitelistRules,
  createManualWhitelistRule,
  defaultWhitelistRuleCommandDependencies,
  deleteWhitelistRule,
  withWhitelistEvents,
} from './whitelist-rule-command.service.js';

export async function createRule(
  input: CreateRuleInput,
  deps: GroupsRulesDependencies = defaultRulesDependencies
): Promise<GroupsResult<{ id: string }>> {
  const cleanedValue = cleanRuleValueForType(input.value, input.type);
  if (!cleanedValue) {
    return { ok: false, error: { code: 'BAD_REQUEST', message: 'Value is required' } };
  }

  const validation = validateRuleValue(cleanedValue, input.type);
  if (!validation.valid) {
    return {
      ok: false,
      error: { code: 'BAD_REQUEST', message: validation.error ?? 'Invalid rule value format' },
    };
  }

  const group = await ensureGroupExists(input.groupId, deps);
  if (!group.ok) {
    return group;
  }

  const result = await createManualWhitelistRule(
    {
      comment: input.comment,
      groupId: input.groupId,
      type: input.type,
      value: cleanedValue,
    },
    {
      createRule: deps.createRule,
      publishWhitelistChanged: deps.publishWhitelistChanged,
      writeTransactionalCommand: DomainEventsService.writeTransactionalCommand,
      withTransaction: deps.withTransaction,
    }
  );

  if (!result.success) {
    return {
      ok: false,
      error: { code: 'CONFLICT', message: result.error ?? 'Rule already exists' },
    };
  }

  if (!result.id) {
    return {
      ok: false,
      error: { code: 'INTERNAL_SERVER_ERROR', message: 'Failed to create rule' },
    };
  }

  return { ok: true, data: { id: result.id } };
}

export async function deleteRule(
  id: string,
  groupId?: string,
  deps: Pick<
    GroupsRulesDependencies,
    | 'deleteRule'
    | 'deleteRuleReturningGroup'
    | 'getRuleById'
    | 'publishWhitelistChanged'
    | 'withTransaction'
  > = defaultRulesDependencies
): Promise<GroupsResult<{ deleted: boolean; undo: DeletedRule[] }>> {
  let ruleGroupId = groupId;
  if (!ruleGroupId && !deps.deleteRuleReturningGroup) {
    const rule = await deps.getRuleById(id);
    ruleGroupId = rule?.groupId;
  }

  const { deleted, deletedRules } = await deleteWhitelistRule(
    { groupId: ruleGroupId, id },
    {
      deleteRule: deps.deleteRule,
      ...(deps.deleteRuleReturningGroup
        ? { deleteRuleReturningGroup: deps.deleteRuleReturningGroup }
        : {}),
      publishWhitelistChanged: deps.publishWhitelistChanged,
      writeTransactionalCommand: DomainEventsService.writeTransactionalCommand,
      withTransaction: deps.withTransaction,
    }
  );

  return { ok: true, data: { deleted, undo: deletedRules } };
}

export async function bulkDeleteRules(
  ids: string[],
  options?: { rules?: Rule[] },
  deps: Pick<
    GroupsRulesDependencies,
    'bulkDeleteRules' | 'getRulesByIds' | 'publishWhitelistChanged' | 'withTransaction'
  > = defaultRulesDependencies
): Promise<GroupsResult<{ deleted: number; rules: Rule[]; undo: DeletedRule[] }>> {
  if (ids.length === 0) {
    return { ok: true, data: { deleted: 0, rules: [], undo: [] } };
  }

  const rules = options?.rules ?? (await deps.getRulesByIds(ids));
  const { deletedRules } = await bulkDeleteWhitelistRules(
    { ids, rules },
    {
      bulkDeleteRules: deps.bulkDeleteRules,
      publishWhitelistChanged: deps.publishWhitelistChanged,
      writeTransactionalCommand: DomainEventsService.writeTransactionalCommand,
      withTransaction: deps.withTransaction,
    }
  );

  return { ok: true, data: { deleted: deletedRules.length, rules, undo: deletedRules } };
}

/** Undo `deleteRule` or `bulkDeleteRules` with the data they returned. */
export async function restoreRules(
  rules: readonly DeletedRule[]
): Promise<GroupsResult<{ restored: number }>> {
  for (const groupId of new Set(rules.map((rule) => rule.groupId))) {
    const group = await ensureGroupExists(groupId);
    if (!group.ok) {
      return group;
    }
  }
  if (await hasUnknownClassroom(rules)) {
    return { ok: false, error: { code: 'BAD_REQUEST', message: 'Classroom does not exist' } };
  }

  try {
    const restored = await withWhitelistEvents(
      defaultWhitelistRuleCommandDependencies,
      async (tx, events) => {
        const result = await restoreDeletedRules(tx, rules, new Date());
        if (result.groupIds.length > 0) {
          await touchWhitelistGroupsUpdatedAt(tx, result.groupIds);
          for (const groupId of result.groupIds) {
            events.publishWhitelistChanged(groupId);
          }
        }
        return result.restored;
      }
    );
    return { ok: true, data: { restored } };
  } catch (error) {
    if (error instanceof WhitelistRuleError) {
      return { ok: false, error: { code: error.code, message: error.message } };
    }
    throw error;
  }
}

export async function updateRule(
  input: UpdateRuleInput,
  deps: Pick<
    GroupsRulesDependencies,
    'getGroupById' | 'getRuleById' | 'publishWhitelistChanged' | 'updateRule' | 'withTransaction'
  > = defaultRulesDependencies
): Promise<GroupsResult<Rule>> {
  const group = await ensureGroupExists(input.groupId, deps);
  if (!group.ok) {
    return group;
  }

  const existingRule = await deps.getRuleById(input.id);
  if (!existingRule) {
    return { ok: false, error: { code: 'NOT_FOUND', message: 'Rule not found' } };
  }

  if (existingRule.groupId !== input.groupId) {
    return {
      ok: false,
      error: { code: 'BAD_REQUEST', message: 'Rule does not belong to this group' },
    };
  }

  let cleanedValue = input.value;
  const didChangeExport =
    cleanedValue !== undefined &&
    cleanRuleValueForType(cleanedValue, existingRule.type) !== existingRule.value;

  if (cleanedValue !== undefined) {
    cleanedValue = cleanRuleValueForType(cleanedValue, existingRule.type);
    if (!cleanedValue) {
      return { ok: false, error: { code: 'BAD_REQUEST', message: 'Value cannot be empty' } };
    }

    const validation = validateRuleValue(cleanedValue, existingRule.type);
    if (!validation.valid) {
      return {
        ok: false,
        error: { code: 'BAD_REQUEST', message: validation.error ?? 'Invalid rule value format' },
      };
    }
  }

  const updated = await DomainEventsService.writeTransactionalCommand(
    {
      publishers: {
        publishWhitelistChanged: deps.publishWhitelistChanged,
      },
      transactionRunner: deps.withTransaction,
    },
    async (tx, events) => {
      const result = await (deps.updateRule ?? groupsStorage.updateRule)(
        {
          id: input.id,
          value: cleanedValue,
          comment: input.comment,
        },
        tx
      );

      if (result && didChangeExport) {
        events.publishWhitelistChanged(input.groupId);
      }

      return result;
    }
  );

  if (!updated) {
    return {
      ok: false,
      error: { code: 'CONFLICT', message: 'A rule with this value already exists' },
    };
  }

  return { ok: true, data: updated };
}

export async function setRuleEnabled(
  input: { id: string; groupId: string; enabled: boolean },
  deps: GroupsRulesDependencies = defaultRulesDependencies
): Promise<GroupsResult<Rule>> {
  const existingRule = await deps.getRuleById(input.id);
  if (!existingRule) {
    return { ok: false, error: { code: 'NOT_FOUND', message: 'Rule not found' } };
  }
  if (existingRule.groupId !== input.groupId) {
    return {
      ok: false,
      error: { code: 'BAD_REQUEST', message: 'Rule does not belong to this group' },
    };
  }

  const didUpdate = await DomainEventsService.writeTransactionalCommand(
    {
      publishers: { publishWhitelistChanged: deps.publishWhitelistChanged },
      transactionRunner: deps.withTransaction,
    },
    async (tx, events) => {
      const result = await (deps.setRuleEnabled ?? groupsStorage.setRuleEnabled)(
        input.id,
        input.enabled,
        tx
      );
      if (result && existingRule.enabled !== input.enabled) {
        events.publishWhitelistChanged(input.groupId);
      }
      return result !== null;
    }
  );

  if (!didUpdate) {
    return { ok: false, error: { code: 'NOT_FOUND', message: 'Rule not found' } };
  }
  const refreshed = await deps.getRuleById(input.id);
  if (!refreshed) {
    return { ok: false, error: { code: 'NOT_FOUND', message: 'Rule not found after update' } };
  }
  return { ok: true, data: refreshed };
}

export async function bulkSetRulesEnabled(
  ids: string[],
  enabled: boolean,
  options?: { rules?: Rule[] },
  deps: GroupsRulesDependencies = defaultRulesDependencies
): Promise<GroupsResult<{ updated: number }>> {
  if (ids.length === 0) {
    return { ok: true, data: { updated: 0 } };
  }
  const rules = options?.rules ?? (await deps.getRulesByIds(ids));

  const updated = await DomainEventsService.writeTransactionalCommand(
    {
      publishers: { publishWhitelistChanged: deps.publishWhitelistChanged },
      transactionRunner: deps.withTransaction,
    },
    async (tx, events) => {
      const count = await (deps.bulkSetRulesEnabled ?? groupsStorage.bulkSetRulesEnabled)(
        ids,
        enabled,
        tx
      );
      if (count > 0) {
        for (const groupId of new Set(rules.map((rule) => rule.groupId))) {
          events.publishWhitelistChanged(groupId);
        }
      }
      return count;
    }
  );

  return { ok: true, data: { updated } };
}

export async function bulkCreateRules(
  input: BulkCreateRulesInput,
  deps: Pick<
    GroupsRulesDependencies,
    'bulkCreateRules' | 'getGroupById' | 'publishWhitelistChanged' | 'withTransaction'
  > = defaultRulesDependencies
): Promise<GroupsResult<{ count: number }>> {
  const group = await ensureGroupExists(input.groupId, deps);
  if (!group.ok) {
    return group;
  }

  let cleanedValues: string[];
  try {
    cleanedValues = input.values.map((value) => normalizeWhitelistRuleValue(input.type, value));
  } catch (error) {
    if (error instanceof WhitelistRuleError) {
      return {
        ok: false,
        error: { code: 'BAD_REQUEST', message: error.message },
      };
    }
    throw error;
  }

  const count = await DomainEventsService.writeTransactionalCommand(
    {
      publishers: {
        publishWhitelistChanged: deps.publishWhitelistChanged,
      },
      transactionRunner: deps.withTransaction,
    },
    async (tx, events) => {
      const createdCount = await (deps.bulkCreateRules ?? groupsStorage.bulkCreateRules)(
        input.groupId,
        input.type,
        cleanedValues,
        tx
      );

      if (createdCount > 0) {
        events.publishWhitelistChanged(input.groupId);
      }

      return createdCount;
    }
  );

  return { ok: true, data: { count } };
}
