import { inferGroupSource, type GroupLike } from '../components/groups/GroupLabel';
import type { CurrentGroupSource } from '../types';
import type { ClassroomListModel } from './classrooms';
import { getGroupLabel, isGroupEnabledLike } from './groups';
import { formatMachineName } from './machine-name';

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

export interface ClassroomOverviewRow {
  classroomId: string;
  name: string;
  navigation: ClassroomNavigation;
  machineCount: number;
  onlineMachineCount: number;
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
      return 0;
    case 'absent-machines':
      return 1;
    case 'app-requests':
      return 2;
    case 'page-requests':
      return 3;
  }
}

export function buildClassroomOverview(input: ClassroomOverviewInput): ClassroomOverview {
  const { classrooms, groups, pendingPageRequests, appRequests, now, locale } = input;
  const collator = new Intl.Collator(locale, { numeric: true, sensitivity: 'base' });
  const groupById = new Map((groups ?? []).map((group) => [group.id, group] as const));
  const rows: ClassroomOverviewRow[] = [];
  const notices: ClassroomOverviewNotice[] = [];
  let unverifiedGroupCount = 0;
  let manualUnrestrictedCount = 0;

  for (const classroom of classrooms ?? []) {
    const name = classroom.displayName || classroom.name;
    const source = inferGroupSource({
      currentGroupSource: classroom.currentGroupSource,
      activeGroupId: classroom.activeGroupId,
      activeGroupUnrestricted: classroom.activeGroupUnrestricted,
      currentGroupId: classroom.currentGroupId,
      defaultGroupId: classroom.defaultGroupId,
    });

    let navigation: ClassroomNavigation;
    if (classroom.activeGroupUnrestricted === true && !classroom.currentGroupId) {
      navigation = { kind: 'manual-unrestricted', groupName: null, source };
      manualUnrestrictedCount += 1;
    } else if (!classroom.currentGroupId) {
      navigation = { kind: 'no-group', groupName: null, source };
      if (classroom.machineCount > 0) {
        notices.push({ kind: 'no-group', classroomId: classroom.id, classroomName: name });
      }
    } else {
      const group = groupById.get(classroom.currentGroupId);
      if (!group) {
        const displayName = classroom.currentGroupDisplayName?.trim()
          ? classroom.currentGroupDisplayName
          : null;
        navigation = { kind: 'unknown-group', groupName: displayName, source };
        if (groups !== null) unverifiedGroupCount += 1;
      } else if (!isGroupEnabledLike(group)) {
        const groupName = getGroupLabel(group);
        navigation = { kind: 'disabled-group', groupName, source };
        if (classroom.machineCount > 0) {
          notices.push({
            kind: 'disabled-group',
            classroomId: classroom.id,
            classroomName: name,
            groupName,
          });
        }
      } else {
        navigation = { kind: 'group', groupName: getGroupLabel(group), source };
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

    rows.push({
      classroomId: classroom.id,
      name,
      navigation,
      machineCount: classroom.machineCount,
      onlineMachineCount: classroom.onlineMachineCount,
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
  };
}
