import React, { useState } from 'react';
import { AlertCircle, Download, Loader2, Monitor, X } from 'lucide-react';
import type { Classroom, ClassroomExemption } from '../../types';
import { useOpenPathI18n } from '../../i18n/product-i18n';
import type { GroupLike } from '../groups/GroupLabel';
import { GroupSelect } from '../groups/GroupSelect';
import { configPostureEntries } from '../../lib/config-posture';
import RemoveMachineDialog from './RemoveMachineDialog';
import EnrollmentPinPanel from './EnrollmentPinPanel';
import { formatMachineName } from '../../lib/machine-name';

interface ClassroomMachinesCardProps {
  admin: boolean;
  classroom: Classroom;
  enrollmentPinPanel?: React.ReactNode;
  groups: GroupLike[];
  hasActiveSchedule: boolean;
  exemptionByMachineId: ReadonlyMap<string, ClassroomExemption>;
  exemptionMutating: Partial<Record<string, boolean>>;
  exemptionsError: string | null;
  loadingExemptions: boolean;
  enrollModalLoadingToken: boolean;
  onOpenEnrollModal: () => void | Promise<void>;
  onCreateExemption: (machineId: string, groupId: string | null) => void | Promise<void>;
  onCreateOperationalExemption: (
    machineId: string,
    durationHours: number,
    reason: string,
    groupId: string | null
  ) => void | Promise<void>;
  onDeleteExemption: (machineId: string) => void | Promise<void>;
  onRequestDecommission: (machineId: string) => void | Promise<void>;
  onCancelDecommission: (machineId: string) => void | Promise<void>;
  onForgetMachine: (machineId: string) => void | Promise<void>;
  removalMutating: boolean;
}

export default function ClassroomMachinesCard({
  admin,
  classroom,
  enrollmentPinPanel,
  groups,
  hasActiveSchedule,
  exemptionByMachineId,
  exemptionMutating,
  exemptionsError,
  loadingExemptions,
  enrollModalLoadingToken,
  onOpenEnrollModal,
  onCreateExemption,
  onCreateOperationalExemption,
  onDeleteExemption,
  onRequestDecommission,
  onCancelDecommission,
  onForgetMachine,
  removalMutating,
}: ClassroomMachinesCardProps) {
  const { locale, t } = useOpenPathI18n();
  const [operationalMachineId, setOperationalMachineId] = useState<string | null>(null);
  const [removeMachineId, setRemoveMachineId] = useState<string | null>(null);
  const [removeForceForget, setRemoveForceForget] = useState(false);
  const removeMachine = removeMachineId
    ? (classroom.machines?.find((m) => m.id === removeMachineId) ?? null)
    : null;
  const [durationHours, setDurationHours] = useState('1');
  const [reason, setReason] = useState('');
  const [operationalGroupId, setOperationalGroupId] = useState('');
  const [pendingGroupByMachine, setPendingGroupByMachine] = useState<Record<string, string>>({});
  // During a scheduled class teachers release a machine until the slot ends;
  // otherwise everyone uses the timed exemption dialog.
  const useScheduleExemption =
    !admin && hasActiveSchedule && classroom.currentGroupSource === 'schedule';

  const submitOperationalExemption = () => {
    if (!operationalMachineId) return;
    void onCreateOperationalExemption(
      operationalMachineId,
      Number(durationHours),
      reason.trim(),
      operationalGroupId === '' ? null : operationalGroupId
    );
    setOperationalMachineId(null);
    setDurationHours('1');
    setReason('');
    setOperationalGroupId('');
  };

  return (
    <div className="bg-white border border-slate-200 rounded-lg p-6 flex-1 min-h-[300px] flex flex-col shadow-sm">
      <div className="flex justify-between items-center mb-6">
        <h3 className="font-semibold text-slate-900 flex items-center gap-2">
          <Monitor size={18} className="text-blue-500" />
          {t('classrooms.machines.title')}
        </h3>
        <div className="flex items-center gap-2">
          {admin && (
            <button
              onClick={() => void onOpenEnrollModal()}
              disabled={enrollModalLoadingToken}
              className="bg-blue-600 hover:bg-blue-700 text-white px-3 py-1.5 rounded-lg text-sm flex items-center gap-2 transition-colors shadow-sm font-medium disabled:opacity-50"
            >
              {enrollModalLoadingToken ? (
                <Loader2 size={16} className="animate-spin" />
              ) : (
                <Download size={16} />
              )}
              {t('classrooms.machines.install')}
            </button>
          )}
          <span className="text-xs bg-slate-100 px-2 py-1 rounded text-slate-600 border border-slate-200 font-medium">
            {t('classrooms.machines.total', { count: classroom.computerCount })}
          </span>
        </div>
      </div>

      {admin
        ? (enrollmentPinPanel ?? <EnrollmentPinPanel classroomId={classroom.id} variant="bar" />)
        : null}

      {exemptionsError && (
        <div className="mb-3 p-3 bg-red-50 text-red-600 text-sm rounded-lg border border-red-100 flex items-center gap-2">
          <AlertCircle size={16} />
          <span>{exemptionsError}</span>
        </div>
      )}

      {classroom.machines && classroom.machines.length > 0 ? (
        <div className="flex-1 space-y-2 overflow-auto">
          {classroom.machines.map((machine) => {
            const exemption = exemptionByMachineId.get(machine.id);
            const isExempt = exemption !== undefined;
            const mutating = exemptionMutating[machine.id] ?? false;

            const statusColor =
              machine.status === 'online'
                ? 'bg-green-500'
                : machine.status === 'stale'
                  ? 'bg-yellow-500'
                  : 'bg-red-500';

            const expiresTime = exemption
              ? new Date(exemption.expiresAt).toTimeString().slice(0, 5)
              : null;
            const exemptionSourceLabel =
              exemption?.source === 'operational'
                ? t('classrooms.machines.exemption.timed')
                : t('classrooms.machines.exemption.schedule');
            const machineStatusLabel =
              machine.status === 'online'
                ? t('classrooms.machines.status.online')
                : machine.status === 'stale'
                  ? t('classrooms.machines.status.stale')
                  : t('classrooms.machines.status.offline');
            const lastSeenLabel = machine.lastSeen
              ? t('classrooms.machines.lastSeen', {
                  date: new Date(machine.lastSeen).toLocaleString(locale),
                })
              : '';
            const postureEntries = configPostureEntries(machine.configPosture);
            const postureLine = postureEntries
              .map((entry) => `${t(`classrooms.machines.posture.${entry.key}`)}: ${entry.value}`)
              .join(' · ');
            const firefoxRegistration = machine.firefoxRegistration ?? null;
            const firefoxRegistrationLabel = firefoxRegistration
              ? t('classrooms.machines.firefox.registration', {
                  registered: firefoxRegistration.registered,
                  target: firefoxRegistration.targetCount,
                })
              : '';
            const firefoxRegistrationDegraded =
              firefoxRegistration !== null &&
              firefoxRegistration.registered < firefoxRegistration.targetCount;
            const decommission = machine.decommission ?? null;
            const decommissionDate = decommission
              ? new Date(
                  decommission.state === 'started' && decommission.startedAt
                    ? decommission.startedAt
                    : decommission.requestedAt
                ).toLocaleString(locale)
              : '';
            const decommissionError =
              decommission?.lastError ?? t('classrooms.machines.removal.failedUnknown');
            const firefoxLastCheckedTitle = firefoxRegistration?.lastCheckedAt
              ? t('classrooms.machines.firefox.lastChecked', {
                  date: new Date(firefoxRegistration.lastCheckedAt).toLocaleString(locale),
                })
              : undefined;

            return (
              <div
                key={machine.id}
                className="flex items-center justify-between p-3 rounded-lg border border-slate-200 bg-white"
              >
                <div className="flex items-center gap-3 min-w-0">
                  <div className={`w-2.5 h-2.5 rounded-full ${statusColor}`} />
                  <div className="min-w-0">
                    <p className="text-sm font-medium text-slate-900 truncate">
                      {formatMachineName(machine.hostname)}
                    </p>
                    <p className="text-xs text-slate-500 truncate">
                      {machineStatusLabel}
                      {lastSeenLabel ? ` · ${lastSeenLabel}` : ''}
                    </p>
                    {postureEntries.length > 0 && (
                      <p className="text-xs text-slate-500 truncate">
                        {t('classrooms.machines.posture.title')}: {postureLine}
                      </p>
                    )}
                    {firefoxRegistrationLabel ? (
                      <p
                        className={`text-xs truncate ${
                          firefoxRegistrationDegraded ? 'text-amber-600' : 'text-slate-500'
                        }`}
                        title={firefoxLastCheckedTitle}
                      >
                        {firefoxRegistrationLabel}
                      </p>
                    ) : null}
                    {decommission?.state === 'pending' && (
                      <p className="text-xs truncate text-amber-600">
                        {t('classrooms.machines.removal.pending', { date: decommissionDate })}
                      </p>
                    )}
                    {decommission?.state === 'started' && (
                      <p className="text-xs text-amber-600">
                        {t('classrooms.machines.removal.started', { date: decommissionDate })}
                        {decommission.lastError
                          ? ` (${t('classrooms.machines.removal.startedFailure', {
                              attempt: decommission.attempt ?? 1,
                              error: decommission.lastError,
                            })})`
                          : ''}
                      </p>
                    )}
                    {decommission?.state === 'failed' && (
                      <p className="text-xs text-red-600">
                        {t('classrooms.machines.removal.failed', { error: decommissionError })}
                      </p>
                    )}
                  </div>
                </div>

                <div className="flex items-center gap-2 flex-shrink-0">
                  {isExempt && (
                    <span className="text-xs bg-green-100 text-green-800 px-2 py-1 rounded-full border border-green-200 font-medium">
                      {exemptionSourceLabel}:{' '}
                      {exemption.groupId
                        ? t('classrooms.machines.exemption.group', {
                            name:
                              groups.find((g) => g.id === exemption.groupId)?.name ??
                              exemption.groupId,
                          })
                        : t('classrooms.machines.exemption.noRestriction')}
                      {expiresTime
                        ? ` · ${t('classrooms.machines.exemption.until', { time: expiresTime })}`
                        : ''}
                      {exemption.source === 'operational' && exemption.reason
                        ? ` · ${exemption.reason}`
                        : ''}
                    </span>
                  )}

                  {admin && decommission?.state === 'pending' && (
                    <button
                      type="button"
                      onClick={() => void onCancelDecommission(machine.id)}
                      disabled={removalMutating}
                      className="px-3 py-1.5 text-sm rounded-lg border border-slate-300 text-slate-700 disabled:opacity-50"
                    >
                      {t('classrooms.machines.removal.cancelRequest')}
                    </button>
                  )}
                  {admin && decommission !== null && (
                    <button
                      type="button"
                      onClick={() => {
                        setRemoveForceForget(true);
                        setRemoveMachineId(machine.id);
                      }}
                      disabled={removalMutating}
                      className="px-3 py-1.5 text-sm rounded-lg border border-red-300 text-red-700 disabled:opacity-50"
                    >
                      {t('classrooms.machines.removal.forget')}
                    </button>
                  )}
                  {admin && decommission === null && (
                    <button
                      type="button"
                      onClick={() => {
                        setRemoveForceForget(false);
                        setRemoveMachineId(machine.id);
                      }}
                      disabled={removalMutating}
                      className="px-3 py-1.5 text-sm rounded-lg border border-red-300 text-red-700 disabled:opacity-50"
                    >
                      {t('classrooms.machines.removal.remove')}
                    </button>
                  )}

                  {isExempt ? (
                    <button
                      onClick={() => void onDeleteExemption(machine.id)}
                      disabled={mutating}
                      className="bg-slate-900 hover:bg-slate-800 text-white px-3 py-1.5 rounded-lg text-sm transition-colors shadow-sm font-medium disabled:opacity-50"
                    >
                      {mutating ? t('common.loadingEllipsis') : t('classrooms.machines.restrict')}
                    </button>
                  ) : !useScheduleExemption ? (
                    <button
                      onClick={() => setOperationalMachineId(machine.id)}
                      disabled={mutating || loadingExemptions}
                      className="bg-green-600 hover:bg-green-700 text-white px-3 py-1.5 rounded-lg text-sm transition-colors shadow-sm font-medium disabled:opacity-50"
                    >
                      {mutating ? t('common.loadingEllipsis') : t('classrooms.machines.exempt')}
                    </button>
                  ) : (
                    <div className="machine-exempt-controls flex flex-wrap items-center gap-2">
                      <label className="sr-only" htmlFor={`grp-${machine.id}`}>
                        {t('classrooms.machines.applyGroup')}
                      </label>
                      <GroupSelect
                        id={`grp-${machine.id}`}
                        value={pendingGroupByMachine[machine.id] ?? ''}
                        disabled={mutating || loadingExemptions}
                        onChange={(next) =>
                          setPendingGroupByMachine((prev) => ({
                            ...prev,
                            [machine.id]: next,
                          }))
                        }
                        groups={groups}
                        includeNoneOption
                        noneLabel={t('classrooms.machines.groupSelect.unrestricted')}
                        inactiveBehavior="hide"
                        className="bg-white border border-slate-300 rounded-lg px-2.5 py-1.5 text-sm text-slate-900 focus:border-blue-500 outline-none shadow-sm disabled:opacity-50"
                      />
                      <button
                        type="button"
                        disabled={mutating || loadingExemptions}
                        className="bg-green-600 hover:bg-green-700 text-white px-3 py-1.5 rounded-lg text-sm transition-colors shadow-sm font-medium disabled:opacity-50"
                        onClick={() =>
                          void onCreateExemption(
                            machine.id,
                            (pendingGroupByMachine[machine.id] ?? '') === ''
                              ? null
                              : (pendingGroupByMachine[machine.id] ?? null)
                          )
                        }
                      >
                        {mutating
                          ? t('common.loadingEllipsis')
                          : t('classrooms.machines.applyGroup')}
                      </button>
                    </div>
                  )}
                </div>
              </div>
            );
          })}
        </div>
      ) : (
        <div className="flex-1 border-2 border-dashed border-slate-200 rounded-lg flex flex-col items-center justify-center p-8 text-center bg-slate-50/50">
          <Monitor size={48} className="text-slate-300 mb-3" />
          <p className="text-slate-900 font-medium text-sm">
            {t('classrooms.machines.emptyTitle')}
          </p>
          <p className="text-slate-500 text-xs mt-1 max-w-xs">
            {t('classrooms.machines.emptyBody')}
          </p>
        </div>
      )}

      {admin && removeMachine && (
        <RemoveMachineDialog
          machine={removeMachine}
          busy={removalMutating}
          forceForget={removeForceForget}
          onRequestDecommission={onRequestDecommission}
          onForgetMachine={onForgetMachine}
          onClose={() => setRemoveMachineId(null)}
        />
      )}

      {operationalMachineId && (
        <div className="fixed inset-0 z-50 bg-slate-900/30 flex items-center justify-center p-4">
          <div className="bg-white border border-slate-200 rounded-lg shadow-xl w-full max-w-sm p-5">
            <div className="flex items-center justify-between mb-4">
              <h4 className="font-semibold text-slate-900">
                {t('classrooms.machines.exemptMachine')}
              </h4>
              <button
                type="button"
                onClick={() => setOperationalMachineId(null)}
                className="text-slate-500 hover:text-slate-700 p-1"
                aria-label={t('classrooms.machines.close')}
              >
                <X size={18} />
              </button>
            </div>
            <label className="block text-sm font-medium text-slate-700 mb-1" htmlFor="hours">
              {t('classrooms.machines.hours')}
            </label>
            <input
              id="hours"
              aria-label={t('classrooms.machines.hours')}
              type="number"
              min={1}
              max={24}
              step={1}
              value={durationHours}
              onChange={(event) => setDurationHours(event.target.value)}
              className="w-full border border-slate-300 rounded-md px-3 py-2 text-sm mb-3"
            />
            <label
              className="block text-sm font-medium text-slate-700 mb-1"
              htmlFor="exemption-group"
            >
              {t('classrooms.machines.group')}
            </label>
            <GroupSelect
              id="exemption-group"
              value={operationalGroupId}
              onChange={setOperationalGroupId}
              groups={groups}
              includeNoneOption
              noneLabel={t('classrooms.machines.groupSelect.unrestricted')}
              inactiveBehavior="hide"
              className="w-full border border-slate-300 rounded-md px-3 py-2 text-sm mb-3"
            />
            <label className="block text-sm font-medium text-slate-700 mb-1" htmlFor="reason">
              {t('classrooms.machines.reason')}
            </label>
            <textarea
              id="reason"
              aria-label={t('classrooms.machines.reason')}
              value={reason}
              onChange={(event) => setReason(event.target.value)}
              className="w-full border border-slate-300 rounded-md px-3 py-2 text-sm min-h-20 mb-4"
            />
            <div className="flex justify-end gap-2">
              <button
                type="button"
                onClick={() => setOperationalMachineId(null)}
                className="px-3 py-1.5 text-sm rounded-md border border-slate-300 text-slate-700"
              >
                {t('common.cancel')}
              </button>
              <button
                type="button"
                onClick={submitOperationalExemption}
                disabled={!reason.trim() || Number(durationHours) < 1 || Number(durationHours) > 24}
                className="px-3 py-1.5 text-sm rounded-md bg-green-600 text-white disabled:opacity-50"
              >
                {t('classrooms.machines.createExemption')}
              </button>
            </div>
          </div>
        </div>
      )}
    </div>
  );
}
