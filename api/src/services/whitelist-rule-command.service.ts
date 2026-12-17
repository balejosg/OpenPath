import { withTransaction, type DbExecutor } from '../db/index.js';
import * as groupsStorage from '../lib/groups-storage.js';
import { deleteRuleReturningGroup } from '../lib/groups-storage-rules-mutation.js';
import type { CreateRuleResult, Rule, RuleType } from '../lib/groups-storage.js';

import DomainEventsService from './domain-events.service.js';
import { updateStoredRequestStatus, type StoredDomainRequest } from './request-command-shared.js';
import type { DomainEventCollector } from './domain-events/types.js';

export interface WhitelistRuleCommandDependencies {
  bulkDeleteRules: typeof groupsStorage.bulkDeleteRules;
  createTransactionalWriter?: typeof DomainEventsService.createTransactionalWriter;
  createRule: typeof groupsStorage.createRule;
  deleteBlockedRule: typeof groupsStorage.deleteBlockedRule;
  deleteRule: typeof groupsStorage.deleteRule;
  deleteRuleReturningGroup?: typeof deleteRuleReturningGroup;
  enableRuleByValue: typeof groupsStorage.enableRuleByValue;
  publishWhitelistChanged: (groupId: string) => void;
  updateRequestStatus: typeof updateStoredRequestStatus;
  writeTransactionalCommand?: typeof DomainEventsService.writeTransactionalCommand;
  withTransaction: typeof withTransaction;
}

export interface ManualWhitelistRuleInput {
  comment?: string | null | undefined;
  groupId: string;
  type: RuleType;
  value: string;
}

export interface ApproveWhitelistRequestInput {
  domain: string;
  requestId: string;
  resolvedBy: string;
  targetGroup: {
    id: string;
    name: string;
  };
  /** Blocking rules deleted in the same transaction; each must still exist. */
  removeBlockedRules?: readonly string[];
  resolutionNote?: string;
  skipRuleCreation?: boolean;
}

export interface ApprovedWhitelistRequestCommandResult {
  createdRule: boolean;
  updated: StoredDomainRequest;
}

export interface BulkDeleteWhitelistRulesInput {
  ids: string[];
  rules: Rule[];
}

type TransactionDeps = Pick<
  WhitelistRuleCommandDependencies,
  | 'createTransactionalWriter'
  | 'publishWhitelistChanged'
  | 'withTransaction'
  | 'writeTransactionalCommand'
>;

type CreateRuleDeps = Pick<
  WhitelistRuleCommandDependencies,
  | 'createRule'
  | 'createTransactionalWriter'
  | 'publishWhitelistChanged'
  | 'withTransaction'
  | 'writeTransactionalCommand'
>;

type DeleteRuleDeps = Pick<
  WhitelistRuleCommandDependencies,
  | 'createTransactionalWriter'
  | 'deleteRule'
  | 'deleteRuleReturningGroup'
  | 'publishWhitelistChanged'
  | 'withTransaction'
  | 'writeTransactionalCommand'
>;

type BulkDeleteRuleDeps = Pick<
  WhitelistRuleCommandDependencies,
  | 'bulkDeleteRules'
  | 'createTransactionalWriter'
  | 'publishWhitelistChanged'
  | 'withTransaction'
  | 'writeTransactionalCommand'
>;

type RequestApprovalDeps = Pick<
  WhitelistRuleCommandDependencies,
  | 'createRule'
  | 'createTransactionalWriter'
  | 'deleteBlockedRule'
  | 'enableRuleByValue'
  | 'publishWhitelistChanged'
  | 'updateRequestStatus'
  | 'writeTransactionalCommand'
  | 'withTransaction'
>;

export const defaultWhitelistRuleCommandDependencies: WhitelistRuleCommandDependencies = {
  bulkDeleteRules: groupsStorage.bulkDeleteRules,
  createRule: groupsStorage.createRule,
  deleteBlockedRule: groupsStorage.deleteBlockedRule,
  deleteRule: groupsStorage.deleteRule,
  deleteRuleReturningGroup,
  enableRuleByValue: groupsStorage.enableRuleByValue,
  publishWhitelistChanged: DomainEventsService.publishWhitelistChanged.bind(DomainEventsService),
  updateRequestStatus: updateStoredRequestStatus,
  writeTransactionalCommand: DomainEventsService.writeTransactionalCommand,
  withTransaction,
};

function normalizeRuleComment(comment: string | null | undefined): string | null {
  return comment ?? null;
}

async function withWhitelistEvents<TResult>(
  deps: TransactionDeps,
  operation: (tx: DbExecutor, events: DomainEventCollector) => Promise<TResult>
): Promise<TResult> {
  const writeTransactionalCommand =
    deps.writeTransactionalCommand ?? DomainEventsService.writeTransactionalCommand;

  return writeTransactionalCommand<DbExecutor, TResult>(
    {
      publishers: {
        publishWhitelistChanged: deps.publishWhitelistChanged,
      },
      transactionRunner: deps.withTransaction,
    },
    operation
  );
}

export async function createManualWhitelistRule(
  input: ManualWhitelistRuleInput,
  deps: CreateRuleDeps = defaultWhitelistRuleCommandDependencies
): Promise<CreateRuleResult> {
  return withWhitelistEvents(deps, async (tx, events) => {
    const created = await deps.createRule(
      input.groupId,
      input.type,
      input.value,
      normalizeRuleComment(input.comment),
      tx
    );

    if (created.success && created.id) {
      events.publishWhitelistChanged(input.groupId);
    }

    return created;
  });
}

export async function deleteWhitelistRule(
  input: { groupId?: string | undefined; id: string },
  deps: DeleteRuleDeps = defaultWhitelistRuleCommandDependencies
): Promise<{ deleted: boolean }> {
  const deleted = await withWhitelistEvents(deps, async (tx, events) => {
    let wasDeleted: boolean;
    let deletedGroupId: string | null = null;

    if (deps.deleteRuleReturningGroup) {
      const result = await deps.deleteRuleReturningGroup(input.id, tx);
      wasDeleted = result.deleted;
      deletedGroupId = result.groupId;
    } else {
      wasDeleted = await deps.deleteRule(input.id, tx);
    }

    const groupIdToPublish = deletedGroupId ?? input.groupId;
    if (wasDeleted && groupIdToPublish) {
      events.publishWhitelistChanged(groupIdToPublish);
    }
    return wasDeleted;
  });

  return { deleted };
}

export async function bulkDeleteWhitelistRules(
  input: BulkDeleteWhitelistRulesInput,
  deps: BulkDeleteRuleDeps = defaultWhitelistRuleCommandDependencies
): Promise<{ deleted: number }> {
  const deleted = await withWhitelistEvents(deps, async (tx, events) => {
    const deletedCount = await deps.bulkDeleteRules(input.ids, tx);

    if (deletedCount > 0) {
      const affectedGroups = new Set(input.rules.map((rule) => rule.groupId));
      for (const groupId of affectedGroups) {
        events.publishWhitelistChanged(groupId);
      }
    }

    return deletedCount;
  });

  return { deleted };
}

export async function approveWhitelistRequest(
  input: ApproveWhitelistRequestInput,
  deps: RequestApprovalDeps = defaultWhitelistRuleCommandDependencies
): Promise<ApprovedWhitelistRequestCommandResult> {
  return withWhitelistEvents(deps, async (tx, events) => {
    const removeBlockedRules = input.removeBlockedRules ?? [];
    for (const blockedRule of removeBlockedRules) {
      const removed = await deps.deleteBlockedRule(input.targetGroup.id, blockedRule, tx);
      if (!removed) {
        throw new Error(`Blocking rule ${blockedRule} no longer exists`);
      }
    }

    const ruleResult = input.skipRuleCreation
      ? { success: false, error: 'Rule already exists' }
      : await deps.createRule(input.targetGroup.id, 'whitelist', input.domain, null, tx);

    if (!ruleResult.success && ruleResult.error !== 'Rule already exists') {
      throw new Error(ruleResult.error ?? 'Failed to add domain to whitelist');
    }

    // An identical rule may exist but be disabled; approving must switch it back on.
    const reenabledRule =
      !input.skipRuleCreation && !ruleResult.success
        ? await deps.enableRuleByValue(input.targetGroup.id, 'whitelist', input.domain, tx)
        : false;

    const actionLabel = reenabledRule ? 'Re-enabled in' : 'Added to';
    const resolutionNote =
      input.resolutionNote ??
      (removeBlockedRules.length > 0
        ? `${actionLabel} ${input.targetGroup.name}; removed blocking rule ${removeBlockedRules.join(', ')}`
        : `${actionLabel} ${input.targetGroup.name}`);

    const updated = await deps.updateRequestStatus(
      input.requestId,
      'approved',
      input.resolvedBy,
      resolutionNote,
      {
        executor: tx,
        expectedStatus: 'pending',
      }
    );

    if (!updated) {
      throw new Error('Request is no longer pending');
    }

    if (ruleResult.success || reenabledRule || removeBlockedRules.length > 0) {
      events.publishWhitelistChanged(input.targetGroup.id);
    }

    return {
      createdRule: ruleResult.success,
      updated,
    };
  });
}

export default {
  approveWhitelistRequest,
  bulkDeleteWhitelistRules,
  createManualWhitelistRule,
  deleteWhitelistRule,
};
