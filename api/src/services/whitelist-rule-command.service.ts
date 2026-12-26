import { randomUUID } from 'node:crypto';
import {
  applyWhitelistApproval as applyWhitelistApprovalDefault,
  type ApplyWhitelistApprovalResult,
} from '@openpath/domain-db/whitelist-rules';
import type { TemporaryApprovalBounds } from '@openpath/domain-db/temporary-approval';
import type { DeletedRule } from '@openpath/shared/schemas';
import { withTransaction, type DbExecutor } from '../db/index.js';
import * as groupsStorage from '../lib/groups-storage.js';
import { deleteRuleReturningGroup } from '../lib/groups-storage-rules-mutation.js';
import type { CreateRuleResult, Rule, RuleType } from '../lib/groups-storage.js';

import DomainEventsService from './domain-events.service.js';
import { updateStoredRequestStatus, type StoredDomainRequest } from './request-command-shared.js';
import type { DomainEventCollector } from './domain-events/types.js';

export interface WhitelistRuleCommandDependencies {
  applyWhitelistApproval: typeof applyWhitelistApprovalDefault;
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
  bounds: TemporaryApprovalBounds | null;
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
  /** Status the request must still have when the decision is written; `pending` by default. */
  expectedStatus?: StoredDomainRequest['status'];
  skipRuleCreation?: boolean;
  temporaryNote?: string;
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
  | 'applyWhitelistApproval'
  | 'createTransactionalWriter'
  | 'deleteBlockedRule'
  | 'publishWhitelistChanged'
  | 'updateRequestStatus'
  | 'writeTransactionalCommand'
  | 'withTransaction'
>;

export const defaultWhitelistRuleCommandDependencies: WhitelistRuleCommandDependencies = {
  applyWhitelistApproval: applyWhitelistApprovalDefault,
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

export async function withWhitelistEvents<TResult>(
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
): Promise<{ deleted: boolean; deletedRules: DeletedRule[] }> {
  return withWhitelistEvents(deps, async (tx, events) => {
    let deleted: boolean;
    let deletedGroupId: string | null = null;
    let deletedRules: DeletedRule[] = [];

    if (deps.deleteRuleReturningGroup) {
      const result = await deps.deleteRuleReturningGroup(input.id, tx);
      deleted = result.deleted;
      deletedGroupId = result.groupId;
      deletedRules = result.deletedRules;
    } else {
      deleted = await deps.deleteRule(input.id, tx);
    }

    const groupIdToPublish = deletedGroupId ?? input.groupId;
    if (deleted && groupIdToPublish) {
      events.publishWhitelistChanged(groupIdToPublish);
    }
    return { deleted, deletedRules };
  });
}

export async function bulkDeleteWhitelistRules(
  input: BulkDeleteWhitelistRulesInput,
  deps: BulkDeleteRuleDeps = defaultWhitelistRuleCommandDependencies
): Promise<{ deletedRules: DeletedRule[] }> {
  const deletedRules = await withWhitelistEvents(deps, async (tx, events) => {
    const deleted = await deps.bulkDeleteRules(input.ids, tx);

    if (deleted.length > 0) {
      const affectedGroups = new Set(input.rules.map((rule) => rule.groupId));
      for (const groupId of affectedGroups) {
        events.publishWhitelistChanged(groupId);
      }
    }

    return deleted;
  });

  return { deletedRules };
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

    let approval: ApplyWhitelistApprovalResult = {
      outcome: 'already_allowed',
      changed: false,
    };
    if (!input.skipRuleCreation) {
      approval = await deps.applyWhitelistApproval(tx, {
        id: randomUUID(),
        groupId: input.targetGroup.id,
        value: input.domain,
        bounds: input.bounds,
      });
    }

    const actionLabel = approval.outcome === 'reenabled' ? 'Re-enabled in' : 'Added to';
    const baseNote =
      input.resolutionNote ??
      (removeBlockedRules.length > 0
        ? `${actionLabel} ${input.targetGroup.name}; removed blocking rule ${removeBlockedRules.join(', ')}`
        : `${actionLabel} ${input.targetGroup.name}`);
    const resolutionNote = input.temporaryNote ? `${baseNote}; ${input.temporaryNote}` : baseNote;

    const expectedStatus = input.expectedStatus ?? 'pending';
    const updated = await deps.updateRequestStatus(
      input.requestId,
      'approved',
      input.resolvedBy,
      resolutionNote,
      {
        executor: tx,
        expectedStatus,
      }
    );

    if (!updated) {
      throw new Error(`Request is no longer ${expectedStatus}`);
    }

    if (approval.changed || removeBlockedRules.length > 0) {
      events.publishWhitelistChanged(input.targetGroup.id);
    }

    return {
      createdRule: approval.outcome === 'created',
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
