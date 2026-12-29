import React from 'react';
import { DashboardAttentionList } from '../components/dashboard/DashboardAttentionList';
import { DashboardClassroomList } from '../components/dashboard/DashboardClassroomList';
import { DashboardStatusHeader } from '../components/dashboard/DashboardStatusHeader';
import { useDashboardViewModel } from '../hooks/useDashboardViewModel';

interface DashboardProps {
  /**
   * Still accepted so wrappers compiled against the previous surface keep
   * building, but it no longer has any effect.
   */
  onNavigateToRules?: (group: { id: string; name: string }) => void;
  onNavigateToClassroom?: (
    classroom: { id: string; name: string },
    tab?: 'machines' | 'apps'
  ) => void;
  /** Still accepted so wrappers compiled against the previous surface keep building, with no effect. */
  onNavigateToGroups?: () => void;
  onNavigateToDomainRequests?: (options?: { scope: 'all' }) => void;
}

const Dashboard: React.FC<DashboardProps> = ({
  onNavigateToClassroom,
  onNavigateToDomainRequests,
}) => {
  const {
    loading,
    overview,
    failedSources,
    complete,
    lastChecked,
    hasClassroomData,
    now,
    refresh,
  } = useDashboardViewModel();

  return (
    <div className="space-y-4">
      <DashboardStatusHeader
        loading={loading}
        overview={overview}
        failedSources={failedSources}
        complete={complete}
        lastChecked={lastChecked}
        onRetry={() => {
          void refresh();
        }}
      />

      {!loading && (
        <>
          <DashboardAttentionList
            notices={overview.notices}
            onNavigateToClassroom={onNavigateToClassroom}
            onNavigateToDomainRequests={onNavigateToDomainRequests}
          />
          <DashboardClassroomList
            rows={overview.rows}
            hasClassroomData={hasClassroomData}
            classroomsFailed={failedSources.includes('classrooms')}
            now={now}
            onNavigateToClassroom={onNavigateToClassroom}
          />
        </>
      )}
    </div>
  );
};

export default Dashboard;
