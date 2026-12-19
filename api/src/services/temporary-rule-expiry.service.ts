import type { CurrentGroupSource } from '@openpath/shared';
import {
  expireWhitelistRules,
  listTemporaryWhitelistRules,
  type TemporaryWhitelistRule,
} from '@openpath/domain-db/whitelist-rules';
import { db } from '../db/index.js';
import { getAllClassrooms } from '../lib/classroom-storage-classrooms.js';
import { resolveClassroomPolicyScopesForClassrooms } from '../lib/classroom-storage-policy.js';
import type {
  ClassroomPolicyScope,
  ClassroomPolicyScopeSource,
} from '../lib/classroom-storage-shared.js';

export interface TemporaryRuleClassScope {
  groupId: string | null;
  currentGroupSource: CurrentGroupSource;
}

export interface TemporaryRuleExpiryDependencies {
  listTemporaryRules?: () => Promise<TemporaryWhitelistRule[]>;
  loadClassrooms?: () => Promise<ClassroomPolicyScopeSource[]>;
  resolveScopes?: (
    classrooms: ClassroomPolicyScopeSource[],
    now: Date
  ) => Promise<Map<string, ClassroomPolicyScope>>;
  expireRules?: (ids: readonly string[]) => Promise<{ groupIds: string[] }>;
}

export function selectRulesToExpire(
  rules: readonly TemporaryWhitelistRule[],
  now: Date,
  scopes: ReadonlyMap<string, TemporaryRuleClassScope>
): string[] {
  const ids: string[] = [];

  for (const rule of rules) {
    if (rule.expiresAt.getTime() <= now.getTime()) {
      ids.push(rule.id);
      continue;
    }

    if (rule.boundGroupSource === null) {
      continue;
    }

    if (rule.boundClassroomId === null) {
      ids.push(rule.id);
      continue;
    }

    const scope = scopes.get(rule.boundClassroomId);
    if (scope?.groupId !== rule.groupId || scope.currentGroupSource !== rule.boundGroupSource) {
      ids.push(rule.id);
    }
  }

  return ids;
}

export async function expireTemporaryRules(
  now: Date,
  deps: TemporaryRuleExpiryDependencies = {}
): Promise<string[]> {
  const listTemporaryRules =
    deps.listTemporaryRules ??
    ((): Promise<TemporaryWhitelistRule[]> => listTemporaryWhitelistRules(db));
  const loadClassrooms = deps.loadClassrooms ?? getAllClassrooms;
  const resolveScopes = deps.resolveScopes ?? resolveClassroomPolicyScopesForClassrooms;
  const expireRules =
    deps.expireRules ??
    ((ids: readonly string[]): Promise<{ groupIds: string[] }> => expireWhitelistRules(db, ids));

  const rules = await listTemporaryRules();
  if (rules.length === 0) {
    return [];
  }

  const boundClassroomIds = new Set<string>();
  for (const rule of rules) {
    if (rule.boundGroupSource !== null && rule.boundClassroomId !== null) {
      boundClassroomIds.add(rule.boundClassroomId);
    }
  }

  const scopes = new Map<string, TemporaryRuleClassScope>();
  if (boundClassroomIds.size > 0) {
    const classrooms = (await loadClassrooms()).filter((classroom) =>
      boundClassroomIds.has(classroom.id)
    );
    if (classrooms.length > 0) {
      const resolved = await resolveScopes(classrooms, now);
      for (const [classroomId, scope] of resolved) {
        scopes.set(classroomId, {
          groupId: scope.currentGroupId,
          currentGroupSource: scope.currentGroupSource,
        });
      }
    }
  }

  const ids = selectRulesToExpire(rules, now, scopes);
  if (ids.length === 0) {
    return [];
  }

  const result = await expireRules(ids);
  return [...new Set(result.groupIds)];
}
