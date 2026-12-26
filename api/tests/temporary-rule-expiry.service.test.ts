import assert from 'node:assert/strict';
import { randomUUID } from 'node:crypto';
import { describe, test } from 'node:test';

import type { TemporaryWhitelistRule } from '@openpath/domain-db/whitelist-rules';
import {
  expireTemporaryRules,
  selectRulesToExpire,
  type TemporaryRuleClassScope,
} from '../src/services/temporary-rule-expiry.service.js';

const now = new Date('2026-12-19T10:00:00Z');

function expiringIds(
  rules: readonly TemporaryWhitelistRule[],
  scopes: ReadonlyMap<string, TemporaryRuleClassScope> = new Map()
): string[] {
  return selectRulesToExpire(rules, now, scopes).map((rule) => rule.id);
}

function makeRule(overrides: Partial<TemporaryWhitelistRule> = {}): TemporaryWhitelistRule {
  return {
    id: `rule-${randomUUID().slice(0, 8)}`,
    groupId: `group-${randomUUID().slice(0, 8)}`,
    expiresAt: new Date('2026-12-19T11:00:00Z'),
    boundClassroomId: null,
    boundGroupSource: null,
    restoreDisabled: false,
    ...overrides,
  };
}

void describe('selectRulesToExpire', () => {
  void test('selects a rule whose expiresAt is at or before now', () => {
    const expired = makeRule({ expiresAt: new Date(now.getTime() - 1000) });
    const atNow = makeRule({ expiresAt: now });
    const active = makeRule({ expiresAt: new Date(now.getTime() + 1000) });

    assert.deepEqual(expiringIds([expired, atNow, active]), [expired.id, atNow.id]);
  });

  void test('selects a bound rule when the classroom changed group', () => {
    const rule = makeRule({
      boundClassroomId: 'classroom-1',
      boundGroupSource: 'schedule',
    });
    const scopes = new Map<string, TemporaryRuleClassScope>([
      ['classroom-1', { groupId: 'other-group', currentGroupSource: 'schedule' }],
    ]);

    assert.deepEqual(expiringIds([rule], scopes), [rule.id]);
  });

  void test('selects a bound rule when the activation source changed', () => {
    const rule = makeRule({
      boundClassroomId: 'classroom-1',
      boundGroupSource: 'schedule',
    });
    const scopes = new Map<string, TemporaryRuleClassScope>([
      ['classroom-1', { groupId: rule.groupId, currentGroupSource: 'manual' }],
    ]);

    assert.deepEqual(expiringIds([rule], scopes), [rule.id]);
  });

  void test('selects a bound rule whose classroom was deleted', () => {
    const rule = makeRule({
      boundClassroomId: null,
      boundGroupSource: 'manual',
    });

    assert.deepEqual(expiringIds([rule]), [rule.id]);
  });

  void test('keeps a bound rule that is still in its class', () => {
    const rule = makeRule({
      boundClassroomId: 'classroom-1',
      boundGroupSource: 'schedule',
    });
    const scopes = new Map<string, TemporaryRuleClassScope>([
      ['classroom-1', { groupId: rule.groupId, currentGroupSource: 'schedule' }],
    ]);

    assert.deepEqual(expiringIds([rule], scopes), []);
  });
});

void describe('expireTemporaryRules', () => {
  void test('returns early when there are no temporary rules', async () => {
    let loaded = false;
    const groupIds = await expireTemporaryRules(now, {
      listTemporaryRules: () => Promise.resolve([]),
      loadClassrooms: () => {
        loaded = true;
        return Promise.resolve([]);
      },
    });

    assert.deepEqual(groupIds, []);
    assert.equal(loaded, false);
  });

  void test('resolves scopes only for bound classrooms and expires selected rules', async () => {
    const expiring = makeRule({
      boundClassroomId: 'classroom-1',
      boundGroupSource: 'schedule',
    });
    const kept = makeRule({
      boundClassroomId: 'classroom-2',
      boundGroupSource: 'manual',
    });
    const loadedIds: string[] = [];
    const expiredIds: string[][] = [];

    const groupIds = await expireTemporaryRules(now, {
      listTemporaryRules: () => Promise.resolve([expiring, kept]),
      loadClassrooms: () =>
        Promise.resolve([
          {
            id: 'classroom-1',
            name: 'room-1',
            displayName: 'Room 1',
            defaultGroupId: null,
            activeGroupId: null,
            activeUnrestricted: false,
            exclusiveAccess: false,
            exclusiveTeacherId: null,
          },
          {
            id: 'classroom-2',
            name: 'room-2',
            displayName: 'Room 2',
            defaultGroupId: null,
            activeGroupId: null,
            activeUnrestricted: false,
            exclusiveAccess: false,
            exclusiveTeacherId: null,
          },
          {
            id: 'classroom-unbound',
            name: 'room-3',
            displayName: 'Room 3',
            defaultGroupId: null,
            activeGroupId: null,
            activeUnrestricted: false,
            exclusiveAccess: false,
            exclusiveTeacherId: null,
          },
        ]),
      resolveScopes: (classrooms) => {
        const map = new Map();
        for (const classroom of classrooms) {
          loadedIds.push(classroom.id);
          map.set(classroom.id, {
            classroomId: classroom.id,
            classroomName: classroom.name,
            classroomDisplayName: classroom.displayName,
            defaultGroupId: classroom.defaultGroupId,
            activeGroupId: classroom.activeGroupId,
            activeUnrestricted: classroom.activeUnrestricted,
            currentGroupId: classroom.id === 'classroom-1' ? 'other-group' : kept.groupId,
            currentGroupSource: classroom.id === 'classroom-1' ? 'schedule' : 'manual',
            mode: 'grouped',
          });
        }
        return Promise.resolve(map);
      },
      expireRules: (rules) => {
        expiredIds.push(rules.map((rule) => rule.id));
        return Promise.resolve({ groupIds: [expiring.groupId, expiring.groupId] });
      },
    });

    assert.deepEqual(loadedIds.sort(), ['classroom-1', 'classroom-2']);
    assert.deepEqual(expiredIds, [[expiring.id]]);
    assert.deepEqual(groupIds, [expiring.groupId]);
  });
});
