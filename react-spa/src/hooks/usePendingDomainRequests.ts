import { useQuery } from '@tanstack/react-query';
import type { DomainRequest } from '@openpath/api';
import { trpc } from '../lib/trpc';

const EMPTY_REQUESTS: DomainRequest[] = [];

/**
 * Pending domain requests visible to the current user (server-scoped by group access).
 *
 * Shares its query key with the pending query in useDomainRequestsData, so approving,
 * rejecting or deleting a request (which invalidates ['domain-requests', 'requests'])
 * refreshes every consumer, including the header notification bell.
 */
export function usePendingDomainRequests(enabled: boolean) {
  // Avoid keeping Node test processes alive via refetch intervals.
  const shouldPoll = import.meta.env.MODE !== 'test';

  const query = useQuery({
    queryKey: ['domain-requests', 'requests', 'pending'],
    queryFn: () => trpc.requests.list.query({ status: 'pending' }),
    enabled,
    refetchInterval: enabled && shouldPoll ? 30000 : false,
    refetchOnWindowFocus: enabled,
  });

  const requests = enabled ? (query.data ?? EMPTY_REQUESTS) : EMPTY_REQUESTS;

  return {
    requests,
    count: requests.length,
    loading: enabled && query.status === 'pending',
  };
}
