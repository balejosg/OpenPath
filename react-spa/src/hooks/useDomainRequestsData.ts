import { useMutation, useQuery, useQueryClient } from '@tanstack/react-query';
import type { DomainRequest } from '@openpath/api';
import type { ApprovalDuration, ApprovalScope } from '@openpath/shared/schemas';
import { trpc } from '../lib/trpc';

export interface DomainRequestGroup {
  id: string;
  name: string;
  path: string;
  ownerUserId?: string | null;
  ownerName?: string | null;
}

export interface ApproveDomainRequestInput {
  id: string;
  scope: ApprovalScope;
  unblock: boolean;
  duration: ApprovalDuration;
}

const EMPTY_REQUESTS: DomainRequest[] = [];
const EMPTY_GROUPS: DomainRequestGroup[] = [];

export function useDomainRequestGroups() {
  return useQuery({
    queryKey: ['domain-requests', 'groups'],
    queryFn: () => trpc.requests.listGroups.query(),
    staleTime: 60 * 1000,
    refetchOnWindowFocus: 'always',
  });
}

/** Requests waiting for review, and the review actions on them. */
export function useDomainRequestsData() {
  const queryClient = useQueryClient();

  // Avoid keeping Node test processes alive via refetch intervals.
  const shouldPoll = import.meta.env.MODE !== 'test';

  const requestsQuery = useQuery({
    queryKey: ['domain-requests', 'requests', 'pending'],
    queryFn: () => trpc.requests.list.query({ status: 'pending' }),
    refetchInterval: shouldPoll ? 10000 : false,
    refetchOnWindowFocus: 'always',
  });

  const groupsQuery = useDomainRequestGroups();

  const invalidateRequests = () =>
    queryClient.invalidateQueries({ queryKey: ['domain-requests', 'requests'] });

  const approveMutation = useMutation({
    mutationFn: async (input: ApproveDomainRequestInput) => {
      return await trpc.requests.approve.mutate(input);
    },
    onSuccess: () => {
      void invalidateRequests();
    },
  });

  const rejectMutation = useMutation({
    mutationFn: async (input: { id: string; reason?: string }) => {
      return await trpc.requests.reject.mutate(input);
    },
    onSuccess: () => {
      void invalidateRequests();
    },
  });

  const deleteMutation = useMutation({
    mutationFn: async (id: string) => {
      return await trpc.requests.delete.mutate({ id });
    },
    onSuccess: () => {
      void invalidateRequests();
    },
  });

  const loading = requestsQuery.status === 'pending' || groupsQuery.status === 'pending';
  const fetching =
    requestsQuery.fetchStatus === 'fetching' || groupsQuery.fetchStatus === 'fetching';
  const hasError = requestsQuery.status === 'error' || groupsQuery.status === 'error';

  return {
    requests: requestsQuery.data ?? EMPTY_REQUESTS,
    groups: groupsQuery.data ?? EMPTY_GROUPS,
    loading,
    fetching,
    error: hasError ? 'Unable to load requests' : null,
    invalidateRequests,
    approveRequest: approveMutation.mutateAsync,
    rejectRequest: rejectMutation.mutateAsync,
    deleteRequest: deleteMutation.mutateAsync,
    actionsLoading:
      approveMutation.status === 'pending' ||
      rejectMutation.status === 'pending' ||
      deleteMutation.status === 'pending',
  };
}
