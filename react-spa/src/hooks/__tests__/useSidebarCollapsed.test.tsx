import { act, renderHook } from '@testing-library/react';
import { afterEach, beforeEach, describe, expect, it, vi } from 'vitest';

import { useSidebarCollapsed } from '../useSidebarCollapsed';

describe('useSidebarCollapsed', () => {
  beforeEach(() => window.localStorage.clear());
  afterEach(() => vi.restoreAllMocks());

  it('starts expanded and persists each toggle', () => {
    const first = renderHook(() => useSidebarCollapsed());
    expect(first.result.current.collapsed).toBe(false);

    act(() => first.result.current.toggleCollapsed());
    expect(first.result.current.collapsed).toBe(true);
    first.unmount();

    const second = renderHook(() => useSidebarCollapsed());
    expect(second.result.current.collapsed).toBe(true);
    act(() => second.result.current.toggleCollapsed());
    second.unmount();

    expect(renderHook(() => useSidebarCollapsed()).result.current.collapsed).toBe(false);
  });

  it('keeps toggling when storage is unavailable', () => {
    vi.spyOn(window.localStorage, 'getItem').mockImplementation(() => {
      throw new Error('denied');
    });
    vi.spyOn(window.localStorage, 'setItem').mockImplementation(() => {
      throw new Error('denied');
    });
    const { result } = renderHook(() => useSidebarCollapsed());

    act(() => result.current.toggleCollapsed());

    expect(result.current.collapsed).toBe(true);
  });
});
