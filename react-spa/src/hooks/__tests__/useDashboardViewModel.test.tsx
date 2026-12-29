import type { PropsWithChildren } from 'react';
import { act, fireEvent, renderHook, waitFor } from '@testing-library/react';
import { QueryClientProvider, type QueryClient } from '@tanstack/react-query';
import { afterEach, beforeEach, describe, expect, it, vi } from 'vitest';
import { useDashboardViewModel } from '../useDashboardViewModel';
import { createTestQueryClient } from '../../test-utils/query';
import { CLASSROOMS_LIST_QUERY_KEY } from '../useClassroomsList';

const mocks = vi.hoisted(() => ({
  classroomsList: vi.fn(),
  groupsList: vi.fn(),
  requestsStats: vi.fn(),
  listAppRequests: vi.fn(),
  reportError: vi.fn(),
}));

vi.mock('../../lib/trpc', () => ({
  trpc: {
    classrooms: {
      list: { query: (): unknown => mocks.classroomsList() },
      listAppRequests: { query: (input: unknown): unknown => mocks.listAppRequests(input) },
    },
    groups: {
      list: { query: (): unknown => mocks.groupsList() },
    },
    requests: {
      stats: { query: (): unknown => mocks.requestsStats() },
    },
  },
}));

vi.mock('../../lib/reportError', () => ({
  reportError: (...args: unknown[]): unknown => mocks.reportError(...args),
}));

const classroomApi = (overrides: Record<string, unknown> = {}) => ({
  id: 'c1',
  name: 'Aula 1',
  displayName: 'Aula 1',
  defaultGroupId: 'g1',
  defaultGroupDisplayName: 'Grupo 1',
  activeGroupId: null,
  activeGroupUnrestricted: false,
  currentGroupId: 'g1',
  currentGroupDisplayName: 'Grupo 1',
  currentGroupSource: 'default',
  status: 'operational',
  machineCount: 1,
  onlineMachineCount: 1,
  machines: [],
  ...overrides,
});

const groupApi = (overrides: Record<string, unknown> = {}) => ({
  id: 'g1',
  name: 'Grupo 1',
  displayName: 'Descripción',
  enabled: true,
  status: 'Active',
  whitelistCount: 0,
  blockedSubdomainCount: 0,
  blockedPathCount: 0,
  ...overrides,
});

const stats = { total: 2, pending: 2, approved: 0, rejected: 0 };

function renderViewModel(options?: { poll?: boolean; queryClient?: QueryClient }) {
  const queryClient = options?.queryClient ?? createTestQueryClient();
  const wrapper = ({ children }: PropsWithChildren) => (
    <QueryClientProvider client={queryClient}>{children}</QueryClientProvider>
  );
  const rendered = renderHook(
    () => useDashboardViewModel(options?.poll !== undefined ? { poll: options.poll } : undefined),
    { wrapper }
  );
  return { ...rendered, queryClient };
}

beforeEach(() => {
  for (const fn of Object.values(mocks)) fn.mockReset();
  mocks.classroomsList.mockResolvedValue([classroomApi()]);
  mocks.groupsList.mockResolvedValue([groupApi()]);
  mocks.requestsStats.mockResolvedValue(stats);
  mocks.listAppRequests.mockResolvedValue([{ classroomId: 'c1' }]);
});

afterEach(() => {
  vi.restoreAllMocks();
  vi.useRealTimers();
});

describe('useDashboardViewModel', () => {
  it.each(['classrooms', 'groups', 'pageRequests', 'appRequests'] as const)(
    'reports %s failing without hiding the sources that answered',
    async (source) => {
      if (source === 'classrooms') {
        mocks.classroomsList.mockRejectedValue(new Error('classrooms down'));
      } else if (source === 'groups') {
        mocks.groupsList.mockRejectedValue(new Error('groups down'));
      } else if (source === 'pageRequests') {
        mocks.requestsStats.mockRejectedValue(new Error('pages down'));
      } else {
        mocks.listAppRequests.mockRejectedValue(new Error('apps down'));
      }

      const { result } = renderViewModel();

      await waitFor(() => {
        expect(result.current.loading).toBe(false);
        expect(result.current.failedSources).toContain(source);
      });

      expect(result.current.failedSources).toEqual([source]);
      expect(result.current.complete).toBe(false);

      if (source !== 'classrooms') {
        expect(result.current.hasClassroomData).toBe(true);
        expect(result.current.overview.rows).toHaveLength(1);
        expect(result.current.overview.rows[0]?.navigation.kind).toBe(
          source === 'groups' ? 'unknown-group' : 'group'
        );
      } else {
        expect(result.current.hasClassroomData).toBe(false);
        expect(result.current.overview.rows).toEqual([]);
      }

      if (source !== 'pageRequests') {
        expect(result.current.overview.notices).toContainEqual({
          kind: 'page-requests',
          count: 2,
        });
      }
      if (source !== 'appRequests' && source !== 'classrooms') {
        expect(result.current.overview.notices).toContainEqual({
          kind: 'app-requests',
          classroomId: 'c1',
          classroomName: 'Aula 1',
          count: 1,
        });
      }
    }
  );

  it('keeps a source without data failed while it retries and does not go back to loading', async () => {
    let rejectSecond: ((error: Error) => void) | null = null;
    mocks.requestsStats.mockRejectedValueOnce(new Error('first failure')).mockImplementationOnce(
      () =>
        new Promise<never>((_, reject) => {
          rejectSecond = reject;
        })
    );

    const { result } = renderViewModel();

    await waitFor(() => {
      expect(result.current.loading).toBe(false);
      expect(result.current.failedSources).toEqual(['pageRequests']);
    });

    act(() => {
      void result.current.refresh();
    });

    await waitFor(() => {
      expect(mocks.requestsStats).toHaveBeenCalledTimes(2);
    });

    expect(result.current.loading).toBe(false);
    expect(result.current.failedSources).toEqual(['pageRequests']);
    expect(result.current.complete).toBe(false);

    act(() => {
      rejectSecond?.(new Error('second failure'));
    });

    await waitFor(() => {
      expect(result.current.loading).toBe(false);
      expect(result.current.failedSources).toEqual(['pageRequests']);
    });
  });

  it('keeps data and its time when a refetch fails, and recovers after a good refresh', async () => {
    vi.useFakeTimers({ toFake: ['Date'] });
    const t0 = new Date(2026, 11, 29, 12, 0, 0, 0).getTime();
    vi.setSystemTime(t0);

    const { result } = renderViewModel();

    await waitFor(() => {
      expect(result.current.loading).toBe(false);
      expect(result.current.complete).toBe(true);
    });

    const rowsBefore = result.current.overview.rows;
    const lastCheckedBefore = result.current.lastChecked;
    expect(rowsBefore).toHaveLength(1);
    expect(lastCheckedBefore).toBe(t0);

    mocks.classroomsList.mockRejectedValueOnce(new Error('refetch failed'));
    vi.setSystemTime(t0 + 60_000);
    await act(async () => {
      await result.current.refresh();
    });

    await waitFor(() => {
      expect(result.current.failedSources).toEqual(['classrooms']);
    });

    expect(result.current.overview.rows).toEqual(rowsBefore);
    expect(result.current.lastChecked).toBe(t0);
    expect(result.current.complete).toBe(false);

    mocks.classroomsList.mockResolvedValue([classroomApi()]);
    await act(async () => {
      await result.current.refresh();
    });

    await waitFor(() => {
      expect(result.current.failedSources).toEqual([]);
      expect(result.current.complete).toBe(true);
    });
    expect(result.current.overview.rows).toEqual(rowsBefore);
  });

  it('requests each source once on mount and once more on focus', async () => {
    const { result } = renderViewModel();

    await waitFor(() => {
      expect(result.current.loading).toBe(false);
    });

    expect(mocks.classroomsList).toHaveBeenCalledTimes(1);
    expect(mocks.groupsList).toHaveBeenCalledTimes(1);
    expect(mocks.requestsStats).toHaveBeenCalledTimes(1);
    expect(mocks.listAppRequests).toHaveBeenCalledTimes(1);

    fireEvent(window, new Event('focus'));

    await waitFor(() => {
      expect(mocks.classroomsList).toHaveBeenCalledTimes(2);
      expect(mocks.groupsList).toHaveBeenCalledTimes(2);
      expect(mocks.requestsStats).toHaveBeenCalledTimes(2);
      expect(mocks.listAppRequests).toHaveBeenCalledTimes(2);
    });
    expect(result.current.loading).toBe(false);
  });

  it('keeps refresh and the interval stable when new data arrives', async () => {
    const setIntervalSpy = vi.spyOn(window, 'setInterval');
    const { result } = renderViewModel({ poll: true });

    await waitFor(() => {
      expect(result.current.loading).toBe(false);
    });

    const refreshBefore = result.current.refresh;
    expect(setIntervalSpy.mock.calls.filter(([, delay]) => delay === 30_000).length).toBe(1);

    mocks.classroomsList.mockResolvedValue([
      classroomApi({ name: 'Aula 2', displayName: 'Aula 2' }),
    ]);
    await act(async () => {
      await result.current.refresh();
    });

    await waitFor(() => {
      expect(result.current.overview.rows[0]?.name).toBe('Aula 2');
    });

    expect(result.current.refresh).toBe(refreshBefore);
    expect(mocks.classroomsList).toHaveBeenCalledTimes(2);
    expect(mocks.groupsList).toHaveBeenCalledTimes(2);
    expect(mocks.requestsStats).toHaveBeenCalledTimes(2);
    expect(mocks.listAppRequests).toHaveBeenCalledTimes(2);
    expect(setIntervalSpy.mock.calls.filter(([, delay]) => delay === 30_000).length).toBe(1);
  });

  it('requests cached recent data once on mount', async () => {
    const queryClient = createTestQueryClient();
    queryClient.setQueryData(CLASSROOMS_LIST_QUERY_KEY, [
      {
        id: 'c1',
        name: 'Aula 1',
        displayName: 'Aula 1',
        defaultGroupId: 'g1',
        defaultGroupDisplayName: 'Grupo 1',
        machineCount: 1,
        activeGroupId: null,
        activeGroupUnrestricted: false,
        currentGroupId: 'g1',
        currentGroupDisplayName: 'Grupo 1',
        currentGroupSource: 'default',
        status: 'operational',
        onlineMachineCount: 1,
        machines: [],
      },
    ]);
    queryClient.setQueryData(['groups.list'], [groupApi()]);
    queryClient.setQueryData(['domain-requests', 'requests', 'stats'], stats);
    queryClient.setQueryData(
      ['classroom-apps', 'requests', 'pending', 'all'],
      [{ classroomId: 'c1' }]
    );

    const { result } = renderViewModel({ queryClient });

    expect(result.current.hasClassroomData).toBe(true);
    await waitFor(() => {
      expect(result.current.loading).toBe(false);
    });

    expect(mocks.classroomsList).toHaveBeenCalledTimes(1);
    expect(mocks.groupsList).toHaveBeenCalledTimes(1);
    expect(mocks.requestsStats).toHaveBeenCalledTimes(1);
    expect(mocks.listAppRequests).toHaveBeenCalledTimes(1);
  });

  it('turns a group that becomes disabled into a notice after refreshing', async () => {
    const { result } = renderViewModel();

    await waitFor(() => {
      expect(result.current.loading).toBe(false);
    });
    expect(result.current.overview.notices.some((notice) => notice.kind === 'disabled-group')).toBe(
      false
    );
    expect(result.current.overview.rows[0]?.navigation.kind).toBe('group');

    mocks.groupsList.mockResolvedValue([groupApi({ enabled: false, status: 'Inactive' })]);
    await act(async () => {
      await result.current.refresh();
    });

    await waitFor(() => {
      expect(result.current.overview.notices).toContainEqual({
        kind: 'disabled-group',
        classroomId: 'c1',
        classroomName: 'Aula 1',
        groupName: 'Grupo 1',
      });
    });
    expect(result.current.overview.rows[0]?.navigation).toEqual({
      kind: 'disabled-group',
      groupName: 'Grupo 1',
      source: 'default',
    });
  });

  it('does not poll while the document is hidden, but retry still refreshes', async () => {
    const setIntervalSpy = vi.spyOn(window, 'setInterval');
    const { result } = renderViewModel({ poll: true });

    await waitFor(() => {
      expect(result.current.loading).toBe(false);
    });

    const intervalCall = setIntervalSpy.mock.calls.find(([, delay]) => delay === 30_000);
    expect(intervalCall).toBeDefined();
    const tick = intervalCall?.[0] as () => void;

    vi.spyOn(document, 'visibilityState', 'get').mockReturnValue('hidden');

    act(() => {
      tick();
    });

    await waitFor(() => {
      expect(mocks.classroomsList).toHaveBeenCalledTimes(1);
      expect(mocks.groupsList).toHaveBeenCalledTimes(1);
      expect(mocks.requestsStats).toHaveBeenCalledTimes(1);
      expect(mocks.listAppRequests).toHaveBeenCalledTimes(1);
    });

    await act(async () => {
      await result.current.refresh();
    });

    await waitFor(() => {
      expect(mocks.classroomsList).toHaveBeenCalledTimes(2);
      expect(mocks.groupsList).toHaveBeenCalledTimes(2);
      expect(mocks.requestsStats).toHaveBeenCalledTimes(2);
      expect(mocks.listAppRequests).toHaveBeenCalledTimes(2);
    });
  });
});
