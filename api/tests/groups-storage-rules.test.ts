import assert from 'node:assert/strict';
import { randomUUID } from 'node:crypto';
import test from 'node:test';

import { fakeExecutor } from './helpers/fake-db-executor.js';

const GroupsStorageRules = await import('../src/lib/groups-storage-rules.js');

function makeRow(
  overrides: Partial<{
    id: string;
    groupId: string;
    type: string;
    value: string;
    enabled: number;
    comment: string | null;
    createdAt: Date;
    expiresAt: Date | null;
    boundClassroomId: string | null;
    boundGroupSource: string | null;
    restoreDisabled: boolean;
  }> = {}
): {
  id: string;
  groupId: string;
  type: string;
  value: string;
  enabled: number;
  comment: string | null;
  createdAt: Date;
  expiresAt: Date | null;
  boundClassroomId: string | null;
  boundGroupSource: string | null;
  restoreDisabled: boolean;
} {
  return {
    id: 'rule-1',
    groupId: 'group-1',
    type: 'whitelist',
    value: 'example.com',
    enabled: 1,
    comment: null,
    createdAt: new Date('2026-12-17T10:00:00Z'),
    expiresAt: null,
    boundClassroomId: null,
    boundGroupSource: null,
    restoreDisabled: false,
    ...overrides,
  };
}

void test('groups-storage rules module exposes rule entrypoints', () => {
  assert.equal(typeof GroupsStorageRules.copyRulesToGroup, 'function');
  assert.equal(typeof GroupsStorageRules.getRulesByGroup, 'function');
  assert.equal(typeof GroupsStorageRules.getRulesByGroupPaginated, 'function');
  assert.equal(typeof GroupsStorageRules.getRulesByGroupGrouped, 'function');
  assert.equal(typeof GroupsStorageRules.createRule, 'function');
  assert.equal(typeof GroupsStorageRules.updateRule, 'function');
  assert.equal(typeof GroupsStorageRules.deleteRule, 'function');
  assert.equal(typeof GroupsStorageRules.bulkCreateRules, 'function');
  assert.equal(typeof GroupsStorageRules.bulkDeleteRules, 'function');
  assert.equal(typeof GroupsStorageRules.isDomainBlocked, 'function');
});

void test('copyRulesToGroup skips temporary rules', async () => {
  const permanentHost = `${randomUUID().slice(0, 12)}.example.test`;
  const temporaryHost = `${randomUUID().slice(0, 12)}.example.test`;
  const { executor, fake } = fakeExecutor([
    [
      makeRow({ id: 'permanent-1', value: permanentHost }),
      makeRow({
        id: 'temporary-1',
        value: temporaryHost,
        expiresAt: new Date('2026-12-19T11:00:00Z'),
      }),
    ],
    [],
  ]);

  const copied = await GroupsStorageRules.copyRulesToGroup(
    { fromGroupId: 'group-1', toGroupId: 'group-2' },
    executor
  );

  assert.equal(copied, 1);
  const insert = fake.trace.find((entry) => entry.kind === 'insert');
  const inserted = insert?.values as { id: string; groupId: string; value: string }[];
  const [first] = inserted;
  assert.ok(first);
  assert.equal(first.groupId, 'group-2');
  assert.equal(first.value, permanentHost);
  assert.notEqual(first.id, 'permanent-1');
});

void test('copyRulesToGroup keeps disabled rules disabled', async () => {
  const { executor, fake } = fakeExecutor([
    [
      makeRow({ id: 'enabled-1', value: 'enabled.example.test', enabled: 1 }),
      makeRow({ id: 'disabled-1', value: 'disabled.example.test', enabled: 0 }),
    ],
    [],
  ]);

  await GroupsStorageRules.copyRulesToGroup(
    { fromGroupId: 'group-1', toGroupId: 'group-2' },
    executor
  );

  const insert = fake.trace.find((entry) => entry.kind === 'insert');
  const inserted = insert?.values as { value: string; enabled: number }[];
  assert.deepEqual(
    inserted.map(({ value, enabled }) => ({ value, enabled })),
    [
      { value: 'enabled.example.test', enabled: 1 },
      { value: 'disabled.example.test', enabled: 0 },
    ]
  );
});

void test('updateRule only touching the comment does not touch whitelist_groups', async () => {
  const existing = makeRow();
  const updated = makeRow({ comment: 'New comment' });
  const { executor, fake } = fakeExecutor([[existing], [updated]]);

  const result = await GroupsStorageRules.updateRule(
    { id: 'rule-1', comment: 'New comment' },
    executor
  );

  assert.equal(result?.comment, 'New comment');
  const updateEntries = fake.trace.filter((entry) => entry.kind === 'update');
  assert.equal(updateEntries.length, 1);
  assert.deepEqual(updateEntries[0]?.set, { comment: 'New comment' });
  assert.deepEqual(
    fake.trace.map((entry) => entry.kind),
    ['select', 'update']
  );
});

void test('updateRule with the same normalized value does not update or touch the group', async () => {
  const existing = makeRow({ value: 'example.com' });
  const { executor, fake } = fakeExecutor([[existing]]);

  const result = await GroupsStorageRules.updateRule(
    { id: 'rule-1', value: 'https://EXAMPLE.COM/' },
    executor
  );

  assert.equal(result?.value, 'example.com');
  assert.equal(fake.trace.filter((entry) => entry.kind === 'update').length, 0);
  assert.deepEqual(
    fake.trace.map((entry) => entry.kind),
    ['select']
  );
});

void test('updateRule translates unique violations to a null result', async () => {
  const existing = makeRow();
  const uniqueError = Object.assign(new Error('duplicate'), { code: '23505' });
  const { executor } = fakeExecutor([[existing], [], uniqueError]);

  const result = await GroupsStorageRules.updateRule(
    { id: 'rule-1', value: 'new.example.com' },
    executor
  );

  assert.equal(result, null);
});

void test('setRuleEnabled with the same state does not touch whitelist_groups', async () => {
  const existing = makeRow({ enabled: 1 });
  const { executor, fake } = fakeExecutor([[existing]]);

  const result = await GroupsStorageRules.setRuleEnabled('rule-1', true, executor);

  assert.equal(result?.enabled, true);
  assert.equal(fake.trace.length, 1);
  assert.equal(fake.trace[0]?.kind, 'select');
});

void test('createRule reports conflicts without a prior select and never throws', async () => {
  const existing = makeRow();
  const { executor, fake } = fakeExecutor([[], [existing]]);

  const result = await GroupsStorageRules.createRule(
    'group-1',
    'whitelist',
    'example.com',
    null,
    executor
  );

  assert.deepEqual(result, { success: false, error: 'Rule already exists' });
  assert.deepEqual(
    fake.trace.map((entry) => entry.kind),
    ['insert', 'select']
  );
  assert.equal(fake.trace[0]?.onConflictDoNothing, true);
});

void test('createRule with allowed_path preserves the trailing slash', async () => {
  const created = makeRow({ type: 'allowed_path', value: 'example.com/docs/' });
  const { executor, fake } = fakeExecutor([[created], []]);

  const result = await GroupsStorageRules.createRule(
    'group-1',
    'allowed_path',
    'HTTPS://Example.com/Docs/',
    null,
    executor
  );

  assert.equal(result.success, true);
  const insert = fake.trace.find((entry) => entry.kind === 'insert');
  assert.equal((insert?.values as { value: string }).value, 'example.com/docs/');
});

void test('bulkCreateRules cleans, deduplicates, and performs a single insert', async () => {
  const first = makeRow({ id: 'id-1', value: 'a.com' });
  const second = makeRow({ id: 'id-2', value: 'b.com' });
  const { executor, fake } = fakeExecutor([[first, second], []]);

  const count = await GroupsStorageRules.bulkCreateRules(
    'group-1',
    'whitelist',
    ['https://A.com/', 'a.com', 'B.com'],
    executor
  );

  assert.equal(count, 2);
  const inserts = fake.trace.filter((entry) => entry.kind === 'insert');
  assert.equal(inserts.length, 1);
  const inserted = inserts[0]?.values as { value: string }[];
  assert.deepEqual(
    inserted.map((row) => row.value),
    ['a.com', 'b.com']
  );
});

void test('deleteRuleReturningGroup returns the real row groupId', async () => {
  const { deleteRuleReturningGroup } = await import('../src/lib/groups-storage-rules-mutation.js');
  const { executor, fake } = fakeExecutor([
    [{ groupId: 'group-real', type: 'whitelist', value: 'a.test', enabled: 1, expiresAt: null }],
    [],
  ]);

  const result = await deleteRuleReturningGroup('rule-1', executor);

  assert.equal(result.deleted, true);
  assert.equal(result.groupId, 'group-real');
  assert.equal(result.deletedRules[0]?.value, 'a.test');
  assert.deepEqual(
    fake.trace.map((entry) => entry.kind),
    ['delete', 'update']
  );
});
