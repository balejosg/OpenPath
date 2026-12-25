import { Edit2, Plus, Trash2 } from 'lucide-react';
import type { OneOffScheduleWithPermissions, ScheduleWithPermissions } from '../../types';
import { useT } from '../../i18n/product-i18n';
import { parseTimeOfDayToMinutes } from '../../lib/time-of-day';
import {
  DAYS,
  DAY_LABEL_KEYS,
  GROUP_COLORS,
  RESERVED_COLOR,
  resolveScheduleGroupName,
  type WeeklyCalendarOneOffSegment,
} from './shared';

const DEFAULT_START_TIME = '08:00';

interface WeeklyCalendarMobileListProps {
  byDay: ReadonlyMap<number, ScheduleWithPermissions[]>;
  oneOffByDay: ReadonlyMap<number, WeeklyCalendarOneOffSegment[]>;
  weekDates: readonly number[];
  todayKey: number | null;
  groupColorMap: ReadonlyMap<string, number>;
  groupNameMap: ReadonlyMap<string, string>;
  onAddClick: (dayOfWeek: number, startTime: string) => void;
  onEditClick: (schedule: ScheduleWithPermissions) => void;
  onDeleteClick: (schedule: ScheduleWithPermissions) => void;
  onOneOffEditClick?: (schedule: OneOffScheduleWithPermissions) => void;
  onOneOffDeleteClick?: (schedule: OneOffScheduleWithPermissions) => void;
}

interface MobileEntry {
  id: string;
  oneOff: boolean;
  startMinutes: number;
  startTime: string;
  endTime: string;
  schedule: ScheduleWithPermissions | OneOffScheduleWithPermissions;
  onEdit?: () => void;
  onDelete?: () => void;
}

/** Phone layout of the weekly calendar: a list per day with always-visible actions. */
export function WeeklyCalendarMobileList({
  byDay,
  oneOffByDay,
  weekDates,
  todayKey,
  groupColorMap,
  groupNameMap,
  onAddClick,
  onEditClick,
  onDeleteClick,
  onOneOffEditClick,
  onOneOffDeleteClick,
}: WeeklyCalendarMobileListProps) {
  const t = useT();

  const getEntries = (day: number): MobileEntry[] => {
    const weekly = (byDay.get(day) ?? []).map((schedule) => ({
      id: schedule.id,
      oneOff: false,
      startMinutes: parseTimeOfDayToMinutes(schedule.startTime) ?? 0,
      startTime: schedule.startTime,
      endTime: schedule.endTime,
      schedule,
      onEdit: () => onEditClick(schedule),
      onDelete: () => onDeleteClick(schedule),
    }));
    const oneOffs = (oneOffByDay.get(day) ?? []).map(({ schedule, ...segment }) => ({
      id: segment.id,
      oneOff: true,
      startMinutes: segment.startMinutes,
      startTime: segment.startTime,
      endTime: segment.endTime,
      schedule,
      onEdit: onOneOffEditClick ? () => onOneOffEditClick(schedule) : undefined,
      onDelete: onOneOffDeleteClick ? () => onOneOffDeleteClick(schedule) : undefined,
    }));
    return [...weekly, ...oneOffs].sort((a, b) => a.startMinutes - b.startMinutes);
  };

  return (
    <div data-testid="weekly-calendar-mobile" className="divide-y divide-slate-200 md:hidden">
      {DAYS.map((day, index) => {
        const dayLabel = t(DAY_LABEL_KEYS[day.key]);
        const entries = getEntries(day.key);
        const isToday = todayKey === day.key;

        return (
          <section key={day.key} aria-label={dayLabel} className="p-3">
            <div className="flex items-center justify-between gap-2">
              <h4
                className={`text-sm font-semibold ${isToday ? 'text-blue-600' : 'text-slate-800'}`}
              >
                {dayLabel} {weekDates[index]}
              </h4>
              <button
                type="button"
                onClick={() => onAddClick(day.key, DEFAULT_START_TIME)}
                aria-label={t('calendar.mobile.addForDay', { day: dayLabel })}
                className="inline-flex h-11 w-11 items-center justify-center rounded-lg border border-slate-200 text-slate-700 hover:bg-slate-50"
              >
                <Plus size={18} />
              </button>
            </div>

            {entries.length === 0 ? (
              <p className="text-xs text-slate-500">{t('calendar.mobile.empty')}</p>
            ) : (
              <ul className="mt-2 space-y-2">
                {entries.map((entry) => {
                  const { schedule, startTime, endTime } = entry;
                  const color = schedule.canEdit
                    ? (GROUP_COLORS[groupColorMap.get(schedule.groupId) ?? 0] ?? GROUP_COLORS[0])
                    : RESERVED_COLOR;
                  const label = resolveScheduleGroupName({
                    groupId: schedule.groupId,
                    groupDisplayName: schedule.groupDisplayName,
                    groupNameMap,
                    canEdit: schedule.canEdit,
                    t,
                  });

                  return (
                    <li
                      key={`${entry.oneOff ? 'one-off' : 'weekly'}-${entry.id}`}
                      data-testid={`${entry.oneOff ? 'one-off' : 'schedule'}-card-${entry.id}`}
                      className={`flex items-center gap-2 rounded-lg border p-3 ${color.bg} ${color.border} ${entry.oneOff ? 'border-dashed' : ''}`}
                    >
                      <div className={`min-w-0 flex-1 ${color.text}`}>
                        <p className="break-words text-sm font-semibold">{label}</p>
                        <p className="text-xs">
                          {startTime} – {endTime}
                          {entry.oneOff ? ` · ${t('classrooms.schedule.oneOff')}` : ''}
                        </p>
                        {schedule.teacherName && <p className="text-xs">{schedule.teacherName}</p>}
                      </div>
                      {schedule.canEdit && entry.onEdit && (
                        <button
                          type="button"
                          onClick={entry.onEdit}
                          aria-label={t('calendar.mobile.editEntry', {
                            label,
                            startTime,
                            endTime,
                          })}
                          className="inline-flex h-11 w-11 shrink-0 items-center justify-center rounded-lg bg-white/70 text-slate-700 hover:bg-white"
                        >
                          <Edit2 size={18} />
                        </button>
                      )}
                      {schedule.canEdit && entry.onDelete && (
                        <button
                          type="button"
                          onClick={entry.onDelete}
                          aria-label={t('calendar.mobile.deleteEntry', {
                            label,
                            startTime,
                            endTime,
                          })}
                          className="inline-flex h-11 w-11 shrink-0 items-center justify-center rounded-lg bg-white/70 text-red-600 hover:bg-white"
                        >
                          <Trash2 size={18} />
                        </button>
                      )}
                    </li>
                  );
                })}
              </ul>
            )}
          </section>
        );
      })}
    </div>
  );
}
