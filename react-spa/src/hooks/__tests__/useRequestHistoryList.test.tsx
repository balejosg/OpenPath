import { act, renderHook } from '@testing-library/react';
import { describe, expect, it } from 'vitest';
import { access, groups, request } from '../../lib/__tests__/request-history.fixtures';
import { useRequestHistoryList } from '../useRequestHistoryList';

const requests = [
  request({ access: access('allowed'), resolvedAt: '2026-03-03T10:00:00.000Z' }),
  request({ access: access('none'), resolvedAt: '2026-03-02T10:00:00.000Z' }),
  request({ access: access('none'), groupId: 'group-2', resolvedAt: '2026-03-01T10:00:00.000Z' }),
];

const render = () =>
  renderHook(() => useRequestHistoryList({ requests, groups, admin: false, currentUserId: null }));

describe('useRequestHistoryList', () => {
  it('pages the rows and goes back to the first page when a filter changes', () => {
    const { result } = render();

    act(() => {
      result.current.filters.onPageSizeChange(2);
    });
    act(() => {
      result.current.pagination.onChangePage(2);
    });
    expect(result.current.pageRows.map((row) => row.latest.id)).toEqual([requests[2]?.id]);

    act(() => {
      result.current.filters.onAccessFilterChange('without-access');
    });

    expect(result.current.pagination.currentPage).toBe(1);
    expect(result.current.filteredRows).toHaveLength(2);
    expect(result.current.isFiltered).toBe(true);
  });

  it('selects the page and forgets selected rows that the filters hide', () => {
    const { result } = render();

    act(() => {
      result.current.selection.togglePage();
    });
    expect(result.current.selection.rows).toHaveLength(3);
    expect(result.current.selection.allPageSelected).toBe(true);

    act(() => {
      result.current.filters.onGroupFilterChange('group-2');
    });
    expect(result.current.selection.rows.map((row) => row.groupId)).toEqual(['group-2']);

    act(() => {
      result.current.clearFilters();
    });
    expect(result.current.isFiltered).toBe(false);
    expect(result.current.getGroupName(result.current.filteredRows[2])).toBe('Grupo 2');
  });

  it("counts an admin's default scope as a filter only while it hides rows", () => {
    const all = renderHook(() =>
      useRequestHistoryList({
        requests: requests.slice(0, 2),
        groups,
        admin: true,
        currentUserId: 'admin-1',
      })
    );
    expect(all.result.current.isFiltered).toBe(false);

    const some = renderHook(() =>
      useRequestHistoryList({ requests, groups, admin: true, currentUserId: 'admin-1' })
    );
    expect(some.result.current.filteredRows).toHaveLength(2);
    expect(some.result.current.isFiltered).toBe(true);
  });
});
