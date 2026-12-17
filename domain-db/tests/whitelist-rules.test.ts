import assert from 'node:assert/strict';
import { readFileSync } from 'node:fs';
import { describe, test } from 'node:test';

import {
  WhitelistRuleError,
  bulkInsertWhitelistRules,
  deleteBlockedRulesByValue,
  deleteWhitelistRule,
  deleteWhitelistRulesByIds,
  enableWhitelistRuleByValue,
  getWhitelistRuleById,
  getWhitelistRulesByGroup,
  getWhitelistRulesByIds,
  insertWhitelistRuleIfAbsent,
  normalizeWhitelistRuleValue,
  setWhitelistRuleEnabled,
  setWhitelistRulesEnabledByIds,
  touchWhitelistGroupsUpdatedAt,
  updateWhitelistRule,
  type WhitelistRuleRow,
} from '../src/whitelist-rules.js';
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
    for (const chunk of record.queryChunks) collectSqlValues(chunk, out);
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
    const { executor, fake } = fakeExecutor([[{ groupId: 'group-real' }]]);

    const result = await deleteWhitelistRule(executor, { id: 'rule-1' });

    assert.deepEqual(result, { deleted: true, groupId: 'group-real' });
    assert.deepEqual(
      fake.trace.map((entry) => entry.kind),
      ['delete']
    );
    assert.equal(fake.trace[0]?.returning, true);
  });

  void test('delete without groupId and no matching row returns deleted false', async () => {
    const { executor } = fakeExecutor([[]]);

    const result = await deleteWhitelistRule(executor, { id: 'missing' });

    assert.deepEqual(result, { deleted: false, groupId: null });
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

    assert.deepEqual(result, { deletedCount: 0, affectedGroupIds: [] });
    assert.equal(fake.trace.length, 0);
  });

  void test('delete by ids deduplicates ids and returns unique affected groups', async () => {
    const { executor, fake } = fakeExecutor([
      [{ groupId: 'group-1' }, { groupId: 'group-2' }, { groupId: 'group-1' }],
    ]);

    const result = await deleteWhitelistRulesByIds(executor, [
      'rule-1',
      'rule-1',
      'rule-2',
      'rule-3',
    ]);

    assert.deepEqual(result, { deletedCount: 3, affectedGroupIds: ['group-1', 'group-2'] });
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
