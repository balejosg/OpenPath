import { act, renderHook } from '@testing-library/react';
import { describe, expect, it, vi } from 'vitest';
import { request } from '../../lib/__tests__/request-history.fixtures';
import { buildHistoryRows } from '../../lib/request-history';
import { useRequestHistoryActions } from '../useRequestHistoryActions';

/** One row holding 450 requests, so clearing it takes three calls. */
const domain = 'many.example';
const requests = Array.from({ length: 450 }, () => request({ domain }));
const rows = buildHistoryRows(requests);
const ids = requests.map((item) => item.id);

function setup(clearRequests: (input: { ids: string[] }) => Promise<{ deleted: number }>) {
  const notify = { success: vi.fn(), error: vi.fn() };
  const onCleared = vi.fn();
  const data = {
    requests,
    loading: false,
    failed: false,
    retry: vi.fn(),
    groups: [],
    allowRequest: vi.fn(),
    setRequestDuration: vi.fn(),
    revokeAccess: vi.fn(),
    restoreAccess: vi.fn(),
    clearRequests,
    actionsLoading: false,
  };
  const hook = renderHook(() => useRequestHistoryActions({ data, rows, notify, onCleared }));
  act(() => {
    hook.result.current.openClear(rows);
  });
  return { ...hook, notify, onCleared };
}

describe('useRequestHistoryActions clearing', () => {
  it('deletes in consecutive chunks of 200', async () => {
    let running = 0;
    let overlapped = false;
    const clear = vi.fn(async (input: { ids: string[] }) => {
      running += 1;
      overlapped ||= running > 1;
      await Promise.resolve();
      running -= 1;
      return { deleted: input.ids.length };
    });
    const { result, notify, onCleared } = setup(clear);
    expect(result.current.clearCount).toBe(450);

    await act(async () => {
      await result.current.confirmClear();
    });

    expect(clear.mock.calls.map(([input]) => input.ids)).toEqual([
      ids.slice(0, 200),
      ids.slice(200, 400),
      ids.slice(400),
    ]);
    expect(overlapped).toBe(false);
    expect(notify.success).toHaveBeenCalledWith('History records deleted: 450');
    expect(onCleared).toHaveBeenCalled();
    expect(result.current.clearCount).toBeNull();
  });

  it('reports how far it got and keeps the rest for another try', async () => {
    const clear = vi
      .fn()
      .mockResolvedValueOnce({ deleted: 200 })
      .mockRejectedValueOnce(new Error('too big'))
      .mockImplementation((input: { ids: string[] }) =>
        Promise.resolve({ deleted: input.ids.length })
      );
    const { result, notify } = setup(clear);

    await act(async () => {
      await result.current.confirmClear();
    });

    expect(clear).toHaveBeenCalledTimes(2);
    expect(notify.error).toHaveBeenCalledWith('Only 200 of 450 history records were deleted');
    expect(result.current.clearCount).toBe(250);

    await act(async () => {
      await result.current.confirmClear();
    });

    expect(clear.mock.calls[2]?.[0]).toEqual({ ids: ids.slice(200, 400) });
    expect(result.current.clearCount).toBeNull();
  });
});
