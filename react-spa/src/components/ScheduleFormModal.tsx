import React, { useState, useEffect } from 'react';
import { Loader2, AlertCircle } from 'lucide-react';
import type { ScheduleWithPermissions } from '../types';
import {
  SCHEDULE_TIME_STEP_MINUTES,
  compareTimeOfDay,
  formatMinutesToTimeOfDay,
  parseTimeOfDayToMinutes,
  roundTimeOfDayDown,
} from '../lib/time-of-day';
import { GroupSelect } from './groups/GroupSelect';
import { isGroupEnabled, type GroupLike } from './groups/GroupLabel';
import { Modal } from './ui/Modal';
import { useT } from '../i18n/product-i18n';

// School-day bounds for the native time inputs. Times must fall on a
// SCHEDULE_TIME_STEP_MINUTES-minute step (see @openpath/shared).
const TIME_MIN = '07:00';
const TIME_MAX = '21:00';

function normalizeDayOfWeek(value: unknown): number | null {
  const n = typeof value === 'number' ? value : typeof value === 'string' ? Number(value) : NaN;
  if (!Number.isInteger(n)) return null;
  if (n < 1 || n > 5) return null;
  return n;
}

interface ScheduleFormModalProps {
  /** null = create mode; populated = edit mode */
  schedule: ScheduleWithPermissions | null;
  /** Optional classroom selector shown in create mode when booking outside a classroom view */
  classrooms?: readonly { id: string; name: string }[];
  /** Pre-selected classroom when `classrooms` is provided */
  defaultClassroomId?: string;
  /** Pre-filled day when creating from calendar click */
  defaultDay?: number;
  /** Pre-filled start time when creating from calendar click */
  defaultStartTime?: string;
  groups: GroupLike[];
  saving: boolean;
  error: string;
  onSave: (data: {
    classroomId?: string;
    dayOfWeek: number;
    startTime: string;
    endTime: string;
    groupId: string;
  }) => void;
  onClose: () => void;
}

const ScheduleFormModal: React.FC<ScheduleFormModalProps> = ({
  schedule,
  classrooms,
  defaultClassroomId,
  defaultDay,
  defaultStartTime,
  groups,
  saving,
  error,
  onSave,
  onClose,
}) => {
  const t = useT();
  const isEdit = schedule !== null;
  const showClassroomSelector = !isEdit && classrooms !== undefined && classrooms.length > 0;

  const DAY_OPTIONS = [
    { value: 1 as const, label: t('teacher.day.monday') },
    { value: 2 as const, label: t('teacher.day.tuesday') },
    { value: 3 as const, label: t('teacher.day.wednesday') },
    { value: 4 as const, label: t('teacher.day.thursday') },
    { value: 5 as const, label: t('teacher.day.friday') },
  ];

  const roundedDefaultStart = defaultStartTime
    ? (roundTimeOfDayDown(defaultStartTime, SCHEDULE_TIME_STEP_MINUTES) ?? defaultStartTime)
    : null;
  const defaultStart = schedule?.startTime ?? roundedDefaultStart ?? '08:00';
  const defaultStartMinutes = parseTimeOfDayToMinutes(defaultStart) ?? 8 * 60;
  const defaultEnd = formatMinutesToTimeOfDay(Math.min(defaultStartMinutes + 60, 21 * 60));

  const [classroomId, setClassroomId] = useState<string>(
    defaultClassroomId ?? classrooms?.[0]?.id ?? ''
  );
  const [dayOfWeek, setDayOfWeek] = useState<number | null>(
    normalizeDayOfWeek(schedule?.dayOfWeek) ?? normalizeDayOfWeek(defaultDay) ?? null
  );
  const [startTime, setStartTime] = useState<string>(
    schedule?.startTime ?? roundedDefaultStart ?? '08:00'
  );
  const [endTime, setEndTime] = useState<string>(schedule?.endTime ?? defaultEnd);
  const [groupId, setGroupId] = useState<string>(
    schedule?.groupId ?? groups.find((g) => isGroupEnabled(g))?.id ?? ''
  );
  const [localError, setLocalError] = useState('');

  // Sync error prop
  useEffect(() => {
    if (error) setLocalError(error);
  }, [error]);

  useEffect(() => {
    if (schedule?.groupId) return;
    if (groupId) return;
    const firstEnabled = groups.find((g) => isGroupEnabled(g));
    if (firstEnabled) setGroupId(firstEnabled.id);
  }, [groups, groupId, schedule?.groupId]);

  const handleSubmit = () => {
    setLocalError('');
    if (showClassroomSelector && !classroomId) {
      setLocalError(t('scheduleForm.errorSelectClassroom'));
      return;
    }
    if (dayOfWeek === null) {
      setLocalError(t('scheduleForm.errorSelectDay'));
      return;
    }
    if (!groupId) {
      setLocalError(t('scheduleForm.errorSelectGroup'));
      return;
    }

    const startMinutes = parseTimeOfDayToMinutes(startTime);
    const endMinutes = parseTimeOfDayToMinutes(endTime);
    if (
      startMinutes === null ||
      endMinutes === null ||
      startMinutes % SCHEDULE_TIME_STEP_MINUTES !== 0 ||
      endMinutes % SCHEDULE_TIME_STEP_MINUTES !== 0
    ) {
      setLocalError(t('scheduleForm.errorTimeStep'));
      return;
    }

    const cmp = compareTimeOfDay(startTime, endTime);
    if (cmp === null || cmp >= 0) {
      setLocalError(t('scheduleForm.errorEndTime'));
      return;
    }
    onSave(
      showClassroomSelector
        ? { classroomId, dayOfWeek, startTime, endTime, groupId }
        : { dayOfWeek, startTime, endTime, groupId }
    );
  };

  const handleClose = () => {
    if (saving) return;
    onClose();
  };

  return (
    <Modal
      isOpen
      onClose={handleClose}
      title={isEdit ? t('scheduleForm.titleEdit') : t('scheduleForm.titleNew')}
      className="max-w-md"
    >
      <div className="space-y-4">
        {showClassroomSelector ? (
          <div>
            <label
              htmlFor="schedule-classroom"
              className="block text-sm font-medium text-slate-700 mb-1"
            >
              {t('scheduleForm.labelClassroom')}
            </label>
            <select
              id="schedule-classroom"
              value={classroomId}
              disabled={saving}
              onChange={(e) => setClassroomId(e.target.value)}
              className="w-full border border-slate-300 rounded-lg px-3 py-2 text-sm focus:ring-2 focus:ring-blue-500 focus:border-blue-500 outline-none disabled:bg-slate-50 disabled:text-slate-500"
            >
              <option value="">{t('scheduleForm.selectClassroom')}</option>
              {classrooms.map((classroom) => (
                <option key={classroom.id} value={classroom.id}>
                  {classroom.name}
                </option>
              ))}
            </select>
          </div>
        ) : null}

        {/* Day */}
        <div>
          <label className="block text-sm font-medium text-slate-700 mb-1">
            {t('scheduleForm.labelDay')}
          </label>
          <div className="flex gap-1.5">
            {DAY_OPTIONS.map((d) => (
              <button
                key={d.value}
                type="button"
                onClick={() => setDayOfWeek(d.value)}
                className={`flex-1 py-2 rounded-lg text-sm font-medium border transition-colors ${
                  dayOfWeek === d.value
                    ? 'bg-blue-600 text-white border-blue-600'
                    : 'bg-white text-slate-600 border-slate-200 hover:border-blue-300 hover:bg-blue-50'
                }`}
              >
                {d.label.slice(0, 3)}
              </button>
            ))}
          </div>
        </div>

        {/* Time range */}
        <div className="grid grid-cols-2 gap-3">
          <div>
            <label
              htmlFor="schedule-start"
              className="block text-sm font-medium text-slate-700 mb-1"
            >
              {t('scheduleForm.labelStartTime')}
            </label>
            <input
              id="schedule-start"
              type="time"
              min={TIME_MIN}
              max={TIME_MAX}
              step={SCHEDULE_TIME_STEP_MINUTES * 60}
              value={startTime}
              onChange={(e) => setStartTime(e.target.value)}
              className="w-full border border-slate-300 rounded-lg px-3 py-2 text-sm focus:ring-2 focus:ring-blue-500 focus:border-blue-500 outline-none"
            />
          </div>
          <div>
            <label htmlFor="schedule-end" className="block text-sm font-medium text-slate-700 mb-1">
              {t('scheduleForm.labelEndTime')}
            </label>
            <input
              id="schedule-end"
              type="time"
              min={TIME_MIN}
              max={TIME_MAX}
              step={SCHEDULE_TIME_STEP_MINUTES * 60}
              value={endTime}
              onChange={(e) => setEndTime(e.target.value)}
              className="w-full border border-slate-300 rounded-lg px-3 py-2 text-sm focus:ring-2 focus:ring-blue-500 focus:border-blue-500 outline-none"
            />
          </div>
        </div>

        {/* Group */}
        <div>
          <label htmlFor="schedule-group" className="block text-sm font-medium text-slate-700 mb-1">
            {t('scheduleForm.labelRuleGroup')}
          </label>
          <GroupSelect
            id="schedule-group"
            value={groupId}
            onChange={setGroupId}
            groups={groups}
            includeNoneOption={false}
            inactiveBehavior={schedule ? 'disable' : 'hide'}
            disabled={saving || groups.length === 0}
            emptyLabel={t('scheduleForm.emptyGroups')}
            className="w-full border border-slate-300 rounded-lg px-3 py-2 text-sm focus:ring-2 focus:ring-blue-500 focus:border-blue-500 outline-none disabled:bg-slate-50 disabled:text-slate-500"
          />
        </div>

        {/* Error */}
        {localError && (
          <p className="text-red-500 text-sm flex items-center gap-1">
            <AlertCircle size={14} /> {localError}
          </p>
        )}

        {/* Actions */}
        <div className="flex gap-3 pt-2">
          <button
            onClick={handleClose}
            disabled={saving}
            className="flex-1 px-4 py-2 border border-slate-300 rounded-lg text-slate-700 hover:bg-slate-50 transition-colors disabled:opacity-50 touch:min-h-11"
          >
            {t('common.cancel')}
          </button>
          <button
            onClick={handleSubmit}
            disabled={saving}
            className="flex-1 px-4 py-2 bg-blue-600 text-white rounded-lg hover:bg-blue-700 transition-colors font-medium disabled:opacity-50 flex items-center justify-center gap-2 touch:min-h-11"
          >
            {saving && <Loader2 size={16} className="animate-spin" />}
            {isEdit ? t('common.saveChanges') : t('scheduleForm.createSchedule')}
          </button>
        </div>
      </div>
    </Modal>
  );
};

export default ScheduleFormModal;
