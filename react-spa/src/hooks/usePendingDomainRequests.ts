import { useQuery } from '@tanstack/react-query';
import type { DomainRequest } from '@openpath/api';
import type { ClassroomAppRequest } from '@openpath/shared';
import { trpc } from '../lib/trpc';

const EMPTY_REQUESTS: DomainRequest[] = [];
const EMPTY_APP_REQUESTS: ClassroomAppRequest[] = [];

export const PENDING_DOMAIN_REQUESTS_QUERY_KEY = [
  'domain-requests',
  'requests',
  'pending',
  'own',
] as const;

export const PENDING_CLASSROOM_APP_REQUESTS_QUERY_KEY = [
  'classroom-apps',
  'requests',
  'pending',
] as const;

/**
 * Pending domain requests for the current user's own groups (server-scoped).
 *
 * Uses a suffix of ['domain-requests', 'requests'] so approving, rejecting or
 * deleting a request still refreshes the bell, without colliding with the full
 * pending query in useDomainRequestsData.
 */
interface ClassroomAppRequestsApi {
  listAppRequests?: {
    query: (input: { status: 'pending'; scope: 'own' }) => Promise<ClassroomAppRequest[]>;
  };
}

function listPendingAppRequests(): Promise<ClassroomAppRequest[]> {
  const classrooms = (trpc as unknown as { classrooms?: ClassroomAppRequestsApi }).classrooms;
  if (classrooms?.listAppRequests?.query) {
    return classrooms.listAppRequests.query({ status: 'pending', scope: 'own' });
  }
  return Promise.resolve(EMPTY_APP_REQUESTS);
}

export interface PendingDomainRequestsResult {
  requests: DomainRequest[];
  appRequests?: ClassroomAppRequest[];
  count: number;
  loading: boolean;
}

export function usePendingDomainRequests(enabled: boolean): PendingDomainRequestsResult {
  // Avoid keeping Node test processes alive via refetch intervals.
  const shouldPoll = import.meta.env.MODE !== 'test';

  const query = useQuery({
    queryKey: PENDING_DOMAIN_REQUESTS_QUERY_KEY,
    queryFn: () => trpc.requests.list.query({ status: 'pending', scope: 'own' }),
    enabled,
    refetchInterval: enabled && shouldPoll ? 30000 : false,
    refetchOnWindowFocus: enabled,
  });

  const appQuery = useQuery({
    queryKey: PENDING_CLASSROOM_APP_REQUESTS_QUERY_KEY,
    queryFn: listPendingAppRequests,
    enabled,
    refetchInterval: enabled && shouldPoll ? 30000 : false,
    refetchOnWindowFocus: enabled,
  });

  const requests = enabled ? (query.data ?? EMPTY_REQUESTS) : EMPTY_REQUESTS;
  const appRequests = enabled ? (appQuery.data ?? EMPTY_APP_REQUESTS) : EMPTY_APP_REQUESTS;

  return {
    requests,
    appRequests,
    count: requests.length + appRequests.length,
    loading: enabled && (query.status === 'pending' || appQuery.status === 'pending'),
  };
}
