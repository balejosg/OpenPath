import { after, before, describe, test } from 'node:test';
import assert from 'node:assert';
import { randomUUID } from 'node:crypto';
import { asc, eq } from 'drizzle-orm';

import {
  type GroupStats,
  type GroupWithCounts,
  type Rule,
  type SystemStatus,
  startGroupsTestHarness,
  uniqueGroupName,
} from './groups-test-harness.js';
import { db } from '../src/db/index.js';
import { whitelistRules } from '../src/db/schema.js';
import { assertStatus, bearerAuth, parseTRPC, TEST_RUN_ID } from './test-utils.js';

let harness: Awaited<ReturnType<typeof startGroupsTestHarness>> | undefined;

function getHarness(): Awaited<ReturnType<typeof startGroupsTestHarness>> {
  if (harness === undefined) {
    throw new Error('Expected groups test harness to be initialized');
  }
  return harness;
}

await describe(
  'Groups Router - rules, bulk ops, clone and status',
  { timeout: 30000 },
  async () => {
    before(async () => {
      harness = await startGroupsTestHarness();
    });

    after(async () => {
      if (harness !== undefined) {
        await harness.close();
      }
    });

    await describe('Rule CRUD Operations', async () => {
      let ruleGroupId = '';
      let testRuleId = '';

      before(async () => {
        ruleGroupId = (
          await getHarness().createGroup({
            displayName: 'Rule Test Group',
            name: uniqueGroupName('rule-test'),
          })
        ).id;
      });

      await test('should list rules (initially empty)', async () => {
        const response = await getHarness().trpcQuery(
          'groups.listRules',
          { groupId: ruleGroupId },
          bearerAuth(getHarness().adminToken)
        );
        assertStatus(response, 200);

        const { data } = (await parseTRPC(response)) as { data?: Rule[] };
        assert.ok(Array.isArray(data));
        assert.strictEqual(data.length, 0);
      });

      await test('should create and list rules by type', async () => {
        const whitelistResp = await getHarness().trpcMutate(
          'groups.createRule',
          {
            groupId: ruleGroupId,
            type: 'whitelist',
            value: 'example.com',
            comment: 'Test whitelist entry',
          },
          bearerAuth(getHarness().adminToken)
        );
        assertStatus(whitelistResp, 200);
        const { data: whitelistData } = (await parseTRPC(whitelistResp)) as {
          data?: { id: string };
        };
        testRuleId = whitelistData?.id ?? '';
        assert.ok(testRuleId);

        const blockedSubdomainResp = await getHarness().trpcMutate(
          'groups.createRule',
          {
            groupId: ruleGroupId,
            type: 'blocked_subdomain',
            value: 'ads.example.com',
          },
          bearerAuth(getHarness().adminToken)
        );
        assertStatus(blockedSubdomainResp, 200);

        const blockedPathResp = await getHarness().trpcMutate(
          'groups.createRule',
          {
            groupId: ruleGroupId,
            type: 'blocked_path',
            value: '*/api/tracking',
          },
          bearerAuth(getHarness().adminToken)
        );
        assertStatus(blockedPathResp, 200);

        const listResp = await getHarness().trpcQuery(
          'groups.listRules',
          { groupId: ruleGroupId },
          bearerAuth(getHarness().adminToken)
        );
        assertStatus(listResp, 200);
        const { data: allRules } = (await parseTRPC(listResp)) as { data?: Rule[] };
        assert.ok(Array.isArray(allRules));
        assert.strictEqual(allRules.length, 3);

        const whitelistOnlyResp = await getHarness().trpcQuery(
          'groups.listRules',
          {
            groupId: ruleGroupId,
            type: 'whitelist',
          },
          bearerAuth(getHarness().adminToken)
        );
        assertStatus(whitelistOnlyResp, 200);

        const { data: whitelistRules } = (await parseTRPC(whitelistOnlyResp)) as { data?: Rule[] };
        assert.ok(Array.isArray(whitelistRules));
        assert.strictEqual(whitelistRules.length, 1);
        assert.strictEqual(whitelistRules[0]?.type, 'whitelist');
      });

      await test('should reject duplicate rule', async () => {
        const response = await getHarness().trpcMutate(
          'groups.createRule',
          {
            groupId: ruleGroupId,
            type: 'whitelist',
            value: 'example.com',
          },
          bearerAuth(getHarness().adminToken)
        );

        assert.strictEqual(response.status, 409);
      });

      await test('should delete a rule', async () => {
        const response = await getHarness().trpcMutate(
          'groups.deleteRule',
          { id: testRuleId },
          bearerAuth(getHarness().adminToken)
        );
        assertStatus(response, 200);

        const { data } = (await parseTRPC(response)) as { data?: { deleted: boolean } };
        assert.strictEqual(data?.deleted, true);
      });
    });

    await describe('Bulk Rule Operations', async () => {
      let bulkGroupId = '';

      before(async () => {
        bulkGroupId = (
          await getHarness().createGroup({
            displayName: 'Bulk Test Group',
            name: uniqueGroupName('bulk-test'),
          })
        ).id;
      });

      await test('should bulk create rules and skip duplicates', async () => {
        const initialResp = await getHarness().trpcMutate(
          'groups.bulkCreateRules',
          {
            groupId: bulkGroupId,
            type: 'whitelist',
            values: ['google.com', 'github.com', 'stackoverflow.com', 'mozilla.org'],
          },
          bearerAuth(getHarness().adminToken)
        );
        assertStatus(initialResp, 200);
        const { data: initialData } = (await parseTRPC(initialResp)) as {
          data?: { count: number };
        };
        assert.strictEqual(initialData?.count, 4);

        const duplicateResp = await getHarness().trpcMutate(
          'groups.bulkCreateRules',
          {
            groupId: bulkGroupId,
            type: 'whitelist',
            values: ['google.com', 'newdomain.com', 'stackoverflow.com'],
          },
          bearerAuth(getHarness().adminToken)
        );
        assertStatus(duplicateResp, 200);
        const { data: duplicateData } = (await parseTRPC(duplicateResp)) as {
          data?: { count: number };
        };
        assert.strictEqual(duplicateData?.count, 1);
      });

      await test('should bulk delete rules (admin) and return ordered rules payload', async () => {
        const valueA = `bulk-delete-a-${TEST_RUN_ID}-${Math.random().toString(36).slice(2, 6)}.com`;
        const valueB = `bulk-delete-b-${TEST_RUN_ID}-${Math.random().toString(36).slice(2, 6)}.com`;

        const createAResp = await getHarness().trpcMutate(
          'groups.createRule',
          {
            groupId: bulkGroupId,
            type: 'whitelist',
            value: valueA,
          },
          bearerAuth(getHarness().adminToken)
        );
        assertStatus(createAResp, 200);
        const { data: createdA } = (await parseTRPC(createAResp)) as { data?: { id: string } };
        const idA = createdA?.id ?? '';
        assert.ok(idA);

        const createBResp = await getHarness().trpcMutate(
          'groups.createRule',
          {
            groupId: bulkGroupId,
            type: 'whitelist',
            value: valueB,
          },
          bearerAuth(getHarness().adminToken)
        );
        assertStatus(createBResp, 200);
        const { data: createdB } = (await parseTRPC(createBResp)) as { data?: { id: string } };
        const idB = createdB?.id ?? '';
        assert.ok(idB);

        const ids = [idB, '00000000-0000-0000-0000-000000000000', idA];
        const bulkResp = await getHarness().trpcMutate(
          'groups.bulkDeleteRules',
          { ids },
          bearerAuth(getHarness().adminToken)
        );
        assertStatus(bulkResp, 200);

        const { data } = (await parseTRPC(bulkResp)) as {
          data?: { deleted: number; rules: Rule[] };
        };
        assert.ok(data);
        assert.strictEqual(data.deleted, 2);
        assert.strictEqual(data.rules.length, 2);
        assert.strictEqual(data.rules[0]?.id, idB);
        assert.strictEqual(data.rules[1]?.id, idA);

        const listResp = await getHarness().trpcQuery(
          'groups.listRules',
          { groupId: bulkGroupId },
          bearerAuth(getHarness().adminToken)
        );
        assertStatus(listResp, 200);
        const { data: remainingRules } = (await parseTRPC(listResp)) as { data?: Rule[] };
        assert.ok(Array.isArray(remainingRules));
        assert.ok(!remainingRules.some((rule) => rule.id === idA));
        assert.ok(!remainingRules.some((rule) => rule.id === idB));
      });
    });

    await describe('Undo Rule Deletion', async () => {
      let groupId = '';

      before(async () => {
        groupId = (
          await getHarness().createGroup({
            displayName: 'Undo Delete Group',
            name: uniqueGroupName('undo-delete'),
          })
        ).id;
      });

      async function storedRules(): Promise<Omit<typeof whitelistRules.$inferSelect, 'id'>[]> {
        const rows = await db
          .select()
          .from(whitelistRules)
          .where(eq(whitelistRules.groupId, groupId))
          .orderBy(asc(whitelistRules.value));
        // A restored rule is a new row; everything that decides what it does must match.
        return rows.map(({ id: _id, createdAt: _createdAt, ...rest }) => ({
          ...rest,
          createdAt: null,
        }));
      }

      async function mutate<T>(path: string, input: unknown): Promise<T> {
        const response = await getHarness().trpcMutate(
          path,
          input,
          bearerAuth(getHarness().adminToken)
        );
        assertStatus(response, 200);
        const { data } = (await parseTRPC(response)) as { data?: T };
        assert.ok(data !== undefined);
        return data;
      }

      await test('puts temporary and disabled rules back as they were', async () => {
        const ids = [randomUUID(), randomUUID(), randomUUID()] as const;
        await db.insert(whitelistRules).values([
          {
            id: ids[0],
            groupId,
            type: 'whitelist',
            value: 'a-temporary.example.test',
            comment: 'for the lab',
            expiresAt: new Date(Date.now() + 3_600_000),
            boundGroupSource: 'manual',
            restoreDisabled: true,
          },
          { id: ids[1], groupId, type: 'whitelist', value: 'b-off.example.test', enabled: 0 },
          { id: ids[2], groupId, type: 'blocked_path', value: 'example.test/games' },
        ]);
        const before = await storedRules();

        const single = await mutate<{ deleted: boolean; undo: unknown[] }>('groups.deleteRule', {
          id: ids[0],
          groupId,
        });
        assert.strictEqual(single.deleted, true);
        assert.strictEqual((await storedRules()).length, 2);
        assert.deepStrictEqual(await mutate('groups.restoreRules', { rules: single.undo }), {
          restored: 1,
        });
        assert.deepStrictEqual(await storedRules(), before);

        const current = await db
          .select({ id: whitelistRules.id })
          .from(whitelistRules)
          .where(eq(whitelistRules.groupId, groupId));
        const bulk = await mutate<{ undo: unknown[] }>('groups.bulkDeleteRules', {
          ids: current.map((rule) => rule.id),
        });
        assert.deepStrictEqual(await storedRules(), []);
        assert.deepStrictEqual(await mutate('groups.restoreRules', { rules: bulk.undo }), {
          restored: 3,
        });
        assert.deepStrictEqual(await storedRules(), before);

        // Undoing twice changes nothing.
        assert.deepStrictEqual(await mutate('groups.restoreRules', { rules: bulk.undo }), {
          restored: 0,
        });
        assert.deepStrictEqual(await storedRules(), before);
      });

      await test('refuses unknown groups and classrooms', async () => {
        const rule = {
          groupId,
          type: 'whitelist',
          value: 'c-refused.example.test',
          enabled: true,
          comment: null,
          expiresAt: new Date(Date.now() + 3_600_000).toISOString(),
          boundClassroomId: null,
          boundGroupSource: null,
          restoreDisabled: false,
        };
        const restore = (override: object): Promise<Response> =>
          getHarness().trpcMutate(
            'groups.restoreRules',
            { rules: [{ ...rule, ...override }] },
            bearerAuth(getHarness().adminToken)
          );

        assert.strictEqual((await restore({ groupId: randomUUID() })).status, 404);
        assert.strictEqual((await restore({ boundClassroomId: 'no-such-room' })).status, 400);
        assert.strictEqual((await restore({ value: 'not a domain' })).status, 400);
      });
    });

    await describe('Set Rule Enabled Operations', async () => {
      let setEnabledGroupId = '';
      let setEnabledRuleId = '';

      before(async () => {
        const activeHarness = getHarness();
        setEnabledGroupId = (
          await activeHarness.createGroup({
            displayName: 'Set Enabled Test Group',
            name: uniqueGroupName('set-enabled'),
          })
        ).id;

        const createResp = await activeHarness.trpcMutate(
          'groups.createRule',
          {
            groupId: setEnabledGroupId,
            type: 'whitelist',
            value: `set-enabled-${TEST_RUN_ID}-${Math.random().toString(36).slice(2, 6)}.com`,
          },
          bearerAuth(activeHarness.adminToken)
        );
        assertStatus(createResp, 200);
        const { data: createdRule } = (await parseTRPC(createResp)) as { data?: { id: string } };
        setEnabledRuleId = createdRule?.id ?? '';
        assert.ok(setEnabledRuleId);
      });

      await test('should disable and re-enable a single rule (admin)', async () => {
        const activeHarness = getHarness();

        // Disable the rule
        const disableResp = await activeHarness.trpcMutate(
          'groups.setRuleEnabled',
          { id: setEnabledRuleId, groupId: setEnabledGroupId, enabled: false },
          bearerAuth(activeHarness.adminToken)
        );
        assertStatus(disableResp, 200);
        const { data: disabledRule } = (await parseTRPC(disableResp)) as {
          data?: { id: string; enabled: boolean };
        };
        assert.ok(disabledRule);
        assert.strictEqual(disabledRule.enabled, false);

        // Re-enable the rule
        const enableResp = await activeHarness.trpcMutate(
          'groups.setRuleEnabled',
          { id: setEnabledRuleId, groupId: setEnabledGroupId, enabled: true },
          bearerAuth(activeHarness.adminToken)
        );
        assertStatus(enableResp, 200);
        const { data: enabledRule } = (await parseTRPC(enableResp)) as {
          data?: { id: string; enabled: boolean };
        };
        assert.ok(enabledRule);
        assert.strictEqual(enabledRule.enabled, true);
      });

      await test('should reject setRuleEnabled when groupId does not match rule owner', async () => {
        const activeHarness = getHarness();

        // Create a second group and use its ID with a rule from the first group
        const wrongGroupId = (
          await activeHarness.createGroup({
            displayName: 'Wrong Group',
            name: uniqueGroupName('wrong-group'),
          })
        ).id;

        const resp = await activeHarness.trpcMutate(
          'groups.setRuleEnabled',
          { id: setEnabledRuleId, groupId: wrongGroupId, enabled: false },
          bearerAuth(activeHarness.adminToken)
        );
        // The middleware assertCanAccessGroupId passes (admin has access to everything),
        // but the service rejects because the rule's groupId doesn't match
        assert.ok(resp.status === 400 || resp.status === 404);
      });

      await test('should bulk enable rules as admin (skips per-group preload)', async () => {
        const activeHarness = getHarness();

        // First disable the rule so we have something to enable
        await activeHarness.trpcMutate(
          'groups.setRuleEnabled',
          { id: setEnabledRuleId, groupId: setEnabledGroupId, enabled: false },
          bearerAuth(activeHarness.adminToken)
        );

        const bulkResp = await activeHarness.trpcMutate(
          'groups.bulkSetRulesEnabled',
          { ids: [setEnabledRuleId], enabled: true },
          bearerAuth(activeHarness.adminToken)
        );
        assertStatus(bulkResp, 200);
        const { data: bulkData } = (await parseTRPC(bulkResp)) as {
          data?: { updated: number };
        };
        assert.ok(bulkData);
        assert.ok(typeof bulkData.updated === 'number');
        assert.ok(bulkData.updated >= 0);
      });

      await test('should bulk enable rules as non-admin teacher (preloads getRulesByIds)', async () => {
        const activeHarness = getHarness();

        // Create a group and rule for the teacher
        const teacherGroupId = (
          await activeHarness.createGroup({
            displayName: 'Teacher Bulk Set Group',
            name: uniqueGroupName('teacher-bulk-set'),
          })
        ).id;

        const createRuleResp = await activeHarness.trpcMutate(
          'groups.createRule',
          {
            groupId: teacherGroupId,
            type: 'whitelist',
            value: `teacher-bulk-${TEST_RUN_ID}-${Math.random().toString(36).slice(2, 6)}.com`,
          },
          bearerAuth(activeHarness.adminToken)
        );
        assertStatus(createRuleResp, 200);
        const { data: teacherRule } = (await parseTRPC(createRuleResp)) as {
          data?: { id: string };
        };
        const teacherRuleId = teacherRule?.id ?? '';
        assert.ok(teacherRuleId);

        const teacher = await activeHarness.createTeacherSession([teacherGroupId]);

        const bulkResp = await activeHarness.trpcMutate(
          'groups.bulkSetRulesEnabled',
          { ids: [teacherRuleId], enabled: false },
          bearerAuth(teacher.accessToken)
        );
        assertStatus(bulkResp, 200);
        const { data: bulkData } = (await parseTRPC(bulkResp)) as {
          data?: { updated: number };
        };
        assert.ok(bulkData);
        assert.ok(typeof bulkData.updated === 'number');
      });

      await test('should reject bulkSetRulesEnabled when teacher targets an unauthorized group', async () => {
        const activeHarness = getHarness();

        // Create a group the teacher does NOT own, add a rule to it
        const unauthorizedGroupId = (
          await activeHarness.createGroup({
            displayName: 'Unauthorized Bulk Group',
            name: uniqueGroupName('unauth-bulk'),
          })
        ).id;

        const createRuleResp = await activeHarness.trpcMutate(
          'groups.createRule',
          {
            groupId: unauthorizedGroupId,
            type: 'whitelist',
            value: `unauth-${TEST_RUN_ID}-${Math.random().toString(36).slice(2, 6)}.com`,
          },
          bearerAuth(activeHarness.adminToken)
        );
        assertStatus(createRuleResp, 200);
        const { data: unauthorizedRule } = (await parseTRPC(createRuleResp)) as {
          data?: { id: string };
        };
        const unauthorizedRuleId = unauthorizedRule?.id ?? '';
        assert.ok(unauthorizedRuleId);

        // Create a teacher with access to a DIFFERENT group
        const ownedGroupId = (
          await activeHarness.createGroup({
            displayName: 'Teacher Owned Group For Unauth',
            name: uniqueGroupName('teacher-owned-unauth'),
          })
        ).id;
        const teacher = await activeHarness.createTeacherSession([ownedGroupId]);

        const bulkResp = await activeHarness.trpcMutate(
          'groups.bulkSetRulesEnabled',
          { ids: [unauthorizedRuleId], enabled: true },
          bearerAuth(teacher.accessToken)
        );
        assert.strictEqual(bulkResp.status, 403);
      });
    });

    await describe('Clone Operations', async () => {
      await test('should clone a group and copy its rules', async () => {
        const source = await getHarness().createGroup({
          displayName: 'Clone Source Group',
          name: uniqueGroupName('clone-source'),
        });

        const seedRulesResp = await getHarness().trpcMutate(
          'groups.bulkCreateRules',
          {
            groupId: source.id,
            type: 'whitelist',
            values: ['clone-source-a.example.com', 'clone-source-b.example.com'],
          },
          bearerAuth(getHarness().adminToken)
        );
        assertStatus(seedRulesResp, 200);

        const cloneResp = await getHarness().trpcMutate(
          'groups.clone',
          {
            sourceGroupId: source.id,
            name: uniqueGroupName('clone-copy'),
            displayName: 'Clone Copy Group',
          },
          bearerAuth(getHarness().adminToken)
        );
        assertStatus(cloneResp, 200);

        const { data: clonedGroup } = (await parseTRPC(cloneResp)) as {
          data?: { id: string; name: string };
        };
        const clonedGroupId = clonedGroup?.id ?? '';
        assert.ok(clonedGroupId);
        assert.notStrictEqual(clonedGroupId, source.id);

        const listClonedRulesResp = await getHarness().trpcQuery(
          'groups.listRules',
          { groupId: clonedGroupId },
          bearerAuth(getHarness().adminToken)
        );
        assertStatus(listClonedRulesResp, 200);

        const { data: clonedRules } = (await parseTRPC(listClonedRulesResp)) as { data?: Rule[] };
        assert.ok(Array.isArray(clonedRules));
        assert.strictEqual(clonedRules.length, 2);
        assert.ok(clonedRules.some((rule) => rule.value === 'clone-source-a.example.com'));
        assert.ok(clonedRules.some((rule) => rule.value === 'clone-source-b.example.com'));
        assert.ok(clonedRules.every((rule) => rule.groupId === clonedGroupId));
      });
    });

    await describe('Statistics and System Status', async () => {
      await test('should return group statistics', async () => {
        const response = await getHarness().trpcQuery(
          'groups.stats',
          undefined,
          bearerAuth(getHarness().adminToken)
        );
        assertStatus(response, 200);

        const { data } = (await parseTRPC(response)) as { data?: GroupStats };
        assert.ok(data);
        assert.ok(typeof data.groupCount === 'number');
        assert.ok(typeof data.whitelistCount === 'number');
        assert.ok(typeof data.blockedCount === 'number');
      });

      await test('should return system status and toggle it', async () => {
        const statusResp = await getHarness().trpcQuery(
          'groups.systemStatus',
          undefined,
          bearerAuth(getHarness().adminToken)
        );
        assertStatus(statusResp, 200);

        const { data: initialStatus } = (await parseTRPC(statusResp)) as { data?: SystemStatus };
        assert.ok(initialStatus);
        assert.ok(typeof initialStatus.enabled === 'boolean');
        assert.ok(typeof initialStatus.totalGroups === 'number');
        assert.ok(typeof initialStatus.activeGroups === 'number');
        assert.ok(typeof initialStatus.pausedGroups === 'number');

        const toggleResp = await getHarness().trpcMutate(
          'groups.toggleSystem',
          {
            enable: !initialStatus.enabled,
          },
          bearerAuth(getHarness().adminToken)
        );
        assertStatus(toggleResp, 200);

        const { data: toggledStatus } = (await parseTRPC(toggleResp)) as { data?: SystemStatus };
        assert.strictEqual(toggledStatus?.enabled, !initialStatus.enabled);

        await getHarness().trpcMutate(
          'groups.toggleSystem',
          {
            enable: initialStatus.enabled,
          },
          bearerAuth(getHarness().adminToken)
        );
      });
    });

    await describe('Paginated and Grouped Rule Queries', async () => {
      let paginatedGroupId = '';
      let groupedGroupId = '';
      let privateGroupId = '';
      let privateGroupName = '';
      let teacherToken = '';

      before(async () => {
        const activeHarness = getHarness();

        paginatedGroupId = (
          await activeHarness.createGroup({
            displayName: 'Paginated Rules Group',
            name: uniqueGroupName('paginated-rules'),
          })
        ).id;

        await activeHarness.trpcMutate(
          'groups.bulkCreateRules',
          {
            groupId: paginatedGroupId,
            type: 'whitelist',
            values: [`paginated-a-${TEST_RUN_ID}.com`, `paginated-b-${TEST_RUN_ID}.com`],
          },
          bearerAuth(activeHarness.adminToken)
        );

        groupedGroupId = (
          await activeHarness.createGroup({
            displayName: 'Grouped Rules Group',
            name: uniqueGroupName('grouped-rules'),
          })
        ).id;

        await activeHarness.trpcMutate(
          'groups.bulkCreateRules',
          {
            groupId: groupedGroupId,
            type: 'whitelist',
            values: [`grouped-a-${TEST_RUN_ID}.com`],
          },
          bearerAuth(activeHarness.adminToken)
        );

        privateGroupName = uniqueGroupName('private-group');
        privateGroupId = (
          await activeHarness.createGroup({
            displayName: 'Private Group',
            name: privateGroupName,
            visibility: 'private',
          })
        ).id;

        const unrelatedGroupId = (
          await activeHarness.createGroup({
            displayName: 'Unrelated Teacher Group',
            name: uniqueGroupName('unrelated-teacher'),
          })
        ).id;
        teacherToken = (await activeHarness.createTeacherSession([unrelatedGroupId])).accessToken;
      });

      await test('listRulesPaginated returns paginated rules for a valid group', async () => {
        const response = await getHarness().trpcQuery(
          'groups.listRulesPaginated',
          { groupId: paginatedGroupId, limit: 10, offset: 0 },
          bearerAuth(getHarness().adminToken)
        );
        assertStatus(response, 200);

        const { data } = (await parseTRPC(response)) as {
          data?: { rules: Rule[]; total: number };
        };
        assert.ok(data);
        assert.ok(typeof data.total === 'number');
        assert.ok(Array.isArray(data.rules));
        assert.ok(data.total >= 2);
      });

      await test('listRulesPaginated returns 404 for unknown groupId', async () => {
        const response = await getHarness().trpcQuery(
          'groups.listRulesPaginated',
          { groupId: '00000000-0000-0000-0000-000000000000', limit: 10, offset: 0 },
          bearerAuth(getHarness().adminToken)
        );
        assert.strictEqual(response.status, 404);
      });

      await test('listRulesGrouped returns grouped rules for a valid group', async () => {
        const response = await getHarness().trpcQuery(
          'groups.listRulesGrouped',
          { groupId: groupedGroupId, limit: 20, offset: 0 },
          bearerAuth(getHarness().adminToken)
        );
        assertStatus(response, 200);

        const { data } = (await parseTRPC(response)) as {
          data?: { totalGroups: number };
        };
        assert.ok(data);
        assert.ok(typeof data.totalGroups === 'number');
      });

      await test('listRulesGrouped returns 404 for unknown groupId', async () => {
        const response = await getHarness().trpcQuery(
          'groups.listRulesGrouped',
          { groupId: '00000000-0000-0000-0000-000000000001', limit: 20, offset: 0 },
          bearerAuth(getHarness().adminToken)
        );
        assert.strictEqual(response.status, 404);
      });

      await test('listRules returns 404 for unknown groupId', async () => {
        const response = await getHarness().trpcQuery(
          'groups.listRules',
          { groupId: '00000000-0000-0000-0000-000000000002' },
          bearerAuth(getHarness().adminToken)
        );
        assert.strictEqual(response.status, 404);
      });

      await test('getById returns the group for admin', async () => {
        const response = await getHarness().trpcQuery(
          'groups.getById',
          { id: privateGroupId },
          bearerAuth(getHarness().adminToken)
        );
        assertStatus(response, 200);
        const { data } = (await parseTRPC(response)) as { data?: GroupWithCounts };
        assert.ok(data);
        assert.strictEqual(data.id, privateGroupId);
      });

      await test('getById returns 404 for a nonexistent group', async () => {
        const response = await getHarness().trpcQuery(
          'groups.getById',
          { id: '00000000-0000-0000-0000-000000000003' },
          bearerAuth(getHarness().adminToken)
        );
        assert.strictEqual(response.status, 404);
      });

      await test('getById returns 403 for teacher without access to a private group', async () => {
        const response = await getHarness().trpcQuery(
          'groups.getById',
          { id: privateGroupId },
          bearerAuth(teacherToken)
        );
        assert.strictEqual(response.status, 403);
      });

      await test('getByName returns the group for admin', async () => {
        const response = await getHarness().trpcQuery(
          'groups.getByName',
          { name: privateGroupName },
          bearerAuth(getHarness().adminToken)
        );
        assertStatus(response, 200);
        const { data } = (await parseTRPC(response)) as { data?: GroupWithCounts };
        assert.ok(data);
        assert.strictEqual(data.name, privateGroupName);
      });

      await test('getByName returns 404 for a nonexistent group name', async () => {
        const response = await getHarness().trpcQuery(
          'groups.getByName',
          { name: 'definitely-does-not-exist-xyz-abc' },
          bearerAuth(getHarness().adminToken)
        );
        assert.strictEqual(response.status, 404);
      });

      await test('getByName returns 403 for teacher without access to a private group', async () => {
        const response = await getHarness().trpcQuery(
          'groups.getByName',
          { name: privateGroupName },
          bearerAuth(teacherToken)
        );
        assert.strictEqual(response.status, 403);
      });
    });
  }
);
