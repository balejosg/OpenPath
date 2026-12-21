import { afterEach, beforeEach, describe, expect, it, vi } from 'vitest';
import { waitFor } from '@testing-library/react';
import { usePendingDomainRequests } from '../usePendingDomainRequests';
import { renderHookWithQueryClient } from '../../test-utils/query';

const { mockList, mockAppList } = vi.hoisted(() => ({
  mockList: vi.fn(),
  mockAppList: vi.fn(),
}));

vi.mock('../../lib/trpc', () => ({
  trpc: {
    requests: { list: { query: mockList } },
    classrooms: { listAppRequests: { query: mockAppList } },
  },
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
    mockAppList.mockResolvedValue([]);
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
    expect(mockList).toHaveBeenCalledWith({ status: 'pending', scope: 'own' });
    expect(result.current.requests.map((request) => request.id)).toEqual(['r1', 'r2']);
    expect(result.current.loading).toBe(false);
  });

  it('uses an own-scope cache key under the requests namespace', async () => {
    mockList.mockResolvedValueOnce([]);

    renderPending(true);

    await waitFor(() => {
      expect(queryClient?.getQueryData(['domain-requests', 'requests', 'pending', 'own'])).toEqual(
        []
      );
    });
    expect(queryClient?.getQueryData(['domain-requests', 'requests', 'pending'])).toBeUndefined();
  });

  it('adds pending classroom app requests to the count', async () => {
    mockList.mockResolvedValueOnce([{ id: 'r1', domain: 'a.example', status: 'pending' }]);
    mockAppList.mockResolvedValueOnce([
      {
        id: 'a1',
        productName: 'WINDOWS TERMINAL',
        displayName: 'Windows Terminal',
        status: 'pending',
      },
    ]);

    const { result } = renderPending(true);

    await waitFor(() => {
      expect(result.current.count).toBe(2);
    });
    expect(mockAppList).toHaveBeenCalledWith({ status: 'pending', scope: 'own' });
    expect(result.current.appRequests?.map((request) => request.id)).toEqual(['a1']);
    expect(result.current.requests.map((request) => request.id)).toEqual(['r1']);
  });

  it('does not query when disabled', () => {
    const { result } = renderPending(false);

    expect(mockList).not.toHaveBeenCalled();
    expect(mockAppList).not.toHaveBeenCalled();
    expect(result.current).toEqual({
      requests: [],
      appRequests: [],
      count: 0,
      loading: false,
    });
  });
});
