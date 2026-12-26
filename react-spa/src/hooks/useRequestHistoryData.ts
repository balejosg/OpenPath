import { useMutation, useQuery, useQueryClient } from '@tanstack/react-query';
import type { DomainRequest } from '@openpath/api';
import type {
  ApprovalDuration,
  RequestAccessUndo,
  RevokeAccessMode,
} from '@openpath/shared/schemas';
import { trpc } from '../lib/trpc';
import { useDomainRequestGroups, type ApproveDomainRequestInput } from './useDomainRequestsData';

const EMPTY_REQUESTS: DomainRequest[] = [];

/** Reviewed requests and the actions on them. Loaded only while the history is on screen. */
export function useRequestHistoryData() {
  const queryClient = useQueryClient();

  // Avoid keeping Node test processes alive via refetch intervals.
  const shouldPoll = import.meta.env.MODE !== 'test';

  const historyQuery = useQuery({
    queryKey: ['domain-requests', 'requests', 'history'],
    queryFn: async () => {
      const requests = await trpc.requests.list.query({});
      return requests.filter((request) => request.status !== 'pending');
    },
    refetchInterval: shouldPoll ? 30000 : false,
    refetchOnWindowFocus: 'always',
  });
  const groupsQuery = useDomainRequestGroups();

  // Also after a failure: a rejected action usually means the list is out of date.
  const onSettled = () => {
    void queryClient.invalidateQueries({ queryKey: ['domain-requests', 'requests'] });
  };

  const allow = useMutation({
    mutationFn: (input: ApproveDomainRequestInput) => trpc.requests.allow.mutate(input),
    onSettled,
  });
  const setDuration = useMutation({
    mutationFn: (input: { id: string; duration: ApprovalDuration }) =>
      trpc.requests.setDuration.mutate(input),
    onSettled,
  });
  const revoke = useMutation({
    mutationFn: (input: { id: string; mode: RevokeAccessMode }) =>
      trpc.requests.revoke.mutate(input),
    onSettled,
  });
  const restore = useMutation({
    mutationFn: (input: { id: string; undo: RequestAccessUndo }) =>
      trpc.requests.restore.mutate(input),
    onSettled,
  });
  const clearHistory = useMutation({
    mutationFn: (input: { ids: string[] }) => trpc.requests.clearHistory.mutate(input),
    onSettled,
  });

  return {
    requests: historyQuery.data ?? EMPTY_REQUESTS,
    /** True only until the first answer, so background refetches keep the list on screen. */
    loading: historyQuery.status === 'pending',
    failed: historyQuery.status === 'error',
    retry: () => void historyQuery.refetch(),
    groups: groupsQuery.data ?? [],
    allowRequest: allow.mutateAsync,
    setRequestDuration: setDuration.mutateAsync,
    revokeAccess: revoke.mutateAsync,
    restoreAccess: restore.mutateAsync,
    clearRequests: clearHistory.mutateAsync,
    actionsLoading: [allow, setDuration, revoke, clearHistory].some(
      (mutation) => mutation.status === 'pending'
    ),
  };
}
