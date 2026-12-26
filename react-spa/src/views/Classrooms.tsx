import React, { useCallback, useEffect, useLayoutEffect, useRef, useState } from 'react';
import type { ClassroomVmInternetStatus } from '@openpath/shared';
import { MonitorCog, Trash2 } from 'lucide-react';

import { useClassroomGroupControls } from '../hooks/useClassroomGroupControls';
import { useClassroomMachines } from '../hooks/useClassroomMachines';
import { useClassroomSchedules } from '../hooks/useClassroomSchedules';
import { useClassroomScreens } from '../hooks/useClassroomScreens';
import { useClassroomsViewModel } from '../hooks/useClassroomsViewModel';
import ClassroomAppsCard from '../components/classrooms/ClassroomAppsCard';
import ClassroomDetailBackBar from '../components/classrooms/ClassroomDetailBackBar';
import ClassroomExclusiveAccessCard from '../components/classrooms/ClassroomExclusiveAccessCard';
import ClassroomVmInternetCard, {
  getClassroomVmInternetStateLine,
} from '../components/classrooms/ClassroomVmInternetCard';
import ClassroomDetailPane, {
  type ClassroomDetailTab,
  type ClassroomDetailTabRequest,
} from '../components/classrooms/ClassroomDetailPane';
import ClassroomListPane from '../components/classrooms/ClassroomListPane';
import DeleteClassroomDialog from '../components/classrooms/DeleteClassroomDialog';
import EnrollClassroomModal from '../components/classrooms/EnrollClassroomModal';
import WindowsOfflineInstallerAction from '../components/classrooms/WindowsOfflineInstallerAction';
import NewClassroomModal from '../components/classrooms/NewClassroomModal';
import ScheduleFormModal from '../components/ScheduleFormModal';
import OneOffScheduleFormModal from '../components/OneOffScheduleFormModal';
import { ConfirmDialog, DangerConfirmDialog } from '../components/ui/ConfirmDialog';
import { useOpenPathI18n } from '../i18n/product-i18n';
import { cn } from '../lib/utils';

interface ClassroomsProps {
  initialSelectedClassroomId?: string | null;
  onInitialSelectedClassroomIdConsumed?: () => void;
  /**
   * Detail tab to open, delivered together with initialSelectedClassroomId. Pass a new
   * object for every request (for example, each click on an application request in the bell).
   */
  initialDetailTab?: ClassroomDetailTabRequest | null;
  /**
   * The classroom whose detail is open; `null` is the list. A host driven by its URL derives
   * it on every render. When omitted the view keeps this itself, starting on the list, or on
   * the detail if `initialSelectedClassroomId` is set.
   */
  openClassroomId?: string | null;
  /** The user tapped or created a classroom. Not called for the automatic first selection. */
  onOpenClassroom?: (classroomId: string) => void;
  /**
   * The user went back to the list, the open classroom was deleted, or the requested
   * classroom is not in the loaded list. Called once per open classroom.
   */
  onCloseDetail?: () => void;
  /**
   * Called when the classroom shown in the detail pane changes, including the automatic
   * first selection, so a host can mirror it (for example, in the URL). `null` means that
   * the shown classroom went away; it is not reported while the list is still loading.
   */
  onSelectedClassroomChange?: (classroomId: string | null) => void;
  /** Called when the visible detail tab changes; the initial default tab is not reported. */
  onActiveTabChange?: (tab: ClassroomDetailTab) => void;
  renderWindowsInstallAction?: (classroomId: string) => React.ReactNode;
  renderEnrollmentPinPanel?: (classroomId: string, variant: 'bar' | 'modal') => React.ReactNode;
  /**
   * Host override for the delete entry point. Defaults to the admin role; a
   * wrapper whose server permits teachers to delete empty classrooms can opt
   * in without changing the dialog or API contract.
   */
  canDeleteClassroom?: boolean;
}

const Classrooms: React.FC<ClassroomsProps> = ({
  initialSelectedClassroomId = null,
  onInitialSelectedClassroomIdConsumed,
  initialDetailTab = null,
  openClassroomId,
  onOpenClassroom,
  onCloseDetail,
  onSelectedClassroomChange,
  onActiveTabChange,
  renderWindowsInstallAction,
  renderEnrollmentPinPanel,
  canDeleteClassroom,
}) => {
  const { locale, t } = useOpenPathI18n();
  const [requestedDetailTab, setRequestedDetailTab] = useState<ClassroomDetailTabRequest | null>(
    initialDetailTab
  );
  const [appsPending, setAppsPending] = useState<{ classroomId: string; count: number } | null>(
    null
  );
  const [vmInternet, setVmInternet] = useState<{
    classroomId: string;
    status: ClassroomVmInternetStatus;
  } | null>(null);

  // The classroom that was open until the change being applied.
  const openIdRef = useRef<string | null>(null);
  const seenDetailTabRef = useRef<ClassroomDetailTabRequest | null>(null);
  useEffect(() => {
    if (initialDetailTab === null || initialDetailTab === seenDetailTabRef.current) return;
    seenDetailTabRef.current = initialDetailTab;
    // Opening a classroom moves focus to it; one that is already open needs the tab focused.
    const moveFocus =
      initialSelectedClassroomId !== null && initialSelectedClassroomId === openIdRef.current;
    setRequestedDetailTab(moveFocus ? { ...initialDetailTab, moveFocus } : initialDetailTab);
  }, [initialDetailTab, initialSelectedClassroomId]);
  const handleRequestedDetailTabApplied = useCallback(() => {
    setRequestedDetailTab(null);
  }, []);
  const {
    admin,
    allowedGroups,
    calendarGroupsForDisplay,
    deleteDialog,
    filteredClassrooms,
    isFavoriteClassroom,
    toggleFavoriteClassroom,
    groupById,
    isInitialLoading,
    loadedClassrooms,
    loadError,
    newModal,
    refetchClassrooms,
    retryLoad,
    searchQuery,
    selectedClassroom,
    selectedClassroomId,
    setSearchQuery,
    setSelectedClassroomId,
  } = useClassroomsViewModel({
    initialSelectedClassroomId,
    openClassroomId,
  });

  useEffect(() => {
    if (initialSelectedClassroomId !== null) {
      onInitialSelectedClassroomIdConsumed?.();
    }
  }, [initialSelectedClassroomId, onInitialSelectedClassroomIdConsumed]);

  const shownClassroomId = selectedClassroom?.id ?? null;
  const { openId, showDetail, openClassroom, closeDetail, rootRef, backButtonRef } =
    useClassroomScreens({
      openClassroomId,
      requestedClassroomId: initialSelectedClassroomId,
      onOpenClassroom,
      onCloseDetail,
      shownClassroomId,
      loadedClassrooms,
    });
  const handleSelectClassroom = (classroomId: string) => {
    setSelectedClassroomId(classroomId);
    openClassroom(classroomId);
  };
  const isMountedRef = useRef(false);
  useEffect(() => {
    isMountedRef.current = true;
    return () => {
      isMountedRef.current = false;
    };
  }, []);
  const handleCreateClassroom = async () => {
    const startedFrom = openIdRef.current;
    const createdId = await newModal.create(
      () => isMountedRef.current && openIdRef.current === startedFrom
    );
    if (createdId) openClassroom(createdId);
  };

  const reportedClassroomIdRef = useRef<string | null>(null);
  useEffect(() => {
    if (reportedClassroomIdRef.current === shownClassroomId) return;
    reportedClassroomIdRef.current = shownClassroomId;
    onSelectedClassroomChange?.(shownClassroomId);
  }, [onSelectedClassroomChange, shownClassroomId]);

  const {
    activeGroupOverwriteConfirm,
    dismissActiveGroupOverwriteConfirm,
    activeGroupOverwriteLoading,
    activeGroupSelectValue,
    classroomConfigError,
    closeActiveGroupOverwriteConfirm,
    confirmActiveGroupOverwrite,
    defaultGroupSelectValue,
    handleDefaultGroupChange,
    handleCaptivePortalDomainsChange,
    requestActiveGroupChange,
    resolveGroupName,
    selectedClassroomSource,
  } = useClassroomGroupControls({
    admin,
    selectedClassroom,
    groupById,
    refetchClassrooms,
  });

  const {
    schedules,
    oneOffSchedules,
    loadingSchedules,
    scheduleFormOpen,
    editingSchedule,
    scheduleFormDay,
    scheduleFormStartTime,
    oneOffFormOpen,
    editingOneOffSchedule,
    scheduleSaving,
    scheduleError,
    scheduleDeleteTarget,
    openScheduleCreate,
    openScheduleEdit,
    closeScheduleForm,
    openOneOffScheduleCreate,
    openOneOffScheduleEdit,
    closeOneOffScheduleForm,
    handleScheduleSave,
    handleOneOffScheduleSave,
    requestScheduleDelete,
    requestOneOffScheduleDelete,
    closeScheduleDelete,
    dismissScheduleDialogs,
    handleConfirmDeleteSchedule,
    refetchSchedules,
  } = useClassroomSchedules({
    selectedClassroomId: selectedClassroom?.id ?? null,
    onSchedulesUpdated: async () => {
      await refetchClassrooms();
    },
  });

  const {
    activeSchedule,
    exemptionByMachineId,
    exemptionMutating,
    exemptionsError,
    handleCreateExemption,
    handleCreateOperationalExemption,
    handleDeleteExemption,
    handleRequestDecommission,
    handleCancelDecommission,
    handleForgetMachine,
    removalMutating,
    loadingExemptions,
    sortedOneOffSchedules,
    enrollModal,
  } = useClassroomMachines({
    selectedClassroom,
    schedules,
    oneOffSchedules,
    refetchClassrooms,
  });

  // Leaving a classroom closes its dialogs; the browser's Back does not go through them.
  const [classroomsLeft, setClassroomsLeft] = useState(0);
  const dismissDialogs = () => {
    dismissScheduleDialogs();
    dismissActiveGroupOverwriteConfirm();
    deleteDialog.dismiss();
    enrollModal.dismiss();
    // The cards keep their own dialogs, so back on the list they start again. On a switch their
    // classroom changes, and new instances would load it twice.
    if (openId === null) setClassroomsLeft((count) => count + 1);
  };
  const dismissDialogsRef = useRef(dismissDialogs);
  useLayoutEffect(() => {
    dismissDialogsRef.current = dismissDialogs;
  });
  const dialogsClassroomIdRef = useRef(openId);
  useLayoutEffect(() => {
    const previous = dialogsClassroomIdRef.current;
    dialogsClassroomIdRef.current = openId;
    if (previous !== null && previous !== openId) dismissDialogsRef.current();
  }, [openId]);
  // After the request for a tab above, which needs the classroom that was open until now.
  useEffect(() => {
    openIdRef.current = openId;
  }, [openId]);

  const windowsInstallAction = selectedClassroom
    ? (renderWindowsInstallAction?.(selectedClassroom.id) ?? (
        <WindowsOfflineInstallerAction classroomId={selectedClassroom.id} />
      ))
    : undefined;

  const machinesPinPanel =
    admin && selectedClassroom
      ? renderEnrollmentPinPanel?.(selectedClassroom.id, 'bar')
      : undefined;
  const modalPinPanel =
    admin && selectedClassroom
      ? renderEnrollmentPinPanel?.(selectedClassroom.id, 'modal')
      : undefined;

  const currentVmStatus =
    vmInternet && vmInternet.classroomId === selectedClassroom?.id ? vmInternet.status : null;
  const vmWithVirtualBoxCount = currentVmStatus
    ? currentVmStatus.machines.total - currentVmStatus.machines.withoutVirtualBox
    : 0;
  const vmInternetSummary =
    currentVmStatus && vmWithVirtualBoxCount > 0 ? (
      <div className="flex flex-col gap-3 rounded-lg border border-slate-200 bg-slate-50 p-4 sm:flex-row sm:items-center sm:justify-between">
        <div className="min-w-0">
          <p className="flex items-center gap-2 text-xs font-semibold uppercase tracking-wider text-slate-500">
            <MonitorCog size={14} className="text-slate-400" />
            {t('classroomVmInternet.title')}
          </p>
          <p className="mt-1 text-sm font-medium text-slate-800">
            {getClassroomVmInternetStateLine(currentVmStatus, locale, t)}
          </p>
        </div>
        <button
          type="button"
          onClick={() => setRequestedDetailTab({ tab: 'apps' })}
          className="inline-flex shrink-0 items-center justify-center rounded-lg border border-slate-300 bg-white px-3 py-1.5 text-sm font-medium text-slate-700 hover:bg-slate-100 touch:min-h-11"
        >
          {t('classrooms.detail.vmSummary.manage')}
        </button>
      </div>
    ) : undefined;

  return (
    <div
      ref={rootRef}
      className="flex flex-col gap-6 xl:h-full xl:min-h-0 xl:flex-row xl:overflow-hidden"
    >
      <ClassroomListPane
        hiddenBelowXl={showDetail}
        admin={admin}
        searchQuery={searchQuery}
        onSearchChange={setSearchQuery}
        onOpenNewModal={newModal.open}
        isInitialLoading={isInitialLoading}
        loadError={loadError}
        filteredClassrooms={filteredClassrooms}
        selectedClassroomId={selectedClassroomId}
        onSelectClassroom={handleSelectClassroom}
        isFavoriteClassroom={isFavoriteClassroom}
        onToggleFavoriteClassroom={toggleFavoriteClassroom}
        groupById={groupById}
        onRetry={retryLoad}
      />

      {/* Detail Column */}
      <div
        className={cn(
          'min-w-0 flex-1 flex-col xl:flex xl:min-h-0 xl:overflow-hidden',
          showDetail ? 'flex' : 'hidden'
        )}
      >
        {selectedClassroom && (
          <ClassroomDetailBackBar
            classroomName={selectedClassroom.name}
            onBack={closeDetail}
            buttonRef={backButtonRef}
          />
        )}
        <ClassroomDetailPane
          admin={admin}
          canDeleteClassroom={canDeleteClassroom ?? admin}
          vmInternetSummary={vmInternetSummary}
          exclusiveAccessCard={
            admin && selectedClassroom ? (
              <ClassroomExclusiveAccessCard
                key={classroomsLeft}
                classroomId={selectedClassroom.id}
                exclusiveAccess={selectedClassroom.exclusiveAccess ?? false}
                exclusiveTeacherId={selectedClassroom.exclusiveTeacherId ?? null}
                onChanged={async () => {
                  // Assigning a teacher may have deleted reservations from the calendar.
                  await Promise.all([refetchClassrooms(), refetchSchedules()]);
                }}
              />
            ) : undefined
          }
          classroomAppsCard={
            selectedClassroom ? (
              <div className="space-y-4">
                <ClassroomVmInternetCard
                  key={`vm-${String(classroomsLeft)}`}
                  classroomId={selectedClassroom.id}
                  admin={admin}
                  onStatusChange={(status) => {
                    if (status) {
                      setVmInternet({ classroomId: selectedClassroom.id, status });
                    }
                  }}
                />
                <ClassroomAppsCard
                  key={`apps-${String(classroomsLeft)}`}
                  classroomId={selectedClassroom.id}
                  onPendingCountChange={(count) =>
                    setAppsPending({ classroomId: selectedClassroom.id, count })
                  }
                />
              </div>
            ) : undefined
          }
          classroomAppsPendingCount={
            appsPending && appsPending.classroomId === selectedClassroom?.id ? appsPending.count : 0
          }
          requestedTab={selectedClassroom ? requestedDetailTab : null}
          onRequestedTabApplied={handleRequestedDetailTabApplied}
          onActiveTabChange={onActiveTabChange}
          enrollmentPinPanel={machinesPinPanel}
          dialogResetKey={classroomsLeft}
          allowedGroups={allowedGroups}
          calendarGroupsForDisplay={calendarGroupsForDisplay}
          classroomConfigError={classroomConfigError}
          activeGroupSelectValue={activeGroupSelectValue}
          defaultGroupSelectValue={defaultGroupSelectValue}
          selectedClassroom={selectedClassroom}
          selectedClassroomSource={selectedClassroomSource}
          groupById={groupById}
          schedules={schedules}
          sortedOneOffSchedules={sortedOneOffSchedules}
          loadingSchedules={loadingSchedules}
          scheduleError={scheduleError}
          activeSchedule={activeSchedule}
          exemptionByMachineId={exemptionByMachineId}
          exemptionMutating={exemptionMutating}
          exemptionsError={exemptionsError}
          loadingExemptions={loadingExemptions}
          enrollModalLoadingToken={enrollModal.loadingToken}
          onOpenNewModal={newModal.open}
          onOpenDeleteDialog={deleteDialog.open}
          onRequestActiveGroupChange={requestActiveGroupChange}
          onDefaultGroupChange={handleDefaultGroupChange}
          onCaptivePortalDomainsChange={handleCaptivePortalDomainsChange}
          onOpenEnrollModal={enrollModal.open}
          onCreateExemption={handleCreateExemption}
          onCreateOperationalExemption={handleCreateOperationalExemption}
          onDeleteExemption={handleDeleteExemption}
          onRequestDecommission={handleRequestDecommission}
          onCancelDecommission={handleCancelDecommission}
          onForgetMachine={handleForgetMachine}
          removalMutating={removalMutating}
          onOpenScheduleCreate={openScheduleCreate}
          onOpenScheduleEdit={openScheduleEdit}
          onRequestScheduleDelete={requestScheduleDelete}
          onOpenOneOffScheduleCreate={openOneOffScheduleCreate}
          onOpenOneOffScheduleEdit={openOneOffScheduleEdit}
          onRequestOneOffScheduleDelete={requestOneOffScheduleDelete}
        />
      </div>

      <NewClassroomModal
        isOpen={newModal.isOpen}
        saving={newModal.saving}
        newName={newModal.newName}
        newGroup={newModal.newGroup}
        newError={newModal.newError}
        groups={allowedGroups}
        onClose={newModal.close}
        onNameChange={newModal.setName}
        onGroupChange={newModal.setGroup}
        onCreate={() => void handleCreateClassroom()}
      />

      <ConfirmDialog
        isOpen={activeGroupOverwriteConfirm !== null}
        title={t('classrooms.dialog.replaceActiveGroup.title')}
        confirmLabel={t('classrooms.dialog.replaceActiveGroup.confirm')}
        cancelLabel={t('common.cancel')}
        isLoading={activeGroupOverwriteLoading}
        onClose={closeActiveGroupOverwriteConfirm}
        onConfirm={() => void confirmActiveGroupOverwrite()}
      >
        <p className="text-sm text-slate-600">
          {t('classrooms.dialog.replaceActiveGroup.current', {
            groupName: resolveGroupName(activeGroupOverwriteConfirm?.currentGroupId ?? null),
          })}
        </p>
        <p className="text-sm text-slate-600">
          {t('classrooms.dialog.replaceActiveGroup.next', {
            groupName: resolveGroupName(activeGroupOverwriteConfirm?.nextGroupId ?? null),
          })}
        </p>
      </ConfirmDialog>

      {/* Modal: Configurar Horario */}
      {scheduleFormOpen && selectedClassroom && (
        <ScheduleFormModal
          key={editingSchedule?.id ?? 'create'}
          schedule={editingSchedule}
          defaultDay={scheduleFormDay}
          defaultStartTime={scheduleFormStartTime}
          groups={allowedGroups}
          saving={scheduleSaving}
          error={scheduleError}
          onSave={(data) => void handleScheduleSave(data)}
          onClose={closeScheduleForm}
        />
      )}

      {oneOffFormOpen && selectedClassroom && (
        <OneOffScheduleFormModal
          key={editingOneOffSchedule?.id ?? 'one-off-create'}
          schedule={editingOneOffSchedule}
          groups={allowedGroups}
          saving={scheduleSaving}
          error={scheduleError}
          onSave={(data) => void handleOneOffScheduleSave(data)}
          onClose={closeOneOffScheduleForm}
        />
      )}

      {/* Modal: Confirmar Eliminación */}
      {deleteDialog.isOpen && selectedClassroom && (
        <DeleteClassroomDialog
          isOpen
          classroomName={selectedClassroom.name}
          machineCount={selectedClassroom.computerCount}
          isAdmin={admin}
          deleting={deleteDialog.deleting}
          bulkAction={deleteDialog.bulkAction}
          errorMessage={deleteDialog.error}
          onClose={deleteDialog.close}
          onDelete={deleteDialog.confirm}
          onDecommissionAll={deleteDialog.decommissionAll}
          onForgetAll={deleteDialog.forgetAll}
        />
      )}

      {/* Modal: Confirmar Eliminación de Horario */}
      {scheduleDeleteTarget && selectedClassroom && (
        <DangerConfirmDialog
          isOpen
          title={t('classrooms.dialog.deleteSchedule.title')}
          confirmLabel={t('common.delete')}
          cancelLabel={t('common.cancel')}
          isLoading={scheduleSaving}
          errorMessage={scheduleError}
          onClose={closeScheduleDelete}
          onConfirm={() => void handleConfirmDeleteSchedule()}
        >
          <div className="text-center">
            <div className="w-12 h-12 bg-red-100 rounded-full flex items-center justify-center mx-auto mb-4">
              <Trash2 className="text-red-600" size={24} />
            </div>
            <p className="text-sm text-slate-600">
              {t('classrooms.dialog.deleteSchedule.body', { label: scheduleDeleteTarget.label })}
            </p>
            <p className="text-xs text-slate-500 mt-1">
              {t('common.dialog.destructiveActionCannotBeUndone')}
            </p>
          </div>
        </DangerConfirmDialog>
      )}

      <EnrollClassroomModal
        isOpen={enrollModal.isOpen}
        enrollToken={enrollModal.enrollToken}
        selectedClassroom={selectedClassroom}
        enrollPlatform={enrollModal.enrollPlatform}
        enrollCommand={enrollModal.enrollCommand}
        windowsInstallAction={windowsInstallAction}
        windowsPinPanel={modalPinPanel}
        onClose={enrollModal.close}
        onSelectPlatform={enrollModal.selectPlatform}
        onCopy={enrollModal.copy}
        isCopied={enrollModal.isCopied}
      />
    </div>
  );
};

export default Classrooms;
