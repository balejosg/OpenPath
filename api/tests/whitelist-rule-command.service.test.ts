import assert from 'node:assert/strict';
import { describe, test } from 'node:test';

import type { DbExecutor } from '../src/db/index.js';
import type { CreateRuleResult, Rule, RuleType } from '../src/lib/groups-storage.js';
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

function createDeps(
  overrides: Partial<WhitelistRuleCommandDependencies> = {},
  createRuleResult: CreateRuleResult = { success: true, id: 'rule-1' }
): {
  calls: string[];
  createdRules: {
    comment: string | null | undefined;
    groupId: string;
    tx: DbExecutor | undefined;
    type: RuleType;
    value: string;
  }[];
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

  const deps: WhitelistRuleCommandDependencies = {
    bulkDeleteRules: () => {
      calls.push('delete:bulk');
      return Promise.resolve(0);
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

  return { calls, createdRules, deps };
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
    const { calls, createdRules, deps } = createDeps();

    const result = await approveWhitelistRequest(
      {
        domain: 'cdn.example.com',
        requestId: 'request-1',
        resolvedBy: 'teacher@example.com',
        targetGroup: { id: 'group-a', name: 'Science' },
      },
      deps
    );

    assert.equal(result.updated.status, 'approved');
    assert.equal(result.createdRule, true);
    assert.deepEqual(createdRules, [
      {
        comment: null,
        groupId: 'group-a',
        tx,
        type: 'whitelist',
        value: 'cdn.example.com',
      },
    ]);
    assert.deepEqual(calls, [
      'begin',
      'create:manual:whitelist',
      'request:request-1:approved:pending',
      'commit',
      'event:group-a',
    ]);
  });

  await test('removes the matching blocked rule before creating the whitelist rule', async () => {
    const { calls, createdRules, deps } = createDeps();

    const result = await approveWhitelistRequest(
      {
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
    assert.deepEqual(createdRules, [
      {
        comment: null,
        groupId: 'group-a',
        tx,
        type: 'whitelist',
        value: 'gemini.google.com',
      },
    ]);
    assert.deepEqual(calls, [
      'begin',
      'delete-blocked:group-a:*.google.com:tx',
      'create:manual:whitelist',
      'request:request-1:approved:pending',
      'commit',
      'event:group-a',
    ]);
  });

  await test('removes every overlapping blocked rule in the same transaction', async () => {
    const { calls, deps } = createDeps();

    const result = await approveWhitelistRequest(
      {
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
    const { calls, deps } = createDeps(
      {
        enableRuleByValue: (groupId, type, value, executor) => {
          calls.push(`enable:${groupId}:${type}:${value}:${executor === tx ? 'tx' : 'root'}`);
          return Promise.resolve(true);
        },
      },
      { success: false, error: 'Rule already exists' }
    );

    const result = await approveWhitelistRequest(
      {
        domain: 'cdn.example.com',
        requestId: 'request-1',
        resolvedBy: 'teacher@example.com',
        targetGroup: { id: 'group-a', name: 'Science' },
      },
      deps
    );

    assert.equal(result.createdRule, false);
    assert.deepEqual(calls, [
      'begin',
      'create:manual:whitelist',
      'enable:group-a:whitelist:cdn.example.com:tx',
      'request:request-1:approved:pending',
      'commit',
      'event:group-a',
    ]);
  });

  await test('does not publish when the existing rule was already enabled', async () => {
    const { calls, deps } = createDeps({}, { success: false, error: 'Rule already exists' });

    await approveWhitelistRequest(
      {
        domain: 'cdn.example.com',
        requestId: 'request-1',
        resolvedBy: 'teacher@example.com',
        targetGroup: { id: 'group-a', name: 'Science' },
      },
      deps
    );

    assert.deepEqual(calls, [
      'begin',
      'create:manual:whitelist',
      'enable:group-a:whitelist:cdn.example.com:tx',
      'request:request-1:approved:pending',
      'commit',
    ]);
  });

  await test('does not publish when deleteRuleReturningGroup reports no deletion', async () => {
    const { calls, deps } = createDeps({
      deleteRuleReturningGroup: (id, executor) => {
        calls.push(`delete-returning:${id}:${executor === tx ? 'tx' : 'root'}`);
        return Promise.resolve({ deleted: false, groupId: null });
      },
    });

    const result = await deleteWhitelistRule({ groupId: 'group-a', id: 'missing' }, deps);

    assert.deepEqual(result, { deleted: false });
    assert.deepEqual(calls, ['begin', 'delete-returning:missing:tx', 'commit']);
  });

  await test('bulk deletion publishes each affected group after commit', async () => {
    const { calls, deps } = createDeps({
      bulkDeleteRules: (_ids, executor) => {
        calls.push(`delete:bulk:${executor === tx ? 'tx' : 'root'}`);
        return Promise.resolve(2);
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

    assert.deepEqual(result, { deleted: 2 });
    assert.deepEqual(calls, [
      'begin',
      'delete:bulk:tx',
      'commit',
      'event:group-a',
      'event:group-b',
    ]);
  });
});
