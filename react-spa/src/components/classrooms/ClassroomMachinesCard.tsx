import React, { useEffect, useMemo, useState } from 'react';
import { AlertCircle, Download, Loader2, Monitor, Search, Wrench } from 'lucide-react';
import type { Classroom, ClassroomExemption } from '../../types';
import { useOpenPathI18n } from '../../i18n/product-i18n';
import type { GroupLike } from '../groups/GroupLabel';
import { GroupSelect } from '../groups/GroupSelect';
import { configPostureEntries } from '../../lib/config-posture';
import { Modal } from '../ui/Modal';
import RemoveMachineDialog from './RemoveMachineDialog';
import { RowMenu, type RowMenuItem } from '../ui/RowMenu';
import { FilterChips } from '../ui/FilterChips';
import EnrollmentPinPanel from './EnrollmentPinPanel';
import { formatMachineName } from '../../lib/machine-name';
import { resolveClassroomNavigation } from '../../lib/classroom-overview';
import {
  classifyMachineProtection,
  machineProtectionReasonKey,
} from '../../lib/machine-protection';

type MachineFilter = 'all' | 'online' | 'offline' | 'firefox' | 'exempt';

type Machine = NonNullable<Classroom['machines']>[number];

/** Cut with an ellipsis only where a mouse can read the rest in `title`. */
const CUT_WITH_MOUSE = 'md:truncate touch:whitespace-normal touch:text-clip';

function isFirefoxDegraded(machine: Machine): boolean {
  const registration = machine.firefoxRegistration ?? null;
  return registration !== null && registration.registered < registration.targetCount;
}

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
    groupId: string | null,
    durationMinutes?: number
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
  const [operationalMachineIds, setOperationalMachineIds] = useState<string[]>([]);
  const [removeMachineId, setRemoveMachineId] = useState<string | null>(null);
  const [removeForceForget, setRemoveForceForget] = useState(false);
  const [searchQuery, setSearchQuery] = useState('');
  const [showDiagnostics, setShowDiagnostics] = useState(false);
  const [machineFilter, setMachineFilter] = useState<MachineFilter>('all');
  const [selectedMachineIds, setSelectedMachineIds] = useState<Set<string>>(() => new Set());
  const [bulkGroupId, setBulkGroupId] = useState('');
  const removeMachine = removeMachineId
    ? (classroom.machines?.find((m) => m.id === removeMachineId) ?? null)
    : null;
  const [durationPreset, setDurationPreset] = useState<
    '15m' | '30m' | '1h' | '2h' | 'class' | 'custom'
  >('1h');
  const [durationHours, setDurationHours] = useState('1');
  const [reason, setReason] = useState('');
  const [operationalGroupId, setOperationalGroupId] = useState('');
  const [pendingGroupByMachine, setPendingGroupByMachine] = useState<Record<string, string>>({});

  useEffect(() => {
    setSearchQuery('');
    setMachineFilter('all');
    setSelectedMachineIds(new Set());
    setBulkGroupId('');
    setOperationalMachineIds([]);
    setRemoveMachineId(null);
  }, [classroom.id]);

  // During a scheduled class teachers release a machine until the slot ends;
  // otherwise everyone uses the timed exemption dialog.
  const canUseScheduleExemption = hasActiveSchedule && classroom.currentGroupSource === 'schedule';
  const useScheduleExemption = !admin && canUseScheduleExemption;
  // Filtering by Firefox alerts must show what the alert is, also to teachers.
  const diagnosticsVisible = admin || showDiagnostics || machineFilter === 'firefox';

  const machines = useMemo(() => classroom.machines ?? [], [classroom.machines]);
  const navigationKind = resolveClassroomNavigation(classroom, groups).kind;
  const protectionEvaluated = navigationKind === 'group' || navigationKind === 'unknown-group';

  const hasAnyDiagnostics = useMemo(
    () =>
      machines.some(
        (machine) =>
          configPostureEntries(machine.configPosture).length > 0 ||
          Boolean(machine.firefoxRegistration)
      ),
    [machines]
  );

  const matchesFilter = useMemo<Record<MachineFilter, (machine: Machine) => boolean>>(
    () => ({
      all: () => true,
      online: (machine) => machine.status === 'online',
      offline: (machine) => machine.status !== 'online',
      firefox: isFirefoxDegraded,
      exempt: (machine) => exemptionByMachineId.has(machine.id),
    }),
    [exemptionByMachineId]
  );

  const filteredMachines = useMemo(() => {
    const query = searchQuery.trim().toLowerCase();
    return machines.filter((machine) => {
      if (!matchesFilter[machineFilter](machine)) return false;
      if (!query) return true;
      const displayName = formatMachineName(machine.hostname).toLowerCase();
      return displayName.includes(query) || machine.hostname.toLowerCase().includes(query);
    });
  }, [machines, searchQuery, machineFilter, matchesFilter]);

  const filterOptions = (
    [
      ['all', t('classrooms.machines.filters.all')],
      ['online', t('classrooms.machines.filters.online')],
      ['offline', t('classrooms.machines.filters.offline')],
      ['firefox', t('classrooms.machines.filters.firefox')],
      ['exempt', t('classrooms.machines.filters.exempt')],
    ] as const
  ).map(([id, label]) => ({ id, label, count: machines.filter(matchesFilter[id]).length }));

  const selectableVisibleMachines = useMemo(
    () => filteredMachines.filter((machine) => !exemptionByMachineId.has(machine.id)),
    [filteredMachines, exemptionByMachineId]
  );

  const activeSelectedIds = useMemo(
    () =>
      machines
        .filter(
          (machine) => selectedMachineIds.has(machine.id) && !exemptionByMachineId.has(machine.id)
        )
        .map((machine) => machine.id),
    [machines, selectedMachineIds, exemptionByMachineId]
  );

  const allVisibleSelected =
    selectableVisibleMachines.length > 0 &&
    selectableVisibleMachines.every((machine) => selectedMachineIds.has(machine.id));

  const toggleMachineSelection = (machineId: string) => {
    setSelectedMachineIds((prev) => {
      const next = new Set(prev);
      if (next.has(machineId)) {
        next.delete(machineId);
      } else {
        next.add(machineId);
      }
      return next;
    });
  };

  const toggleSelectAllVisible = () => {
    setSelectedMachineIds((prev) => {
      const next = new Set(prev);
      if (allVisibleSelected) {
        for (const machine of selectableVisibleMachines) {
          next.delete(machine.id);
        }
      } else {
        for (const machine of selectableVisibleMachines) {
          next.add(machine.id);
        }
      }
      return next;
    });
  };

  const openOperationalModal = (machineIds: string[]) => {
    setOperationalMachineIds(machineIds);
    setDurationPreset('1h');
    setDurationHours('1');
    setReason('');
    setOperationalGroupId('');
  };

  const closeOperationalModal = () => {
    setOperationalMachineIds([]);
    setDurationPreset('1h');
    setDurationHours('1');
    setReason('');
    setOperationalGroupId('');
  };

  const handleBulkScheduleApply = () => {
    if (activeSelectedIds.length === 0) return;
    const nextGroupId = bulkGroupId === '' ? null : bulkGroupId;
    for (const machineId of activeSelectedIds) {
      void onCreateExemption(machineId, nextGroupId);
    }
    setSelectedMachineIds(new Set());
  };

  const isDurationValid =
    durationPreset === 'class' ||
    durationPreset === '15m' ||
    durationPreset === '30m' ||
    (Number.isInteger(Number(durationHours)) &&
      Number(durationHours) >= 1 &&
      Number(durationHours) <= 24);

  const canSubmitOperational =
    operationalMachineIds.length > 0 &&
    isDurationValid &&
    (durationPreset === 'class' || reason.trim().length > 0);

  const submitOperationalExemption = () => {
    if (!canSubmitOperational) return;
    const targetGroupId = operationalGroupId === '' ? null : operationalGroupId;
    const trimmedReason = reason.trim();
    const subHourMinutes =
      durationPreset === '15m' ? 15 : durationPreset === '30m' ? 30 : undefined;
    const hoursValue =
      durationPreset === '1h' ? 1 : durationPreset === '2h' ? 2 : Number(durationHours);

    for (const machineId of operationalMachineIds) {
      if (durationPreset === 'class') {
        void onCreateExemption(machineId, targetGroupId);
      } else if (subHourMinutes !== undefined) {
        void onCreateOperationalExemption(
          machineId,
          hoursValue,
          trimmedReason,
          targetGroupId,
          subHourMinutes
        );
      } else {
        void onCreateOperationalExemption(machineId, hoursValue, trimmedReason, targetGroupId);
      }
    }

    setSelectedMachineIds((prev) => {
      const next = new Set(prev);
      for (const machineId of operationalMachineIds) {
        next.delete(machineId);
      }
      return next;
    });
    closeOperationalModal();
  };

  const reasonPresets = [
    t('classrooms.machines.reasonPreset.activity'),
    t('classrooms.machines.reasonPreset.exam'),
    t('classrooms.machines.reasonPreset.support'),
  ];

  return (
    <div className="bg-white border border-slate-200 rounded-lg p-4 md:p-6 flex-1 min-h-[300px] flex flex-col shadow-sm">
      <div className="flex flex-wrap justify-between items-center gap-2 mb-4">
        <h3 className="font-semibold text-slate-900 flex items-center gap-2">
          <Monitor size={18} className="text-blue-500" />
          {t('classrooms.machines.title')}
        </h3>
        <div className="flex flex-wrap items-center gap-2">
          {!admin && hasAnyDiagnostics ? (
            <button
              type="button"
              aria-expanded={showDiagnostics}
              onClick={() => setShowDiagnostics((prev) => !prev)}
              className="inline-flex items-center gap-1.5 rounded-lg border border-slate-200 bg-white px-2.5 py-1 text-xs font-medium text-slate-600 hover:bg-slate-50"
            >
              <Wrench size={13} />
              {showDiagnostics
                ? t('classrooms.machines.hideDiagnostics')
                : t('classrooms.machines.showDiagnostics')}
            </button>
          ) : null}
          {admin && (
            <button
              onClick={() => void onOpenEnrollModal()}
              disabled={enrollModalLoadingToken}
              className="bg-blue-600 hover:bg-blue-700 text-white px-3 py-1.5 rounded-lg text-sm flex items-center gap-2 transition-colors shadow-sm font-medium disabled:opacity-50 touch:min-h-11"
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

      {machines.length > 0 ? (
        <>
          <div className="mb-3 flex flex-wrap items-center gap-2">
            <div className="relative flex-1 min-w-[180px]">
              <Search
                size={15}
                className="pointer-events-none absolute left-3 top-1/2 -translate-y-1/2 text-slate-400"
              />
              <input
                type="search"
                value={searchQuery}
                onChange={(event) => setSearchQuery(event.target.value)}
                placeholder={t('classrooms.machines.searchPlaceholder')}
                aria-label={t('classrooms.machines.searchPlaceholder')}
                className="w-full rounded-lg border border-slate-300 bg-white pl-9 pr-3 py-1.5 text-sm text-slate-900 focus:border-blue-500 outline-none"
              />
            </div>
            {selectableVisibleMachines.length > 1 ? (
              <label className="inline-flex cursor-pointer items-center gap-2 rounded-lg border border-slate-200 bg-slate-50 px-3 py-1.5 text-xs font-medium text-slate-700 hover:bg-slate-100">
                <input
                  type="checkbox"
                  checked={allVisibleSelected}
                  onChange={toggleSelectAllVisible}
                  className="h-4 w-4 rounded border-slate-300 text-blue-600 focus:ring-blue-500"
                />
                {t('classrooms.machines.selectAll')}
              </label>
            ) : null}
          </div>

          <FilterChips
            className="mb-3"
            options={filterOptions}
            activeId={machineFilter}
            onChange={(id) => setMachineFilter(id as MachineFilter)}
          />

          {activeSelectedIds.length > 0 ? (
            <div className="mb-3 flex flex-wrap items-center justify-between gap-2 rounded-lg border border-blue-200 bg-blue-50 px-3 py-2">
              <span className="text-xs font-semibold text-blue-800">
                {t('classrooms.machines.selectedCount', { count: activeSelectedIds.length })}
              </span>
              <div className="flex flex-wrap items-center gap-2">
                {useScheduleExemption ? (
                  <>
                    <label className="sr-only" htmlFor="bulk-exemption-group">
                      {t('classrooms.machines.applyGroup')}
                    </label>
                    <GroupSelect
                      id="bulk-exemption-group"
                      value={bulkGroupId}
                      disabled={loadingExemptions}
                      onChange={setBulkGroupId}
                      groups={groups}
                      includeNoneOption
                      noneLabel={t('classrooms.machines.groupSelect.unrestricted')}
                      inactiveBehavior="hide"
                      className="max-w-56 bg-white border border-blue-200 rounded-lg px-2.5 py-1 text-xs text-slate-900 focus:border-blue-500 outline-none"
                    />
                    <button
                      type="button"
                      disabled={loadingExemptions}
                      onClick={handleBulkScheduleApply}
                      className="rounded-lg bg-green-600 px-3 py-1.5 text-xs font-medium text-white hover:bg-green-700 disabled:opacity-50 touch:min-h-11"
                    >
                      {t('classrooms.machines.applySelected', { count: activeSelectedIds.length })}
                    </button>
                  </>
                ) : (
                  <button
                    type="button"
                    disabled={loadingExemptions}
                    onClick={() => openOperationalModal(activeSelectedIds)}
                    className="rounded-lg bg-green-600 px-3 py-1.5 text-xs font-medium text-white hover:bg-green-700 disabled:opacity-50 touch:min-h-11"
                  >
                    {t('classrooms.machines.exemptSelected', { count: activeSelectedIds.length })}
                  </button>
                )}
                <button
                  type="button"
                  onClick={() => setSelectedMachineIds(new Set())}
                  className="rounded-lg border border-blue-200 bg-white px-2.5 py-1.5 text-xs font-medium text-blue-700 hover:bg-blue-100 touch:min-h-11"
                >
                  {t('classrooms.machines.clearSelection')}
                </button>
              </div>
            </div>
          ) : null}

          {filteredMachines.length === 0 ? (
            <div className="flex-1 rounded-lg border border-dashed border-slate-200 bg-slate-50/50 p-6 text-center text-sm text-slate-500">
              {t('classrooms.machines.noSearchResults')}
            </div>
          ) : (
            <div className="flex-1 space-y-2">
              {filteredMachines.map((machine) => {
                const exemption = exemptionByMachineId.get(machine.id);
                const isExempt = exemption !== undefined;
                const mutating = exemptionMutating[machine.id] ?? false;
                const displayName = formatMachineName(machine.hostname);
                const protection =
                  protectionEvaluated &&
                  machine.status === 'online' &&
                  machine.decommission == null &&
                  machine.health !== undefined
                    ? classifyMachineProtection(machine.health)
                    : null;
                const unrestrictedExemption = exemption !== undefined && exemption.groupId == null;
                const unprotectedReason =
                  protection?.state === 'unprotected' && !unrestrictedExemption
                    ? protection.reason
                    : null;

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
                const statusLine = lastSeenLabel
                  ? `${machineStatusLabel} · ${lastSeenLabel}`
                  : machineStatusLabel;
                const postureEntries = configPostureEntries(machine.configPosture);
                const postureValues = postureEntries
                  .map(
                    (entry) => `${t(`classrooms.machines.posture.${entry.key}`)}: ${entry.value}`
                  )
                  .join(' · ');
                const postureLine = `${t('classrooms.machines.posture.title')}: ${postureValues}`;
                const firefoxRegistration = machine.firefoxRegistration ?? null;
                const firefoxRegistrationLabel = firefoxRegistration
                  ? t('classrooms.machines.firefox.registration', {
                      registered: firefoxRegistration.registered,
                      target: firefoxRegistration.targetCount,
                    })
                  : '';
                const firefoxRegistrationDegraded = isFirefoxDegraded(machine);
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

                const exemptionLabel = exemption
                  ? [
                      `${exemptionSourceLabel}: ${
                        exemption.groupId
                          ? t('classrooms.machines.exemption.group', {
                              name:
                                groups.find((g) => g.id === exemption.groupId)?.name ??
                                exemption.groupId,
                            })
                          : t('classrooms.machines.exemption.noRestriction')
                      }`,
                      expiresTime
                        ? t('classrooms.machines.exemption.until', { time: expiresTime })
                        : '',
                      exemption.source === 'operational' ? (exemption.reason ?? '') : '',
                    ]
                      .filter(Boolean)
                      .join(' · ')
                  : '';

                const openRemoveDialog = (forceForget: boolean) => {
                  setRemoveForceForget(forceForget);
                  setRemoveMachineId(machine.id);
                };
                const menuItems: RowMenuItem[] = [];
                if (decommission?.state === 'pending') {
                  menuItems.push({
                    label: t('classrooms.machines.removal.cancelRequest'),
                    disabled: removalMutating,
                    onSelect: () => void onCancelDecommission(machine.id),
                  });
                }
                menuItems.push({
                  label:
                    decommission === null
                      ? t('classrooms.machines.removal.remove')
                      : t('classrooms.machines.removal.forget'),
                  danger: true,
                  disabled: removalMutating,
                  onSelect: () => openRemoveDialog(decommission !== null),
                });

                const pendingLine = t('classrooms.machines.removal.pending', {
                  date: decommissionDate,
                });

                return (
                  <div
                    key={machine.id}
                    className="flex flex-col gap-2 p-3 rounded-lg border border-slate-200 bg-white md:flex-row md:items-center"
                  >
                    <div className="flex items-center gap-3 min-w-0 md:contents">
                      <div className="flex shrink-0 items-center gap-3 md:mr-1">
                        {!isExempt ? (
                          <label className="flex shrink-0 touch:-m-3 touch:cursor-pointer touch:p-3">
                            <input
                              type="checkbox"
                              checked={selectedMachineIds.has(machine.id)}
                              onChange={() => toggleMachineSelection(machine.id)}
                              aria-label={t('classrooms.machines.selectMachine', {
                                hostname: displayName,
                              })}
                              className="h-4 w-4 rounded border-slate-300 text-blue-600 focus:ring-blue-500"
                            />
                          </label>
                        ) : null}
                        <div className={`w-2.5 h-2.5 shrink-0 rounded-full ${statusColor}`} />
                      </div>
                      <div className="min-w-24 flex-auto md:-mr-2 md:touch:min-w-48">
                        <p className="text-sm font-medium text-slate-900 truncate touch:whitespace-normal touch:text-clip touch:[overflow-wrap:anywhere]">
                          {displayName}
                        </p>
                        {/* Only the name asks for width; the lines below use what it gets. */}
                        <div className="w-0 min-w-full break-words">
                          <p
                            className={`text-xs text-slate-500 ${CUT_WITH_MOUSE}`}
                            title={statusLine}
                          >
                            {statusLine}
                          </p>
                          {unprotectedReason ? (
                            <p className="text-xs text-red-600 break-words">
                              {t('machineProtection.unprotected', {
                                reason: t(machineProtectionReasonKey(unprotectedReason)),
                              })}
                            </p>
                          ) : null}
                          {diagnosticsVisible && postureEntries.length > 0 && (
                            <p
                              className={`text-xs text-slate-500 ${CUT_WITH_MOUSE}`}
                              title={postureLine}
                            >
                              {postureLine}
                            </p>
                          )}
                          {diagnosticsVisible && firefoxRegistrationLabel ? (
                            <p
                              className={`text-xs ${CUT_WITH_MOUSE} ${
                                firefoxRegistrationDegraded ? 'text-amber-600' : 'text-slate-500'
                              }`}
                              title={[firefoxRegistrationLabel, firefoxLastCheckedTitle]
                                .filter(Boolean)
                                .join(' · ')}
                            >
                              {firefoxRegistrationLabel}
                            </p>
                          ) : null}
                          {decommission?.state === 'pending' && (
                            <p
                              className={`text-xs text-amber-600 ${CUT_WITH_MOUSE}`}
                              title={pendingLine}
                            >
                              {pendingLine}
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
                              {t('classrooms.machines.removal.failed', {
                                error: decommissionError,
                              })}
                            </p>
                          )}
                        </div>
                      </div>
                    </div>

                    <div className="flex flex-wrap items-center justify-end gap-2 md:contents">
                      {isExempt && (
                        <span
                          title={exemptionLabel}
                          className={`min-w-16 break-words rounded-lg border border-green-200 bg-green-100 px-2 py-1 text-xs font-medium text-green-800 md:shrink-[999] md:rounded-full touch:rounded-lg ${CUT_WITH_MOUSE}`}
                        >
                          {exemptionLabel}
                        </span>
                      )}

                      {isExempt ? (
                        <button
                          onClick={() => void onDeleteExemption(machine.id)}
                          disabled={mutating}
                          className="shrink-0 bg-slate-900 hover:bg-slate-800 text-white px-3 py-1.5 rounded-lg text-sm transition-colors shadow-sm font-medium disabled:opacity-50 touch:min-h-11"
                        >
                          {mutating
                            ? t('common.loadingEllipsis')
                            : t('classrooms.machines.restrict')}
                        </button>
                      ) : !useScheduleExemption ? (
                        <button
                          onClick={() => openOperationalModal([machine.id])}
                          disabled={mutating || loadingExemptions}
                          className="shrink-0 bg-green-600 hover:bg-green-700 text-white px-3 py-1.5 rounded-lg text-sm transition-colors shadow-sm font-medium disabled:opacity-50 touch:min-h-11"
                        >
                          {mutating ? t('common.loadingEllipsis') : t('classrooms.machines.exempt')}
                        </button>
                      ) : (
                        <div className="machine-exempt-controls flex flex-wrap items-center justify-end gap-2 md:shrink-0">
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
                            className="max-w-56 bg-white border border-slate-300 rounded-lg px-2.5 py-1.5 text-sm text-slate-900 focus:border-blue-500 outline-none shadow-sm disabled:opacity-50"
                          />
                          <button
                            type="button"
                            disabled={mutating || loadingExemptions}
                            className="bg-green-600 hover:bg-green-700 text-white px-3 py-1.5 rounded-lg text-sm transition-colors shadow-sm font-medium disabled:opacity-50 touch:min-h-11"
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

                      {admin && (
                        <RowMenu
                          label={t('classrooms.machines.rowMenu', { hostname: displayName })}
                          items={menuItems}
                        />
                      )}
                    </div>
                  </div>
                );
              })}
            </div>
          )}
        </>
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

      <Modal
        isOpen={operationalMachineIds.length > 0}
        onClose={closeOperationalModal}
        title={
          operationalMachineIds.length > 1
            ? t('classrooms.machines.exemptSelectedTitle', {
                count: operationalMachineIds.length,
              })
            : t('classrooms.machines.exemptMachine')
        }
        closeLabel={t('classrooms.machines.close')}
        className="max-w-sm"
      >
        <div className="mb-3">
          <span className="block text-xs font-medium text-slate-600 mb-1.5">
            {t('classrooms.machines.durationPresetsLabel')}
          </span>
          <div
            role="group"
            aria-label={t('classrooms.machines.durationPresetsLabel')}
            className="flex flex-wrap gap-1.5"
          >
            {(
              [
                { id: '15m', label: t('classrooms.machines.preset.15m') },
                { id: '30m', label: t('classrooms.machines.preset.30m') },
                { id: '1h', label: t('classrooms.machines.preset.1h') },
                { id: '2h', label: t('classrooms.machines.preset.2h') },
                ...(canUseScheduleExemption
                  ? [{ id: 'class' as const, label: t('classrooms.machines.preset.classEnd') }]
                  : []),
                { id: 'custom', label: t('classrooms.machines.preset.custom') },
              ] as const
            ).map((preset) => (
              <button
                key={preset.id}
                type="button"
                aria-pressed={durationPreset === preset.id}
                onClick={() => {
                  setDurationPreset(preset.id);
                  if (preset.id === '1h') setDurationHours('1');
                  if (preset.id === '2h') setDurationHours('2');
                }}
                className={`rounded-md border px-2.5 py-1 text-xs font-medium transition-colors ${
                  durationPreset === preset.id
                    ? 'border-blue-600 bg-blue-600 text-white'
                    : 'border-slate-300 bg-white text-slate-700 hover:bg-slate-50'
                }`}
              >
                {preset.label}
              </button>
            ))}
          </div>
        </div>

        {durationPreset === 'custom' ? (
          <>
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
          </>
        ) : null}
        <label className="block text-sm font-medium text-slate-700 mb-1" htmlFor="exemption-group">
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
        {durationPreset !== 'class' ? (
          <>
            <label className="block text-sm font-medium text-slate-700 mb-1" htmlFor="reason">
              {t('classrooms.machines.reason')}
            </label>
            <div
              role="group"
              aria-label={t('classrooms.machines.reasonPresetsLabel')}
              className="mb-2 flex flex-wrap gap-1.5"
            >
              {reasonPresets.map((presetReason) => (
                <button
                  key={presetReason}
                  type="button"
                  onClick={() => setReason(presetReason)}
                  className="rounded-full border border-slate-200 bg-slate-50 px-2.5 py-0.5 touch:min-h-8 text-xs text-slate-700 hover:border-blue-300 hover:bg-blue-50"
                >
                  {presetReason}
                </button>
              ))}
            </div>
            <textarea
              id="reason"
              aria-label={t('classrooms.machines.reason')}
              value={reason}
              onChange={(event) => setReason(event.target.value)}
              className="w-full border border-slate-300 rounded-md px-3 py-2 text-sm min-h-20 mb-4"
            />
          </>
        ) : null}
        <div className="flex justify-end gap-2">
          <button
            type="button"
            onClick={closeOperationalModal}
            className="px-3 py-1.5 text-sm rounded-md border border-slate-300 text-slate-700 touch:min-h-11"
          >
            {t('common.cancel')}
          </button>
          <button
            type="button"
            onClick={submitOperationalExemption}
            disabled={!canSubmitOperational}
            className="px-3 py-1.5 text-sm rounded-md bg-green-600 text-white disabled:opacity-50 touch:min-h-11"
          >
            {t('classrooms.machines.createExemption')}
          </button>
        </div>
      </Modal>
    </div>
  );
}
