import { useMemo, useRef, useState } from 'react';
import type { DomainRequest } from '@openpath/api';
import {
  buildHistoryRows,
  filterHistoryRows,
  type HistoryAccessFilter,
  type HistoryRow,
} from '../lib/request-history';
import { useAdminGroupScope } from './useAdminGroupScope';
import type { DomainRequestGroup } from './useDomainRequestsData';

interface UseRequestHistoryListOptions {
  requests: DomainRequest[];
  groups: DomainRequestGroup[];
  admin: boolean;
  currentUserId: string | null;
}

/** Rows of the history with their filters, pagination and selection. */
export function useRequestHistoryList({
  requests,
  groups,
  admin,
  currentUserId,
}: UseRequestHistoryListOptions) {
  const searchInputRef = useRef<HTMLInputElement>(null);
  const [searchTerm, setSearchTerm] = useState('');
  const [accessFilter, setAccessFilter] = useState<HistoryAccessFilter>('all');
  const [pageSize, setPageSize] = useState(20);
  const [requestedPage, setPage] = useState(1);
  const [selectedKeys, setSelectedKeys] = useState<string[]>([]);
  const scope = useAdminGroupScope({ groups, admin, currentUserId });
  const { matchesGroup } = scope;

  const rows = useMemo(() => buildHistoryRows(requests), [requests]);
  const filteredRows = useMemo(
    () =>
      filterHistoryRows(rows, searchTerm, accessFilter).filter((row) => matchesGroup(row.groupId)),
    [rows, searchTerm, accessFilter, matchesGroup]
  );

  const totalPages = Math.max(1, Math.ceil(filteredRows.length / pageSize));
  const currentPage = Math.min(requestedPage, totalPages);
  const pageRows = filteredRows.slice((currentPage - 1) * pageSize, currentPage * pageSize);

  // A row that the filters hide must not be deleted by "delete selected".
  const selectedRows = filteredRows.filter((row) => selectedKeys.includes(row.key));
  const pageKeys = pageRows.map((row) => row.key);
  const allPageSelected =
    pageKeys.length > 0 && pageKeys.every((key) => selectedKeys.includes(key));

  // Every change of filter starts again from the first page.
  const resettingPage =
    <T>(setValue: (value: T) => void) =>
    (value: T) => {
      setValue(value);
      setPage(1);
    };

  const clearSearch = () => {
    setSearchTerm('');
    setPage(1);
    searchInputRef.current?.focus();
  };

  const clearFilters = () => {
    setAccessFilter('all');
    scope.setScopeFilter('all');
    clearSearch();
  };

  const getGroup = (row: HistoryRow) => groups.find((group) => group.path === row.groupId);

  return {
    rows,
    filteredRows,
    pageRows,
    getGroup,
    getGroupName: (row: HistoryRow) => getGroup(row)?.name ?? row.groupId,
    isFiltered:
      searchTerm.trim() !== '' ||
      accessFilter !== 'all' ||
      scope.groupFilter !== '' ||
      // The default "my groups" scope only counts when it is actually hiding something.
      (scope.onlyOwnGroups && filteredRows.length < rows.length),
    clearFilters,
    selection: {
      rows: selectedRows,
      isSelected: (row: HistoryRow) => selectedKeys.includes(row.key),
      allPageSelected,
      toggle: (row: HistoryRow) =>
        setSelectedKeys((keys) =>
          keys.includes(row.key) ? keys.filter((key) => key !== row.key) : [...keys, row.key]
        ),
      togglePage: () =>
        setSelectedKeys((keys) =>
          allPageSelected
            ? keys.filter((key) => !pageKeys.includes(key))
            : Array.from(new Set([...keys, ...pageKeys]))
        ),
      clear: () => setSelectedKeys([]),
    },
    filters: {
      searchInputRef,
      searchTerm,
      accessFilter,
      pageSize,
      scopeFilter: scope.scopeFilter,
      groupFilter: scope.groupFilter,
      groupOptions: scope.groupOptions,
      onSearchChange: resettingPage(setSearchTerm),
      onAccessFilterChange: resettingPage(setAccessFilter),
      onPageSizeChange: resettingPage(setPageSize),
      onScopeFilterChange: resettingPage(scope.setScopeFilter),
      onGroupFilterChange: resettingPage(scope.setGroupFilter),
      onClearSearch: clearSearch,
    },
    pagination: {
      currentPage,
      pageSize,
      totalPages,
      totalItems: filteredRows.length,
      visibleStart: (currentPage - 1) * pageSize + 1,
      visibleEnd: Math.min(currentPage * pageSize, filteredRows.length),
      onChangePage: (updater: number | ((page: number) => number)) =>
        setPage(typeof updater === 'function' ? updater(currentPage) : updater),
    },
  };
}

export type RequestHistoryListModel = ReturnType<typeof useRequestHistoryList>;
