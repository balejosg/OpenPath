import React from 'react';
import {
  Folder,
  CheckCircle,
  Ban,
  Shield,
  AlertCircle,
  Loader2,
  ShieldCheck,
  ShieldOff,
  Inbox,
} from 'lucide-react';
import { GroupLabel } from '../components/groups/GroupLabel';
import { DashboardQuickAccessSection } from '../components/dashboard/DashboardQuickAccessSection';
import { useDashboardViewModel } from '../hooks/useDashboardViewModel';
import { useOpenPathI18n } from '../i18n/product-i18n';

interface StatCardColor {
  bg: string;
  text: string;
  badgeBg: string;
  badgeText: string;
}

interface StatCardProps {
  title: string;
  value: string;
  icon: React.ReactNode;
  color: StatCardColor;
  subtext: string;
  loading: boolean;
  onClick?: () => void;
}

interface DashboardProps {
  onNavigateToRules?: (group: { id: string; name: string }) => void;
  onNavigateToClassroom?: (classroom: { id: string; name: string }) => void;
  onNavigateToGroups?: () => void;
  onNavigateToDomainRequests?: () => void;
}

const StatCard = ({ title, value, icon, color, subtext, loading, onClick }: StatCardProps) => {
  const className =
    'block w-full text-left bg-white border border-slate-200 rounded-lg p-5 shadow-sm transition-shadow';
  const content = (
    <>
      <div className="flex justify-between items-start mb-4">
        <div className={`p-2 rounded-lg ${color.bg} ${color.text}`}>{icon}</div>
        {loading ? (
          <span aria-hidden="true" className="h-6 w-20 animate-pulse rounded-full bg-slate-100" />
        ) : (
          <span
            className={`text-xs font-medium px-2 py-1 rounded-full ${color.badgeBg} ${color.badgeText}`}
          >
            {subtext}
          </span>
        )}
      </div>
      <div>
        {loading ? (
          <div
            data-testid="stat-value-skeleton"
            aria-hidden="true"
            className="mb-1 h-7 w-12 animate-pulse rounded bg-slate-200"
          />
        ) : (
          <h3 className="text-2xl font-bold text-slate-800">{value}</h3>
        )}
        <p className="text-slate-500 text-sm font-medium">{title}</p>
      </div>
    </>
  );

  return onClick ? (
    <button
      type="button"
      onClick={onClick}
      className={`${className} hover:shadow-md hover:border-blue-300 focus-visible:outline-none focus-visible:ring-2 focus-visible:ring-blue-500`}
    >
      {content}
    </button>
  ) : (
    <div className={className}>{content}</div>
  );
};

const Dashboard: React.FC<DashboardProps> = ({
  onNavigateToRules,
  onNavigateToClassroom,
  onNavigateToGroups,
  onNavigateToDomainRequests,
}) => {
  const { locale, t } = useOpenPathI18n();
  const {
    loading,
    error,
    stats,
    systemStatus,
    classrooms,
    classroomsLoading,
    classroomsError,
    groups,
    groupsLoading,
    groupsError,
    sortBy,
    setSortBy,
    showSortDropdown,
    setShowSortDropdown,
    sortedGroups,
    hasMoreGroups,
    activeGroupsByClassroom,
  } = useDashboardViewModel();

  return (
    <div className="space-y-6">
      {/* Welcome Banner */}
      <div className="bg-white border border-slate-200 rounded-lg p-6 shadow-sm flex flex-col sm:flex-row sm:items-start sm:justify-between gap-4">
        <div className="min-w-0">
          <h2
            className="text-xl font-semibold text-slate-800 flex items-center gap-2"
            data-testid="dashboard-system-status"
          >
            {loading ? (
              <>
                <Loader2 size={20} className="animate-spin text-slate-400" />
                {t('dashboard.status.checking')}
              </>
            ) : !systemStatus ? (
              <>
                <AlertCircle size={20} className="text-slate-500" />
                {t('dashboard.status.unavailable')}
              </>
            ) : systemStatus.activeGroups > 0 ? (
              <>
                <ShieldCheck size={20} className="text-green-600" />
                {t('dashboard.status.secure')}
              </>
            ) : (
              <>
                <ShieldOff size={20} className="text-amber-600" />
                {t('dashboard.status.noGroups')}
              </>
            )}
          </h2>
          <p className="text-slate-500 text-sm mt-1">
            {loading
              ? t('dashboard.status.loadingInfo')
              : !systemStatus
                ? t('dashboard.status.unable')
                : systemStatus.activeGroups > 0
                  ? t('dashboard.status.enabledGroups', { count: systemStatus.activeGroups })
                  : t('dashboard.status.noGroupsBody')}
            {systemStatus?.lastChecked && !loading && (
              <span className="ml-1">
                {t('dashboard.status.lastCheck', {
                  time: systemStatus.lastChecked.toLocaleTimeString(locale),
                })}
              </span>
            )}
          </p>
        </div>

        <div className="w-full sm:w-[340px] bg-slate-50 border border-slate-200 rounded-lg p-4">
          <div className="flex items-center justify-between">
            <p className="text-xs font-semibold text-slate-600 uppercase tracking-wider">
              {t('dashboard.activeGroupByClassroom')}
            </p>
            <Shield className="text-slate-400 w-4 h-4" />
          </div>

          {classroomsLoading ? (
            <div className="flex items-center gap-2 mt-3 text-sm text-slate-500">
              <Loader2 size={14} className="animate-spin text-slate-400" />
              {t('dashboard.classrooms.loading')}
            </div>
          ) : classroomsError ? (
            <p className="mt-3 text-sm text-red-600">{classroomsError}</p>
          ) : activeGroupsByClassroom.length === 0 ? (
            <p className="mt-3 text-sm text-slate-500">
              {classrooms.length === 0
                ? t('dashboard.classrooms.noneConfigured')
                : t('dashboard.classrooms.noneAssigned')}
            </p>
          ) : (
            <ul className="mt-3 space-y-2 max-h-36 overflow-y-auto pr-1 custom-scrollbar">
              {activeGroupsByClassroom.map((row) => {
                const rowContent = (
                  <>
                    <span className="min-w-0 text-sm text-slate-700 [overflow-wrap:anywhere]">
                      {row.classroomName}
                    </span>
                    <GroupLabel
                      className="min-w-0 text-xs [overflow-wrap:anywhere]"
                      groupId={row.groupId}
                      group={row.group}
                      source={row.source}
                      revealUnknownId
                      showSourceTag={row.source !== 'none'}
                      showInactiveTag
                    />
                  </>
                );

                return (
                  <li key={row.classroomId}>
                    {onNavigateToClassroom ? (
                      <button
                        type="button"
                        className="flex w-full flex-wrap items-center justify-between gap-x-3 gap-y-1 rounded-md px-2 py-1.5 text-left transition-colors hover:bg-white"
                        data-testid={`dashboard-classroom-${row.classroomId}`}
                        onClick={() =>
                          onNavigateToClassroom({
                            id: row.classroomId,
                            name: row.classroomName,
                          })
                        }
                      >
                        {rowContent}
                      </button>
                    ) : (
                      <div className="flex flex-wrap items-center justify-between gap-x-3 gap-y-1 px-2 py-1.5">
                        {rowContent}
                      </div>
                    )}
                  </li>
                );
              })}
            </ul>
          )}
        </div>
      </div>

      {/* Stats Grid */}
      <div className="grid grid-cols-1 md:grid-cols-2 lg:grid-cols-4 gap-6">
        <StatCard
          title={t('dashboard.stats.activeGroups')}
          value={String(stats?.groupCount ?? 0)}
          loading={loading}
          onClick={onNavigateToGroups}
          icon={<Folder size={20} />}
          color={{
            bg: 'bg-blue-50',
            text: 'text-blue-600',
            badgeBg: 'bg-blue-50',
            badgeText: 'text-blue-700',
          }}
          subtext={t('dashboard.stats.total')}
        />
        <StatCard
          title={t('dashboard.stats.allowedDomains')}
          value={String(stats?.whitelistCount ?? 0)}
          loading={loading}
          onClick={onNavigateToGroups}
          icon={<CheckCircle size={20} />}
          color={{
            bg: 'bg-emerald-50',
            text: 'text-emerald-600',
            badgeBg: 'bg-emerald-50',
            badgeText: 'text-emerald-700',
          }}
          subtext={t('dashboard.stats.whitelist')}
        />
        <StatCard
          title={t('dashboard.stats.blockedSites')}
          value={String(stats?.blockedCount ?? 0)}
          loading={loading}
          onClick={onNavigateToGroups}
          icon={<Ban size={20} />}
          color={{
            bg: 'bg-slate-100',
            text: 'text-slate-600',
            badgeBg: 'bg-slate-100',
            badgeText: 'text-slate-600',
          }}
          subtext={t('dashboard.stats.security')}
        />
        <StatCard
          title={t('dashboard.stats.pendingRequests')}
          value={String(stats?.pendingRequests ?? 0)}
          loading={loading}
          onClick={onNavigateToDomainRequests}
          icon={<Inbox size={20} />}
          color={{
            bg: 'bg-amber-50',
            text: 'text-amber-600',
            badgeBg: 'bg-amber-50',
            badgeText: 'text-amber-700',
          }}
          subtext={
            stats?.pendingRequests
              ? t('dashboard.stats.needsAttention')
              : t('dashboard.stats.nonePending')
          }
        />
      </div>

      {/* Error message if stats failed to load */}
      {error && (
        <div className="bg-red-50 border border-red-200 rounded-lg p-4 text-red-700 text-sm">
          {error}
        </div>
      )}

      {/* Quick Access Section */}
      {onNavigateToRules && (
        <DashboardQuickAccessSection
          groups={groups}
          groupsLoading={groupsLoading}
          groupsError={groupsError}
          sortedGroups={sortedGroups}
          sortBy={sortBy}
          showSortDropdown={showSortDropdown}
          setSortBy={setSortBy}
          setShowSortDropdown={setShowSortDropdown}
          hasMoreGroups={hasMoreGroups}
          onNavigateToRules={onNavigateToRules}
        />
      )}
    </div>
  );
};

export default Dashboard;
