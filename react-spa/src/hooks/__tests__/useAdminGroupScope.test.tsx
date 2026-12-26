import { act, renderHook } from '@testing-library/react';
import { describe, expect, it } from 'vitest';
import { groups, request } from '../../lib/__tests__/request-history.fixtures';
import { useAdminGroupScope } from '../useAdminGroupScope';

describe('useAdminGroupScope', () => {
  it('narrows admins to their own groups until they choose otherwise', () => {
    const { result } = renderHook(() =>
      useAdminGroupScope({ groups, admin: true, currentUserId: 'admin-1' })
    );

    expect(result.current.scopeFilter).toBe('my');
    expect(result.current.matchesGroup('group-1')).toBe(true);
    expect(result.current.matchesGroup('group-2')).toBe(false);
    expect(result.current.groupOptions).toEqual([{ value: 'group-1', label: 'Grupo 1' }]);

    act(() => {
      result.current.setGroupFilter('group-1');
    });
    act(() => {
      result.current.setScopeFilter('all');
    });

    expect(result.current.groupFilter).toBe('');
    expect(result.current.matchesGroup('group-2')).toBe(true);
    expect(result.current.groupOptions).toHaveLength(2);
  });

  it('does not narrow teachers and counts only pending requests', () => {
    const { result } = renderHook(() =>
      useAdminGroupScope({ groups, admin: false, currentUserId: 'admin-1' })
    );

    expect(result.current.scopeFilter).toBe('all');
    expect(result.current.matchesGroup('group-2')).toBe(true);
    expect(result.current.countPending([request({ status: 'pending' }), request()])).toEqual({
      mine: 0,
      all: 1,
    });
  });
});
