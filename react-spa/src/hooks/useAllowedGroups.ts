import { useMemo } from 'react';
import { useQuery } from '@tanstack/react-query';
import { trpc } from '../lib/trpc';
import { getCurrentUser } from '../lib/auth';
import { getGroupLabel, isGroupEnabledLike, partitionGroupsByOwnership } from '../lib/groups';
import { toQuerySourceState } from '../lib/query-source-state';

type GroupsListOutput = Awaited<ReturnType<typeof trpc.groups.list.query>>;
type AllowedGroup = GroupsListOutput[number];

const EMPTY_GROUPS: GroupsListOutput = [];

export interface AllowedGroupOption {
  value: string;
  label: string;
}

function isGroupEnabled(group: AllowedGroup): boolean {
  const maybe = group as AllowedGroup & {
    enabled?: boolean | number | null;
    status?: string | null;
  };
  return isGroupEnabledLike(maybe);
}

export function useAllowedGroups(hookOptions?: { refetchOnWindowFocus?: boolean }) {
  const query = useQuery({
    queryKey: ['groups.list'],
    queryFn: () => trpc.groups.list.query(),
    ...(hookOptions?.refetchOnWindowFocus !== undefined
      ? { refetchOnWindowFocus: hookOptions.refetchOnWindowFocus }
      : {}),
  });

  const groups = query.data ?? EMPTY_GROUPS;
  const currentUserId = getCurrentUser()?.id ?? null;

  const groupById = useMemo(() => {
    return new Map<string, AllowedGroup>(groups.map((g) => [g.id, g] as const));
  }, [groups]);

  const { ownGroups, otherGroups } = useMemo(
    () => partitionGroupsByOwnership(groups, currentUserId),
    [groups, currentUserId]
  );

  const ownGroupIds = useMemo(
    () => new Set<string>(ownGroups.map((group) => group.id)),
    [ownGroups]
  );

  const options = useMemo<AllowedGroupOption[]>(() => {
    return groups.filter(isGroupEnabled).map((g) => ({
      value: g.id,
      label: getGroupLabel(g),
    }));
  }, [groups]);

  const error = query.error ? query.error.message : null;
  const isLoading = query.status === 'pending' || query.fetchStatus === 'fetching';

  return {
    groups,
    groupById,
    options,
    currentUserId,
    ownGroups,
    otherGroups,
    ownGroupIds,
    isLoading,
    error,
    source: toQuerySourceState(query),
    refetch: query.refetch,
  };
}
