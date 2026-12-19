import { act, renderHook } from '@testing-library/react';
import { afterEach, beforeEach, describe, expect, it, vi } from 'vitest';
import type { Classroom } from '../../types';
import { useClassroomMachineRemoval } from '../useClassroomMachineRemoval';

const { mockRequest, mockCancel, mockForget } = vi.hoisted(() => ({
  mockRequest: vi.fn(),
  mockCancel: vi.fn(),
  mockForget: vi.fn(),
}));

vi.mock('../../lib/trpc', () => ({
  trpc: {
    classrooms: {
      requestMachineDecommission: { mutate: (input: unknown): unknown => mockRequest(input) },
      cancelMachineDecommission: { mutate: (input: unknown): unknown => mockCancel(input) },
      forgetMachine: { mutate: (input: unknown): unknown => mockForget(input) },
    },
  },
}));

vi.mock('../../lib/reportError', () => ({ reportError: vi.fn() }));

function buildClassroom(id: string, state: 'pending' | 'started' | 'failed' | null): Classroom {
  return {
    id,
    name: id,
    displayName: id,
    defaultGroupId: null,
    computerCount: 1,
    activeGroup: null,
    currentGroupId: null,
    status: 'operational',
    onlineMachineCount: 1,
    machines: [
      {
        id: 'machine-1',
        hostname: 'pc-1',
        lastSeen: null,
        status: 'online',
        decommission: state
          ? {
              state,
              requestedAt: '2026-12-05T10:00:00.000Z',
              startedAt: null,
              attempt: null,
              failedAt: null,
              lastError: null,
            }
          : null,
      },
    ],
  };
}

describe('useClassroomMachineRemoval', () => {
  beforeEach(() => {
    vi.useFakeTimers();
    mockRequest.mockReset().mockResolvedValue({ commandId: 'c' });
    mockCancel.mockReset().mockResolvedValue({ success: true });
    mockForget.mockReset().mockResolvedValue({ success: true });
  });

  afterEach(() => {
    vi.useRealTimers();
  });

  it('requestDecommission calls trpc.classrooms.requestMachineDecommission with machineId and classroomId then refetches', async () => {
    const refetch = vi.fn().mockResolvedValue([]);
    const { result } = renderHook(() =>
      useClassroomMachineRemoval(buildClassroom('room-1', null), refetch)
    );

    await act(async () => {
      await result.current.requestDecommission('machine-1');
    });

    expect(mockRequest).toHaveBeenCalledWith({ machineId: 'machine-1', classroomId: 'room-1' });
    expect(refetch).toHaveBeenCalledTimes(1);
    expect(result.current.removalError).toBeNull();
  });

  it('cancelDecommission and forgetMachine call their mutations then refetch', async () => {
    const refetch = vi.fn().mockResolvedValue([]);
    const { result } = renderHook(() =>
      useClassroomMachineRemoval(buildClassroom('room-1', null), refetch)
    );

    await act(async () => {
      await result.current.cancelDecommission('machine-1');
      await result.current.forgetMachine('machine-1');
    });

    expect(mockCancel).toHaveBeenCalledWith({ machineId: 'machine-1', classroomId: 'room-1' });
    expect(mockForget).toHaveBeenCalledWith({ machineId: 'machine-1', classroomId: 'room-1' });
    expect(refetch).toHaveBeenCalledTimes(2);
  });

  it('on error sets removalError and does not refetch', async () => {
    mockForget.mockRejectedValue(new Error('boom'));
    const refetch = vi.fn().mockResolvedValue([]);
    const { result } = renderHook(() =>
      useClassroomMachineRemoval(buildClassroom('room-1', null), refetch)
    );

    await act(async () => {
      await result.current.forgetMachine('machine-1');
    });

    expect(result.current.removalError).toBe('Unable to remove the computer');
    expect(result.current.removalMutating).toBe(false);
    expect(refetch).not.toHaveBeenCalled();
  });

  it('polls every 10 s while a machine is pending or started and stops when none remain', async () => {
    const refetch = vi.fn().mockResolvedValue([]);
    const { rerender } = renderHook(
      ({ classroom }: { classroom: Classroom }) => useClassroomMachineRemoval(classroom, refetch),
      { initialProps: { classroom: buildClassroom('room-1', 'pending') } }
    );

    expect(refetch).not.toHaveBeenCalled();
    await act(async () => {
      await vi.advanceTimersByTimeAsync(10_000);
    });
    expect(refetch).toHaveBeenCalledTimes(1);

    rerender({ classroom: buildClassroom('room-1', 'started') });
    await act(async () => {
      await vi.advanceTimersByTimeAsync(10_000);
    });
    expect(refetch).toHaveBeenCalledTimes(2);

    rerender({ classroom: buildClassroom('room-1', 'failed') });
    await act(async () => {
      await vi.advanceTimersByTimeAsync(30_000);
    });
    expect(refetch).toHaveBeenCalledTimes(2);
  });

  it('stops polling on classroom change and unmount', async () => {
    const refetch = vi.fn().mockResolvedValue([]);
    const { rerender, unmount } = renderHook(
      ({ classroom }: { classroom: Classroom }) => useClassroomMachineRemoval(classroom, refetch),
      { initialProps: { classroom: buildClassroom('room-1', 'pending') } }
    );

    rerender({ classroom: buildClassroom('room-2', null) });
    await act(async () => {
      await vi.advanceTimersByTimeAsync(30_000);
    });
    expect(refetch).not.toHaveBeenCalled();

    rerender({ classroom: buildClassroom('room-3', 'started') });
    unmount();
    await act(async () => {
      await vi.advanceTimersByTimeAsync(30_000);
    });
    expect(refetch).not.toHaveBeenCalled();
  });

  it('ignores a second call while one is in flight', async () => {
    let release: () => void = () => undefined;
    mockForget.mockReturnValue(new Promise<void>((resolve) => (release = resolve)));
    const refetch = vi.fn().mockResolvedValue([]);
    const { result } = renderHook(() =>
      useClassroomMachineRemoval(buildClassroom('room-1', null), refetch)
    );

    let first: Promise<void> = Promise.resolve();
    await act(async () => {
      first = result.current.forgetMachine('machine-1');
      await result.current.requestDecommission('machine-1');
    });
    expect(mockRequest).not.toHaveBeenCalled();
    expect(mockForget).toHaveBeenCalledTimes(1);

    await act(async () => {
      release();
      await first;
    });
    expect(refetch).toHaveBeenCalledTimes(1);
  });
});
