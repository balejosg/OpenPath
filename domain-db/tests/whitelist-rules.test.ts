import assert from 'node:assert/strict';
import { randomUUID } from 'node:crypto';
import { readFileSync } from 'node:fs';
import { describe, test } from 'node:test';

import {
  WhitelistRuleError,
  applyWhitelistApproval,
  bulkInsertWhitelistRules,
  deleteBlockedRulesByValue,
  deleteWhitelistRule,
  deleteWhitelistRulesByIds,
  enableWhitelistRuleByValue,
  expireWhitelistRules,
  getWhitelistRuleById,
  getWhitelistRulesByGroup,
  getWhitelistRulesByIds,
  insertWhitelistRuleIfAbsent,
  listTemporaryWhitelistRules,
  normalizeWhitelistRuleValue,
  restoreDeletedRules,
  setWhitelistRuleEnabled,
  setWhitelistRulesEnabledByIds,
  touchWhitelistGroupsUpdatedAt,
  updateWhitelistRule,
  type ExpiringWhitelistRule,
  type WhitelistRuleRow,
} from '../src/whitelist-rules.js';
import type { DeletedRule } from '@openpath/shared/schemas';
import type { TemporaryApprovalBounds } from '../src/temporary-approval.js';
import { fakeExecutor, type FakeTraceEntry } from './helpers/fake-executor.js';

interface NormalizationCase {
  type: 'whitelist' | 'blocked_subdomain' | 'blocked_path' | 'allowed_path';
  input: string;
  expected?: string;
  error?: 'BAD_REQUEST';
}

const normalizationCases = JSON.parse(
  readFileSync(
    new URL('./fixtures/whitelist-rule-normalization-cases.json', import.meta.url),
    'utf-8'
  )
) as NormalizationCase[];

function makeRow(overrides: Partial<WhitelistRuleRow> = {}): WhitelistRuleRow {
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

function randomHost(): string {
  return `${randomUUID().slice(0, 12)}.example.test`;
}

function randomBounds(overrides: Partial<TemporaryApprovalBounds> = {}): TemporaryApprovalBounds {
  return {
    expiresAt: new Date('2026-12-19T11:00:00Z'),
    boundClassroomId: null,
    boundGroupSource: null,
    ...overrides,
  };
}

function expiringRule(overrides: Partial<ExpiringWhitelistRule> = {}): ExpiringWhitelistRule {
  return {
    id: 'rule-1',
    expiresAt: new Date('2026-12-19T11:00:00Z'),
    boundClassroomId: null,
    boundGroupSource: null,
    ...overrides,
  };
}

function collectSqlValues(node: unknown, out: unknown[] = []): unknown[] {
  if (!node || typeof node !== 'object') {
    return out;
  }
  const record = node as {
    constructor?: { name?: string };
    value?: unknown;
    queryChunks?: unknown[];
  };
  if (record.constructor?.name === 'Param') {
    out.push(record.value);
    return out;
  }
  if (Array.isArray(node)) {
    if (node.every((item) => item === null || typeof item !== 'object')) {
      out.push(...node);
      return out;
    }
    for (const item of node) collectSqlValues(item, out);
    return out;
  }
  if (Array.isArray(record.queryChunks)) {
    for (const chunk of record.queryChunks) {
      // Values interpolated into an sql`` template stay raw in queryChunks.
      if (chunk === null || typeof chunk !== 'object') {
        out.push(chunk);
      } else {
        collectSqlValues(chunk, out);
      }
    }
  }
  return out;
}

function whereValues(entry: FakeTraceEntry | undefined): unknown[] {
  if (!entry?.where) return [];
  return entry.where.flatMap((arg) => collectSqlValues(arg));
}

void describe('whitelist rules domain primitives', () => {
  void test('exports the error contract', () => {
    const error = new WhitelistRuleError('CONFLICT', 'duplicate');
    assert.equal(error.code, 'CONFLICT');
    assert.equal(error.message, 'duplicate');
    assert.ok(error instanceof Error);
  });

  void test('normalizes and validates every fixture case', () => {
    for (const testCase of normalizationCases) {
      if (testCase.error) {
        assert.throws(
          () => normalizeWhitelistRuleValue(testCase.type, testCase.input),
          (error: unknown) =>
            error instanceof WhitelistRuleError &&
            error.code === testCase.error &&
            error.message.length > 0,
          `${testCase.type}: ${JSON.stringify(testCase.input)}`
        );
      } else {
        assert.equal(
          normalizeWhitelistRuleValue(testCase.type, testCase.input),
          testCase.expected,
          `${testCase.type}: ${JSON.stringify(testCase.input)}`
        );
      }
    }
  });

  void test('inserts a new rule, normalizing the value and defaulting comment and id', async () => {
    const created = makeRow({ id: 'generated', value: 'example.com', comment: null });
    const { executor, fake } = fakeExecutor([[created]]);

    const result = await insertWhitelistRuleIfAbsent(executor, {
      groupId: 'group-1',
      type: 'whitelist',
      value: 'https://Example.com/',
    });

    assert.deepEqual(result, { row: created, created: true });
    const inserted = fake.trace[0];
    assert.equal(inserted?.kind, 'insert');
    assert.equal(inserted?.onConflictDoNothing, true);
    assert.equal(inserted?.returning, true);
    assert.deepEqual(
      fake.trace.map((entry) => entry.kind),
      ['insert']
    );
    const values = inserted?.values as {
      id: string;
      groupId: string;
      type: string;
      value: string;
      comment: string | null;
    };
    assert.match(values.id, /^[0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12}$/);
    assert.equal(values.groupId, 'group-1');
    assert.equal(values.type, 'whitelist');
    assert.equal(values.value, 'example.com');
    assert.equal(values.comment, null);
  });

  void test('inserts with explicit id and comment', async () => {
    const created = makeRow({ id: 'explicit', value: 'docs.example.com', comment: 'Docs' });
    const { executor, fake } = fakeExecutor([[created]]);

    const result = await insertWhitelistRuleIfAbsent(executor, {
      id: 'explicit',
      groupId: 'group-1',
      type: 'whitelist',
      value: 'Docs.Example.com',
      comment: 'Docs',
    });

    assert.deepEqual(result, { row: created, created: true });
    const values = fake.trace[0]?.values as { id: string; comment: string | null };
    assert.equal(values.id, 'explicit');
    assert.equal(values.comment, 'Docs');
  });

  void test('insert conflict returns the existing row without a prior select', async () => {
    const existing = makeRow();
    const { executor, fake } = fakeExecutor([[], [existing]]);

    const result = await insertWhitelistRuleIfAbsent(executor, {
      groupId: 'group-1',
      type: 'whitelist',
      value: 'https://example.com/',
    });

    assert.deepEqual(result, { row: existing, created: false });
    assert.deepEqual(
      fake.trace.map((entry) => entry.kind),
      ['insert', 'select']
    );
    assert.equal(fake.trace[0]?.onConflictDoNothing, true);
    assert.equal(fake.trace[0]?.returning, true);
  });

  void test('insert conflict returns undefined row when the existing row cannot be read', async () => {
    const { executor } = fakeExecutor([[], []]);

    const result = await insertWhitelistRuleIfAbsent(executor, {
      groupId: 'group-1',
      type: 'whitelist',
      value: 'example.com',
    });

    assert.deepEqual(result, { row: undefined, created: false });
  });

  void test('rejects invalid values before writing on insert', async () => {
    const { executor, fake } = fakeExecutor([]);

    await assert.rejects(
      () =>
        insertWhitelistRuleIfAbsent(executor, {
          groupId: 'group-1',
          type: 'whitelist',
          value: '   ',
        }),
      (error: unknown) => error instanceof WhitelistRuleError && error.code === 'BAD_REQUEST'
    );
    assert.equal(fake.trace.length, 0);
  });

  void test('bulk insert with no values does not query', async () => {
    const { executor, fake } = fakeExecutor([]);

    const rows = await bulkInsertWhitelistRules(executor, {
      groupId: 'group-1',
      type: 'whitelist',
      values: [],
    });

    assert.deepEqual(rows, []);
    assert.equal(fake.trace.length, 0);
  });

  void test('bulk insert normalizes, deduplicates, uses createId, and returns inserted rows', async () => {
    const first = makeRow({ id: 'id-1', value: 'a.com' });
    const second = makeRow({ id: 'id-2', value: 'b.com' });
    const { executor, fake } = fakeExecutor([[first, second]]);
    let sequence = 0;

    const rows = await bulkInsertWhitelistRules(executor, {
      groupId: 'group-1',
      type: 'whitelist',
      values: ['https://A.com/', ' a.com ', 'B.com'],
      createId: () => `id-${++sequence}`,
    });

    assert.deepEqual(rows, [first, second]);
    assert.deepEqual(
      fake.trace.map((entry) => entry.kind),
      ['insert']
    );
    const inserted = fake.trace[0]?.values as Array<{
      id: string;
      groupId: string;
      type: string;
      value: string;
      comment: string | null;
    }>;
    assert.deepEqual(
      inserted.map((row) => ({ id: row.id, value: row.value })),
      [
        { id: 'id-1', value: 'a.com' },
        { id: 'id-2', value: 'b.com' },
      ]
    );
    assert.equal(inserted[0]?.comment, null);
    assert.equal(fake.trace[0]?.onConflictDoNothing, true);
    assert.equal(fake.trace[0]?.returning, true);
  });

  void test('bulk insert rejects the whole batch on an invalid value without writing', async () => {
    const { executor, fake } = fakeExecutor([]);

    await assert.rejects(
      () =>
        bulkInsertWhitelistRules(executor, {
          groupId: 'group-1',
          type: 'whitelist',
          values: ['valid.com', 'not a domain'],
        }),
      (error: unknown) => error instanceof WhitelistRuleError && error.code === 'BAD_REQUEST'
    );
    assert.equal(fake.trace.length, 0);
  });

  void test('update works by id without groupId and updates comment', async () => {
    const existing = makeRow();
    const updated = makeRow({ comment: 'New comment' });
    const { executor, fake } = fakeExecutor([[existing], [updated]]);

    const result = await updateWhitelistRule(executor, {
      id: 'rule-1',
      comment: 'New comment',
    });

    assert.deepEqual(result, { row: updated, valueChanged: false });
    assert.deepEqual(
      fake.trace.map((entry) => entry.kind),
      ['select', 'update']
    );
    assert.deepEqual(fake.trace[1]?.set, { comment: 'New comment' });
    assert.equal(fake.trace[1]?.returning, true);
  });

  void test('update with a foreign groupId throws NOT_FOUND', async () => {
    const existing = makeRow({ groupId: 'group-1' });
    const { executor, fake } = fakeExecutor([[existing]]);

    await assert.rejects(
      () => updateWhitelistRule(executor, { id: 'rule-1', groupId: 'group-2', value: 'new.com' }),
      (error: unknown) =>
        error instanceof WhitelistRuleError &&
        error.code === 'NOT_FOUND' &&
        error.message === 'Rule not found'
    );
    assert.deepEqual(
      fake.trace.map((entry) => entry.kind),
      ['select']
    );
  });

  void test('update throws NOT_FOUND when the rule does not exist', async () => {
    const { executor } = fakeExecutor([[]]);

    await assert.rejects(
      () => updateWhitelistRule(executor, { id: 'missing', value: 'new.com' }),
      (error: unknown) => error instanceof WhitelistRuleError && error.code === 'NOT_FOUND'
    );
  });

  void test('update throws CONFLICT when another rule has the target value', async () => {
    const existing = makeRow({ id: 'rule-1', value: 'old.com' });
    const duplicate = makeRow({ id: 'rule-2', value: 'new.com' });
    const { executor, fake } = fakeExecutor([[existing], [duplicate]]);

    await assert.rejects(
      () => updateWhitelistRule(executor, { id: 'rule-1', value: 'https://new.com/' }),
      (error: unknown) =>
        error instanceof WhitelistRuleError &&
        error.code === 'CONFLICT' &&
        error.message === 'A rule with this value already exists'
    );
    assert.deepEqual(
      fake.trace.map((entry) => entry.kind),
      ['select', 'select']
    );
  });

  void test('update translates direct and nested 23505 unique violations to CONFLICT', async () => {
    for (const uniqueError of [
      Object.assign(new Error('duplicate'), { code: '23505' }),
      Object.assign(new Error('duplicate'), { cause: { code: '23505' } }),
    ]) {
      const existing = makeRow({ value: 'old.com' });
      const { executor } = fakeExecutor([[existing], [], uniqueError]);

      await assert.rejects(
        () => updateWhitelistRule(executor, { id: 'rule-1', value: 'new.com' }),
        (error: unknown) => error instanceof WhitelistRuleError && error.code === 'CONFLICT'
      );
    }
  });

  void test('update with a changed value sets valueChanged and normalizes for path types', async () => {
    const existing = makeRow({ type: 'allowed_path', value: 'example.com/docs' });
    const updated = makeRow({ type: 'allowed_path', value: 'example.com/docs/' });
    const { executor, fake } = fakeExecutor([[existing], [], [updated]]);

    const result = await updateWhitelistRule(executor, {
      id: 'rule-1',
      value: 'HTTPS://Example.com/Docs/',
    });

    assert.deepEqual(result, { row: updated, valueChanged: true });
    const updateEntry = fake.trace.find((entry) => entry.kind === 'update');
    assert.deepEqual(updateEntry?.set, { value: 'example.com/docs/' });
    assert.equal(updateEntry?.returning, true);
  });

  void test('update with the same normalized value reports valueChanged false without extra queries', async () => {
    const existing = makeRow({ value: 'example.com' });
    const { executor, fake } = fakeExecutor([[existing]]);

    const result = await updateWhitelistRule(executor, {
      id: 'rule-1',
      value: 'https://EXAMPLE.COM/',
    });

    assert.deepEqual(result, { row: existing, valueChanged: false });
    assert.deepEqual(
      fake.trace.map((entry) => entry.kind),
      ['select']
    );
  });

  void test('update falls back to the merged row when update returning is empty', async () => {
    const existing = makeRow();
    const { executor } = fakeExecutor([[existing], []]);

    const result = await updateWhitelistRule(executor, {
      id: 'rule-1',
      comment: 'New comment',
    });

    assert.deepEqual(result, {
      row: { ...existing, comment: 'New comment' },
      valueChanged: false,
    });
  });

  void test('update rejects an invalid value', async () => {
    const existing = makeRow();
    const { executor } = fakeExecutor([[existing]]);

    await assert.rejects(
      () => updateWhitelistRule(executor, { id: 'rule-1', value: 'not a domain' }),
      (error: unknown) => error instanceof WhitelistRuleError && error.code === 'BAD_REQUEST'
    );
  });

  void test('set enabled updates by id without groupId', async () => {
    const existing = makeRow({ enabled: 1 });
    const updated = makeRow({ enabled: 0 });
    const { executor, fake } = fakeExecutor([[existing], [updated]]);

    const result = await setWhitelistRuleEnabled(executor, { id: 'rule-1', enabled: false });

    assert.deepEqual(result, { row: updated, changed: true });
    assert.deepEqual(
      fake.trace.map((entry) => entry.kind),
      ['select', 'update']
    );
    assert.deepEqual(fake.trace[1]?.set, { enabled: 0 });
  });

  void test('set enabled with a foreign groupId throws NOT_FOUND', async () => {
    const existing = makeRow({ groupId: 'group-1' });
    const { executor, fake } = fakeExecutor([[existing]]);

    await assert.rejects(
      () => setWhitelistRuleEnabled(executor, { id: 'rule-1', groupId: 'group-2', enabled: true }),
      (error: unknown) => error instanceof WhitelistRuleError && error.code === 'NOT_FOUND'
    );
    assert.deepEqual(
      fake.trace.map((entry) => entry.kind),
      ['select']
    );
  });

  void test('set enabled with the same state reports changed false without updating', async () => {
    const existing = makeRow({ enabled: 1 });
    const { executor, fake } = fakeExecutor([[existing]]);

    const result = await setWhitelistRuleEnabled(executor, { id: 'rule-1', enabled: true });

    assert.deepEqual(result, { row: existing, changed: false });
    assert.deepEqual(
      fake.trace.map((entry) => entry.kind),
      ['select']
    );
  });

  void test('set enabled falls back to the merged row when update returning is empty', async () => {
    const existing = makeRow({ enabled: 1 });
    const { executor } = fakeExecutor([[existing], []]);

    const result = await setWhitelistRuleEnabled(executor, { id: 'rule-1', enabled: false });

    assert.deepEqual(result, { row: { ...existing, enabled: 0 }, changed: true });
  });

  void test('set rules enabled by ids with no ids returns zeros without querying', async () => {
    const { executor, fake } = fakeExecutor([]);

    const result = await setWhitelistRulesEnabledByIds(executor, { ids: [], enabled: true });

    assert.deepEqual(result, { updatedCount: 0, affectedGroupIds: [] });
    assert.equal(fake.trace.length, 0);
  });

  void test('set rules enabled by ids deduplicates ids and returns unique affected groups', async () => {
    const { executor, fake } = fakeExecutor([
      [{ groupId: 'group-1' }, { groupId: 'group-2' }, { groupId: 'group-1' }],
    ]);

    const result = await setWhitelistRulesEnabledByIds(executor, {
      ids: ['rule-1', 'rule-1', 'rule-2', 'rule-3'],
      enabled: true,
    });

    assert.deepEqual(result, { updatedCount: 3, affectedGroupIds: ['group-1', 'group-2'] });
    assert.deepEqual(
      fake.trace.map((entry) => entry.kind),
      ['update']
    );
    assert.equal(fake.trace[0]?.returning, true);
    assert.deepEqual(fake.trace[0]?.set, { enabled: 1 });
    assert.deepEqual(
      whereValues(fake.trace[0]).filter((value) => typeof value === 'string'),
      ['rule-1', 'rule-2', 'rule-3']
    );
  });

  void test('delete without groupId returns the real deleted groupId', async () => {
    const { executor, fake } = fakeExecutor([
      [
        makeRow({
          groupId: 'group-real',
          enabled: 0,
          comment: 'for the lab',
          expiresAt: new Date('2026-12-19T11:00:00Z'),
          boundClassroomId: 'classroom-3',
          boundGroupSource: 'schedule',
          restoreDisabled: true,
        }),
      ],
    ]);

    const result = await deleteWhitelistRule(executor, { id: 'rule-1' });

    assert.deepEqual(result, {
      deleted: true,
      groupId: 'group-real',
      deletedRules: [
        {
          groupId: 'group-real',
          type: 'whitelist',
          value: 'example.com',
          enabled: false,
          comment: 'for the lab',
          expiresAt: '2026-12-19T11:00:00.000Z',
          boundClassroomId: 'classroom-3',
          boundGroupSource: 'schedule',
          restoreDisabled: true,
        },
      ],
    });
    assert.deepEqual(
      fake.trace.map((entry) => entry.kind),
      ['delete']
    );
    assert.equal(fake.trace[0]?.returning, true);
  });

  void test('delete without groupId and no matching row returns deleted false', async () => {
    const { executor } = fakeExecutor([[]]);

    const result = await deleteWhitelistRule(executor, { id: 'missing' });

    assert.deepEqual(result, { deleted: false, groupId: null, deletedRules: [] });
  });

  void test('delete with groupId and no matching row throws NOT_FOUND', async () => {
    const { executor } = fakeExecutor([[]]);

    await assert.rejects(
      () => deleteWhitelistRule(executor, { id: 'rule-1', groupId: 'other-group' }),
      (error: unknown) =>
        error instanceof WhitelistRuleError &&
        error.code === 'NOT_FOUND' &&
        error.message === 'Rule not found'
    );
  });

  void test('delete by ids with no ids returns zeros without querying', async () => {
    const { executor, fake } = fakeExecutor([]);

    const result = await deleteWhitelistRulesByIds(executor, []);

    assert.deepEqual(result, { deletedRules: [], affectedGroupIds: [] });
    assert.equal(fake.trace.length, 0);
  });

  void test('delete by ids deduplicates ids and returns unique affected groups', async () => {
    const { executor, fake } = fakeExecutor([
      [
        makeRow({ value: 'a.test' }),
        makeRow({ groupId: 'group-2', value: 'b.test' }),
        makeRow({ value: 'c.test' }),
      ],
    ]);

    const result = await deleteWhitelistRulesByIds(executor, [
      'rule-1',
      'rule-1',
      'rule-2',
      'rule-3',
    ]);

    assert.deepEqual(
      result.deletedRules.map((rule) => rule.value),
      ['a.test', 'b.test', 'c.test']
    );
    assert.deepEqual(result.affectedGroupIds, ['group-1', 'group-2']);
    assert.deepEqual(
      fake.trace.map((entry) => entry.kind),
      ['delete']
    );
    assert.equal(fake.trace[0]?.returning, true);
    assert.deepEqual(
      whereValues(fake.trace[0]).filter((value) => typeof value === 'string'),
      ['rule-1', 'rule-2', 'rule-3']
    );
  });

  void test('delete blocked rules by value with no values returns zero without querying', async () => {
    const { executor, fake } = fakeExecutor([]);

    const deleted = await deleteBlockedRulesByValue(executor, { groupId: 'group-1', values: [] });

    assert.equal(deleted, 0);
    assert.equal(fake.trace.length, 0);
  });

  void test('delete blocked rules by value ignores whitespace-only values without querying', async () => {
    const { executor, fake } = fakeExecutor([]);

    const deleted = await deleteBlockedRulesByValue(executor, {
      groupId: 'group-1',
      values: ['', '   ', '\t'],
    });

    assert.equal(deleted, 0);
    assert.equal(fake.trace.length, 0);
  });

  void test('delete blocked rules by value removes legacy and cleaned unions without validating', async () => {
    const { executor, fake } = fakeExecutor([[{ id: 'rule-1' }, { id: 'rule-2' }]]);

    const deleted = await deleteBlockedRulesByValue(executor, {
      groupId: 'group-1',
      values: ['https://Blocked.com/', 'not a domain', '', '  '],
    });

    assert.equal(deleted, 2);
    assert.deepEqual(
      fake.trace.map((entry) => entry.kind),
      ['delete']
    );
    assert.equal(fake.trace[0]?.returning, true);
    const values = whereValues(fake.trace[0]).filter((value) => typeof value === 'string');
    assert.ok(values.includes('https://Blocked.com/'));
    assert.ok(values.includes('blocked.com'));
    assert.ok(values.includes('not a domain'));
  });

  void test('enable by value returns true only when a disabled row was updated', async () => {
    const { executor, fake } = fakeExecutor([[{ id: 'rule-1' }], []]);

    assert.equal(
      await enableWhitelistRuleByValue(executor, {
        groupId: 'group-1',
        type: 'whitelist',
        value: 'https://Example.com/',
      }),
      true
    );
    assert.equal(
      await enableWhitelistRuleByValue(executor, {
        groupId: 'group-1',
        type: 'whitelist',
        value: 'example.com',
      }),
      false
    );
    assert.deepEqual(
      fake.trace.map((entry) => entry.kind),
      ['update', 'update']
    );
    assert.equal(fake.trace[0]?.returning, true);
    assert.deepEqual(fake.trace[0]?.set, { enabled: 1 });
    const values = whereValues(fake.trace[0]).filter((value) => typeof value === 'string');
    assert.ok(values.includes('example.com'));
    assert.ok(values.includes('whitelist'));
    assert.ok(values.includes('group-1'));
  });

  void test('enable by value validates the value before querying', async () => {
    const { executor, fake } = fakeExecutor([]);

    await assert.rejects(
      () =>
        enableWhitelistRuleByValue(executor, {
          groupId: 'group-1',
          type: 'whitelist',
          value: '   ',
        }),
      (error: unknown) => error instanceof WhitelistRuleError && error.code === 'BAD_REQUEST'
    );
    assert.equal(fake.trace.length, 0);
  });

  void test('queries return rows or null and short-circuit empty id lists', async () => {
    const row = makeRow();
    const { executor, fake } = fakeExecutor([[row], [row]]);

    assert.deepEqual(await getWhitelistRuleById(executor, 'rule-1'), row);
    assert.deepEqual(await getWhitelistRulesByIds(executor, []), []);
    assert.deepEqual(await getWhitelistRulesByIds(executor, ['rule-1']), [row]);
    assert.deepEqual(
      fake.trace.map((entry) => entry.kind),
      ['select', 'select']
    );

    const missing = fakeExecutor([[]]).executor;
    assert.equal(await getWhitelistRuleById(missing, 'missing'), null);
  });

  void test('get rules by group applies optional type and enabled filters', async () => {
    const row = makeRow({ type: 'blocked_path', value: 'example.com/ads' });
    const { executor, fake } = fakeExecutor([[row]]);

    const rows = await getWhitelistRulesByGroup(executor, 'group-1', {
      type: 'blocked_path',
      enabled: false,
    });

    assert.deepEqual(rows, [row]);
    const sqlValues = whereValues(fake.trace[0]);
    assert.ok(sqlValues.includes('group-1'));
    assert.ok(sqlValues.includes('blocked_path'));
    assert.ok(sqlValues.includes(0));
  });

  void test('get rules by group without filters queries only by group', async () => {
    const row = makeRow();
    const { executor, fake } = fakeExecutor([[row]]);

    const rows = await getWhitelistRulesByGroup(executor, 'group-1');

    assert.deepEqual(rows, [row]);
    const values = whereValues(fake.trace[0]).filter((value) => typeof value === 'string');
    assert.deepEqual(values, ['group-1']);
  });

  void test('apply approval creates a permanent rule when absent', async () => {
    const value = randomHost();
    const { executor, fake } = fakeExecutor([[], []]);

    const result = await applyWhitelistApproval(executor, {
      id: 'rule-new',
      groupId: 'group-1',
      value,
      bounds: null,
    });

    assert.deepEqual(result, { outcome: 'created', changed: true });
    assert.deepEqual(
      fake.trace.map((entry) => entry.kind),
      ['select', 'insert']
    );
    assert.equal(fake.trace[0]?.lockStrength, 'update');
    assert.deepEqual(fake.trace[1]?.values, {
      id: 'rule-new',
      groupId: 'group-1',
      type: 'whitelist',
      value,
      enabled: 1,
      comment: null,
      expiresAt: null,
      boundClassroomId: null,
      boundGroupSource: null,
      restoreDisabled: false,
    });
  });

  void test('apply approval creates a temporary rule when absent', async () => {
    const value = randomHost();
    const bounds = randomBounds({
      boundClassroomId: 'classroom-1',
      boundGroupSource: 'schedule',
    });
    const { executor, fake } = fakeExecutor([[], []]);

    const result = await applyWhitelistApproval(executor, {
      id: 'rule-new',
      groupId: 'group-1',
      value,
      bounds,
    });

    assert.deepEqual(result, { outcome: 'created', changed: true });
    assert.deepEqual(
      fake.trace.map((entry) => entry.kind),
      ['select', 'insert']
    );
    assert.deepEqual(fake.trace[1]?.values, {
      id: 'rule-new',
      groupId: 'group-1',
      type: 'whitelist',
      value,
      enabled: 1,
      comment: null,
      expiresAt: bounds.expiresAt,
      boundClassroomId: 'classroom-1',
      boundGroupSource: 'schedule',
      restoreDisabled: false,
    });
  });

  void test('apply approval leaves an enabled permanent rule untouched', async () => {
    const value = randomHost();
    for (const bounds of [null, randomBounds()]) {
      const existing = makeRow({ value, enabled: 1, expiresAt: null });
      const { executor, fake } = fakeExecutor([[existing]]);

      const result = await applyWhitelistApproval(executor, {
        id: 'rule-new',
        groupId: 'group-1',
        value,
        bounds,
      });

      assert.deepEqual(result, { outcome: 'already_allowed', changed: false });
      assert.deepEqual(
        fake.trace.map((entry) => entry.kind),
        ['select']
      );
    }
  });

  void test('apply approval makes an enabled temporary rule permanent', async () => {
    const value = randomHost();
    const existing = makeRow({
      value,
      enabled: 1,
      expiresAt: new Date('2026-12-19T11:00:00Z'),
      boundClassroomId: 'classroom-1',
      boundGroupSource: 'schedule',
      restoreDisabled: true,
    });
    const { executor, fake } = fakeExecutor([[existing], []]);

    const result = await applyWhitelistApproval(executor, {
      id: 'rule-new',
      groupId: 'group-1',
      value,
      bounds: null,
    });

    assert.deepEqual(result, { outcome: 'made_permanent', changed: true });
    assert.deepEqual(fake.trace[1]?.set, {
      expiresAt: null,
      boundClassroomId: null,
      boundGroupSource: null,
      restoreDisabled: false,
    });
    assert.deepEqual(
      whereValues(fake.trace[1]).filter((item) => typeof item === 'string'),
      ['rule-1']
    );
  });

  void test('apply approval replaces the duration of an enabled temporary rule', async () => {
    const value = randomHost();
    const existing = makeRow({
      value,
      enabled: 1,
      expiresAt: new Date('2026-12-19T10:30:00Z'),
      boundClassroomId: 'classroom-1',
      boundGroupSource: 'schedule',
      restoreDisabled: true,
    });
    const bounds = randomBounds({
      boundClassroomId: 'classroom-2',
      boundGroupSource: 'manual',
    });
    const { executor, fake } = fakeExecutor([[existing], []]);

    const result = await applyWhitelistApproval(executor, {
      id: 'rule-new',
      groupId: 'group-1',
      value,
      bounds,
    });

    assert.deepEqual(result, { outcome: 'duration_replaced', changed: true });
    assert.deepEqual(fake.trace[1]?.set, {
      expiresAt: bounds.expiresAt,
      boundClassroomId: 'classroom-2',
      boundGroupSource: 'manual',
    });
    assert.equal((fake.trace[1]?.set as { restoreDisabled?: boolean }).restoreDisabled, undefined);
  });

  void test('apply approval reenables a disabled permanent rule', async () => {
    const value = randomHost();
    const existing = makeRow({ value, enabled: 0 });
    const { executor, fake } = fakeExecutor([[existing], []]);

    const result = await applyWhitelistApproval(executor, {
      id: 'rule-new',
      groupId: 'group-1',
      value,
      bounds: null,
    });

    assert.deepEqual(result, { outcome: 'reenabled', changed: true });
    assert.deepEqual(fake.trace[1]?.set, {
      enabled: 1,
      expiresAt: null,
      boundClassroomId: null,
      boundGroupSource: null,
      restoreDisabled: false,
    });
  });

  void test('apply approval reenables a disabled permanent rule as temporary with restore', async () => {
    const value = randomHost();
    const existing = makeRow({ value, enabled: 0 });
    const bounds = randomBounds();
    const { executor, fake } = fakeExecutor([[existing], []]);

    const result = await applyWhitelistApproval(executor, {
      id: 'rule-new',
      groupId: 'group-1',
      value,
      bounds,
    });

    assert.deepEqual(result, { outcome: 'reenabled', changed: true });
    assert.deepEqual(fake.trace[1]?.set, {
      enabled: 1,
      expiresAt: bounds.expiresAt,
      boundClassroomId: null,
      boundGroupSource: null,
      restoreDisabled: true,
    });
  });

  void test('lists temporary rules with their binding fields', async () => {
    const expiresAt = new Date('2026-12-19T11:00:00Z');
    const { executor, fake } = fakeExecutor([
      [
        {
          id: 'rule-1',
          groupId: 'group-1',
          expiresAt,
          boundClassroomId: 'classroom-1',
          boundGroupSource: 'schedule',
          restoreDisabled: true,
        },
      ],
    ]);

    const rows = await listTemporaryWhitelistRules(executor);

    assert.deepEqual(rows, [
      {
        id: 'rule-1',
        groupId: 'group-1',
        expiresAt,
        boundClassroomId: 'classroom-1',
        boundGroupSource: 'schedule',
        restoreDisabled: true,
      },
    ]);
    assert.equal(fake.trace[0]?.kind, 'select');
  });

  void test('expire rules deletes created temporaries and disables restored ones', async () => {
    const { executor, fake } = fakeExecutor([[{ groupId: 'group-1' }], [{ groupId: 'group-2' }]]);
    const first = expiringRule({ id: 'rule-1' });

    const result = await expireWhitelistRules(executor, [
      first,
      first,
      expiringRule({ id: 'rule-2' }),
    ]);

    assert.deepEqual([...result.groupIds].sort(), ['group-1', 'group-2']);
    assert.deepEqual(
      fake.trace.map((entry) => entry.kind),
      ['delete', 'update']
    );
    assert.deepEqual(fake.trace[1]?.set, {
      enabled: 0,
      expiresAt: null,
      boundClassroomId: null,
      boundGroupSource: null,
      restoreDisabled: false,
    });
  });

  void test('expire rules only matches rules still as they were listed', async () => {
    const { executor, fake } = fakeExecutor([[], []]);
    const rule = expiringRule({
      id: 'rule-1',
      expiresAt: new Date('2026-12-19T11:00:00.123Z'),
      boundClassroomId: 'classroom-1',
      boundGroupSource: 'schedule',
    });

    await expireWhitelistRules(executor, [rule]);

    for (const entry of fake.trace) {
      const values = whereValues(entry);
      assert.ok(values.includes('rule-1'));
      assert.ok(values.includes('2026-12-19T11:00:00.123Z'));
      assert.ok(values.includes('classroom-1'));
      assert.ok(values.includes('schedule'));
    }
  });

  void test('expire rules with no rules returns no groups without querying', async () => {
    const { executor, fake } = fakeExecutor([]);

    const result = await expireWhitelistRules(executor, []);

    assert.deepEqual(result, { groupIds: [] });
    assert.equal(fake.trace.length, 0);
  });

  void test('expire rules deduplicates affected group ids', async () => {
    const { executor } = fakeExecutor([
      [{ groupId: 'group-1' }, { groupId: 'group-1' }],
      [{ groupId: 'group-1' }, { groupId: 'group-2' }, { groupId: 'group-2' }],
    ]);

    const result = await expireWhitelistRules(executor, [
      expiringRule({ id: 'rule-1' }),
      expiringRule({ id: 'rule-2' }),
    ]);

    assert.deepEqual([...result.groupIds].sort(), ['group-1', 'group-2']);
  });

  void test('touch whitelist groups updated at deduplicates ids and skips empty lists', async () => {
    const empty = fakeExecutor([]);
    await touchWhitelistGroupsUpdatedAt(empty.executor, []);
    assert.equal(empty.fake.trace.length, 0);

    const { executor, fake } = fakeExecutor([[]]);
    await touchWhitelistGroupsUpdatedAt(executor, ['group-1', 'group-1']);

    assert.deepEqual(
      fake.trace.map((entry) => entry.kind),
      ['update']
    );
    assert.ok((fake.trace[0]?.set as { updatedAt?: unknown }).updatedAt instanceof Date);
    assert.deepEqual(
      whereValues(fake.trace[0]).filter((value) => typeof value === 'string'),
      ['group-1']
    );
  });
});

void describe('restoreDeletedRules', () => {
  const now = new Date('2026-12-19T10:00:00Z');
  const deleted: DeletedRule = {
    groupId: 'group-1',
    type: 'whitelist',
    value: 'example.com',
    enabled: true,
    comment: 'for the lab',
    expiresAt: '2026-12-19T11:00:00.000Z',
    boundClassroomId: 'classroom-3',
    boundGroupSource: 'schedule',
    restoreDisabled: false,
  };

  function insertedRow(fake: { trace: FakeTraceEntry[] }): Record<string, unknown> {
    const [row] = fake.trace[0]?.values as Record<string, unknown>[];
    assert.ok(row);
    return row;
  }

  void test('puts a temporary rule back with its expiry and class', async () => {
    const { executor, fake } = fakeExecutor([[{ groupId: 'group-1' }]]);

    const result = await restoreDeletedRules(executor, [deleted], now);

    assert.deepEqual(result, { restored: 1, groupIds: ['group-1'] });
    const { id, ...row } = insertedRow(fake);
    assert.equal(typeof id, 'string');
    assert.deepEqual(row, {
      groupId: 'group-1',
      type: 'whitelist',
      value: 'example.com',
      enabled: 1,
      comment: 'for the lab',
      expiresAt: new Date('2026-12-19T11:00:00Z'),
      boundClassroomId: 'classroom-3',
      boundGroupSource: 'schedule',
      restoreDisabled: false,
    });
    assert.equal(fake.trace[0]?.onConflictDoNothing, true);
  });

  void test('puts a disabled rule back disabled', async () => {
    const { executor, fake } = fakeExecutor([[{ groupId: 'group-1' }]]);

    await restoreDeletedRules(executor, [{ ...deleted, enabled: false, expiresAt: null }], now);

    const row = insertedRow(fake);
    assert.equal(row.enabled, 0);
    assert.equal(row.expiresAt, null);
    assert.equal(row.boundClassroomId, null);
    assert.equal(row.boundGroupSource, null);
  });

  void test('leaves out a temporary rule that has expired meanwhile', async () => {
    const { executor, fake } = fakeExecutor([]);

    const result = await restoreDeletedRules(
      executor,
      [{ ...deleted, expiresAt: now.toISOString() }],
      now
    );

    assert.deepEqual(result, { restored: 0, groupIds: [] });
    assert.equal(fake.trace.length, 0);
  });

  void test('an expired rule that was disabled before goes back to being disabled', async () => {
    const { executor, fake } = fakeExecutor([[{ groupId: 'group-1' }]]);

    await restoreDeletedRules(
      executor,
      [{ ...deleted, expiresAt: now.toISOString(), restoreDisabled: true }],
      now
    );

    const row = insertedRow(fake);
    assert.equal(row.enabled, 0);
    assert.equal(row.expiresAt, null);
    assert.equal(row.restoreDisabled, false);
  });

  void test('refuses a value that is not valid for its type', async () => {
    const { executor } = fakeExecutor([]);

    await assert.rejects(
      restoreDeletedRules(executor, [{ ...deleted, value: 'not a domain' }], now),
      (error: unknown) => error instanceof WhitelistRuleError && error.code === 'BAD_REQUEST'
    );
  });
});
