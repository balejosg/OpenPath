import { useEffect, useMemo, useState } from 'react';
import type { DomainRequest } from '@openpath/api';
import { normalizeSearchTerm, useNormalizedSearch } from './useNormalizedSearch';
import type { DomainRequestGroup } from './useDomainRequestsData';
import { formatMachineName } from '../lib/machine-name';
import { useAdminGroupScope, type ScopeFilter } from './useAdminGroupScope';

export type SortOption = 'newest' | 'oldest';
export type SourceFilter = 'all' | 'firefox-extension' | 'manual';
export type { ScopeFilter };

interface UseDomainRequestsStateOptions {
  /** Pending requests, the only ones this state handles. */
  requests: DomainRequest[];
  groups: DomainRequestGroup[];
  admin?: boolean;
  currentUserId?: string | null;
  initialScope?: 'all';
}

export function useDomainRequestsState({
  requests,
  groups,
  admin = false,
  currentUserId = null,
  initialScope,
}: UseDomainRequestsStateOptions) {
  const [searchTerm, setSearchTerm] = useState('');
  const normalizedSearchTerm = useNormalizedSearch(searchTerm);
  const [sourceFilter, setSourceFilter] = useState<SourceFilter>('all');
  const [sortBy, setSortBy] = useState<SortOption>('oldest');
  const [currentPage, setCurrentPage] = useState(1);
  const [pageSize, setPageSize] = useState(20);
  const [selectedRequestIds, setSelectedRequestIds] = useState<string[]>([]);
  const {
    scopeFilter,
    setScopeFilter,
    groupFilter,
    setGroupFilter,
    ownGroupIds,
    matchesGroup,
    groupOptions,
    countPending,
  } = useAdminGroupScope({ groups, admin, currentUserId, initialScope });

  const filteredRequests = useMemo(
    () =>
      requests.filter((req) => {
        const matchesSearch =
          !normalizedSearchTerm ||
          normalizeSearchTerm(req.domain).includes(normalizedSearchTerm) ||
          normalizeSearchTerm(formatMachineName(req.machineHostname ?? '')).includes(
            normalizedSearchTerm
          );

        if (!matchesSearch) return false;
        if (sourceFilter === 'firefox-extension' && req.source !== 'firefox-extension')
          return false;
        if (sourceFilter === 'manual' && (req.source ?? 'manual') === 'firefox-extension') {
          return false;
        }
        return matchesGroup(req.groupId);
      }),
    [requests, normalizedSearchTerm, sourceFilter, matchesGroup]
  );

  const sortedRequests = useMemo(() => {
    const direction = sortBy === 'newest' ? -1 : 1;
    return [...filteredRequests].sort(
      (a, b) => direction * (new Date(a.createdAt).getTime() - new Date(b.createdAt).getTime())
    );
  }, [filteredRequests, sortBy]);

  const totalPages = Math.max(1, Math.ceil(sortedRequests.length / pageSize));

  const paginatedRequests = useMemo(() => {
    const start = (currentPage - 1) * pageSize;
    return sortedRequests.slice(start, start + pageSize);
  }, [sortedRequests, currentPage, pageSize]);

  const pendingIdsInPage = useMemo(
    () =>
      paginatedRequests
        .filter((request) => request.status === 'pending')
        .map((request) => request.id),
    [paginatedRequests]
  );

  const selectedPendingRequests = useMemo(
    () =>
      requests.filter(
        (request) => request.status === 'pending' && selectedRequestIds.includes(request.id)
      ),
    [requests, selectedRequestIds]
  );

  const groupNameByPath = useMemo(() => {
    const map = new Map<string, string>();
    for (const group of groups) {
      map.set(group.path, group.name);
    }
    return map;
  }, [groups]);

  const pendingCount = useMemo(() => {
    return filteredRequests.reduce(
      (count, request) => (request.status === 'pending' ? count + 1 : count),
      0
    );
  }, [filteredRequests]);

  const { mine: myPendingCount, all: allPendingCount } = useMemo(
    () => countPending(requests),
    [countPending, requests]
  );

  const hasActiveFilters =
    normalizedSearchTerm.length > 0 || sourceFilter !== 'all' || groupFilter !== '';
  const canBulkSelectInPage = pendingIdsInPage.length > 0;
  const bulkSelectTitle = canBulkSelectInPage
    ? 'Select pending items on this page'
    : 'No selectable pending items on this page';

  useEffect(() => {
    setCurrentPage(1);
  }, [searchTerm, sourceFilter, sortBy, pageSize, scopeFilter, groupFilter]);

  useEffect(() => {
    setSelectedRequestIds((prev) => {
      const next = prev.filter((id) => sortedRequests.some((request) => request.id === id));
      if (next.length === prev.length && next.every((id, idx) => id === prev[idx])) {
        return prev;
      }
      return next;
    });
  }, [sortedRequests]);

  const toggleRequestSelection = (requestId: string) => {
    setSelectedRequestIds((prev) =>
      prev.includes(requestId) ? prev.filter((id) => id !== requestId) : [...prev, requestId]
    );
  };

  const toggleSelectAllInPage = () => {
    const allSelected =
      pendingIdsInPage.length > 0 &&
      pendingIdsInPage.every((id) => selectedRequestIds.includes(id));

    if (allSelected) {
      setSelectedRequestIds((prev) => prev.filter((id) => !pendingIdsInPage.includes(id)));
      return;
    }

    setSelectedRequestIds((prev) => Array.from(new Set([...prev, ...pendingIdsInPage])));
  };

  const getGroupName = (groupId: string) => groupNameByPath.get(groupId) ?? groupId;

  return {
    searchTerm,
    setSearchTerm,
    sourceFilter,
    setSourceFilter,
    sortBy,
    setSortBy,
    currentPage,
    setCurrentPage,
    pageSize,
    setPageSize,
    selectedRequestIds,
    setSelectedRequestIds,
    scopeFilter,
    setScopeFilter,
    groupFilter,
    setGroupFilter,
    ownGroupIds,
    groupOptions,
    myPendingCount,
    allPendingCount,
    filteredRequests,
    sortedRequests,
    paginatedRequests,
    pendingIdsInPage,
    selectedPendingRequests,
    pendingCount,
    hasActiveFilters,
    canBulkSelectInPage,
    bulkSelectTitle,
    totalPages,
    getGroupName,
    toggleRequestSelection,
    toggleSelectAllInPage,
  };
}
