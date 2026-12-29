import { inferGroupSource, type GroupLike } from '../components/groups/GroupLabel';
import type { CurrentGroupSource } from '../types';
import type { ClassroomListModel } from './classrooms';
import { getGroupLabel, isGroupEnabledLike } from './groups';
import { formatMachineName } from './machine-name';
import {
  classifyMachineProtection,
  MACHINE_PROTECTION_REASON_ORDER,
  type MachineProtection,
  type MachineProtectionReason,
} from './machine-protection';

const SEVEN_DAYS_MS = 7 * 24 * 60 * 60 * 1000;

export type ClassroomNavigationKind =
  | 'group'
  | 'manual-unrestricted'
  | 'no-group'
  | 'disabled-group'
  | 'unknown-group';

export interface ClassroomNavigation {
  kind: ClassroomNavigationKind;
  groupName: string | null;
  source: CurrentGroupSource;
}

export interface ClassroomNavigationSource {
  activeGroupId?: string | null;
  activeGroup?: string | null;
  activeGroupUnrestricted?: boolean | null;
  currentGroupId: string | null;
  currentGroupSource?: CurrentGroupSource | null;
  currentGroupDisplayName?: string | null;
  defaultGroupId: string | null;
}

export interface ClassroomOverviewRow {
  classroomId: string;
  name: string;
  navigation: ClassroomNavigation;
  currentClass: { teacherName: string | null; endsAt: number } | null;
  machineCount: number;
  onlineMachineCount: number;
  unverifiedMachineCount: number;
  lastSeen: number | null;
}

export type ClassroomOverviewNotice =
  | {
      kind: 'no-group';
      classroomId: string;
      classroomName: string;
    }
  | {
      kind: 'disabled-group';
      classroomId: string;
      classroomName: string;
      groupName: string;
    }
  | {
      kind: 'absent-machines';
      classroomId: string;
      classroomName: string;
      count: number;
      machineNames: string[];
    }
  | {
      kind: 'unprotected-machines';
      classroomId: string;
      classroomName: string;
      count: number;
      reason: MachineProtectionReason;
      otherReasons: boolean;
      machineNames: string[];
    }
  | {
      kind: 'app-requests';
      classroomId: string;
      classroomName: string;
      count: number;
    }
  | {
      kind: 'page-requests';
      count: number;
    };

export interface ClassroomOverviewAppRequestLike {
  classroomId: string;
}

export interface ClassroomOverviewInput {
  classrooms: readonly ClassroomListModel[] | null;
  groups: readonly GroupLike[] | null;
  pendingPageRequests: number | null;
  appRequests: readonly ClassroomOverviewAppRequestLike[] | null;
  now: number;
  locale: string;
}

export interface ClassroomOverview {
  rows: ClassroomOverviewRow[];
  notices: ClassroomOverviewNotice[];
  unverifiedGroupCount: number;
  orphanAppRequestCount: number;
  manualUnrestrictedCount: number;
  protection: { checked: number; online: number } | null;
}

type Machine = NonNullable<ClassroomListModel['machines']>[number];

function parseLastSeen(machine: Machine): number | null {
  if (!machine.lastSeen) return null;
  const value = Date.parse(machine.lastSeen);
  return Number.isFinite(value) ? value : null;
}

function noticePriority(notice: ClassroomOverviewNotice): number {
  switch (notice.kind) {
    case 'no-group':
    case 'disabled-group':
    case 'unprotected-machines':
      return 0;
    case 'absent-machines':
      return 1;
    case 'app-requests':
      return 2;
    case 'page-requests':
      return 3;
  }
}

export function resolveClassroomNavigation(
  classroom: ClassroomNavigationSource,
  groups: readonly GroupLike[] | null | undefined
): ClassroomNavigation {
  const activeGroupId = classroom.activeGroupId ?? classroom.activeGroup ?? null;
  const source = inferGroupSource({
    currentGroupSource: classroom.currentGroupSource,
    activeGroupId,
    activeGroupUnrestricted: classroom.activeGroupUnrestricted,
    currentGroupId: classroom.currentGroupId,
    defaultGroupId: classroom.defaultGroupId,
  });

  if (classroom.activeGroupUnrestricted === true && !classroom.currentGroupId) {
    return { kind: 'manual-unrestricted', groupName: null, source };
  }
  if (!classroom.currentGroupId) {
    return { kind: 'no-group', groupName: null, source };
  }

  const group = (groups ?? []).find((item) => item.id === classroom.currentGroupId);
  if (!group) {
    const displayName = classroom.currentGroupDisplayName?.trim()
      ? classroom.currentGroupDisplayName
      : null;
    return { kind: 'unknown-group', groupName: displayName, source };
  }
  if (!isGroupEnabledLike(group)) {
    return { kind: 'disabled-group', groupName: getGroupLabel(group), source };
  }
  return { kind: 'group', groupName: getGroupLabel(group), source };
}

function parseCurrentClass(
  currentClass: ClassroomListModel['currentClass'],
  now: number
): ClassroomOverviewRow['currentClass'] {
  if (!currentClass) return null;
  const endsAt = typeof currentClass.endsAt === 'string' ? Date.parse(currentClass.endsAt) : NaN;
  if (!Number.isFinite(endsAt) || endsAt <= now) return null;
  const teacherName =
    typeof currentClass.teacherName === 'string' ? currentClass.teacherName.trim() : '';
  return { teacherName: teacherName.length > 0 ? teacherName : null, endsAt };
}

function machineProtectionOf(machine: Machine): MachineProtection | null {
  if (machine.health === undefined) return null;
  return classifyMachineProtection(machine.health);
}

export function buildClassroomOverview(input: ClassroomOverviewInput): ClassroomOverview {
  const { classrooms, groups, pendingPageRequests, appRequests, now, locale } = input;
  const collator = new Intl.Collator(locale, { numeric: true, sensitivity: 'base' });
  const rows: ClassroomOverviewRow[] = [];
  const notices: ClassroomOverviewNotice[] = [];
  let unverifiedGroupCount = 0;
  let manualUnrestrictedCount = 0;
  let protectedChecked = 0;
  let protectedOnline = 0;

  for (const classroom of classrooms ?? []) {
    const name = classroom.displayName || classroom.name;
    const navigation = resolveClassroomNavigation(classroom, groups);
    if (navigation.kind === 'manual-unrestricted') {
      manualUnrestrictedCount += 1;
    } else if (navigation.kind === 'no-group') {
      if (classroom.machineCount > 0) {
        notices.push({ kind: 'no-group', classroomId: classroom.id, classroomName: name });
      }
    } else if (navigation.kind === 'unknown-group') {
      if (groups !== null) unverifiedGroupCount += 1;
    } else if (navigation.kind === 'disabled-group') {
      if (classroom.machineCount > 0) {
        notices.push({
          kind: 'disabled-group',
          classroomId: classroom.id,
          classroomName: name,
          groupName: navigation.groupName ?? '',
        });
      }
    }

    const machines = classroom.machines ?? [];
    let lastSeen: number | null = null;
    for (const machine of machines) {
      const seen = parseLastSeen(machine);
      if (seen !== null && (lastSeen === null || seen > lastSeen)) {
        lastSeen = seen;
      }
    }

    const threshold = now - SEVEN_DAYS_MS;
    const counting: { machine: Machine; seen: number }[] = [];
    for (const machine of machines) {
      if (machine.decommission != null) continue;
      const seen = parseLastSeen(machine);
      if (seen === null) continue;
      counting.push({ machine, seen });
    }
    const recentCount = counting.filter((item) => item.seen >= threshold).length;
    const absent = counting.filter((item) => item.seen < threshold).sort((a, b) => a.seen - b.seen);
    if (recentCount * 4 >= counting.length * 3 && absent.length > 0) {
      notices.push({
        kind: 'absent-machines',
        classroomId: classroom.id,
        classroomName: name,
        count: absent.length,
        machineNames: absent.slice(0, 3).map((item) => formatMachineName(item.machine.hostname)),
      });
    }

    let unverifiedMachineCount = 0;
    if (navigation.kind === 'group' || navigation.kind === 'unknown-group') {
      const unprotected: { machine: Machine; reason: MachineProtectionReason }[] = [];
      for (const machine of machines) {
        if (machine.status !== 'online' || machine.decommission != null) continue;
        const protection = machineProtectionOf(machine);
        if (protection === null) continue;
        protectedOnline += 1;
        if (protection.state === 'unverified') {
          unverifiedMachineCount += 1;
          continue;
        }
        protectedChecked += 1;
        if (protection.state === 'unprotected') {
          unprotected.push({ machine, reason: protection.reason });
        }
      }

      if (unprotected.length > 0) {
        const reasonCounts = new Map<MachineProtectionReason, number>();
        for (const item of unprotected) {
          reasonCounts.set(item.reason, (reasonCounts.get(item.reason) ?? 0) + 1);
        }
        let reason = MACHINE_PROTECTION_REASON_ORDER[0] ?? 'filter-off';
        let bestCount = -1;
        for (const candidate of MACHINE_PROTECTION_REASON_ORDER) {
          const count = reasonCounts.get(candidate) ?? 0;
          if (count > bestCount) {
            bestCount = count;
            reason = candidate;
          }
        }
        const machineNames = unprotected
          .map((item) => formatMachineName(item.machine.hostname))
          .sort((a, b) => collator.compare(a, b))
          .slice(0, 3);
        notices.push({
          kind: 'unprotected-machines',
          classroomId: classroom.id,
          classroomName: name,
          count: unprotected.length,
          reason,
          otherReasons: reasonCounts.size > 1,
          machineNames,
        });
      }
    }

    rows.push({
      classroomId: classroom.id,
      name,
      navigation,
      currentClass: parseCurrentClass(classroom.currentClass, now),
      machineCount: classroom.machineCount,
      onlineMachineCount: classroom.onlineMachineCount,
      unverifiedMachineCount,
      lastSeen,
    });
  }

  rows.sort((a, b) => collator.compare(a.name, b.name));

  let orphanAppRequestCount = 0;
  if (classrooms !== null && appRequests !== null) {
    const classroomIds = new Set(classrooms.map((classroom) => classroom.id));
    const countByClassroom = new Map<string, number>();
    for (const request of appRequests) {
      countByClassroom.set(
        request.classroomId,
        (countByClassroom.get(request.classroomId) ?? 0) + 1
      );
    }
    for (const [classroomId, count] of countByClassroom) {
      if (!classroomIds.has(classroomId)) {
        orphanAppRequestCount += count;
      }
    }
    for (const row of rows) {
      const count = countByClassroom.get(row.classroomId) ?? 0;
      if (count > 0) {
        notices.push({
          kind: 'app-requests',
          classroomId: row.classroomId,
          classroomName: row.name,
          count,
        });
      }
    }
  }

  if (pendingPageRequests !== null && pendingPageRequests > 0) {
    notices.push({ kind: 'page-requests', count: pendingPageRequests });
  }

  notices.sort((a, b) => {
    const priority = noticePriority(a) - noticePriority(b);
    if (priority !== 0) return priority;
    const aName = 'classroomName' in a ? a.classroomName : '';
    const bName = 'classroomName' in b ? b.classroomName : '';
    return collator.compare(aName, bName);
  });

  return {
    rows,
    notices,
    unverifiedGroupCount,
    orphanAppRequestCount,
    manualUnrestrictedCount,
    protection: protectedOnline > 0 ? { checked: protectedChecked, online: protectedOnline } : null,
  };
}
