import assert from 'node:assert/strict';
import { randomUUID } from 'node:crypto';
import { after, before, beforeEach, describe, test } from 'node:test';

import { eq, sql } from 'drizzle-orm';

process.env.NODE_ENV = 'test';
process.env.OPENPATH_EXPORT_CACHE_MAX = '2';

const { db, whitelistGroups, whitelistRules } = await import('../src/db/index.js');
const { buildWhitelistEtag } = await import('../src/lib/server-assets.js');
const { ensureWhitelistGroup } = await import('./fixtures.js');
const { resetDb } = await import('./test-utils.js');
const groupsStorage = await import('../src/lib/groups-storage.js');
const {
  getGroupWhitelistCacheStats,
  getGroupWhitelistSnapshot,
  readGroupWhitelistVersion,
  renderGroupWhitelist,
  resetGroupWhitelistCacheForTests,
  runSingleFlight,
} = await import('../src/lib/group-whitelist-snapshot.js');

type RuleType = 'whitelist' | 'blocked_subdomain' | 'blocked_path' | 'allowed_path';

interface TestRule {
  id: string;
  type: RuleType;
  value: string;
  enabled?: number;
  comment?: string | null;
}

async function insertRules(groupId: string, rules: readonly TestRule[]): Promise<void> {
  for (const rule of rules) {
    await db.insert(whitelistRules).values({
      id: rule.id,
      groupId,
      type: rule.type,
      value: rule.value,
      enabled: rule.enabled ?? 1,
      comment: rule.comment ?? null,
    });
  }
}

async function createGroup(groupId: string, rules: readonly TestRule[] = []): Promise<void> {
  await ensureWhitelistGroup(groupId);
  await insertRules(groupId, rules);
}

const RENDER_RULES: readonly TestRule[] = [
  { id: 'render-w-z', type: 'whitelist', value: 'zeta.example.com' },
  { id: 'render-w-a', type: 'whitelist', value: 'alpha.example.com' },
  { id: 'render-w-off', type: 'whitelist', value: 'disabled.example.com', enabled: 0 },
  { id: 'render-sub', type: 'blocked_subdomain', value: 'cdn.example.com' },
  { id: 'render-path', type: 'blocked_path', value: 'example.com/path' },
  { id: 'render-allowed', type: 'allowed_path', value: 'example.com/allowed' },
];

function renderInput(
  rules: readonly TestRule[],
  enabled = true
): Parameters<typeof renderGroupWhitelist>[0] {
  return {
    enabled,
    rules: rules.map((rule) => ({
      type: rule.type,
      value: rule.value,
      enabled: (rule.enabled ?? 1) === 1,
    })),
  };
}

await describe('group whitelist snapshot', async () => {
  before(async () => {
    await resetDb();
  });

  beforeEach(async () => {
    await resetDb();
    resetGroupWhitelistCacheForTests();
  });

  after(async () => {
    await resetDb();
  });

  await test('render matches exportGroup and does not depend on input order', async () => {
    await createGroup('snapshot-render', RENDER_RULES);

    const exported = await groupsStorage.exportGroup('snapshot-render');
    assert.ok(exported);
    assert.strictEqual(renderGroupWhitelist(renderInput(RENDER_RULES)), exported);

    const reversed = [...RENDER_RULES].reverse();
    assert.strictEqual(renderGroupWhitelist(renderInput(reversed)), exported);

    await db
      .update(whitelistGroups)
      .set({ enabled: 0 })
      .where(eq(whitelistGroups.id, 'snapshot-render'));

    assert.strictEqual(await groupsStorage.exportGroup('snapshot-render'), '#DESACTIVADO\n');
    assert.strictEqual(renderGroupWhitelist(renderInput(RENDER_RULES, false)), '#DESACTIVADO\n');
  });

  await test('fingerprint does not depend on rule insertion order', async () => {
    const rules: readonly TestRule[] = [
      { id: 'order-a', type: 'whitelist', value: 'order-a.example.com' },
      { id: 'order-b', type: 'blocked_subdomain', value: 'order-b.example.com' },
      { id: 'order-c', type: 'blocked_path', value: 'order-c.example.com/path' },
    ];
    await createGroup('snapshot-order-1', rules);
    const reversedRules = [...rules]
      .reverse()
      .map((rule, index) => ({ ...rule, id: `order-reversed-${String(index)}` }));
    await createGroup('snapshot-order-2', reversedRules);

    const first = await readGroupWhitelistVersion('snapshot-order-1');
    const second = await readGroupWhitelistVersion('snapshot-order-2');
    assert.ok(first);
    assert.ok(second);
    assert.strictEqual(second.rulesFingerprint, first.rulesFingerprint);
  });

  await test('fingerprint changes with every content change', async () => {
    await createGroup('snapshot-fingerprint', [
      { id: 'fp-w', type: 'whitelist', value: 'base-whitelist.example.com' },
      { id: 'fp-sub', type: 'blocked_subdomain', value: 'base-sub.example.com' },
      { id: 'fp-path', type: 'blocked_path', value: 'base-path.example.com/path' },
      { id: 'fp-allowed', type: 'allowed_path', value: 'base-allowed.example.com/path' },
    ]);

    const baseline = await readGroupWhitelistVersion('snapshot-fingerprint');
    assert.ok(baseline);

    for (const [index, type] of (
      ['whitelist', 'blocked_subdomain', 'blocked_path', 'allowed_path'] as const
    ).entries()) {
      const id = `fp-add-${String(index)}`;
      const value = `added-${String(index)}.example.com`;
      await db.execute(
        sql`INSERT INTO whitelist_rules (id, group_id, type, value) VALUES (${id}, 'snapshot-fingerprint', ${type}, ${value})`
      );
      const afterAdd = await readGroupWhitelistVersion('snapshot-fingerprint');
      assert.ok(afterAdd);
      assert.notStrictEqual(afterAdd.rulesFingerprint, baseline.rulesFingerprint);

      await db.execute(sql`DELETE FROM whitelist_rules WHERE id = ${id}`);
      const afterDelete = await readGroupWhitelistVersion('snapshot-fingerprint');
      assert.ok(afterDelete);
      assert.strictEqual(afterDelete.rulesFingerprint, baseline.rulesFingerprint);
    }

    await db.update(whitelistRules).set({ enabled: 0 }).where(eq(whitelistRules.id, 'fp-w'));
    const afterDisable = await readGroupWhitelistVersion('snapshot-fingerprint');
    assert.ok(afterDisable);
    assert.notStrictEqual(afterDisable.rulesFingerprint, baseline.rulesFingerprint);

    await db.update(whitelistRules).set({ enabled: 1 }).where(eq(whitelistRules.id, 'fp-w'));
    const afterReenable = await readGroupWhitelistVersion('snapshot-fingerprint');
    assert.ok(afterReenable);
    assert.strictEqual(afterReenable.rulesFingerprint, baseline.rulesFingerprint);

    await db
      .update(whitelistRules)
      .set({ value: 'changed-sub.example.com' })
      .where(eq(whitelistRules.id, 'fp-sub'));
    const afterValueChange = await readGroupWhitelistVersion('snapshot-fingerprint');
    assert.ok(afterValueChange);
    assert.notStrictEqual(afterValueChange.rulesFingerprint, baseline.rulesFingerprint);

    await db
      .update(whitelistRules)
      .set({ comment: 'comment only' })
      .where(eq(whitelistRules.id, 'fp-sub'));
    const afterComment = await readGroupWhitelistVersion('snapshot-fingerprint');
    assert.ok(afterComment);
    assert.strictEqual(afterComment.rulesFingerprint, afterValueChange.rulesFingerprint);

    await db.execute(
      sql`INSERT INTO whitelist_rules (id, group_id, type, value, enabled) VALUES ('fp-disabled-add', 'snapshot-fingerprint', 'whitelist', 'disabled-add.example.com', 0)`
    );
    const afterDisabledAdd = await readGroupWhitelistVersion('snapshot-fingerprint');
    assert.ok(afterDisabledAdd);
    assert.strictEqual(afterDisabledAdd.rulesFingerprint, afterValueChange.rulesFingerprint);
  });

  await test('fingerprint changes when a rule type changes without changing its value', async () => {
    await createGroup('snapshot-type-change', [
      { id: 'type-change-w', type: 'whitelist', value: 'same-value.example.com' },
    ]);

    const baseline = await readGroupWhitelistVersion('snapshot-type-change');
    assert.ok(baseline);

    await db
      .update(whitelistRules)
      .set({ type: 'blocked_subdomain' })
      .where(eq(whitelistRules.id, 'type-change-w'));

    const afterTypeChange = await readGroupWhitelistVersion('snapshot-type-change');
    assert.ok(afterTypeChange);
    assert.notStrictEqual(afterTypeChange.rulesFingerprint, baseline.rulesFingerprint);
  });

  await test('fingerprint changes when replacing one rule with another', async () => {
    await createGroup('snapshot-swap', [
      { id: 'swap-a', type: 'whitelist', value: 'swap-a.example.com' },
      { id: 'swap-b', type: 'whitelist', value: 'swap-b.example.com' },
    ]);

    const baseline = await readGroupWhitelistVersion('snapshot-swap');
    assert.ok(baseline);

    await db.execute(sql`DELETE FROM whitelist_rules WHERE id = 'swap-b'`);
    await db.execute(
      sql`INSERT INTO whitelist_rules (id, group_id, type, value) VALUES ('swap-c', 'snapshot-swap', 'whitelist', 'swap-c.example.com')`
    );

    const afterSwap = await readGroupWhitelistVersion('snapshot-swap');
    assert.ok(afterSwap);
    assert.notStrictEqual(afterSwap.rulesFingerprint, baseline.rulesFingerprint);
  });

  await test('empty group has a fixed fingerprint and hits on the second read', async () => {
    await createGroup('snapshot-empty');

    const first = await getGroupWhitelistSnapshot('snapshot-empty');
    const second = await getGroupWhitelistSnapshot('snapshot-empty');

    assert.ok(first);
    assert.ok(second);
    assert.strictEqual(first.content, '\n');
    assert.strictEqual(first.etag, second.etag);

    const version = await readGroupWhitelistVersion('snapshot-empty');
    const secondVersion = await readGroupWhitelistVersion('snapshot-empty');
    assert.ok(version);
    assert.ok(secondVersion);
    assert.strictEqual(version.rulesFingerprint, '0:0:0');
    assert.strictEqual(secondVersion.rulesFingerprint, version.rulesFingerprint);

    const stats = getGroupWhitelistCacheStats();
    assert.strictEqual(stats.fills, 1);
    assert.strictEqual(stats.hits, 1);
  });

  await test('second read without changes is a cache hit with the unchanged ETag formula', async () => {
    await createGroup('snapshot-hit', RENDER_RULES);

    const first = await getGroupWhitelistSnapshot('snapshot-hit');
    const second = await getGroupWhitelistSnapshot('snapshot-hit');

    assert.ok(first);
    assert.ok(second);
    assert.strictEqual(second.etag, first.etag);
    assert.strictEqual(second.content, first.content);

    const group = await groupsStorage.getGroupMetaById('snapshot-hit');
    const exported = await groupsStorage.exportGroup('snapshot-hit');
    assert.ok(group);
    assert.ok(exported);
    assert.strictEqual(
      first.etag,
      buildWhitelistEtag({
        groupId: 'snapshot-hit',
        updatedAt: group.updatedAt,
        enabled: group.enabled,
        content: exported,
      })
    );

    const stats = getGroupWhitelistCacheStats();
    assert.strictEqual(stats.fills, 1);
    assert.strictEqual(stats.hits, 1);
  });

  await test('direct writes without touching the group invalidate the snapshot', async () => {
    await createGroup('snapshot-direct', [
      { id: 'direct-keep', type: 'whitelist', value: 'keep.example.com' },
      { id: 'direct-remove', type: 'whitelist', value: 'remove.example.com' },
    ]);

    const initial = await getGroupWhitelistSnapshot('snapshot-direct');
    assert.ok(initial);
    assert.ok(initial.content.includes('keep.example.com'));
    assert.ok(initial.content.includes('remove.example.com'));

    await db.execute(
      sql`INSERT INTO whitelist_rules (id, group_id, type, value) VALUES ('direct-new', 'snapshot-direct', 'whitelist', 'new.example.com')`
    );
    const afterInsert = await getGroupWhitelistSnapshot('snapshot-direct');
    assert.ok(afterInsert);
    assert.ok(afterInsert.content.includes('new.example.com'));
    assert.notStrictEqual(afterInsert.etag, initial.etag);

    await db.execute(sql`UPDATE whitelist_rules SET enabled = 0 WHERE id = 'direct-keep'`);
    const afterDisable = await getGroupWhitelistSnapshot('snapshot-direct');
    assert.ok(afterDisable);
    assert.ok(!afterDisable.content.includes('keep.example.com'));
    assert.notStrictEqual(afterDisable.etag, afterInsert.etag);

    await db.execute(sql`DELETE FROM whitelist_rules WHERE id = 'direct-new'`);
    const afterDelete = await getGroupWhitelistSnapshot('snapshot-direct');
    assert.ok(afterDelete);
    assert.ok(!afterDelete.content.includes('new.example.com'));
    assert.notStrictEqual(afterDelete.etag, afterDisable.etag);

    const version = await readGroupWhitelistVersion('snapshot-direct');
    assert.ok(version);
    assert.strictEqual(version.updatedAt.getTime(), initial.updatedAt.getTime());
  });

  await test('disable and re-enable the group changes the served content and ETag', async () => {
    await createGroup('snapshot-toggle', [
      { id: 'toggle-w', type: 'whitelist', value: 'toggle.example.com' },
    ]);

    const enabledSnapshot = await getGroupWhitelistSnapshot('snapshot-toggle');
    assert.ok(enabledSnapshot);
    assert.ok(enabledSnapshot.content.includes('toggle.example.com'));

    await db
      .update(whitelistGroups)
      .set({ enabled: 0 })
      .where(eq(whitelistGroups.id, 'snapshot-toggle'));
    const disabledSnapshot = await getGroupWhitelistSnapshot('snapshot-toggle');
    assert.ok(disabledSnapshot);
    assert.strictEqual(disabledSnapshot.enabled, false);
    assert.strictEqual(disabledSnapshot.content, '#DESACTIVADO\n');
    assert.notStrictEqual(disabledSnapshot.etag, enabledSnapshot.etag);

    await db
      .update(whitelistGroups)
      .set({ enabled: 1 })
      .where(eq(whitelistGroups.id, 'snapshot-toggle'));
    const reenabledSnapshot = await getGroupWhitelistSnapshot('snapshot-toggle');
    assert.ok(reenabledSnapshot);
    assert.strictEqual(reenabledSnapshot.content, enabledSnapshot.content);
    assert.strictEqual(reenabledSnapshot.etag, enabledSnapshot.etag);
  });

  await test('deleted group returns null and drops the entry', async () => {
    await createGroup('snapshot-deleted', [
      { id: 'deleted-w', type: 'whitelist', value: 'deleted.example.com' },
    ]);

    const snapshot = await getGroupWhitelistSnapshot('snapshot-deleted');
    assert.ok(snapshot);
    assert.strictEqual(getGroupWhitelistCacheStats().entries, 1);

    await db.execute(sql`DELETE FROM whitelist_groups WHERE id = 'snapshot-deleted'`);

    assert.strictEqual(await getGroupWhitelistSnapshot('snapshot-deleted'), null);
    assert.strictEqual(getGroupWhitelistCacheStats().entries, 0);
    assert.strictEqual(await readGroupWhitelistVersion('snapshot-deleted'), null);
  });

  await test('concurrent reads after a change fill once', async () => {
    await createGroup('snapshot-concurrent', [
      { id: 'concurrent-w', type: 'whitelist', value: 'concurrent.example.com' },
    ]);

    await getGroupWhitelistSnapshot('snapshot-concurrent');
    assert.strictEqual(getGroupWhitelistCacheStats().fills, 1);

    await db.execute(
      sql`INSERT INTO whitelist_rules (id, group_id, type, value) VALUES ('concurrent-new', 'snapshot-concurrent', 'whitelist', 'new-concurrent.example.com')`
    );

    const snapshots = await Promise.all(
      Array.from({ length: 30 }, () => getGroupWhitelistSnapshot('snapshot-concurrent'))
    );

    const etags = new Set(snapshots.map((snapshot) => snapshot?.etag));
    assert.strictEqual(etags.size, 1);
    for (const snapshot of snapshots) {
      assert.ok(snapshot);
      assert.ok(snapshot.content.includes('new-concurrent.example.com'));
    }
    assert.strictEqual(getGroupWhitelistCacheStats().fills, 2);
  });

  await test('the cache evicts the oldest entry at its configured limit', async () => {
    await createGroup('snapshot-lru-1', [
      { id: 'lru-1-w', type: 'whitelist', value: 'lru-1.example.com' },
    ]);
    await createGroup('snapshot-lru-2', [
      { id: 'lru-2-w', type: 'whitelist', value: 'lru-2.example.com' },
    ]);
    await createGroup('snapshot-lru-3', [
      { id: 'lru-3-w', type: 'whitelist', value: 'lru-3.example.com' },
    ]);

    assert.ok(await getGroupWhitelistSnapshot('snapshot-lru-1'));
    assert.ok(await getGroupWhitelistSnapshot('snapshot-lru-2'));
    assert.strictEqual(getGroupWhitelistCacheStats().entries, 2);

    assert.ok(await getGroupWhitelistSnapshot('snapshot-lru-3'));
    assert.strictEqual(getGroupWhitelistCacheStats().entries, 2);

    const fillsBeforeReload = getGroupWhitelistCacheStats().fills;
    assert.ok(await getGroupWhitelistSnapshot('snapshot-lru-1'));
    assert.strictEqual(getGroupWhitelistCacheStats().fills, fillsBeforeReload + 1);
  });

  await test('expired temporary rules are excluded from snapshot and export', async () => {
    const host = `${randomUUID().slice(0, 12)}.example.test`;
    const soonHost = `${randomUUID().slice(0, 12)}.example.test`;
    const groupId = `snapshot-temp-${randomUUID().slice(0, 8)}`;
    await ensureWhitelistGroup(groupId);
    await db.insert(whitelistRules).values([
      {
        id: `expired-${randomUUID().slice(0, 8)}`,
        groupId,
        type: 'whitelist',
        value: host,
        enabled: 1,
        expiresAt: new Date(Date.now() - 1000),
      },
      {
        id: `future-${randomUUID().slice(0, 8)}`,
        groupId,
        type: 'whitelist',
        value: soonHost,
        enabled: 1,
        expiresAt: new Date(Date.now() + 60_000),
      },
    ]);

    const snapshot = await getGroupWhitelistSnapshot(groupId);
    assert.ok(snapshot);
    assert.ok(!snapshot.content.includes(host));
    assert.ok(snapshot.content.includes(soonHost));

    const exported = await groupsStorage.exportGroup(groupId);
    assert.ok(exported);
    assert.ok(!exported.includes(host));
    assert.ok(exported.includes(soonHost));
  });

  await test('a temporary rule stops affecting the ETag once it expires without a sweep', async () => {
    const host = `${randomUUID().slice(0, 12)}.example.test`;
    const groupId = `snapshot-expiry-${randomUUID().slice(0, 8)}`;
    await ensureWhitelistGroup(groupId);
    await db.execute(sql`
      INSERT INTO whitelist_rules (id, group_id, type, value, enabled, expires_at)
      VALUES (${`expires-${randomUUID().slice(0, 8)}`}, ${groupId}, 'whitelist', ${host}, 1, now() + interval '1 second')
    `);

    const beforeExpiry = await getGroupWhitelistSnapshot(groupId);
    assert.ok(beforeExpiry);
    assert.ok(beforeExpiry.content.includes(host));
    const beforeVersion = await readGroupWhitelistVersion(groupId);
    assert.ok(beforeVersion);

    await new Promise((resolve) => setTimeout(resolve, 1500));

    const version = await readGroupWhitelistVersion(groupId);
    assert.ok(version);
    assert.notStrictEqual(version.rulesFingerprint, beforeVersion.rulesFingerprint);
    const afterExpiry = await getGroupWhitelistSnapshot(groupId);
    assert.ok(afterExpiry);
    assert.ok(!afterExpiry.content.includes(host));
    assert.notStrictEqual(afterExpiry.etag, beforeExpiry.etag);
  });

  await test('the expiry sweep keeps a rule changed after it was listed', async () => {
    const { applyWhitelistApproval, expireWhitelistRules, listTemporaryWhitelistRules } =
      await import('@openpath/domain-db/whitelist-rules');
    const groupId = `snapshot-race-${randomUUID().slice(0, 8)}`;
    await ensureWhitelistGroup(groupId);
    const madePermanent = `${randomUUID().slice(0, 12)}.example.test`;
    const extended = `${randomUUID().slice(0, 12)}.example.test`;
    const locked = `${randomUUID().slice(0, 12)}.example.test`;
    const untouched = `${randomUUID().slice(0, 12)}.example.test`;
    // Inserted with now(): microsecond expiries, as a manual SQL write would leave them.
    for (const host of [madePermanent, extended, locked, untouched]) {
      await db.execute(sql`
        INSERT INTO whitelist_rules (id, group_id, type, value, enabled, expires_at)
        VALUES (${`race-${randomUUID().slice(0, 8)}`}, ${groupId}, 'whitelist', ${host}, 1, now() - interval '1 second')
      `);
    }

    const listed = (await listTemporaryWhitelistRules(db)).filter(
      (rule) => rule.groupId === groupId
    );
    assert.equal(listed.length, 4);

    await applyWhitelistApproval(db, {
      id: randomUUID(),
      groupId,
      value: madePermanent,
      bounds: null,
    });
    await applyWhitelistApproval(db, {
      id: randomUUID(),
      groupId,
      value: extended,
      bounds: {
        expiresAt: new Date(Date.now() + 3_600_000),
        boundClassroomId: null,
        boundGroupSource: null,
      },
    });

    // An approval still in flight holds the row: the sweep waits for it and then
    // sees the new expiry.
    let releaseApproval!: () => void;
    const approvalHeld = new Promise<void>((resolve) => {
      releaseApproval = resolve;
    });
    let approvalLocked!: () => void;
    const lockTaken = new Promise<void>((resolve) => {
      approvalLocked = resolve;
    });
    const inFlightApproval = db.transaction(async (tx) => {
      await applyWhitelistApproval(tx, { id: randomUUID(), groupId, value: locked, bounds: null });
      approvalLocked();
      await approvalHeld;
    });
    await lockTaken;
    const sweep = expireWhitelistRules(db, listed);
    await new Promise((resolve) => setTimeout(resolve, 200));
    releaseApproval();
    await inFlightApproval;
    const result = await sweep;

    assert.deepEqual(result.groupIds, [groupId]);
    const remaining = await db
      .select({ value: whitelistRules.value, expiresAt: whitelistRules.expiresAt })
      .from(whitelistRules)
      .where(eq(whitelistRules.groupId, groupId));
    const byValue = new Map(remaining.map((row) => [row.value, row.expiresAt]));
    assert.equal(byValue.has(untouched), false);
    assert.equal(byValue.get(madePermanent), null);
    assert.equal(byValue.get(locked), null);
    const extendedExpiry = byValue.get(extended);
    assert.ok(extendedExpiry instanceof Date && extendedExpiry.getTime() > Date.now());
  });

  await test('permanentOnly excludes temporary rules', async () => {
    const groupId = `snapshot-perm-${randomUUID().slice(0, 8)}`;
    await ensureWhitelistGroup(groupId);
    const permanentHost = `${randomUUID().slice(0, 12)}.example.test`;
    const temporaryHost = `${randomUUID().slice(0, 12)}.example.test`;
    await db.insert(whitelistRules).values([
      {
        id: `perm-${randomUUID().slice(0, 8)}`,
        groupId,
        type: 'whitelist',
        value: permanentHost,
        enabled: 1,
      },
      {
        id: `temp-${randomUUID().slice(0, 8)}`,
        groupId,
        type: 'whitelist',
        value: temporaryHost,
        enabled: 1,
        expiresAt: new Date(Date.now() + 60_000),
      },
    ]);

    const rules = await groupsStorage.getRulesByGroup(groupId, undefined, undefined, {
      permanentOnly: true,
    });
    assert.deepEqual(
      rules.map((rule) => rule.value),
      [permanentHost]
    );
  });

  await test('single-flight forgets failed tasks', async () => {
    let calls = 0;
    const failingTask = (): Promise<never> => {
      calls += 1;
      return Promise.reject(new Error('fill failed'));
    };

    const results = await Promise.allSettled([
      runSingleFlight('failed-key', failingTask),
      runSingleFlight('failed-key', failingTask),
    ]);

    assert.strictEqual(calls, 1);
    assert.deepStrictEqual(
      results.map((result) => result.status),
      ['rejected', 'rejected']
    );

    await assert.rejects(() => runSingleFlight('failed-key', failingTask), /fill failed/);
    assert.strictEqual(calls, 2);
  });
});
