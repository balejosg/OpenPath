import { useCallback, useEffect, useMemo, useState } from 'react';
import type { DomainRequest } from '@openpath/api';
import type { DomainRequestGroup } from './useDomainRequestsData';

export type ScopeFilter = 'my' | 'all';

interface UseAdminGroupScopeOptions {
  groups: DomainRequestGroup[];
  admin: boolean;
  currentUserId: string | null;
  initialScope?: 'all';
}

/** Group filtering of the requests screen: admins can narrow it to the groups they own. */
export function useAdminGroupScope({
  groups,
  admin,
  currentUserId,
  initialScope,
}: UseAdminGroupScopeOptions) {
  const [scopeFilter, setScopeFilterState] = useState<ScopeFilter>(initialScope ?? 'all');
  const [hasUserSelectedScope, setHasUserSelectedScope] = useState(initialScope === 'all');
  const [groupFilter, setGroupFilter] = useState('');

  const ownGroupIds = useMemo(() => {
    const ids = new Set<string>();
    if (!admin || !currentUserId) return ids;
    for (const group of groups) {
      if (group.ownerUserId === currentUserId) {
        ids.add(group.path);
      }
    }
    return ids;
  }, [groups, admin, currentUserId]);

  useEffect(() => {
    if (!admin || hasUserSelectedScope) return;
    const nextScope: ScopeFilter = ownGroupIds.size > 0 ? 'my' : 'all';
    if (scopeFilter !== nextScope) {
      setScopeFilterState(nextScope);
    }
  }, [admin, hasUserSelectedScope, ownGroupIds.size, scopeFilter]);

  const setScopeFilter = useCallback((nextScope: ScopeFilter) => {
    setHasUserSelectedScope(true);
    setScopeFilterState(nextScope);
    setGroupFilter('');
  }, []);

  const onlyOwnGroups = admin && scopeFilter === 'my';

  const matchesGroup = useCallback(
    (groupId: string) => {
      if (onlyOwnGroups && !ownGroupIds.has(groupId)) return false;
      return groupFilter === '' || groupId === groupFilter;
    },
    [onlyOwnGroups, ownGroupIds, groupFilter]
  );

  const groupOptions = useMemo(
    () =>
      groups
        .filter((group) => !onlyOwnGroups || ownGroupIds.has(group.path))
        .map((group) => ({ value: group.path, label: group.name })),
    [groups, onlyOwnGroups, ownGroupIds]
  );

  const countPending = useCallback(
    (requests: readonly DomainRequest[]) => {
      const pending = requests.filter((request) => request.status === 'pending');
      return {
        mine: pending.filter((request) => ownGroupIds.has(request.groupId)).length,
        all: pending.length,
      };
    },
    [ownGroupIds]
  );

  return {
    scopeFilter,
    setScopeFilter,
    groupFilter,
    setGroupFilter,
    ownGroupIds,
    onlyOwnGroups,
    matchesGroup,
    groupOptions,
    countPending,
  };
}
