import { afterEach, beforeEach, describe, expect, it, vi } from 'vitest';
import { waitFor } from '@testing-library/react';
import { usePendingDomainRequests } from '../usePendingDomainRequests';
import { renderHookWithQueryClient } from '../../test-utils/query';

const { mockList } = vi.hoisted(() => ({ mockList: vi.fn() }));

vi.mock('../../lib/trpc', () => ({
  trpc: { requests: { list: { query: mockList } } },
}));

let queryClient: ReturnType<typeof renderHookWithQueryClient>['queryClient'] | null = null;

function renderPending(enabled: boolean) {
  const rendered = renderHookWithQueryClient(() => usePendingDomainRequests(enabled));
  queryClient = rendered.queryClient;
  return rendered;
}

afterEach(() => {
  queryClient?.clear();
  queryClient = null;
});

describe('usePendingDomainRequests', () => {
  beforeEach(() => {
    vi.clearAllMocks();
  });

  it('fetches pending requests and exposes their count', async () => {
    mockList.mockResolvedValueOnce([
      { id: 'r1', domain: 'a.example', status: 'pending' },
      { id: 'r2', domain: 'b.example', status: 'pending' },
    ]);

    const { result } = renderPending(true);

    await waitFor(() => {
      expect(result.current.count).toBe(2);
    });
    expect(mockList).toHaveBeenCalledWith({ status: 'pending' });
    expect(result.current.requests.map((request) => request.id)).toEqual(['r1', 'r2']);
    expect(result.current.loading).toBe(false);
  });

  it('shares the pending cache key used by the domain requests view', async () => {
    mockList.mockResolvedValueOnce([]);

    renderPending(true);

    await waitFor(() => {
      expect(queryClient?.getQueryData(['domain-requests', 'requests', 'pending'])).toEqual([]);
    });
  });

  it('does not query when disabled', () => {
    const { result } = renderPending(false);

    expect(mockList).not.toHaveBeenCalled();
    expect(result.current).toEqual({ requests: [], count: 0, loading: false });
  });
});
