import React, { useState } from 'react';
import type { OneOffScheduleWithPermissions, ScheduleWithPermissions } from '../types';
import { WeeklyCalendarDayColumn } from './weekly-calendar/WeeklyCalendarDayColumn';
import { WeeklyCalendarMobileList } from './weekly-calendar/WeeklyCalendarMobileList';
import { WeeklyCalendarHeader } from './weekly-calendar/WeeklyCalendarHeader';
import { DAYS, HOURS, START_HOUR, type WeeklyCalendarGroupInfo } from './weekly-calendar/shared';
import { useWeeklyCalendarLayout } from './weekly-calendar/useWeeklyCalendarLayout';
import { getWeekMonday } from './teacher/teacher-schedule-model';
import { cn } from '../lib/utils';

interface WeeklyCalendarProps {
  schedules: ScheduleWithPermissions[];
  groups: WeeklyCalendarGroupInfo[];
  onAddClick: (dayOfWeek: number, startTime: string) => void;
  onEditClick: (schedule: ScheduleWithPermissions) => void;
  onDeleteClick: (schedule: ScheduleWithPermissions) => void;
  /** One-off assignments; those overlapping the displayed week are drawn on it. */
  oneOffSchedules?: readonly OneOffScheduleWithPermissions[];
  onOneOffEditClick?: (schedule: OneOffScheduleWithPermissions) => void;
  onOneOffDeleteClick?: (schedule: OneOffScheduleWithPermissions) => void;
  fillAvailable?: boolean;
}

function shiftWeek(monday: Date, weeks: number): Date {
  const next = new Date(monday);
  next.setDate(next.getDate() + weeks * 7);
  return next;
}

const WeeklyCalendar: React.FC<WeeklyCalendarProps> = ({
  schedules,
  groups,
  onAddClick,
  onEditClick,
  onDeleteClick,
  oneOffSchedules,
  onOneOffEditClick,
  onOneOffDeleteClick,
  fillAvailable = false,
}) => {
  const rowHeight = 64;
  const [weekMonday, setWeekMonday] = useState(() => getWeekMonday(new Date()));
  const {
    groupColorMap,
    groupNameMap,
    byDay,
    oneOffByDay,
    weekDates,
    weekMonthLabel,
    todayKey,
    isCurrentWeek,
  } = useWeeklyCalendarLayout(schedules, groups, weekMonday, oneOffSchedules);

  return (
    <div
      className={cn(
        'border border-slate-200 rounded-lg bg-white overflow-hidden shadow-sm',
        fillAvailable ? 'xl:min-h-0 xl:flex-1 xl:flex xl:flex-col' : ''
      )}
    >
      <WeeklyCalendarHeader
        weekMonthLabel={weekMonthLabel}
        weekDates={weekDates}
        todayKey={todayKey}
        isCurrentWeek={isCurrentWeek}
        onPrevWeek={() => setWeekMonday((m) => shiftWeek(m, -1))}
        onNextWeek={() => setWeekMonday((m) => shiftWeek(m, 1))}
        onToday={() => setWeekMonday(getWeekMonday(new Date()))}
      />

      <div
        data-testid="weekly-calendar-scroll"
        className={cn(
          'hidden md:block overflow-y-auto [scrollbar-gutter:stable]',
          fillAvailable ? 'max-h-[520px] xl:max-h-none xl:min-h-0 xl:flex-1' : 'max-h-[640px]'
        )}
      >
        <div
          className="grid grid-cols-[60px_repeat(5,minmax(0,1fr))] relative"
          style={{ height: HOURS.length * rowHeight }}
        >
          <div className="relative border-r border-slate-200">
            {HOURS.map((h) => (
              <div
                key={h}
                className={cn(
                  'absolute w-full text-right pr-2 text-[10px] text-slate-400',
                  // The first label sits on the top edge of the scroll area; centring it
                  // on the line would clip its upper half.
                  h === START_HOUR ? 'translate-y-0.5' : '-translate-y-1/2'
                )}
                style={{ top: (h - START_HOUR) * rowHeight }}
              >
                {String(h).padStart(2, '0')}:00
              </div>
            ))}
          </div>

          {DAYS.map((d) => (
            <WeeklyCalendarDayColumn
              key={d.key}
              dayKey={d.key}
              dayFull={d.full}
              daySchedules={byDay.get(d.key) ?? []}
              dayOneOffs={oneOffByDay.get(d.key) ?? []}
              onOneOffEditClick={onOneOffEditClick}
              onOneOffDeleteClick={onOneOffDeleteClick}
              groupColorMap={groupColorMap}
              groupNameMap={groupNameMap}
              rowHeight={rowHeight}
              onAddClick={onAddClick}
              onEditClick={onEditClick}
              onDeleteClick={onDeleteClick}
            />
          ))}
        </div>
      </div>

      <WeeklyCalendarMobileList
        byDay={byDay}
        oneOffByDay={oneOffByDay}
        weekDates={weekDates}
        todayKey={todayKey}
        groupColorMap={groupColorMap}
        groupNameMap={groupNameMap}
        onAddClick={onAddClick}
        onEditClick={onEditClick}
        onDeleteClick={onDeleteClick}
        onOneOffEditClick={onOneOffEditClick}
        onOneOffDeleteClick={onOneOffDeleteClick}
      />
    </div>
  );
};

export default WeeklyCalendar;
