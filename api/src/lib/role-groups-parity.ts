/**
 * OpenPath - Strict Internet Access Control
 * Copyright (C) 2025 OpenPath Authors
 *
 * Parity verification and idempotent reconciliation between legacy roles.group_ids
 * and the role_groups join table.
 */

import { eq } from 'drizzle-orm';
import { db, roleGroups, roles, whitelistGroups } from '../db/index.js';
import type { DbExecutor } from '../db/index.js';
import { runInExecutor, syncRoleGroups } from './role-storage-shared.js';

export interface RoleParityRow {
  id: string;
  userId: string;
  role: string;
  groupIds: string[] | null;
}

export interface RoleGroupParityRow {
  roleId: string;
  groupId: string;
}

export interface RoleGroupsParityInput {
  roles: RoleParityRow[];
  roleGroups: RoleGroupParityRow[];
  validGroupIds: Iterable<string>;
}

export interface RoleGroupPair {
  roleId: string;
  groupId: string;
}

export interface RoleArrayAnomaly {
  roleId: string;
  rawValue: string;
  reason: 'blank' | 'duplicate';
}

export interface RoleGroupsParityReport {
  ok: boolean;
  totalRoles: number;
  totalRoleGroupRows: number;
  missingInRoleGroups: RoleGroupPair[];
  extraInRoleGroups: RoleGroupPair[];
  orphanedArrayEntries: RoleGroupPair[];
  blankOrDuplicateArrayEntries: RoleArrayAnomaly[];
}

export interface RoleGroupsParityRepairResult {
  repairedRoles: number;
  insertedRows: number;
  removedRows: number;
  cleanedArrayRoles: number;
  before: RoleGroupsParityReport;
  after: RoleGroupsParityReport;
}

export function evaluateRoleGroupsParity(input: RoleGroupsParityInput): RoleGroupsParityReport {
  const validGroupIdSet = new Set(input.validGroupIds);
  const joinByRoleId = new Map<string, Set<string>>();

  for (const row of input.roleGroups) {
    let set = joinByRoleId.get(row.roleId);
    if (!set) {
      set = new Set<string>();
      joinByRoleId.set(row.roleId, set);
    }
    set.add(row.groupId);
  }

  const missingInRoleGroups: RoleGroupPair[] = [];
  const extraInRoleGroups: RoleGroupPair[] = [];
  const orphanedArrayEntries: RoleGroupPair[] = [];
  const blankOrDuplicateArrayEntries: RoleArrayAnomaly[] = [];
  const knownRoleIds = new Set<string>();

  for (const roleRow of input.roles) {
    knownRoleIds.add(roleRow.id);
    const rawGroupIds = roleRow.groupIds ?? [];
    const seenValid = new Set<string>();
    const expectedValid = new Set<string>();

    for (const rawValue of rawGroupIds) {
      const trimmed = rawValue.trim();
      if (trimmed === '') {
        blankOrDuplicateArrayEntries.push({
          roleId: roleRow.id,
          rawValue,
          reason: 'blank',
        });
        continue;
      }

      if (seenValid.has(trimmed)) {
        blankOrDuplicateArrayEntries.push({
          roleId: roleRow.id,
          rawValue,
          reason: 'duplicate',
        });
        continue;
      }
      seenValid.add(trimmed);

      if (!validGroupIdSet.has(trimmed)) {
        orphanedArrayEntries.push({
          roleId: roleRow.id,
          groupId: trimmed,
        });
        continue;
      }

      expectedValid.add(trimmed);
    }

    const actualJoin = joinByRoleId.get(roleRow.id) ?? new Set<string>();

    for (const groupId of expectedValid) {
      if (!actualJoin.has(groupId)) {
        missingInRoleGroups.push({ roleId: roleRow.id, groupId });
      }
    }

    for (const groupId of actualJoin) {
      if (!expectedValid.has(groupId)) {
        extraInRoleGroups.push({ roleId: roleRow.id, groupId });
      }
    }
  }

  for (const [roleId, groupSet] of joinByRoleId.entries()) {
    if (!knownRoleIds.has(roleId)) {
      for (const groupId of groupSet) {
        extraInRoleGroups.push({ roleId, groupId });
      }
    }
  }

  const ok =
    missingInRoleGroups.length === 0 &&
    extraInRoleGroups.length === 0 &&
    orphanedArrayEntries.length === 0 &&
    blankOrDuplicateArrayEntries.length === 0;

  return {
    ok,
    totalRoles: input.roles.length,
    totalRoleGroupRows: input.roleGroups.length,
    missingInRoleGroups,
    extraInRoleGroups,
    orphanedArrayEntries,
    blankOrDuplicateArrayEntries,
  };
}

async function loadParityInput(executor: DbExecutor): Promise<RoleGroupsParityInput> {
  const [roleRows, roleGroupRows, groupRows] = await Promise.all([
    executor
      .select({
        id: roles.id,
        userId: roles.userId,
        role: roles.role,
        groupIds: roles.groupIds,
      })
      .from(roles),
    executor
      .select({
        roleId: roleGroups.roleId,
        groupId: roleGroups.groupId,
      })
      .from(roleGroups),
    executor.select({ id: whitelistGroups.id }).from(whitelistGroups),
  ]);

  return {
    roles: roleRows,
    roleGroups: roleGroupRows,
    validGroupIds: groupRows.map((row) => row.id),
  };
}

export async function verifyRoleGroupsParity(
  executor: DbExecutor = db
): Promise<RoleGroupsParityReport> {
  const input = await loadParityInput(executor);
  return evaluateRoleGroupsParity(input);
}

export async function reconcileRoleGroupsFromArray(
  executor: DbExecutor = db
): Promise<RoleGroupsParityRepairResult> {
  return runInExecutor(executor, async (tx) => {
    const beforeInput = await loadParityInput(tx);
    const before = evaluateRoleGroupsParity(beforeInput);

    if (before.ok) {
      return {
        repairedRoles: 0,
        insertedRows: 0,
        removedRows: 0,
        cleanedArrayRoles: 0,
        before,
        after: before,
      };
    }

    const validGroupIdSet = new Set(beforeInput.validGroupIds);
    const joinByRoleId = new Map<string, Set<string>>();
    for (const row of beforeInput.roleGroups) {
      let set = joinByRoleId.get(row.roleId);
      if (!set) {
        set = new Set<string>();
        joinByRoleId.set(row.roleId, set);
      }
      set.add(row.groupId);
    }

    let repairedRoles = 0;
    let insertedRows = 0;
    let removedRows = 0;
    let cleanedArrayRoles = 0;

    for (const roleRow of beforeInput.roles) {
      const rawGroupIds = roleRow.groupIds ?? [];
      const canonicalGroupIds: string[] = [];
      const seen = new Set<string>();
      let arrayChanged = false;

      for (const rawValue of rawGroupIds) {
        const trimmed = rawValue.trim();
        if (trimmed === '' || seen.has(trimmed) || !validGroupIdSet.has(trimmed)) {
          arrayChanged = true;
          continue;
        }
        if (trimmed !== rawValue) {
          arrayChanged = true;
        }
        seen.add(trimmed);
        canonicalGroupIds.push(trimmed);
      }

      const actualJoin = joinByRoleId.get(roleRow.id) ?? new Set<string>();
      let joinChanged = false;

      for (const groupId of canonicalGroupIds) {
        if (!actualJoin.has(groupId)) {
          insertedRows++;
          joinChanged = true;
        }
      }

      for (const groupId of actualJoin) {
        if (!seen.has(groupId)) {
          removedRows++;
          joinChanged = true;
        }
      }

      if (arrayChanged) {
        await tx.update(roles).set({ groupIds: canonicalGroupIds }).where(eq(roles.id, roleRow.id));
        cleanedArrayRoles++;
      }

      if (joinChanged) {
        await syncRoleGroups(roleRow.id, canonicalGroupIds, tx);
      }

      if (arrayChanged || joinChanged) {
        repairedRoles++;
      }
    }

    const after = await verifyRoleGroupsParity(tx);
    return {
      repairedRoles,
      insertedRows,
      removedRows,
      cleanedArrayRoles,
      before,
      after,
    };
  });
}
