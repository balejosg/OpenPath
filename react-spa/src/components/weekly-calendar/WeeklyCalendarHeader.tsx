import React from 'react';
import { ChevronLeft, ChevronRight } from 'lucide-react';
import { DAYS, DAY_LABEL_KEYS } from './shared';
import { useT } from '../../i18n/product-i18n';

interface WeeklyCalendarHeaderProps {
  weekMonthLabel: string;
  weekDates: number[];
  todayKey: number | null;
  isCurrentWeek: boolean;
  onPrevWeek: () => void;
  onNextWeek: () => void;
  onToday: () => void;
}

export const WeeklyCalendarHeader: React.FC<WeeklyCalendarHeaderProps> = ({
  weekMonthLabel,
  weekDates,
  todayKey,
  isCurrentWeek,
  onPrevWeek,
  onNextWeek,
  onToday,
}) => {
  const t = useT();
  return (
    <>
      <div className="px-4 py-1.5 bg-slate-50 border-b border-slate-200 flex items-center justify-between gap-2">
        <span
          className="text-xs font-semibold text-slate-500 uppercase tracking-wider"
          data-testid="weekly-calendar-month-label"
        >
          {weekMonthLabel}
        </span>
        <div className="flex items-center gap-1">
          <button
            type="button"
            onClick={onPrevWeek}
            className="p-1 rounded-md text-slate-500 hover:bg-slate-200 hover:text-slate-800 transition-colors"
            aria-label={t('teacher.calendar.previousWeek')}
            title={t('teacher.calendar.previousWeek')}
          >
            <ChevronLeft size={16} />
          </button>
          <button
            type="button"
            onClick={onToday}
            disabled={isCurrentWeek}
            className="px-2 py-0.5 touch:min-h-8 rounded-md text-xs font-medium text-slate-600 border border-slate-200 bg-white hover:bg-slate-100 disabled:opacity-50 disabled:cursor-default disabled:hover:bg-white transition-colors"
          >
            {t('teacher.calendar.today')}
          </button>
          <button
            type="button"
            onClick={onNextWeek}
            className="p-1 rounded-md text-slate-500 hover:bg-slate-200 hover:text-slate-800 transition-colors"
            aria-label={t('teacher.calendar.nextWeek')}
            title={t('teacher.calendar.nextWeek')}
          >
            <ChevronRight size={16} />
          </button>
        </div>
      </div>
      <div
        data-testid="weekly-calendar-days"
        className="hidden md:grid grid-cols-[60px_repeat(5,minmax(0,1fr))] overflow-hidden border-b border-slate-200 bg-slate-50 [scrollbar-gutter:stable]"
      >
        <div className="p-2 text-xs font-semibold text-slate-400 text-center flex items-center justify-center">
          {t('calendar.header.time')}
        </div>
        {DAYS.map((d, i) => {
          const isToday = todayKey === d.key;
          return (
            <div
              key={d.key}
              className={`p-2 text-center border-l border-slate-200 flex flex-col items-center justify-center gap-0.5 ${isToday ? 'bg-blue-50' : ''}`}
            >
              <span
                className={`text-xs font-semibold uppercase tracking-wider ${isToday ? 'text-blue-600' : 'text-slate-500'}`}
              >
                {t(DAY_LABEL_KEYS[d.key])}
              </span>
              <span
                className={`text-lg font-bold leading-tight ${isToday ? 'text-white bg-blue-600 w-8 h-8 rounded-full flex items-center justify-center' : 'text-slate-800'}`}
              >
                {weekDates[i]}
              </span>
            </div>
          );
        })}
      </div>
    </>
  );
};
