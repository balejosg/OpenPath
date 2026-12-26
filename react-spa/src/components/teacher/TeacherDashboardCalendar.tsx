import React, { useMemo } from 'react';
import { Loader2, Plus } from 'lucide-react';

import type { TeacherScheduleEntry } from './teacher-schedule-model';
import { getWeekMonday, groupTeacherScheduleEntriesByDay } from './teacher-schedule-model';
import { TeacherCalendarDayColumn } from './TeacherCalendarDayColumn';
import { DAYS, GROUP_COLORS, HOURS, START_HOUR } from '../weekly-calendar/shared';
import { useOpenPathI18n } from '../../i18n/product-i18n';
import type { ProductT } from '../../i18n/product-i18n';

export interface TeacherDashboardCalendarProps {
  entries: readonly TeacherScheduleEntry[];
  loading: boolean;
  error: string | null;
  weekMonday: Date;
  onPrevWeek: () => void;
  onNextWeek: () => void;
  onToday: () => void;
  onRetry: () => void;
  onSelectEntry: (entry: TeacherScheduleEntry) => void;
  onCreateWeekly?: (dayOfWeek?: number, startTime?: string) => void;
  onCreateOneOff?: () => void;
}

function isEntryInWeek(entry: TeacherScheduleEntry, weekMonday: Date): boolean {
  const weekStart = getWeekMonday(weekMonday);
  const weekEnd = new Date(weekStart);
  weekEnd.setDate(weekEnd.getDate() + 5);

  return entry.endAt.getTime() > weekStart.getTime() && entry.startAt.getTime() < weekEnd.getTime();
}

function formatWeekLabel(weekMonday: Date, locale: string): string {
  const weekFriday = new Date(weekMonday);
  weekFriday.setDate(weekFriday.getDate() + 4);

  const formatter = new Intl.DateTimeFormat(locale, {
    day: 'numeric',
    month: 'short',
  });

  return `${formatter.format(weekMonday)} - ${formatter.format(weekFriday)}`;
}

function formatDayLabel(dayKey: (typeof DAYS)[number]['key'], t: ProductT): string {
  const labels = {
    1: t('teacher.day.monday'),
    2: t('teacher.day.tuesday'),
    3: t('teacher.day.wednesday'),
    4: t('teacher.day.thursday'),
    5: t('teacher.day.friday'),
  };
  return labels[dayKey];
}

export const TeacherDashboardCalendar: React.FC<TeacherDashboardCalendarProps> = ({
  entries,
  loading,
  error,
  weekMonday,
  onPrevWeek,
  onNextWeek,
  onToday,
  onRetry,
  onSelectEntry,
  onCreateWeekly,
  onCreateOneOff,
}) => {
  const { locale, t } = useOpenPathI18n();
  const normalizedWeekMonday = getWeekMonday(weekMonday);
  const visibleEntries = useMemo(
    () => entries.filter((entry) => isEntryInWeek(entry, normalizedWeekMonday)),
    [entries, normalizedWeekMonday]
  );
  const entriesByDay = useMemo(
    () => groupTeacherScheduleEntriesByDay(visibleEntries),
    [visibleEntries]
  );
  const colorMap = useMemo(() => {
    const map = new Map<string, number>();
    let next = 0;

    for (const entry of visibleEntries) {
      if (map.has(entry.colorKey)) continue;
      map.set(entry.colorKey, next % GROUP_COLORS.length);
      next += 1;
    }

    return map;
  }, [visibleEntries]);
  const rowHeight = 64;

  if (loading) {
    return (
      <section className="rounded-lg border border-slate-200 bg-white p-6 shadow-sm">
        <div className="flex items-center gap-2 text-sm text-slate-500">
          <Loader2 size={16} className="animate-spin text-slate-400" />
          <span>{t('teacher.schedule.loading')}</span>
        </div>
      </section>
    );
  }

  if (error) {
    return (
      <section className="rounded-lg border border-slate-200 bg-white p-6 shadow-sm">
        <div className="flex flex-col gap-3 sm:flex-row sm:items-center sm:justify-between">
          <p className="text-sm text-red-600">{error}</p>
          <button
            type="button"
            onClick={onRetry}
            className="inline-flex items-center justify-center rounded-lg border border-red-200 px-3 py-2 text-sm font-medium text-red-700 hover:bg-red-50 touch:min-h-11"
          >
            {t('common.retry')}
          </button>
        </div>
      </section>
    );
  }

  return (
    <section className="rounded-lg border border-slate-200 bg-white p-4 shadow-sm sm:p-6">
      <div className="flex flex-col gap-4 sm:flex-row sm:items-center sm:justify-between">
        <div>
          <h3 className="text-lg font-semibold text-slate-800">{t('teacher.calendar.week')}</h3>
          <p className="mt-1 text-sm text-slate-500">
            {formatWeekLabel(normalizedWeekMonday, locale)}
          </p>
        </div>
        <div className="flex flex-wrap items-center gap-2">
          {onCreateOneOff ? (
            <button
              type="button"
              onClick={onCreateOneOff}
              className="inline-flex items-center justify-center gap-1 rounded-lg border border-blue-200 bg-blue-50 px-3 py-2 text-sm font-medium text-blue-700 hover:bg-blue-100 touch:min-h-11"
            >
              <Plus size={14} />
              {t('teacher.calendar.bookOneOff')}
            </button>
          ) : null}
          {onCreateWeekly ? (
            <button
              type="button"
              onClick={() => onCreateWeekly()}
              className="inline-flex items-center justify-center gap-1 rounded-lg bg-blue-600 px-3 py-2 text-sm font-medium text-white hover:bg-blue-700 touch:min-h-11"
            >
              <Plus size={14} />
              {t('teacher.calendar.bookWeekly')}
            </button>
          ) : null}
          <button
            type="button"
            onClick={onPrevWeek}
            className="inline-flex items-center justify-center rounded-lg border border-slate-300 bg-white px-3 py-2 text-sm font-medium text-slate-700 hover:bg-slate-100 touch:min-h-11"
          >
            {t('teacher.calendar.previousWeek')}
          </button>
          <button
            type="button"
            onClick={onToday}
            className="inline-flex items-center justify-center rounded-lg border border-slate-300 bg-white px-3 py-2 text-sm font-medium text-slate-700 hover:bg-slate-100 touch:min-h-11"
          >
            {t('teacher.calendar.today')}
          </button>
          <button
            type="button"
            onClick={onNextWeek}
            className="inline-flex items-center justify-center rounded-lg border border-slate-300 bg-white px-3 py-2 text-sm font-medium text-slate-700 hover:bg-slate-100 touch:min-h-11"
          >
            {t('teacher.calendar.nextWeek')}
          </button>
        </div>
      </div>

      {visibleEntries.length === 0 ? (
        <div className="mt-6 flex flex-col gap-3 rounded-xl border border-dashed border-slate-300 bg-slate-50 p-4 text-sm text-slate-600 sm:flex-row sm:items-center sm:justify-between">
          <span>{t('teacher.calendar.noSchedules')}</span>
          {onCreateWeekly ? (
            <button
              type="button"
              onClick={() => onCreateWeekly()}
              className="inline-flex shrink-0 items-center justify-center gap-1.5 rounded-lg bg-blue-600 px-3 py-2 text-sm font-medium text-white hover:bg-blue-700 touch:min-h-11"
            >
              <Plus size={14} />
              {t('teacher.calendar.emptyCta')}
            </button>
          ) : null}
        </div>
      ) : (
        <>
          <div className="mt-6 space-y-4 md:hidden">
            {DAYS.map((day) => {
              const dayEntries = entriesByDay.get(day.key) ?? [];
              if (dayEntries.length === 0) return null;

              return (
                <div key={day.key} className="rounded-xl border border-slate-200 bg-slate-50 p-4">
                  <h4 className="text-sm font-semibold uppercase tracking-wide text-slate-500">
                    {formatDayLabel(day.key, t)}
                  </h4>
                  <ul className="mt-3 space-y-2">
                    {dayEntries.map((entry) => (
                      <li key={entry.id}>
                        <button
                          type="button"
                          onClick={() => onSelectEntry(entry)}
                          className="flex w-full items-start justify-between gap-3 rounded-lg border border-slate-200 bg-white px-3 py-3 text-left"
                        >
                          <div>
                            <p className="text-sm font-medium text-slate-800">{entry.label}</p>
                            <p className="mt-1 text-sm text-slate-600">
                              {entry.startTime}-{entry.endTime}
                            </p>
                          </div>
                          {entry.kind === 'one_off' ? (
                            <span className="rounded-full border border-amber-200 bg-amber-50 px-2.5 py-1 text-xs font-medium text-amber-700">
                              {t('teacher.schedule.oneOff')}
                            </span>
                          ) : null}
                        </button>
                      </li>
                    ))}
                  </ul>
                </div>
              );
            })}
          </div>

          <div className="mt-6 hidden overflow-hidden rounded-lg border border-slate-200 md:block">
            <div className="grid grid-cols-[60px_repeat(5,1fr)] border-b border-slate-200 bg-slate-50">
              <div className="flex items-center justify-center p-2 text-xs font-semibold uppercase tracking-wider text-slate-400">
                {t('teacher.calendar.time')}
              </div>
              {DAYS.map((day) => (
                <div
                  key={day.key}
                  className="border-l border-slate-200 p-2 text-center text-xs font-semibold uppercase tracking-wider text-slate-500"
                >
                  {formatDayLabel(day.key, t)}
                </div>
              ))}
            </div>

            <div className="max-h-[640px] overflow-y-auto">
              <div
                className="grid grid-cols-[60px_repeat(5,1fr)]"
                style={{ height: HOURS.length * rowHeight }}
              >
                <div className="relative border-r border-slate-200">
                  {HOURS.map((hour) => (
                    <div
                      key={hour}
                      className="absolute w-full -translate-y-1/2 pr-2 text-right text-[10px] text-slate-400"
                      style={{ top: (hour - START_HOUR) * rowHeight }}
                    >
                      {String(hour).padStart(2, '0')}:00
                    </div>
                  ))}
                </div>

                {DAYS.map((day) => (
                  <TeacherCalendarDayColumn
                    key={day.key}
                    dayKey={day.key}
                    dayFull={formatDayLabel(day.key, t)}
                    entries={entriesByDay.get(day.key) ?? []}
                    rowHeight={rowHeight}
                    colorMap={colorMap}
                    onSelectEntry={onSelectEntry}
                    onAddClick={onCreateWeekly}
                  />
                ))}
              </div>
            </div>
          </div>
        </>
      )}
    </section>
  );
};
