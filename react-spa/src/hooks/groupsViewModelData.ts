import { useMemo } from 'react';
import { useQuery } from '@tanstack/react-query';
import type { GroupVisibility } from '@openpath/shared';
import { trpc } from '../lib/trpc';
import { isOwnGroup } from '../lib/groups';
import { useAllowedGroups } from './useAllowedGroups';
import type { GroupsActiveView, GroupCardViewModel, LibraryGroup } from './groupsViewModel.types';

export function useGroupsViewModelData(activeView: GroupsActiveView, admin: boolean) {
  const {
    groups: allowedGroups,
    ownGroups: allowedOwnGroups,
    currentUserId,
    groupById: allowedGroupById,
    isLoading,
    error: groupsQueryError,
    refetch: refetchGroups,
  } = useAllowedGroups();

  const ownGroups = allowedOwnGroups;
  const libraryQuery = useQuery({
    queryKey: ['groups.libraryList'],
    queryFn: () => trpc.groups.libraryList.query(),
    enabled: activeView === 'library',
  });

  const libraryGroups: LibraryGroup[] = (libraryQuery.data ?? []) as LibraryGroup[];
  const libraryLoading =
    libraryQuery.status === 'pending' || libraryQuery.fetchStatus === 'fetching';
  const libraryError = libraryQuery.error ? 'Unable to load library' : null;
  const visibleGroups =
    activeView === 'library'
      ? libraryGroups
      : activeView === 'all'
        ? allowedGroups
        : admin
          ? ownGroups
          : allowedGroups;

  const groups = useMemo<GroupCardViewModel[]>(() => {
    return visibleGroups.map((group) => {
      const status: 'Active' | 'Inactive' = group.enabled ? 'Active' : 'Inactive';
      const ownership = group as {
        ownerUserId?: string | null;
        ownerName?: string | null;
      };

      return {
        id: group.id,
        name: group.name,
        displayName: group.displayName || group.name,
        description: group.displayName || group.name,
        domainCount: group.whitelistCount + group.blockedSubdomainCount + group.blockedPathCount,
        status,
        visibility: (group.visibility as GroupVisibility | undefined) ?? 'private',
        isOwn: activeView !== 'library' && isOwnGroup(ownership, currentUserId),
        ownerName: ownership.ownerName ?? null,
      };
    });
  }, [visibleGroups, activeView, currentUserId]);

  const loading = activeView === 'library' ? libraryLoading : isLoading;
  const error =
    activeView === 'library' ? libraryError : groupsQueryError ? 'Unable to load groups' : null;

  const refetchActiveView = async () => {
    if (activeView === 'library') {
      await libraryQuery.refetch();
      return;
    }

    await refetchGroups();
  };

  return {
    groups,
    loading,
    isLoading,
    error,
    refetchActiveView,
    allowedGroups,
    allowedGroupById,
    ownGroups,
    currentUserId,
    myGroupCount: admin ? ownGroups.length : allowedGroups.length,
    allGroupCount: allowedGroups.length,
    libraryGroups,
    refetchGroups,
    groupsQueryError,
  };
}
