import React from 'react';
import { Edit2, Plus, Trash2 } from 'lucide-react';
import { parseTimeOfDayToMinutes } from '../../lib/time-of-day';
import {
  END_HOUR,
  GROUP_COLORS,
  HOURS,
  RESERVED_COLOR,
  START_HOUR,
  minutesToPx,
  resolveScheduleGroupName,
  type WeeklyCalendarDayColumnProps,
} from './shared';
import { useT } from '../../i18n/product-i18n';

const TOUCH_ACTION = 'touch:flex touch:size-6 touch:items-center touch:justify-center';
/** Shorter blocks cannot show the time below actions sized for a finger. */
const MIN_HEIGHT_FOR_TOUCH_TIME = 40;

export const WeeklyCalendarDayColumn: React.FC<WeeklyCalendarDayColumnProps> = ({
  dayKey,
  dayFull,
  daySchedules,
  groupColorMap,
  groupNameMap,
  rowHeight,
  onAddClick,
  onEditClick,
  onDeleteClick,
  dayOneOffs = [],
  onOneOffEditClick,
  onOneOffDeleteClick,
}) => {
  const t = useT();
  return (
    <div className="relative border-l border-slate-200">
      {HOURS.map((h) => (
        <div
          key={h}
          className="absolute w-full border-t border-slate-100 group/cell cursor-pointer"
          style={{ top: (h - START_HOUR) * rowHeight, height: rowHeight }}
          onClick={() => onAddClick(dayKey, `${String(h).padStart(2, '0')}:00`)}
          role="button"
          tabIndex={0}
          aria-label={t('calendar.cell.addAriaLabel', {
            day: dayFull,
            time: `${String(h).padStart(2, '0')}:00`,
          })}
          onKeyDown={(e) => {
            if (e.key === 'Enter' || e.key === ' ') {
              e.preventDefault();
              onAddClick(dayKey, `${String(h).padStart(2, '0')}:00`);
            }
          }}
        >
          <div className="opacity-0 group-hover/cell:opacity-100 transition-opacity flex items-center justify-center h-full">
            <Plus size={14} className="text-slate-300" />
          </div>
        </div>
      ))}

      {daySchedules.map((s) => {
        const startAbs = parseTimeOfDayToMinutes(s.startTime);
        const endAbs = parseTimeOfDayToMinutes(s.endTime);
        if (startAbs === null || endAbs === null) return null;
        return (
          <ScheduleBlock
            key={s.id}
            testId={`schedule-block-${s.id}`}
            startMinutes={startAbs}
            endMinutes={endAbs}
            startTime={s.startTime}
            endTime={s.endTime}
            groupId={s.groupId}
            groupDisplayName={s.groupDisplayName ?? null}
            teacherName={s.teacherName ?? null}
            canEdit={s.canEdit}
            groupColorMap={groupColorMap}
            groupNameMap={groupNameMap}
            rowHeight={rowHeight}
            onEdit={() => onEditClick(s)}
            onDelete={() => onDeleteClick(s)}
          />
        );
      })}

      {dayOneOffs.map((segment) => {
        const s = segment.schedule;
        return (
          <ScheduleBlock
            key={segment.id}
            testId={`one-off-block-${segment.id}`}
            oneOff
            startMinutes={segment.startMinutes}
            endMinutes={segment.endMinutes}
            startTime={segment.startTime}
            endTime={segment.endTime}
            groupId={s.groupId}
            groupDisplayName={s.groupDisplayName ?? null}
            teacherName={s.teacherName ?? null}
            canEdit={s.canEdit && onOneOffEditClick !== undefined}
            groupColorMap={groupColorMap}
            groupNameMap={groupNameMap}
            rowHeight={rowHeight}
            onEdit={() => onOneOffEditClick?.(s)}
            onDelete={onOneOffDeleteClick ? () => onOneOffDeleteClick(s) : undefined}
          />
        );
      })}
    </div>
  );
};

interface ScheduleBlockProps {
  testId: string;
  oneOff?: boolean;
  startMinutes: number;
  endMinutes: number;
  startTime: string;
  endTime: string;
  groupId: string;
  groupDisplayName: string | null;
  teacherName: string | null;
  canEdit: boolean;
  groupColorMap: Map<string, number>;
  groupNameMap: Map<string, string>;
  rowHeight: number;
  onEdit: () => void;
  onDelete?: () => void;
}

const ScheduleBlock: React.FC<ScheduleBlockProps> = ({
  testId,
  oneOff = false,
  startMinutes,
  endMinutes,
  startTime,
  endTime,
  groupId,
  groupDisplayName,
  teacherName,
  canEdit,
  groupColorMap,
  groupNameMap,
  rowHeight,
  onEdit,
  onDelete,
}) => {
  const t = useT();
  const visibleStartMin = Math.max(startMinutes - START_HOUR * 60, 0);
  const visibleEndMin = Math.min(endMinutes - START_HOUR * 60, (END_HOUR - START_HOUR) * 60);
  const durationMin = visibleEndMin - visibleStartMin;
  if (durationMin <= 0) return null;

  const top = minutesToPx(visibleStartMin, rowHeight);
  const height = minutesToPx(durationMin, rowHeight);
  const colorIdx = groupColorMap.get(groupId) ?? 0;
  const color = canEdit ? (GROUP_COLORS[colorIdx] ?? GROUP_COLORS[0]) : RESERVED_COLOR;
  const groupName = resolveScheduleGroupName({
    groupId,
    groupDisplayName,
    groupNameMap,
    canEdit,
    t,
  });
  const kindLabel = oneOff ? `${t('classrooms.schedule.oneOff')} · ` : '';

  return (
    <div
      className={`@container absolute touch:min-h-[26px] rounded-md border ${color.bg} ${color.border} ${color.hover} overflow-hidden transition-colors group/block ${
        oneOff ? 'inset-x-2 z-20 border-dashed shadow-sm' : 'inset-x-1 z-10'
      } ${canEdit ? 'cursor-pointer' : 'cursor-default opacity-90'}`}
      style={{ top, height: Math.max(height, 20) }}
      onClick={(e) => {
        e.stopPropagation();
        if (canEdit) onEdit();
      }}
      onKeyDown={(e) => {
        // Keys pressed on the buttons inside the block belong to those buttons.
        if (e.target !== e.currentTarget) return;
        if (!canEdit) return;
        if (e.key === 'Enter' || e.key === ' ') {
          e.preventDefault();
          onEdit();
        }
      }}
      role={canEdit ? 'button' : undefined}
      tabIndex={canEdit ? 0 : -1}
      aria-label={
        canEdit
          ? `Edit ${kindLabel}${groupName} ${startTime}-${endTime}`
          : `${kindLabel}${groupName} ${startTime}-${endTime}`
      }
      data-testid={testId}
      title={`${kindLabel}${groupName}\n${startTime} – ${endTime}${teacherName ? `\n${teacherName}` : ''}`}
    >
      <div className="px-1.5 py-0.5 h-full flex flex-col justify-between">
        <div className="flex items-start justify-between gap-0.5">
          <span
            className={`min-w-0 text-[10px] font-semibold leading-tight truncate ${color.text}`}
          >
            {groupName}
          </span>
          {canEdit && (
            <div className="ml-auto flex shrink-0 gap-0.5 opacity-0 transition-opacity group-hover/block:opacity-100 group-focus-visible/block:opacity-100 group-has-focus-visible/block:opacity-100 touch:-mr-1.5 touch:-mt-0.5 touch:opacity-100">
              <button
                className={`p-0.5 rounded hover:bg-white/60 ${TOUCH_ACTION} ${
                  onDelete ? 'touch:@max-[88px]:hidden' : ''
                }`}
                onClick={(e) => {
                  e.stopPropagation();
                  onEdit();
                }}
                title={t('common.edit')}
              >
                <Edit2 size={10} className={color.text} />
              </button>
              {onDelete && (
                <button
                  className={`p-0.5 rounded hover:bg-red-100 ${TOUCH_ACTION}`}
                  onClick={(e) => {
                    e.stopPropagation();
                    onDelete();
                  }}
                  title={t('common.delete')}
                >
                  <Trash2 size={10} className="text-red-500" />
                </button>
              )}
            </div>
          )}
        </div>
        {height >= 32 && (
          <span
            className={`text-[9px] ${color.text} opacity-70 ${
              height < MIN_HEIGHT_FOR_TOUCH_TIME ? 'touch:hidden' : ''
            }`}
          >
            {oneOff ? kindLabel : ''}
            {startTime} – {endTime}
          </span>
        )}
      </div>
    </div>
  );
};
