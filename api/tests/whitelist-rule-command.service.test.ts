import assert from 'node:assert/strict';
import { describe, test } from 'node:test';

import type { DeletedRule } from '@openpath/shared/schemas';
import type { DbExecutor } from '../src/db/index.js';
import type { CreateRuleResult, Rule, RuleType } from '../src/lib/groups-storage.js';
import type {
  ApplyWhitelistApprovalInput,
  ApplyWhitelistApprovalResult,
} from '@openpath/domain-db/whitelist-rules';
import DomainEventsService from '../src/services/domain-events.service.js';
import {
  approveWhitelistRequest,
  bulkDeleteWhitelistRules,
  createManualWhitelistRule,
  deleteWhitelistRule,
  type WhitelistRuleCommandDependencies,
} from '../src/services/whitelist-rule-command.service.js';
import type { StoredDomainRequest } from '../src/services/request-command-shared.js';

const tx = 'tx-1' as unknown as DbExecutor;

function createStoredRequest(overrides: Partial<StoredDomainRequest> = {}): StoredDomainRequest {
  return {
    clientVersion: null,
    createdAt: '',
    domain: 'cdn.example.com',
    errorType: null,
    groupId: 'group-a',
    id: 'request-1',
    machineHostname: null,
    originHost: null,
    originPage: null,
    reason: '',
    requesterEmail: '',
    resolutionNote: '',
    resolvedAt: null,
    resolvedBy: null,
    source: 'manual',
    status: 'approved',
    updatedAt: '',
    ...overrides,
  };
}

function createAutoRule(overrides: Partial<Rule> = {}): Rule {
  return {
    id: 'rule-auto-1',
    groupId: 'group-a',
    type: 'whitelist',
    value: 'cdn.example.com',
    enabled: true,
    comment: null,
    createdAt: '',
    expiresAt: null,
    untilClassEnds: false,
    ...overrides,
  };
}

function deletedRule(overrides: Partial<DeletedRule> = {}): DeletedRule {
  return {
    groupId: 'group-a',
    type: 'whitelist',
    value: 'example.com',
    enabled: true,
    comment: null,
    expiresAt: null,
    boundClassroomId: null,
    boundGroupSource: null,
    restoreDisabled: false,
    ...overrides,
  };
}

function createDeps(
  overrides: Partial<WhitelistRuleCommandDependencies> = {},
  createRuleResult: CreateRuleResult = { success: true, id: 'rule-1' },
  applyResult: ApplyWhitelistApprovalResult = { outcome: 'created', changed: true }
): {
  calls: string[];
  createdRules: {
    comment: string | null | undefined;
    groupId: string;
    tx: DbExecutor | undefined;
    type: RuleType;
    value: string;
  }[];
  applied: ApplyWhitelistApprovalInput[];
  deps: WhitelistRuleCommandDependencies;
} {
  const calls: string[] = [];
  const createdRules: {
    comment: string | null | undefined;
    groupId: string;
    tx: DbExecutor | undefined;
    type: RuleType;
    value: string;
  }[] = [];
  const applied: ApplyWhitelistApprovalInput[] = [];

  const deps: WhitelistRuleCommandDependencies = {
    applyWhitelistApproval: (executor, input) => {
      calls.push(
        `apply:${input.groupId}:${input.value}:${input.bounds === null ? 'permanent' : 'temporary'}:${executor === tx ? 'tx' : 'root'}`
      );
      applied.push(input);
      return Promise.resolve(applyResult);
    },
    bulkDeleteRules: () => {
      calls.push('delete:bulk');
      return Promise.resolve([]);
    },
    createTransactionalWriter: DomainEventsService.createTransactionalWriter,
    createRule: (groupId, type, value, comment, executor) => {
      calls.push(`create:manual:${type}`);
      createdRules.push({ groupId, type, value, comment, tx: executor });
      return Promise.resolve(createRuleResult);
    },
    deleteRule: (id) => {
      calls.push(`delete:${id}`);
      return Promise.resolve(true);
    },
    deleteBlockedRule: (groupId, value, executor) => {
      calls.push(`delete-blocked:${groupId}:${value}:${executor === tx ? 'tx' : 'root'}`);
      return Promise.resolve(true);
    },
    enableRuleByValue: (groupId, type, value, executor) => {
      calls.push(`enable:${groupId}:${type}:${value}:${executor === tx ? 'tx' : 'root'}`);
      return Promise.resolve(false);
    },
    publishWhitelistChanged: (groupId) => {
      calls.push(`event:${groupId}`);
    },
    updateRequestStatus: (id, status, resolvedBy, note, options) => {
      calls.push(`request:${id}:${status}:${options?.expectedStatus ?? 'any'}`);
      return Promise.resolve(
        createStoredRequest({
          id,
          status,
          resolvedBy: resolvedBy ?? null,
          resolutionNote: note ?? '',
        })
      );
    },
    withTransaction: async (operation) => {
      calls.push('begin');
      const result = await operation(tx);
      calls.push('commit');
      return result;
    },
    ...overrides,
  };

  return { calls, applied, createdRules, deps };
}

await describe('whitelist rule command service', async () => {
  await test('creates manual rules and publishes whitelist changes after commit', async () => {
    const { calls, createdRules, deps } = createDeps();

    const result = await createManualWhitelistRule(
      {
        comment: undefined,
        groupId: 'group-a',
        type: 'whitelist',
        value: 'cdn.example.com',
      },
      deps
    );

    assert.deepEqual(result, { success: true, id: 'rule-1' });
    assert.deepEqual(createdRules, [
      {
        comment: null,
        groupId: 'group-a',
        tx,
        type: 'whitelist',
        value: 'cdn.example.com',
      },
    ]);
    assert.deepEqual(calls, ['begin', 'create:manual:whitelist', 'commit', 'event:group-a']);
  });

  await test('approves requests by creating the rule and updating status in one transaction', async () => {
    const { calls, applied, createdRules, deps } = createDeps();

    const result = await approveWhitelistRequest(
      {
        bounds: null,
        domain: 'cdn.example.com',
        requestId: 'request-1',
        resolvedBy: 'teacher@example.com',
        targetGroup: { id: 'group-a', name: 'Science' },
      },
      deps
    );

    assert.equal(result.updated.status, 'approved');
    assert.equal(result.createdRule, true);
    assert.deepEqual(createdRules, []);
    assert.equal(applied.length, 1);
    const [appliedInput] = applied;
    assert.ok(appliedInput);
    assert.match(appliedInput.id, /^[0-9a-f-]{36}$/);
    assert.equal(appliedInput.groupId, 'group-a');
    assert.equal(appliedInput.value, 'cdn.example.com');
    assert.equal(appliedInput.bounds, null);
    assert.deepEqual(calls, [
      'begin',
      'apply:group-a:cdn.example.com:permanent:tx',
      'request:request-1:approved:pending',
      'commit',
      'event:group-a',
    ]);
  });

  await test('removes the matching blocked rule before creating the whitelist rule', async () => {
    const { calls, createdRules, deps } = createDeps();

    const result = await approveWhitelistRequest(
      {
        bounds: null,
        domain: 'gemini.google.com',
        requestId: 'request-1',
        resolvedBy: 'admin@example.com',
        targetGroup: { id: 'group-a', name: 'Science' },
        removeBlockedRules: ['*.google.com'],
        resolutionNote: 'Added to Science; removed blocking rule *.google.com',
      },
      deps
    );

    assert.equal(result.updated.status, 'approved');
    assert.equal(result.createdRule, true);
    assert.deepEqual(createdRules, []);
    assert.deepEqual(calls, [
      'begin',
      'delete-blocked:group-a:*.google.com:tx',
      'apply:group-a:gemini.google.com:permanent:tx',
      'request:request-1:approved:pending',
      'commit',
      'event:group-a',
    ]);
  });

  await test('removes every overlapping blocked rule in the same transaction', async () => {
    const { calls, deps } = createDeps();

    const result = await approveWhitelistRequest(
      {
        bounds: null,
        domain: 'google.com',
        requestId: 'request-1',
        resolvedBy: 'teacher@example.com',
        targetGroup: { id: 'group-a', name: 'Science' },
        removeBlockedRules: ['*.google.com', 'gemini.google.com'],
      },
      deps
    );

    assert.equal(
      result.updated.resolutionNote,
      'Added to Science; removed blocking rule *.google.com, gemini.google.com'
    );
    assert.deepEqual(calls.slice(0, 3), [
      'begin',
      'delete-blocked:group-a:*.google.com:tx',
      'delete-blocked:group-a:gemini.google.com:tx',
    ]);
  });

  await test('fails the approval when one overlapping blocked rule is already gone', async () => {
    const { calls, deps } = createDeps({
      deleteBlockedRule: (_groupId, value) => Promise.resolve(value !== 'gemini.google.com'),
    });

    await assert.rejects(
      () =>
        approveWhitelistRequest(
          {
            bounds: null,
            domain: 'google.com',
            requestId: 'request-1',
            resolvedBy: 'teacher@example.com',
            targetGroup: { id: 'group-a', name: 'Science' },
            removeBlockedRules: ['*.google.com', 'gemini.google.com'],
          },
          deps
        ),
      /Blocking rule gemini\.google\.com no longer exists/
    );
    assert.ok(!calls.includes('commit'));
  });

  await test('skips rule creation for an already allowed host', async () => {
    const { calls, createdRules, deps } = createDeps();

    const result = await approveWhitelistRequest(
      {
        bounds: null,
        domain: 'maps.google.com',
        requestId: 'request-1',
        resolvedBy: 'teacher@example.com',
        targetGroup: { id: 'group-a', name: 'Science' },
        skipRuleCreation: true,
        resolutionNote: 'Already allowed by google.com',
      },
      deps
    );

    assert.equal(result.createdRule, false);
    assert.deepEqual(createdRules, []);
    assert.deepEqual(calls, ['begin', 'request:request-1:approved:pending', 'commit']);
  });

  await test('re-enables an existing disabled rule and publishes the change', async () => {
    const { calls, deps } = createDeps({}, undefined, {
      outcome: 'reenabled',
      changed: true,
    });

    const result = await approveWhitelistRequest(
      {
        bounds: null,
        domain: 'cdn.example.com',
        requestId: 'request-1',
        resolvedBy: 'teacher@example.com',
        targetGroup: { id: 'group-a', name: 'Science' },
      },
      deps
    );

    assert.equal(result.createdRule, false);
    assert.equal(result.updated.resolutionNote, 'Re-enabled in Science');
    assert.deepEqual(calls, [
      'begin',
      'apply:group-a:cdn.example.com:permanent:tx',
      'request:request-1:approved:pending',
      'commit',
      'event:group-a',
    ]);
  });

  await test('does not publish when the existing rule was already enabled', async () => {
    const { calls, deps } = createDeps({}, undefined, {
      outcome: 'already_allowed',
      changed: false,
    });

    await approveWhitelistRequest(
      {
        bounds: null,
        domain: 'cdn.example.com',
        requestId: 'request-1',
        resolvedBy: 'teacher@example.com',
        targetGroup: { id: 'group-a', name: 'Science' },
      },
      deps
    );

    assert.deepEqual(calls, [
      'begin',
      'apply:group-a:cdn.example.com:permanent:tx',
      'request:request-1:approved:pending',
      'commit',
    ]);
  });

  await test('passes temporary bounds and appends the temporary note', async () => {
    const { applied, calls, deps } = createDeps();
    const bounds = {
      expiresAt: new Date('2026-12-19T11:00:00Z'),
      boundClassroomId: 'classroom-3',
      boundGroupSource: 'schedule' as const,
    };

    const result = await approveWhitelistRequest(
      {
        bounds,
        domain: 'cdn.example.com',
        requestId: 'request-1',
        resolvedBy: 'teacher@example.com',
        targetGroup: { id: 'group-a', name: 'Science' },
        temporaryNote: 'Temporary until the class in Aula 3 ends',
      },
      deps
    );

    const [appliedInput] = applied;
    assert.ok(appliedInput);
    assert.deepEqual(appliedInput.bounds, bounds);
    assert.equal(
      result.updated.resolutionNote,
      'Added to Science; Temporary until the class in Aula 3 ends'
    );
    assert.deepEqual(calls, [
      'begin',
      'apply:group-a:cdn.example.com:temporary:tx',
      'request:request-1:approved:pending',
      'commit',
      'event:group-a',
    ]);
  });

  await test('does not publish when deleteRuleReturningGroup reports no deletion', async () => {
    const { calls, deps } = createDeps({
      deleteRuleReturningGroup: (id, executor) => {
        calls.push(`delete-returning:${id}:${executor === tx ? 'tx' : 'root'}`);
        return Promise.resolve({ deleted: false, groupId: null, deletedRules: [] });
      },
    });

    const result = await deleteWhitelistRule({ groupId: 'group-a', id: 'missing' }, deps);

    assert.deepEqual(result, { deletedRules: [], deleted: false });
    assert.deepEqual(calls, ['begin', 'delete-returning:missing:tx', 'commit']);
  });

  await test('bulk deletion publishes each affected group after commit', async () => {
    const deletedRules = [deletedRule({ groupId: 'group-a' }), deletedRule({ groupId: 'group-b' })];
    const { calls, deps } = createDeps({
      bulkDeleteRules: (_ids, executor) => {
        calls.push(`delete:bulk:${executor === tx ? 'tx' : 'root'}`);
        return Promise.resolve(deletedRules);
      },
    });

    const result = await bulkDeleteWhitelistRules(
      {
        ids: ['rule-1', 'rule-2'],
        rules: [
          createAutoRule({ groupId: 'group-a', id: 'rule-1' }),
          createAutoRule({ groupId: 'group-b', id: 'rule-2' }),
        ],
      },
      deps
    );

    assert.deepEqual(result, { deletedRules });
    assert.deepEqual(calls, [
      'begin',
      'delete:bulk:tx',
      'commit',
      'event:group-a',
      'event:group-b',
    ]);
  });
});
