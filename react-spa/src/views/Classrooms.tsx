import React, { useCallback, useEffect, useState } from 'react';
import { Trash2 } from 'lucide-react';

import { useClassroomGroupControls } from '../hooks/useClassroomGroupControls';
import { useClassroomMachines } from '../hooks/useClassroomMachines';
import { useClassroomSchedules } from '../hooks/useClassroomSchedules';
import { useClassroomsViewModel } from '../hooks/useClassroomsViewModel';
import ClassroomAppsCard from '../components/classrooms/ClassroomAppsCard';
import ClassroomVmInternetCard from '../components/classrooms/ClassroomVmInternetCard';
import ClassroomDetailPane, {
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
import { useT } from '../i18n/product-i18n';

interface ClassroomsProps {
  initialSelectedClassroomId?: string | null;
  onInitialSelectedClassroomIdConsumed?: () => void;
  /**
   * Detail tab to open, delivered together with initialSelectedClassroomId. Pass a new
   * object for every request (for example, each click on an application request in the bell).
   */
  initialDetailTab?: ClassroomDetailTabRequest | null;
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
  renderWindowsInstallAction,
  renderEnrollmentPinPanel,
  canDeleteClassroom,
}) => {
  const t = useT();
  const [requestedDetailTab, setRequestedDetailTab] = useState<ClassroomDetailTabRequest | null>(
    initialDetailTab
  );
  const [appsPending, setAppsPending] = useState<{ classroomId: string; count: number } | null>(
    null
  );

  useEffect(() => {
    if (initialDetailTab !== null) {
      setRequestedDetailTab(initialDetailTab);
    }
  }, [initialDetailTab]);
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
  });

  useEffect(() => {
    if (initialSelectedClassroomId !== null) {
      onInitialSelectedClassroomIdConsumed?.();
    }
  }, [initialSelectedClassroomId, onInitialSelectedClassroomIdConsumed]);

  const {
    activeGroupOverwriteConfirm,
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
    setSelectedClassroom: (classroom) => setSelectedClassroomId(classroom?.id ?? null),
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
    handleConfirmDeleteSchedule,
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

  return (
    <div className="flex flex-col gap-6 lg:h-full lg:min-h-0 lg:flex-row lg:overflow-hidden">
      <ClassroomListPane
        admin={admin}
        searchQuery={searchQuery}
        onSearchChange={setSearchQuery}
        onOpenNewModal={newModal.open}
        isInitialLoading={isInitialLoading}
        loadError={loadError}
        filteredClassrooms={filteredClassrooms}
        selectedClassroomId={selectedClassroomId}
        onSelectClassroom={(id) => setSelectedClassroomId(id)}
        isFavoriteClassroom={isFavoriteClassroom}
        onToggleFavoriteClassroom={toggleFavoriteClassroom}
        groupById={groupById}
        onRetry={retryLoad}
      />

      {/* Detail Column */}
      <div className="min-w-0 flex-1 flex flex-col lg:min-h-0 lg:overflow-hidden">
        <ClassroomDetailPane
          admin={admin}
          canDeleteClassroom={canDeleteClassroom ?? admin}
          classroomAppsCard={
            selectedClassroom ? (
              <div className="space-y-4">
                <ClassroomVmInternetCard classroomId={selectedClassroom.id} admin={admin} />
                <ClassroomAppsCard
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
          enrollmentPinPanel={machinesPinPanel}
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
        onCreate={() => void newModal.create()}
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
