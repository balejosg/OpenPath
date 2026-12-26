import React from 'react';
import { AppWindow, Clock, Cog, Monitor, Plus } from 'lucide-react';
import type {
  Classroom,
  ClassroomExemption,
  CurrentGroupSource,
  OneOffScheduleWithPermissions,
  ScheduleWithPermissions,
} from '../../types';
import type { GroupLike } from '../groups/GroupLabel';
import ClassroomConfigCard from './ClassroomConfigCard';
import ClassroomMachinesCard from './ClassroomMachinesCard';
import ClassroomScheduleCard from './ClassroomScheduleCard';
import { useT } from '../../i18n/product-i18n';
import Tabs from '../ui/Tabs';

interface CalendarGroupDisplay {
  id: string;
  displayName: string;
}

interface ClassroomDetailPaneProps {
  admin: boolean;
  canDeleteClassroom?: boolean;
  vmInternetSummary?: React.ReactNode;
  exclusiveAccessCard?: React.ReactNode;
  classroomAppsCard?: React.ReactNode;
  /** Pending application requests of the selected classroom, shown on the Applications tab. */
  classroomAppsPendingCount?: number;
  /**
   * Opens a tab when a new request object arrives (for example, from the header bell).
   * The user can still switch tabs afterwards.
   */
  requestedTab?: ClassroomDetailTabRequest | null;
  /** Called once a requested tab has been applied so the host can clear that request. */
  onRequestedTabApplied?: (requestedTab: ClassroomDetailTabRequest) => void;
  /** Called when the visible tab changes (user, request or reset); not on the initial tab. */
  onActiveTabChange?: (tab: ClassroomDetailTab) => void;
  enrollmentPinPanel?: React.ReactNode;
  /** A new value discards the dialogs the computers card has open. */
  dialogResetKey?: React.Key;
  allowedGroups: readonly GroupLike[];
  calendarGroupsForDisplay: CalendarGroupDisplay[];
  classroomConfigError: string;
  activeGroupSelectValue: string;
  defaultGroupSelectValue: string;
  selectedClassroom: Classroom | null;
  selectedClassroomSource: CurrentGroupSource;
  groupById: ReadonlyMap<string, GroupLike>;
  schedules: ScheduleWithPermissions[];
  sortedOneOffSchedules: OneOffScheduleWithPermissions[];
  loadingSchedules: boolean;
  scheduleError: string;
  activeSchedule: ScheduleWithPermissions | OneOffScheduleWithPermissions | null;
  exemptionByMachineId: ReadonlyMap<string, ClassroomExemption>;
  exemptionMutating: Partial<Record<string, boolean>>;
  exemptionsError: string | null;
  loadingExemptions: boolean;
  enrollModalLoadingToken: boolean;
  onOpenNewModal: () => void;
  onOpenDeleteDialog: () => void;
  onRequestActiveGroupChange: (next: string) => void;
  onDefaultGroupChange: (next: string) => void | Promise<void>;
  onCaptivePortalDomainsChange: (domains: string[]) => unknown;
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
  onOpenScheduleCreate: (dayOfWeek?: number, startTime?: string) => void;
  onOpenScheduleEdit: (schedule: ScheduleWithPermissions) => void;
  onRequestScheduleDelete: (schedule: ScheduleWithPermissions) => void;
  onOpenOneOffScheduleCreate: () => void;
  onOpenOneOffScheduleEdit: (schedule: OneOffScheduleWithPermissions) => void;
  onRequestOneOffScheduleDelete: (schedule: OneOffScheduleWithPermissions) => void;
}

export type ClassroomDetailTab = 'settings' | 'machines' | 'schedule' | 'apps';

export interface ClassroomDetailTabRequest {
  tab: ClassroomDetailTab;
  /** Also focus the tab, when nothing else brings the user to it. */
  moveFocus?: boolean;
}

export default function ClassroomDetailPane({
  admin,
  canDeleteClassroom,
  vmInternetSummary,
  exclusiveAccessCard,
  classroomAppsCard,
  classroomAppsPendingCount,
  requestedTab = null,
  onRequestedTabApplied,
  onActiveTabChange,
  enrollmentPinPanel,
  dialogResetKey,
  allowedGroups,
  calendarGroupsForDisplay,
  classroomConfigError,
  activeGroupSelectValue,
  defaultGroupSelectValue,
  selectedClassroom,
  selectedClassroomSource,
  groupById,
  schedules,
  sortedOneOffSchedules,
  loadingSchedules,
  scheduleError,
  activeSchedule,
  exemptionByMachineId,
  exemptionMutating,
  exemptionsError,
  loadingExemptions,
  enrollModalLoadingToken,
  onOpenNewModal,
  onOpenDeleteDialog,
  onRequestActiveGroupChange,
  onDefaultGroupChange,
  onCaptivePortalDomainsChange,
  onOpenEnrollModal,
  onCreateExemption,
  onCreateOperationalExemption,
  onDeleteExemption,
  onRequestDecommission,
  onCancelDecommission,
  onForgetMachine,
  removalMutating,
  onOpenScheduleCreate,
  onOpenScheduleEdit,
  onRequestScheduleDelete,
  onOpenOneOffScheduleCreate,
  onOpenOneOffScheduleEdit,
  onRequestOneOffScheduleDelete,
}: ClassroomDetailPaneProps) {
  const t = useT();
  const [activeTab, setActiveTab] = React.useState<ClassroomDetailTab>('settings');

  React.useEffect(() => {
    if (!selectedClassroom) {
      setActiveTab('settings');
    }
  }, [selectedClassroom]);

  const hasAppsTab = classroomAppsCard !== undefined;
  React.useEffect(() => {
    if (requestedTab === null) return;
    if (requestedTab.tab === 'apps' && !hasAppsTab) return;
    // Each request is a new object, so the same tab can be requested again.
    setActiveTab(requestedTab.tab);
    if (requestedTab.moveFocus) {
      document.getElementById(`classroom-detail-tab-${requestedTab.tab}`)?.focus();
    }
    onRequestedTabApplied?.(requestedTab);
  }, [hasAppsTab, onRequestedTabApplied, requestedTab]);

  const reportedTabRef = React.useRef(activeTab);
  React.useEffect(() => {
    if (reportedTabRef.current === activeTab) return;
    reportedTabRef.current = activeTab;
    onActiveTabChange?.(activeTab);
  }, [activeTab, onActiveTabChange]);

  if (!selectedClassroom) {
    return (
      <div
        data-testid="classrooms-empty-state"
        className="bg-white border border-slate-200 rounded-lg p-6 shadow-sm"
      >
        <h2 className="text-2xl font-bold text-slate-900 mb-1">{t('classrooms.empty.title')}</h2>
        <p className="text-slate-500 text-sm">
          {admin ? t('classrooms.empty.adminBody') : t('classrooms.empty.userBody')}
        </p>
        {admin && (
          <button
            onClick={onOpenNewModal}
            className="mt-6 bg-blue-600 hover:bg-blue-700 text-white px-4 py-2 rounded-lg text-sm inline-flex items-center gap-2 transition-colors shadow-sm font-medium touch:min-h-11"
          >
            <Plus size={16} /> {t('classrooms.empty.create')}
          </button>
        )}
      </div>
    );
  }

  const tabs = [
    { id: 'settings', label: t('classrooms.tabs.settings'), icon: <Cog size={16} /> },
    {
      id: 'machines',
      label: t('classrooms.tabs.machines'),
      count: selectedClassroom.computerCount,
      icon: <Monitor size={16} />,
    },
    {
      id: 'schedule',
      label: t('classrooms.tabs.schedule'),
      count: schedules.length + sortedOneOffSchedules.length,
      icon: <Clock size={16} />,
    },
    ...(hasAppsTab
      ? [
          {
            id: 'apps',
            label: t('classrooms.tabs.apps'),
            ...(classroomAppsPendingCount ? { count: classroomAppsPendingCount } : {}),
            icon: <AppWindow size={16} />,
          },
        ]
      : []),
  ];

  return (
    <div className="flex min-h-0 flex-1 flex-col">
      <Tabs
        tabs={tabs}
        activeTab={activeTab}
        onChange={(next) => setActiveTab(next as ClassroomDetailTab)}
        ariaLabel={t('classrooms.tabs.ariaLabel')}
        getTabId={(id) => `classroom-detail-tab-${id}`}
        getPanelId={(id) => `classroom-detail-panel-${id}`}
      />
      <div className="min-h-0 flex-1">
        <section
          id="classroom-detail-panel-settings"
          role="tabpanel"
          aria-labelledby="classroom-detail-tab-settings"
          hidden={activeTab !== 'settings'}
          className="h-full min-h-0 xl:overflow-y-auto custom-scrollbar"
        >
          <ClassroomConfigCard
            admin={admin}
            canDelete={canDeleteClassroom ?? admin}
            allowedGroups={allowedGroups}
            classroomConfigError={classroomConfigError}
            activeGroupSelectValue={activeGroupSelectValue}
            defaultGroupSelectValue={defaultGroupSelectValue}
            classroom={selectedClassroom}
            classroomSource={selectedClassroomSource}
            groupById={groupById}
            vmInternetSummary={vmInternetSummary}
            exclusiveAccessCard={exclusiveAccessCard}
            onOpenDeleteDialog={onOpenDeleteDialog}
            onRequestActiveGroupChange={onRequestActiveGroupChange}
            onDefaultGroupChange={onDefaultGroupChange}
            onCaptivePortalDomainsChange={onCaptivePortalDomainsChange}
          />
        </section>

        <section
          id="classroom-detail-panel-machines"
          role="tabpanel"
          aria-labelledby="classroom-detail-tab-machines"
          hidden={activeTab !== 'machines'}
          className="h-full min-h-0 xl:overflow-y-auto custom-scrollbar"
        >
          <ClassroomMachinesCard
            key={dialogResetKey}
            admin={admin}
            classroom={selectedClassroom}
            enrollmentPinPanel={enrollmentPinPanel}
            groups={allowedGroups as GroupLike[]}
            hasActiveSchedule={activeSchedule !== null}
            exemptionByMachineId={exemptionByMachineId}
            exemptionMutating={exemptionMutating}
            exemptionsError={exemptionsError}
            loadingExemptions={loadingExemptions}
            enrollModalLoadingToken={enrollModalLoadingToken}
            onOpenEnrollModal={onOpenEnrollModal}
            onCreateExemption={onCreateExemption}
            onCreateOperationalExemption={onCreateOperationalExemption}
            onDeleteExemption={onDeleteExemption}
            onRequestDecommission={onRequestDecommission}
            onCancelDecommission={onCancelDecommission}
            onForgetMachine={onForgetMachine}
            removalMutating={removalMutating}
          />
        </section>

        <section
          id="classroom-detail-panel-schedule"
          role="tabpanel"
          aria-labelledby="classroom-detail-tab-schedule"
          hidden={activeTab !== 'schedule'}
          className="h-full min-h-0 xl:overflow-hidden"
        >
          <ClassroomScheduleCard
            admin={admin}
            calendarGroupsForDisplay={calendarGroupsForDisplay}
            groupById={groupById}
            schedules={schedules}
            sortedOneOffSchedules={sortedOneOffSchedules}
            loadingSchedules={loadingSchedules}
            scheduleError={scheduleError}
            onOpenScheduleCreate={onOpenScheduleCreate}
            onOpenScheduleEdit={onOpenScheduleEdit}
            onRequestScheduleDelete={onRequestScheduleDelete}
            onOpenOneOffScheduleCreate={onOpenOneOffScheduleCreate}
            onOpenOneOffScheduleEdit={onOpenOneOffScheduleEdit}
            onRequestOneOffScheduleDelete={onRequestOneOffScheduleDelete}
            fillAvailable={activeTab === 'schedule'}
          />
        </section>

        {hasAppsTab ? (
          <section
            id="classroom-detail-panel-apps"
            role="tabpanel"
            aria-labelledby="classroom-detail-tab-apps"
            hidden={activeTab !== 'apps'}
            className="h-full min-h-0 xl:overflow-y-auto custom-scrollbar"
          >
            {classroomAppsCard}
          </section>
        ) : null}
      </div>
    </div>
  );
}
