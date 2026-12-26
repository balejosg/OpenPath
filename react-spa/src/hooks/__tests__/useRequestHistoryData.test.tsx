import { act, waitFor } from '@testing-library/react';
import { beforeEach, describe, expect, it, vi } from 'vitest';
import { request } from '../../lib/__tests__/request-history.fixtures';
import { renderHookWithQueryClient } from '../../test-utils/query';
import { useRequestHistoryData } from '../useRequestHistoryData';

const { mockList, mockClear } = vi.hoisted(() => ({ mockList: vi.fn(), mockClear: vi.fn() }));

vi.mock('../../lib/trpc', () => ({
  trpc: {
    requests: {
      list: { query: mockList },
      listGroups: { query: vi.fn().mockResolvedValue([]) },
      clearHistory: { mutate: mockClear },
    },
  },
}));

describe('useRequestHistoryData', () => {
  beforeEach(() => {
    vi.clearAllMocks();
  });

  it('asks for every request and keeps only the reviewed ones', async () => {
    const approved = request();
    mockList.mockResolvedValue([approved, request({ status: 'pending' })]);

    const { result } = renderHookWithQueryClient(() => useRequestHistoryData());
    expect(result.current.loading).toBe(true);

    await waitFor(() => {
      expect(result.current.loading).toBe(false);
    });

    expect(mockList).toHaveBeenCalledWith({});
    expect(result.current.requests.map((item) => item.id)).toEqual([approved.id]);
  });

  it('refetches after an action, also a failed one, without going back to loading', async () => {
    mockList.mockResolvedValue([request()]);
    mockClear.mockRejectedValue(new Error('nope'));

    const { result } = renderHookWithQueryClient(() => useRequestHistoryData());
    await waitFor(() => {
      expect(result.current.loading).toBe(false);
    });

    await act(async () => {
      await expect(result.current.clearRequests({ ids: ['x'] })).rejects.toThrow('nope');
    });

    await waitFor(() => {
      expect(mockList).toHaveBeenCalledTimes(2);
    });
    expect(result.current.loading).toBe(false);
  });
});
