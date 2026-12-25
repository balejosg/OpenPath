import type { OneOffScheduleWithPermissions, ScheduleWithPermissions } from '../../types';
import type { ProductT } from '../../i18n/product-i18n';
import { resolveGroupDisplayName } from '../groups/GroupLabel';

export const DAYS = [
  { key: 1, short: 'Mon', full: 'Monday' },
  { key: 2, short: 'Tue', full: 'Tuesday' },
  { key: 3, short: 'Wed', full: 'Wednesday' },
  { key: 4, short: 'Thu', full: 'Thursday' },
  { key: 5, short: 'Fri', full: 'Friday' },
] as const;

export const DAY_LABEL_KEYS = {
  1: 'teacher.day.monday',
  2: 'teacher.day.tuesday',
  3: 'teacher.day.wednesday',
  4: 'teacher.day.thursday',
  5: 'teacher.day.friday',
} as const;

export const START_HOUR = 7;
export const END_HOUR = 21;
export const HOURS = Array.from({ length: END_HOUR - START_HOUR }, (_, i) => START_HOUR + i);

export const GROUP_COLORS = [
  {
    bg: 'bg-blue-100',
    border: 'border-blue-300',
    text: 'text-blue-800',
    hover: 'hover:bg-blue-200',
  },
  {
    bg: 'bg-emerald-100',
    border: 'border-emerald-300',
    text: 'text-emerald-800',
    hover: 'hover:bg-emerald-200',
  },
  {
    bg: 'bg-violet-100',
    border: 'border-violet-300',
    text: 'text-violet-800',
    hover: 'hover:bg-violet-200',
  },
  {
    bg: 'bg-amber-100',
    border: 'border-amber-300',
    text: 'text-amber-800',
    hover: 'hover:bg-amber-200',
  },
  {
    bg: 'bg-rose-100',
    border: 'border-rose-300',
    text: 'text-rose-800',
    hover: 'hover:bg-rose-200',
  },
  {
    bg: 'bg-cyan-100',
    border: 'border-cyan-300',
    text: 'text-cyan-800',
    hover: 'hover:bg-cyan-200',
  },
  {
    bg: 'bg-orange-100',
    border: 'border-orange-300',
    text: 'text-orange-800',
    hover: 'hover:bg-orange-200',
  },
] as const;

export const RESERVED_COLOR = {
  bg: 'bg-slate-100',
  border: 'border-slate-300',
  text: 'text-slate-700',
  hover: 'hover:bg-slate-200',
};

export interface WeeklyCalendarGroupInfo {
  id: string;
  displayName: string;
}

/** One-off assignment clipped to a single weekday of the displayed week. */
export interface WeeklyCalendarOneOffSegment {
  id: string;
  schedule: OneOffScheduleWithPermissions;
  startMinutes: number;
  endMinutes: number;
  startTime: string;
  endTime: string;
}

export interface WeeklyCalendarDayColumnProps {
  dayKey: number;
  dayFull: string;
  daySchedules: ScheduleWithPermissions[];
  dayOneOffs?: WeeklyCalendarOneOffSegment[];
  groupColorMap: Map<string, number>;
  groupNameMap: Map<string, string>;
  rowHeight: number;
  onAddClick: (dayOfWeek: number, startTime: string) => void;
  onEditClick: (schedule: ScheduleWithPermissions) => void;
  onDeleteClick: (schedule: ScheduleWithPermissions) => void;
  onOneOffEditClick?: (schedule: OneOffScheduleWithPermissions) => void;
  onOneOffDeleteClick?: (schedule: OneOffScheduleWithPermissions) => void;
}

/** Group name shown on a schedule, hiding unknown ids from people who cannot edit it. */
export function resolveScheduleGroupName(params: {
  groupId: string;
  groupDisplayName: string | null | undefined;
  groupNameMap: ReadonlyMap<string, string>;
  canEdit: boolean;
  t: ProductT;
}): string {
  const { groupId, groupDisplayName, groupNameMap, canEdit, t } = params;
  const knownName = groupNameMap.get(groupId) ?? groupDisplayName;
  return resolveGroupDisplayName({
    groupId,
    group: knownName ? { id: groupId, name: knownName, displayName: knownName } : null,
    source: 'schedule',
    revealUnknownId: canEdit,
    t,
  });
}

export function minutesToPx(minutes: number, rowHeight: number): number {
  return (minutes / 60) * rowHeight;
}
