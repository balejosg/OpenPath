import { useCallback, useEffect, useMemo, useRef } from 'react';
import { useQuery } from '@tanstack/react-query';
import { buildClassroomOverview, type ClassroomOverview } from '../lib/classroom-overview';
import { reportError } from '../lib/reportError';
import { toQuerySourceState, type QuerySourceState } from '../lib/query-source-state';
import { trpc } from '../lib/trpc';
import { useOpenPathI18n } from '../i18n/product-i18n';
import { useClassroomListModelsQuery } from './useClassroomsList';
import { useAllowedGroups } from './useAllowedGroups';
import { PENDING_CLASSROOM_APP_REQUESTS_QUERY_KEY } from './usePendingDomainRequests';
import { useIntervalRefetch, useRefetchOnFocus } from './useLiveRefetch';

export type DashboardSourceId = 'classrooms' | 'groups' | 'pageRequests' | 'appRequests';

const DASHBOARD_SOURCE_IDS: readonly DashboardSourceId[] = [
  'classrooms',
  'groups',
  'pageRequests',
  'appRequests',
];

const PAGE_REQUESTS_STATS_QUERY_KEY = ['domain-requests', 'requests', 'stats'] as const;
const DASHBOARD_APP_REQUESTS_QUERY_KEY = [
  ...PENDING_CLASSROOM_APP_REQUESTS_QUERY_KEY,
  'all',
] as const;

export interface UseDashboardViewModelOptions {
  poll?: boolean;
}

export function useDashboardViewModel(options?: UseDashboardViewModelOptions) {
  const { locale } = useOpenPathI18n();
  const shouldPoll = options?.poll ?? import.meta.env.MODE !== 'test';

  const classroomsQuery = useClassroomListModelsQuery({
    refetchIntervalMs: false,
    refetchOnWindowFocus: false,
  });
  const groupsQuery = useAllowedGroups({ refetchOnWindowFocus: false });
  const pageRequestsQuery = useQuery({
    queryKey: PAGE_REQUESTS_STATS_QUERY_KEY,
    queryFn: () => trpc.requests.stats.query(),
    refetchInterval: false,
    refetchOnWindowFocus: false,
  });
  const appRequestsQuery = useQuery({
    queryKey: DASHBOARD_APP_REQUESTS_QUERY_KEY,
    queryFn: () => trpc.classrooms.listAppRequests.query({ status: 'pending', scope: 'all' }),
    refetchInterval: false,
    refetchOnWindowFocus: false,
  });

  const groupsError = groupsQuery.error;
  const pageRequestsError = pageRequestsQuery.error;
  const appRequestsError = appRequestsQuery.error;

  useEffect(() => {
    if (groupsError) reportError('Failed to fetch groups:', groupsError);
  }, [groupsError]);

  useEffect(() => {
    if (pageRequestsError) {
      reportError('Failed to fetch page request statistics:', pageRequestsError);
    }
  }, [pageRequestsError]);

  useEffect(() => {
    if (appRequestsError) {
      reportError('Failed to fetch application requests:', appRequestsError);
    }
  }, [appRequestsError]);

  const sources: Record<DashboardSourceId, QuerySourceState> = {
    classrooms: classroomsQuery.source,
    groups: groupsQuery.source,
    pageRequests: toQuerySourceState(pageRequestsQuery),
    appRequests: toQuerySourceState(appRequestsQuery),
  };
  const failedSources = DASHBOARD_SOURCE_IDS.filter((id) => sources[id].failed);
  const loading = DASHBOARD_SOURCE_IDS.some((id) => !sources[id].settled);

  const latestUpdate = Math.max(
    sources.classrooms.updatedAt ?? 0,
    sources.groups.updatedAt ?? 0,
    sources.pageRequests.updatedAt ?? 0,
    sources.appRequests.updatedAt ?? 0
  );
  const now = useMemo(() => Date.now(), [latestUpdate]);

  const hasClassroomData = classroomsQuery.hasData;
  const classroomsData = hasClassroomData ? classroomsQuery.data : null;
  const groupsData = sources.groups.updatedAt !== null ? groupsQuery.groups : null;
  const pendingPageRequests = pageRequestsQuery.data?.pending ?? null;
  const appRequests = appRequestsQuery.data ?? null;

  const overview = useMemo<ClassroomOverview>(
    () =>
      buildClassroomOverview({
        classrooms: classroomsData,
        groups: groupsData,
        pendingPageRequests,
        appRequests,
        now,
        locale,
      }),
    [classroomsData, groupsData, pendingPageRequests, appRequests, now, locale]
  );

  const complete =
    failedSources.length === 0 &&
    overview.unverifiedGroupCount === 0 &&
    overview.orphanAppRequestCount === 0;

  const updatedTimes = DASHBOARD_SOURCE_IDS.map((id) => sources[id].updatedAt).filter(
    (value): value is number => value !== null
  );
  const lastChecked = updatedTimes.length > 0 ? Math.min(...updatedTimes) : null;

  const refetchRef = useRef({
    classrooms: classroomsQuery.refetchClassrooms,
    groups: groupsQuery.refetch,
    pageRequests: pageRequestsQuery.refetch,
    appRequests: appRequestsQuery.refetch,
  });
  refetchRef.current = {
    classrooms: classroomsQuery.refetchClassrooms,
    groups: groupsQuery.refetch,
    pageRequests: pageRequestsQuery.refetch,
    appRequests: appRequestsQuery.refetch,
  };

  const refresh = useCallback(async () => {
    const refetch = refetchRef.current;
    await Promise.allSettled([
      refetch.classrooms({ cancelRefetch: false }),
      refetch.groups({ cancelRefetch: false }),
      refetch.pageRequests({ cancelRefetch: false }),
      refetch.appRequests({ cancelRefetch: false }),
    ]);
  }, []);

  const refreshIfVisible = useCallback(() => {
    if (typeof document !== 'undefined' && document.visibilityState === 'hidden') {
      return Promise.resolve();
    }
    return refresh();
  }, [refresh]);

  useEffect(() => {
    void refresh();
  }, [refresh]);

  useIntervalRefetch(refreshIfVisible, 30000, { enabled: shouldPoll });
  useRefetchOnFocus(refreshIfVisible);

  return {
    loading,
    overview,
    failedSources,
    complete,
    lastChecked,
    hasClassroomData,
    now,
    refresh,
  };
}
