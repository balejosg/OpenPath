import React from 'react';
import { AlertTriangle, CheckCircle2, Loader2 } from 'lucide-react';

import { useT } from '../../i18n/product-i18n';
import type { ClassroomListModel } from '../../lib/classrooms';
import { resolveGroupDisplayNameFromLookup, type GroupLike } from '../groups/GroupLabel';
import type { TeacherScheduleEntry, TeacherScheduleFocus } from './teacher-schedule-model';

interface TeacherTodayFocusPanelProps {
  focus: TeacherScheduleFocus;
  focusClassroom?: ClassroomListModel | null;
  groupById?: ReadonlyMap<string, GroupLike>;
  loading: boolean;
  error: string | null;
  onRetry: () => void;
  onOpenClassroom?: (entry: TeacherScheduleEntry) => void;
  onOpenRules: (entry: TeacherScheduleEntry) => void;
  onTakeControl: (entry: TeacherScheduleEntry) => void;
  onReleaseClassroom: (entry: TeacherScheduleEntry) => void;
  onFreeBrowsing?: (entry: TeacherScheduleEntry) => void;
  onSelectEntry: (entry: TeacherScheduleEntry) => void;
}

export const TeacherTodayFocusPanel: React.FC<TeacherTodayFocusPanelProps> = ({
  focus,
  focusClassroom = null,
  groupById,
  loading,
  error,
  onRetry,
  onOpenClassroom,
  onOpenRules,
  onTakeControl,
  onReleaseClassroom,
  onFreeBrowsing,
  onSelectEntry,
}) => {
  const t = useT();

  if (loading) {
    return (
      <section className="bg-white border border-slate-200 rounded-lg p-6 shadow-sm">
        <div className="flex items-center gap-2 text-sm text-slate-500">
          <Loader2 size={16} className="animate-spin text-slate-400" />
          <span>{t('teacher.schedule.loading')}</span>
        </div>
      </section>
    );
  }

  if (error) {
    return (
      <section className="bg-white border border-slate-200 rounded-lg p-6 shadow-sm">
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

  const focusEntry = focus.currentEntry ?? focus.nextEntry;
  const isCurrentClass = focus.currentEntry !== null;
  const headline = isCurrentClass ? t('teacher.today.currentClass') : t('teacher.today.nextClass');
  const remainingEntries = focus.todayEntries.filter((entry) => entry.id !== focusEntry?.id);

  // Determine live classroom state when classroom context is available
  const hasClassroomState = focusEntry !== null && focusClassroom !== null;
  const isActiveManualForEntry =
    hasClassroomState &&
    focusClassroom.currentGroupSource === 'manual' &&
    !focusClassroom.activeGroupUnrestricted &&
    focusClassroom.activeGroupId === focusEntry.schedule.groupId;
  const isActiveScheduleForEntry =
    hasClassroomState &&
    focusClassroom.currentGroupSource === 'schedule' &&
    !focusClassroom.activeGroupUnrestricted &&
    focusClassroom.currentGroupId === focusEntry.schedule.groupId;
  const isAppliedNow = isActiveManualForEntry || isActiveScheduleForEntry;
  const isManualOverrideByOther =
    hasClassroomState &&
    (Boolean(focusClassroom.activeGroupUnrestricted) ||
      Boolean(
        focusClassroom.activeGroupId && focusClassroom.activeGroupId !== focusEntry.schedule.groupId
      ));

  const overrideGroupName =
    hasClassroomState && isManualOverrideByOther
      ? focusClassroom.activeGroupUnrestricted
        ? t('groups.label.unrestricted')
        : resolveGroupDisplayNameFromLookup({
            groupId: focusClassroom.activeGroupId ?? focusClassroom.currentGroupId,
            groupById: groupById ?? new Map(),
            displayName: focusClassroom.currentGroupDisplayName,
            source: 'manual',
            t,
          })
      : '';

  return (
    <section className="bg-white border border-slate-200 rounded-lg p-6 shadow-sm">
      <div className="flex flex-col gap-6">
        <div className="flex items-start justify-between gap-4">
          <div>
            <h3 className="text-lg font-semibold text-slate-800">{t('teacher.today.title')}</h3>
            <p className="mt-1 text-sm text-slate-500">{t('teacher.today.body')}</p>
          </div>
        </div>

        {focusEntry ? (
          <div className="rounded-xl border border-slate-200 bg-slate-50 p-4 sm:p-5">
            <div className="flex flex-wrap items-center justify-between gap-2">
              <p className="text-sm font-medium uppercase tracking-wide text-slate-500">
                {headline}
              </p>
              {isAppliedNow ? (
                <span className="inline-flex items-center gap-1.5 rounded-full border border-green-200 bg-green-50 px-2.5 py-1 text-xs font-medium text-green-700">
                  <CheckCircle2 size={14} />
                  {isActiveManualForEntry
                    ? t('teacher.today.statusActiveManual')
                    : t('teacher.today.statusActiveSchedule')}
                </span>
              ) : isManualOverrideByOther ? (
                <span className="inline-flex items-center gap-1.5 rounded-full border border-amber-200 bg-amber-50 px-2.5 py-1 text-xs font-medium text-amber-800">
                  <AlertTriangle size={14} />
                  {t('teacher.today.statusOverridden', { groupName: overrideGroupName })}
                </span>
              ) : null}
            </div>

            <div className="mt-3 flex flex-col gap-3">
              <div className="flex flex-wrap items-center gap-2">
                <h4 className="text-xl font-semibold text-slate-900">{focusEntry.label}</h4>
                {focusEntry.kind === 'one_off' ? (
                  <span className="rounded-full border border-amber-200 bg-amber-50 px-2.5 py-1 text-xs font-medium text-amber-700">
                    {t('teacher.schedule.oneOff')}
                  </span>
                ) : null}
              </div>
              <p className="text-sm font-medium text-slate-600">
                {focusEntry.startTime}-{focusEntry.endTime}
              </p>

              <div className="flex flex-wrap gap-2">
                {isManualOverrideByOther ? (
                  <>
                    <button
                      type="button"
                      onClick={() => onTakeControl(focusEntry)}
                      className="inline-flex items-center justify-center rounded-lg bg-amber-600 px-3 py-2 text-sm font-medium text-white hover:bg-amber-700 touch:min-h-11"
                    >
                      {t('teacher.today.applyMyGroup')}
                    </button>
                    {onOpenClassroom ? (
                      <button
                        type="button"
                        onClick={() => onOpenClassroom(focusEntry)}
                        className="inline-flex items-center justify-center rounded-lg border border-slate-300 bg-white px-3 py-2 text-sm font-medium text-slate-700 hover:bg-slate-100 touch:min-h-11"
                      >
                        {t('teacher.today.goToClassroom')}
                      </button>
                    ) : null}
                    <button
                      type="button"
                      onClick={() => onOpenRules(focusEntry)}
                      className="inline-flex items-center justify-center rounded-lg border border-slate-300 bg-white px-3 py-2 text-sm font-medium text-slate-700 hover:bg-slate-100 touch:min-h-11"
                    >
                      {t('teacher.today.viewRules')}
                    </button>
                    <button
                      type="button"
                      onClick={() => onSelectEntry(focusEntry)}
                      className="inline-flex items-center justify-center rounded-lg border border-slate-300 bg-white px-3 py-2 text-sm font-medium text-slate-700 hover:bg-slate-100 touch:min-h-11"
                    >
                      {t('teacher.today.viewDetails')}
                    </button>
                  </>
                ) : isAppliedNow ? (
                  <>
                    {onOpenClassroom ? (
                      <button
                        type="button"
                        onClick={() => onOpenClassroom(focusEntry)}
                        className="inline-flex items-center justify-center rounded-lg bg-blue-600 px-3 py-2 text-sm font-medium text-white hover:bg-blue-700 touch:min-h-11"
                      >
                        {t('teacher.today.goToClassroom')}
                      </button>
                    ) : null}
                    <button
                      type="button"
                      onClick={() => onOpenRules(focusEntry)}
                      className="inline-flex items-center justify-center rounded-lg border border-slate-300 bg-white px-3 py-2 text-sm font-medium text-slate-700 hover:bg-slate-100 touch:min-h-11"
                    >
                      {t('teacher.today.viewRules')}
                    </button>
                    {isActiveManualForEntry ? (
                      <button
                        type="button"
                        onClick={() => onReleaseClassroom(focusEntry)}
                        className="inline-flex items-center justify-center rounded-lg border border-slate-300 bg-white px-3 py-2 text-sm font-medium text-slate-700 hover:bg-slate-100 touch:min-h-11"
                      >
                        {t('teacher.today.releaseClassroom')}
                      </button>
                    ) : onFreeBrowsing ? (
                      <button
                        type="button"
                        onClick={() => onFreeBrowsing(focusEntry)}
                        className="inline-flex items-center justify-center rounded-lg border border-slate-300 bg-white px-3 py-2 text-sm font-medium text-slate-700 hover:bg-slate-100 touch:min-h-11"
                      >
                        {t('teacher.today.freeBrowsing')}
                      </button>
                    ) : null}
                    <button
                      type="button"
                      onClick={() => onSelectEntry(focusEntry)}
                      className="inline-flex items-center justify-center rounded-lg border border-slate-300 bg-white px-3 py-2 text-sm font-medium text-slate-700 hover:bg-slate-100 touch:min-h-11"
                    >
                      {t('teacher.today.viewDetails')}
                    </button>
                  </>
                ) : (
                  <>
                    {onOpenClassroom ? (
                      <button
                        type="button"
                        onClick={() => onOpenClassroom(focusEntry)}
                        className="inline-flex items-center justify-center rounded-lg bg-blue-600 px-3 py-2 text-sm font-medium text-white hover:bg-blue-700 touch:min-h-11"
                      >
                        {t('teacher.today.goToClassroom')}
                      </button>
                    ) : null}
                    <button
                      type="button"
                      onClick={() => onTakeControl(focusEntry)}
                      className="inline-flex items-center justify-center rounded-lg border border-slate-300 bg-white px-3 py-2 text-sm font-medium text-slate-700 hover:bg-slate-100 touch:min-h-11"
                    >
                      {t('teacher.today.takeControl')}
                    </button>
                    <button
                      type="button"
                      onClick={() => onOpenRules(focusEntry)}
                      className="inline-flex items-center justify-center rounded-lg border border-slate-300 bg-white px-3 py-2 text-sm font-medium text-slate-700 hover:bg-slate-100 touch:min-h-11"
                    >
                      {t('teacher.today.viewRules')}
                    </button>
                    <button
                      type="button"
                      onClick={() => onSelectEntry(focusEntry)}
                      className="inline-flex items-center justify-center rounded-lg border border-slate-300 bg-white px-3 py-2 text-sm font-medium text-slate-700 hover:bg-slate-100 touch:min-h-11"
                    >
                      {t('teacher.today.viewDetails')}
                    </button>
                  </>
                )}
              </div>
            </div>
          </div>
        ) : (
          <div className="rounded-xl border border-dashed border-slate-300 bg-slate-50 p-4 text-sm text-slate-600">
            {t('teacher.today.noMoreClasses')}
          </div>
        )}

        <div>
          <h4 className="text-sm font-semibold uppercase tracking-wide text-slate-500">
            {t('teacher.today.today')}
          </h4>
          {remainingEntries.length > 0 ? (
            <ul className="mt-3 space-y-2">
              {remainingEntries.map((entry) => (
                <li key={entry.id} className="rounded-lg border border-slate-200 px-3 py-3">
                  <button
                    type="button"
                    onClick={() => onSelectEntry(entry)}
                    className="flex w-full items-start justify-between gap-3 text-left"
                  >
                    <span className="text-sm font-medium text-slate-700">
                      {entry.startTime}-{entry.endTime}
                    </span>
                    <span className="flex-1 text-sm text-slate-800">{entry.label}</span>
                  </button>
                </li>
              ))}
            </ul>
          ) : (
            <p className="mt-3 text-sm text-slate-500">{t('teacher.today.noPending')}</p>
          )}
        </div>
      </div>
    </section>
  );
};
