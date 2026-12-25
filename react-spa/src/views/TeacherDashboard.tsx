import React, { useMemo, useState } from 'react';
import { useT } from '../i18n/product-i18n';

import OneOffScheduleFormModal from '../components/OneOffScheduleFormModal';
import ScheduleFormModal from '../components/ScheduleFormModal';
import { TeacherActiveClassroomsCard } from '../components/teacher/TeacherActiveClassroomsCard';
import { TeacherClassroomControlCard } from '../components/teacher/TeacherClassroomControlCard';
import { TeacherDashboardCalendar } from '../components/teacher/TeacherDashboardCalendar';
import { TeacherDashboardHero } from '../components/teacher/TeacherDashboardHero';
import { TeacherGettingStartedCard } from '../components/teacher/TeacherGettingStartedCard';
import { TeacherScheduleDetailPanel } from '../components/teacher/TeacherScheduleDetailPanel';
import { TeacherTodayFocusPanel } from '../components/teacher/TeacherTodayFocusPanel';
import {
  buildTeacherScheduleEntries,
  getTeacherScheduleFocus,
  getWeekMonday,
} from '../components/teacher/teacher-schedule-model';
import { DangerConfirmDialog, ConfirmDialog } from '../components/ui/ConfirmDialog';
import type { GroupLike } from '../components/groups/GroupLabel';
import type { OneOffScheduleWithPermissions, ScheduleWithPermissions } from '../types';
import { useScheduleBoundaryInvalidation } from '../hooks/useScheduleBoundaryInvalidation';
import { useTeacherDashboardViewModel } from '../hooks/useTeacherDashboardViewModel';
import { useTeacherScheduleCommands } from '../hooks/useTeacherScheduleCommands';

interface TeacherDashboardProps {
  onNavigateToRules?: (group: { id: string; name: string }) => void;
  onNavigateToClassroom?: (classroom: { id: string; name: string }) => void;
  onNavigateToGroups?: () => void;
}

function toEditableGroups(groups: readonly GroupLike[]): GroupLike[] {
  return groups.map((group) => ({
    ...group,
    enabled: group.enabled ?? true,
  }));
}

const TeacherDashboard: React.FC<TeacherDashboardProps> = ({
  onNavigateToRules,
  onNavigateToClassroom,
  onNavigateToGroups,
}) => {
  const t = useT();
  const viewModel = useTeacherDashboardViewModel();
  const [now, setNow] = useState(() => new Date());
  const [weekMonday, setWeekMonday] = useState(() => getWeekMonday(new Date()));

  const allSchedulesForBoundaries = useMemo(
    () => [...viewModel.weeklySchedules, ...viewModel.oneOffSchedules],
    [viewModel.weeklySchedules, viewModel.oneOffSchedules]
  );

  useScheduleBoundaryInvalidation({
    schedules: allSchedulesForBoundaries,
    enabled: import.meta.env.MODE !== 'test',
    onBoundary: () => {
      setNow(new Date());
      void viewModel.refetchClassrooms();
    },
  });

  const currentWeekMonday = useMemo(() => getWeekMonday(now), [now]);

  const entries = useMemo(
    () =>
      buildTeacherScheduleEntries({
        weeklySchedules: viewModel.weeklySchedules,
        oneOffSchedules: viewModel.oneOffSchedules,
        classroomNameMap: viewModel.classroomNameMap,
        groupNameMap: viewModel.groupDisplayNameMap,
        weekMonday,
      }),
    [
      viewModel.weeklySchedules,
      viewModel.oneOffSchedules,
      viewModel.classroomNameMap,
      viewModel.groupDisplayNameMap,
      weekMonday,
    ]
  );

  const todayEntries = useMemo(() => {
    if (weekMonday.getTime() === currentWeekMonday.getTime()) {
      return entries;
    }

    return buildTeacherScheduleEntries({
      weeklySchedules: viewModel.weeklySchedules,
      oneOffSchedules: viewModel.oneOffSchedules,
      classroomNameMap: viewModel.classroomNameMap,
      groupNameMap: viewModel.groupDisplayNameMap,
      weekMonday: currentWeekMonday,
    });
  }, [
    weekMonday,
    currentWeekMonday,
    entries,
    viewModel.weeklySchedules,
    viewModel.oneOffSchedules,
    viewModel.classroomNameMap,
    viewModel.groupDisplayNameMap,
  ]);

  const focus = useMemo(() => getTeacherScheduleFocus(todayEntries, now), [todayEntries, now]);
  const focusEntry = focus.currentEntry ?? focus.nextEntry;
  const focusClassroom = useMemo(
    () =>
      focusEntry
        ? (viewModel.classrooms.find((classroom) => classroom.id === focusEntry.classroomId) ??
          null)
        : null,
    [focusEntry, viewModel.classrooms]
  );
  const classroomOptions = useMemo(() => {
    const favorites = viewModel.classrooms.filter((c) => viewModel.favoriteClassroomIds.has(c.id));
    const others = viewModel.classrooms.filter((c) => !viewModel.favoriteClassroomIds.has(c.id));
    return [...favorites, ...others].map((c) => ({
      id: c.id,
      name: c.displayName || c.name,
    }));
  }, [viewModel.classrooms, viewModel.favoriteClassroomIds]);
  const editableGroups = useMemo(() => toEditableGroups(viewModel.groups), [viewModel.groups]);
  const scheduleCommands = useTeacherScheduleCommands({
    refetchClassrooms: viewModel.refetchClassrooms,
    refetchMySchedules: viewModel.refetchMySchedules,
    onNavigateToRules,
    onNavigateToClassroom,
  });
  const handleOpenClassroom = onNavigateToClassroom
    ? scheduleCommands.handleOpenClassroom
    : undefined;

  const hasGroups = viewModel.groups.length > 0;
  const hasSchedules = allSchedulesForBoundaries.length > 0;
  const showGettingStarted =
    !viewModel.classroomsLoading &&
    !viewModel.groupsLoading &&
    !viewModel.schedulesLoading &&
    !viewModel.classroomsError &&
    !viewModel.groupsError &&
    !viewModel.schedulesError &&
    (!hasGroups || !hasSchedules);
  const firstClassroom = classroomOptions.at(0);

  const currentWeeklySchedule =
    scheduleCommands.editingEntry?.kind === 'weekly'
      ? (scheduleCommands.editingEntry.schedule as ScheduleWithPermissions)
      : null;
  const currentOneOffSchedule =
    scheduleCommands.editingEntry?.kind === 'one_off'
      ? (scheduleCommands.editingEntry.schedule as OneOffScheduleWithPermissions)
      : null;

  return (
    <div className="space-y-6">
      <TeacherDashboardHero
        classroomsLoading={viewModel.classroomsLoading}
        activeCount={viewModel.activeClassrooms.length}
        classroomsError={viewModel.classroomsError}
        onRetry={() => void viewModel.refetchClassrooms()}
      />

      {showGettingStarted ? (
        <TeacherGettingStartedCard
          hasGroups={hasGroups}
          hasFavorites={viewModel.favoriteClassroomIds.size > 0}
          hasSchedules={hasSchedules}
          hasClassrooms={firstClassroom !== undefined}
          onOpenGroups={onNavigateToGroups}
          onOpenClassrooms={
            onNavigateToClassroom && firstClassroom
              ? () => onNavigateToClassroom(firstClassroom)
              : undefined
          }
          onBookSchedule={firstClassroom ? () => scheduleCommands.openCreateWeekly() : undefined}
        />
      ) : null}

      <div className="grid grid-cols-1 gap-6 lg:grid-cols-2">
        <TeacherTodayFocusPanel
          focus={focus}
          focusClassroom={focusClassroom}
          groupById={viewModel.groupById}
          loading={viewModel.schedulesLoading}
          error={viewModel.schedulesError}
          onRetry={() => void viewModel.refetchMySchedules()}
          onOpenClassroom={handleOpenClassroom}
          onOpenRules={scheduleCommands.handleOpenRules}
          onTakeControl={(entry) =>
            viewModel.requestControlChange(entry.classroomId, entry.schedule.groupId, false)
          }
          onFreeBrowsing={(entry) => viewModel.requestControlChange(entry.classroomId, null, true)}
          onReleaseClassroom={(entry) => void viewModel.handleReleaseClass(entry.classroomId)}
          onSelectEntry={scheduleCommands.setSelectedEntry}
        />
        <TeacherClassroomControlCard viewModel={viewModel} onNavigateToRules={onNavigateToRules} />
      </div>

      <TeacherActiveClassroomsCard viewModel={viewModel} />

      <TeacherDashboardCalendar
        entries={entries}
        loading={viewModel.schedulesLoading}
        error={viewModel.schedulesError}
        weekMonday={weekMonday}
        onPrevWeek={() =>
          setWeekMonday((current) => {
            const next = new Date(current);
            next.setDate(next.getDate() - 7);
            return getWeekMonday(next);
          })
        }
        onNextWeek={() =>
          setWeekMonday((current) => {
            const next = new Date(current);
            next.setDate(next.getDate() + 7);
            return getWeekMonday(next);
          })
        }
        onToday={() => setWeekMonday(getWeekMonday(new Date()))}
        onRetry={() => void viewModel.refetchMySchedules()}
        onSelectEntry={scheduleCommands.setSelectedEntry}
        onCreateWeekly={classroomOptions.length > 0 ? scheduleCommands.openCreateWeekly : undefined}
        onCreateOneOff={classroomOptions.length > 0 ? scheduleCommands.openCreateOneOff : undefined}
      />

      <TeacherScheduleDetailPanel
        entry={scheduleCommands.selectedEntry}
        isSaving={scheduleCommands.scheduleSaving}
        error={scheduleCommands.scheduleError}
        onClose={scheduleCommands.closeDetailPanel}
        onOpenClassroom={handleOpenClassroom}
        onOpenRules={scheduleCommands.handleOpenRules}
        onTakeControl={(entry) => void scheduleCommands.handleTakeControl(entry)}
        onReleaseClassroom={(entry) => void scheduleCommands.handleReleaseClassroom(entry)}
        onEditSchedule={scheduleCommands.handleEditSchedule}
        onDeleteSchedule={scheduleCommands.handleDeleteSchedule}
      />

      <ConfirmDialog
        isOpen={viewModel.controlConfirm !== null}
        title={t('teacher.control.confirmChangeTitle')}
        confirmLabel={
          viewModel.controlConfirm?.nextGroupId || viewModel.controlConfirm?.nextUnrestricted
            ? t('classrooms.dialog.replaceActiveGroup.confirm')
            : t('teacher.control.releaseClassroom')
        }
        cancelLabel={t('common.cancel')}
        isLoading={viewModel.controlLoading}
        errorMessage={viewModel.controlConfirm ? (viewModel.controlError ?? undefined) : undefined}
        onClose={() => {
          viewModel.setControlConfirm(null);
          viewModel.setControlError(null);
        }}
        onConfirm={async () => {
          if (!viewModel.controlConfirm) return;
          const ok = await viewModel.applyControlChange(
            viewModel.controlConfirm.classroomId,
            viewModel.controlConfirm.nextGroupId,
            viewModel.controlConfirm.nextUnrestricted
          );
          if (!ok) return;
          viewModel.setControlConfirm(null);
        }}
      >
        <p className="text-sm text-slate-600">
          {t('teacher.control.confirmBodyCurrent')}
          <strong>{viewModel.controlConfirm?.currentName}</strong>).
        </p>
        <p className="text-sm text-slate-600">
          {viewModel.controlConfirm?.nextGroupId || viewModel.controlConfirm?.nextUnrestricted
            ? t('teacher.control.confirmBodyReplaceWith')
            : t('teacher.control.confirmBodyRelease')}
          : <strong>{viewModel.controlConfirm?.nextName}</strong>?
        </p>
      </ConfirmDialog>

      {currentWeeklySchedule ? (
        <ScheduleFormModal
          key={currentWeeklySchedule.id}
          schedule={currentWeeklySchedule}
          groups={editableGroups}
          saving={scheduleCommands.scheduleSaving}
          error={scheduleCommands.scheduleError}
          onSave={(data) => void scheduleCommands.handleSaveWeeklySchedule(data)}
          onClose={scheduleCommands.closeEditSchedule}
        />
      ) : null}

      {currentOneOffSchedule ? (
        <OneOffScheduleFormModal
          key={currentOneOffSchedule.id}
          schedule={currentOneOffSchedule}
          groups={editableGroups}
          saving={scheduleCommands.scheduleSaving}
          error={scheduleCommands.scheduleError}
          onSave={(data) => void scheduleCommands.handleSaveOneOffSchedule(data)}
          onClose={scheduleCommands.closeEditSchedule}
        />
      ) : null}

      {scheduleCommands.creatingWeekly ? (
        <ScheduleFormModal
          key={`create-weekly-${scheduleCommands.creatingWeekly.dayOfWeek ?? 'any'}-${scheduleCommands.creatingWeekly.startTime ?? 'any'}`}
          schedule={null}
          classrooms={classroomOptions}
          defaultClassroomId={classroomOptions[0]?.id}
          defaultDay={scheduleCommands.creatingWeekly.dayOfWeek}
          defaultStartTime={scheduleCommands.creatingWeekly.startTime}
          groups={editableGroups}
          saving={scheduleCommands.scheduleSaving}
          error={scheduleCommands.scheduleError}
          onSave={(data) => void scheduleCommands.handleCreateWeeklySchedule(data)}
          onClose={scheduleCommands.closeCreateSchedule}
        />
      ) : null}

      {scheduleCommands.creatingOneOff ? (
        <OneOffScheduleFormModal
          key="create-one-off"
          schedule={null}
          classrooms={classroomOptions}
          defaultClassroomId={classroomOptions[0]?.id}
          groups={editableGroups}
          saving={scheduleCommands.scheduleSaving}
          error={scheduleCommands.scheduleError}
          onSave={(data) => void scheduleCommands.handleCreateOneOffSchedule(data)}
          onClose={scheduleCommands.closeCreateSchedule}
        />
      ) : null}

      {scheduleCommands.deleteEntry ? (
        <DangerConfirmDialog
          isOpen
          title={t('teacher.detail.deleteSchedule')}
          confirmLabel={t('common.delete')}
          cancelLabel={t('common.cancel')}
          isLoading={scheduleCommands.scheduleSaving}
          errorMessage={scheduleCommands.scheduleError || undefined}
          onClose={scheduleCommands.closeDeleteSchedule}
          onConfirm={() => void scheduleCommands.handleConfirmDeleteSchedule()}
        >
          <div className="space-y-2 text-sm text-slate-600">
            <p>
              {t('teacher.deleteSchedule.confirmDelete')}{' '}
              <strong>{scheduleCommands.deleteEntry.label}</strong>?
            </p>
            <p>
              {t('teacher.deleteSchedule.typeLabel')}
              {scheduleCommands.deleteEntry.kind === 'one_off'
                ? t('teacher.schedule.oneOff')
                : t('teacher.schedule.weekly')}
            </p>
            <p>
              {t('teacher.deleteSchedule.scheduleLabel')}
              {scheduleCommands.deleteEntry.startTime} - {scheduleCommands.deleteEntry.endTime}
            </p>
          </div>
        </DangerConfirmDialog>
      ) : null}
    </div>
  );
};

export default TeacherDashboard;
