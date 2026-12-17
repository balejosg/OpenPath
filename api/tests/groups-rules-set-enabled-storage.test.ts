// api/tests/groups-rules-set-enabled-storage.test.ts
import { test, before } from 'node:test';
import assert from 'node:assert/strict';
import { eq, inArray } from 'drizzle-orm';
import { db, whitelistGroups, whitelistRules } from '../src/db/index.js';
import {
  createRule,
  updateRule,
  setRuleEnabled,
  bulkSetRulesEnabled,
} from '../src/lib/groups-storage-rules-mutation.js';

const GID = 'g-set-enabled';
const GID2 = 'g-bulk-reenable';
const GID3 = 'g-rules-race-and-path';
before(async () => {
  await db
    .insert(whitelistGroups)
    .values([
      { id: GID, name: GID, displayName: GID },
      { id: GID2, name: GID2, displayName: GID2 },
      { id: GID3, name: GID3, displayName: GID3 },
    ])
    .onConflictDoNothing();
  await db
    .insert(whitelistRules)
    .values([
      {
        id: 'se-1',
        groupId: GID,
        type: 'whitelist',
        value: 'a.example.com',
        enabled: 1,
      },
      {
        id: 'se-2',
        groupId: GID,
        type: 'whitelist',
        value: 'b.example.com',
        enabled: 1,
      },
      {
        id: 'se-bulk-1',
        groupId: GID2,
        type: 'whitelist',
        value: 'c.example.com',
        enabled: 1,
      },
      {
        id: 'se-bulk-2',
        groupId: GID2,
        type: 'whitelist',
        value: 'd.example.com',
        enabled: 1,
      },
    ])
    .onConflictDoNothing();
});

void test('setRuleEnabled disables a rule and returns it', async () => {
  const updated = await setRuleEnabled('se-1', false);
  assert.equal(updated?.enabled, false);
  const [row] = await db.select().from(whitelistRules).where(eq(whitelistRules.id, 'se-1'));
  assert.ok(row, 'expected row to exist');
  assert.equal(row.enabled, 0);
});

void test('setRuleEnabled with non-existent id returns null', async () => {
  assert.equal(await setRuleEnabled('nope', false), null);
});

void test('bulkSetRulesEnabled applies to multiple rules', async () => {
  const n = await bulkSetRulesEnabled(['se-1', 'se-2'], false);
  assert.equal(n, 2);
});

void test('bulkSetRulesEnabled re-enables previously disabled rules', async () => {
  await bulkSetRulesEnabled(['se-bulk-1', 'se-bulk-2'], false);
  const n = await bulkSetRulesEnabled(['se-bulk-1', 'se-bulk-2'], true);
  assert.equal(n, 2);
  const rows = await db
    .select()
    .from(whitelistRules)
    .where(inArray(whitelistRules.id, ['se-bulk-1', 'se-bulk-2']));
  assert.equal(rows.length, 2);
  for (const row of rows) {
    assert.equal(row.enabled, 1);
  }
});

void test('bulkSetRulesEnabled with empty ids returns 0', async () => {
  const n = await bulkSetRulesEnabled([], true);
  assert.equal(n, 0);
});

void test('concurrent createRule calls create once and report the other as duplicate', async () => {
  const value = `race-${Date.now().toString()}-${Math.random().toString(36).slice(2, 8)}.example.com`;
  const results = await Promise.all([
    createRule(GID3, 'whitelist', value),
    createRule(GID3, 'whitelist', value),
  ]);

  assert.equal(results.filter((result) => result.success).length, 1);
  const duplicate = results.find((result) => !result.success);
  assert.ok(duplicate);
  assert.equal(duplicate.error, 'Rule already exists');

  const rows = await db.select().from(whitelistRules).where(eq(whitelistRules.groupId, GID3));
  assert.equal(rows.filter((row) => row.value === value).length, 1);
});

void test('createRule and updateRule preserve the trailing slash for allowed_path', async () => {
  const token = `${Date.now().toString()}-${Math.random().toString(36).slice(2, 8)}`;
  const created = await createRule(
    GID3,
    'allowed_path',
    `HTTPS://Docs-${token}.Example.com/Guide/`
  );
  assert.equal(created.success, true);
  assert.ok(created.id);

  const [createdRow] = await db
    .select()
    .from(whitelistRules)
    .where(eq(whitelistRules.id, created.id ?? ''));
  assert.equal(createdRow?.value, `docs-${token}.example.com/guide/`);

  const updated = await updateRule({
    id: created.id ?? '',
    value: `HTTPS://Docs-${token}.Example.com/Next/`,
  });
  assert.equal(updated?.value, `docs-${token}.example.com/next/`);
});
