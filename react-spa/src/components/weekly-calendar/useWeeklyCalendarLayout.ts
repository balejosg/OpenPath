import { useMemo } from 'react';
import type { OneOffScheduleWithPermissions, ScheduleWithPermissions } from '../../types';
import { useOpenPathI18n } from '../../i18n/product-i18n';
import { buildTeacherScheduleEntries, getWeekMonday } from '../teacher/teacher-schedule-model';
import type { WeeklyCalendarGroupInfo, WeeklyCalendarOneOffSegment } from './shared';
import { DAYS, GROUP_COLORS } from './shared';

const EMPTY_ONE_OFFS: readonly OneOffScheduleWithPermissions[] = [];

export function useWeeklyCalendarLayout(
  schedules: ScheduleWithPermissions[],
  groups: WeeklyCalendarGroupInfo[],
  weekMonday: Date,
  oneOffSchedules: readonly OneOffScheduleWithPermissions[] = EMPTY_ONE_OFFS
) {
  const { locale } = useOpenPathI18n();
  const weekStartMs = getWeekMonday(weekMonday).getTime();

  const groupColorMap = useMemo(() => {
    const uniqueIds = [
      ...new Set([...schedules.map((s) => s.groupId), ...oneOffSchedules.map((s) => s.groupId)]),
    ];
    const map = new Map<string, number>();
    uniqueIds.forEach((id, i) => map.set(id, i % GROUP_COLORS.length));
    return map;
  }, [schedules, oneOffSchedules]);

  const groupNameMap = useMemo(() => {
    const map = new Map<string, string>();
    groups.forEach((g) => map.set(g.id, g.displayName));
    return map;
  }, [groups]);

  const byDay = useMemo(() => {
    const map = new Map<number, ScheduleWithPermissions[]>();
    for (const s of schedules) {
      const list = map.get(s.dayOfWeek) ?? [];
      list.push(s);
      map.set(s.dayOfWeek, list);
    }
    return map;
  }, [schedules]);

  const oneOffByDay = useMemo(() => {
    const scheduleById = new Map(oneOffSchedules.map((s) => [s.id, s]));
    const entries = buildTeacherScheduleEntries({
      weeklySchedules: [],
      oneOffSchedules,
      classroomNameMap: new Map(),
      groupNameMap: new Map(),
      weekMonday: new Date(weekStartMs),
    });
    const map = new Map<number, WeeklyCalendarOneOffSegment[]>();
    for (const entry of entries) {
      const schedule = scheduleById.get(entry.schedule.id);
      if (!schedule) continue;
      const list = map.get(entry.dayOfWeek) ?? [];
      list.push({
        id: entry.id,
        schedule,
        startMinutes: entry.startMinutes,
        endMinutes: entry.endMinutes,
        startTime: entry.startTime,
        endTime: entry.endTime,
      });
      map.set(entry.dayOfWeek, list);
    }
    return map;
  }, [oneOffSchedules, weekStartMs]);

  const weekDates = useMemo(() => {
    const monday = new Date(weekStartMs);
    return DAYS.map((_, i) => {
      const d = new Date(monday);
      d.setDate(monday.getDate() + i);
      return d.getDate();
    });
  }, [weekStartMs]);

  const weekMonthLabel = useMemo(() => {
    const monday = new Date(weekStartMs);
    const friday = new Date(monday);
    friday.setDate(monday.getDate() + 4);
    const fmt = new Intl.DateTimeFormat(locale, { month: 'long' });
    const cap = (s: string) => s.charAt(0).toUpperCase() + s.slice(1);
    const mon = cap(fmt.format(monday));
    const fri = cap(fmt.format(friday));
    const year = friday.getFullYear();
    if (mon === fri) return `${mon} ${year}`;
    return monday.getFullYear() === year
      ? `${mon} – ${fri} ${year}`
      : `${mon} ${monday.getFullYear()} – ${fri} ${year}`;
  }, [locale, weekStartMs]);

  const isCurrentWeek = getWeekMonday(new Date()).getTime() === weekStartMs;

  const todayKey = useMemo(() => {
    if (!isCurrentWeek) return null;
    const d = new Date().getDay();
    return d >= 1 && d <= 5 ? d : null;
  }, [isCurrentWeek]);

  return {
    groupColorMap,
    groupNameMap,
    byDay,
    oneOffByDay,
    weekDates,
    weekMonthLabel,
    todayKey,
    isCurrentWeek,
  };
}
