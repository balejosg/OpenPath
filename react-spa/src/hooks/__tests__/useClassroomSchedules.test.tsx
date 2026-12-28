import { act, renderHook, waitFor } from '@testing-library/react';
import { beforeEach, describe, expect, it, vi } from 'vitest';
import type { ScheduleWithPermissions } from '../../types';
import { useClassroomSchedules } from '../useClassroomSchedules';

const mockGetByClassroomQuery = vi.fn();
const mockCreateMutate = vi.fn();
const mockCreateOneOffMutate = vi.fn();
const mockUpdateMutate = vi.fn();
const mockUpdateOneOffMutate = vi.fn();
const mockDeleteMutate = vi.fn();

vi.mock('../../lib/trpc', () => ({
  trpc: {
    schedules: {
      getByClassroom: { query: (input: unknown): unknown => mockGetByClassroomQuery(input) },
      create: { mutate: (input: unknown): unknown => mockCreateMutate(input) },
      createOneOff: { mutate: (input: unknown): unknown => mockCreateOneOffMutate(input) },
      update: { mutate: (input: unknown): unknown => mockUpdateMutate(input) },
      updateOneOff: { mutate: (input: unknown): unknown => mockUpdateOneOffMutate(input) },
      delete: { mutate: (input: unknown): unknown => mockDeleteMutate(input) },
    },
  },
}));

const makeSchedule = (
  overrides: Partial<ScheduleWithPermissions> = {}
): ScheduleWithPermissions => ({
  id: 'schedule-1',
  classroomId: 'classroom-1',
  dayOfWeek: 1,
  startTime: '08:00',
  endTime: '09:00',
  groupId: 'group-1',
  teacherId: 'teacher-1',
  recurrence: undefined,
  createdAt: '2026-01-01T00:00:00.000Z',
  updatedAt: '2026-01-01T00:00:00.000Z',
  isMine: true,
  canEdit: true,
  ...overrides,
});

function deferred<T>() {
  let resolve!: (value: T) => void;
  let reject!: (reason: Error) => void;
  const promise = new Promise<T>((onResolve, onReject) => {
    resolve = onResolve;
    reject = onReject;
  });
  return { promise, resolve, reject };
}

describe('useClassroomSchedules', () => {
  beforeEach(() => {
    vi.clearAllMocks();
    mockGetByClassroomQuery.mockResolvedValue({ schedules: [makeSchedule()], oneOffSchedules: [] });
    mockCreateMutate.mockResolvedValue(undefined);
    mockCreateOneOffMutate.mockResolvedValue(undefined);
    mockUpdateMutate.mockResolvedValue(undefined);
    mockUpdateOneOffMutate.mockResolvedValue(undefined);
    mockDeleteMutate.mockResolvedValue(undefined);
  });

  it('loads schedules for selected classroom and clears when no classroom is selected', async () => {
    const { result, rerender } = renderHook(
      ({ selectedClassroomId }) => useClassroomSchedules({ selectedClassroomId }),
      { initialProps: { selectedClassroomId: 'classroom-1' as string | null } }
    );

    await waitFor(() => {
      expect(mockGetByClassroomQuery).toHaveBeenCalledWith({ classroomId: 'classroom-1' });
      expect(result.current.schedules).toHaveLength(1);
    });

    rerender({ selectedClassroomId: null });

    await waitFor(() => {
      expect(result.current.schedules).toEqual([]);
      expect(result.current.oneOffSchedules).toEqual([]);
    });
  });

  it('creates a one-off schedule and refreshes list on save', async () => {
    const { result } = renderHook(() =>
      useClassroomSchedules({ selectedClassroomId: 'classroom-1' })
    );

    await waitFor(() => {
      expect(result.current.loadingSchedules).toBe(false);
    });

    act(() => {
      result.current.openOneOffScheduleCreate();
    });

    expect(result.current.oneOffFormOpen).toBe(true);
    expect(result.current.editingOneOffSchedule).toBeNull();

    await act(async () => {
      await result.current.handleOneOffScheduleSave({
        startAt: '2026-02-23T10:00:00.000Z',
        endAt: '2026-02-23T11:00:00.000Z',
        groupId: 'group-2',
      });
    });

    expect(mockCreateOneOffMutate).toHaveBeenCalledWith({
      classroomId: 'classroom-1',
      startAt: '2026-02-23T10:00:00.000Z',
      endAt: '2026-02-23T11:00:00.000Z',
      groupId: 'group-2',
    });
    expect(mockGetByClassroomQuery).toHaveBeenCalledTimes(2);
    expect(result.current.oneOffFormOpen).toBe(false);
  });

  it('opens create form with defaults and resets state on close', async () => {
    const { result } = renderHook(() =>
      useClassroomSchedules({ selectedClassroomId: 'classroom-1' })
    );

    await waitFor(() => {
      expect(result.current.loadingSchedules).toBe(false);
    });

    act(() => {
      result.current.openScheduleCreate(3, '09:30');
    });

    expect(result.current.scheduleFormOpen).toBe(true);
    expect(result.current.editingSchedule).toBeNull();
    expect(result.current.scheduleFormDay).toBe(3);
    expect(result.current.scheduleFormStartTime).toBe('09:30');

    act(() => {
      result.current.closeScheduleForm();
    });

    expect(result.current.scheduleFormOpen).toBe(false);
    expect(result.current.scheduleFormDay).toBeUndefined();
    expect(result.current.scheduleFormStartTime).toBeUndefined();
  });

  it('defaults create form to Monday 08:00 when args are omitted', async () => {
    const { result } = renderHook(() =>
      useClassroomSchedules({ selectedClassroomId: 'classroom-1' })
    );

    await waitFor(() => {
      expect(result.current.loadingSchedules).toBe(false);
    });

    act(() => {
      result.current.openScheduleCreate();
    });

    expect(result.current.scheduleFormOpen).toBe(true);
    expect(result.current.editingSchedule).toBeNull();
    expect(result.current.scheduleFormDay).toBe(1);
    expect(result.current.scheduleFormStartTime).toBe('08:00');
  });

  it('creates a schedule and refreshes list on save', async () => {
    const { result } = renderHook(() =>
      useClassroomSchedules({ selectedClassroomId: 'classroom-1' })
    );

    await waitFor(() => {
      expect(result.current.loadingSchedules).toBe(false);
    });

    act(() => {
      result.current.openScheduleCreate(2, '10:00');
    });

    await act(async () => {
      await result.current.handleScheduleSave({
        dayOfWeek: 2,
        startTime: '10:00',
        endTime: '11:00',
        groupId: 'group-2',
      });
    });

    expect(mockCreateMutate).toHaveBeenCalledWith({
      classroomId: 'classroom-1',
      dayOfWeek: 2,
      startTime: '10:00',
      endTime: '11:00',
      groupId: 'group-2',
    });
    expect(mockGetByClassroomQuery).toHaveBeenCalledTimes(2);
    expect(result.current.scheduleFormOpen).toBe(false);
    expect(result.current.scheduleError).toBe('');
  });

  it('translates schedule conflict errors using tRPC code', async () => {
    mockCreateMutate.mockRejectedValueOnce({
      data: { code: 'CONFLICT' },
      message: 'This time slot is already reserved',
    });

    const { result } = renderHook(() =>
      useClassroomSchedules({ selectedClassroomId: 'classroom-1' })
    );

    await waitFor(() => {
      expect(result.current.loadingSchedules).toBe(false);
    });

    act(() => {
      result.current.openScheduleCreate(2, '10:00');
    });

    await act(async () => {
      await result.current.handleScheduleSave({
        dayOfWeek: 2,
        startTime: '10:00',
        endTime: '11:00',
        groupId: 'group-2',
      });
    });

    expect(result.current.scheduleError).toBe('That time slot is already reserved');
  });

  it('shows the forbidden message when saving a schedule is forbidden', async () => {
    mockCreateMutate.mockRejectedValueOnce({
      data: { code: 'FORBIDDEN' },
      message: 'Server forbids this save',
    });

    const { result } = renderHook(() =>
      useClassroomSchedules({ selectedClassroomId: 'classroom-1' })
    );

    await waitFor(() => {
      expect(result.current.loadingSchedules).toBe(false);
    });

    act(() => {
      result.current.openScheduleCreate(2, '10:00');
    });

    await act(async () => {
      await result.current.handleScheduleSave({
        dayOfWeek: 2,
        startTime: '10:00',
        endTime: '11:00',
        groupId: 'group-2',
      });
    });

    expect(result.current.scheduleError).toBe(
      'You do not have permission to save this schedule in this classroom with this group.'
    );
    expect(result.current.scheduleError).not.toContain('Server forbids this save');
  });

  it('shows the forbidden message when deleting a schedule is forbidden', async () => {
    mockDeleteMutate.mockRejectedValueOnce({
      data: { code: 'FORBIDDEN' },
      message: 'Server forbids this delete',
    });
    const schedule = makeSchedule({ id: 'schedule-delete' });
    const { result } = renderHook(() =>
      useClassroomSchedules({ selectedClassroomId: 'classroom-1' })
    );

    await waitFor(() => {
      expect(result.current.loadingSchedules).toBe(false);
    });

    act(() => {
      result.current.requestScheduleDelete(schedule);
    });

    await act(async () => {
      await result.current.handleConfirmDeleteSchedule();
    });

    expect(result.current.scheduleError).toBe(
      'You do not have permission to delete this schedule.'
    );
    expect(result.current.scheduleError).not.toContain('Server forbids this delete');
  });

  it('updates existing schedule when editing', async () => {
    const schedule = makeSchedule({ id: 'schedule-edit', dayOfWeek: 4, startTime: '12:00' });
    const { result } = renderHook(() =>
      useClassroomSchedules({ selectedClassroomId: 'classroom-1' })
    );

    await waitFor(() => {
      expect(result.current.loadingSchedules).toBe(false);
    });

    act(() => {
      result.current.openScheduleEdit(schedule);
    });

    await act(async () => {
      await result.current.handleScheduleSave({
        dayOfWeek: 4,
        startTime: '12:30',
        endTime: '13:30',
        groupId: 'group-3',
      });
    });

    expect(mockUpdateMutate).toHaveBeenCalledWith({
      id: 'schedule-edit',
      dayOfWeek: 4,
      startTime: '12:30',
      endTime: '13:30',
      groupId: 'group-3',
    });
  });

  it('surfaces delete errors and keeps delete target until closed', async () => {
    mockDeleteMutate.mockRejectedValueOnce(new Error('Delete failed'));
    const schedule = makeSchedule({ id: 'schedule-delete' });
    const { result } = renderHook(() =>
      useClassroomSchedules({ selectedClassroomId: 'classroom-1' })
    );

    await waitFor(() => {
      expect(result.current.loadingSchedules).toBe(false);
    });

    act(() => {
      result.current.requestScheduleDelete(schedule);
    });

    await act(async () => {
      await result.current.handleConfirmDeleteSchedule();
    });

    expect(result.current.scheduleDeleteTarget?.id).toBe('schedule-delete');
    expect(result.current.scheduleError).toBe('Unable to delete schedule');
    expect(result.current.scheduleError).not.toContain('Delete failed');

    act(() => {
      result.current.closeScheduleDelete();
    });

    expect(result.current.scheduleDeleteTarget).toBeNull();
    expect(result.current.scheduleError).toBe('');
  });

  it('reloads the shown classroom on request, even from a stale callback', async () => {
    const { result, rerender } = renderHook(
      ({ selectedClassroomId }) => useClassroomSchedules({ selectedClassroomId }),
      { initialProps: { selectedClassroomId: 'classroom-1' } }
    );
    await waitFor(() => expect(result.current.schedules).toHaveLength(1));
    const staleRefetch = result.current.refetchSchedules;

    rerender({ selectedClassroomId: 'classroom-2' });
    await waitFor(() => expect(result.current.loadingSchedules).toBe(false));
    mockGetByClassroomQuery.mockClear();
    await act(() => staleRefetch());

    expect(mockGetByClassroomQuery).toHaveBeenCalledExactlyOnceWith({
      classroomId: 'classroom-2',
    });
  });

  describe('after a switch to another classroom', () => {
    const answerFor = (classroomId: string) => ({
      schedules: [makeSchedule({ id: `of-${classroomId}`, classroomId })],
      oneOffSchedules: [],
    });

    beforeEach(() => {
      mockGetByClassroomQuery.mockImplementation(({ classroomId }: { classroomId: string }) =>
        Promise.resolve(answerFor(classroomId))
      );
    });

    const renderShown = () =>
      renderHook(({ selectedClassroomId }) => useClassroomSchedules({ selectedClassroomId }), {
        initialProps: { selectedClassroomId: 'classroom-1' },
      });
    type Shown = ReturnType<typeof renderShown>['result'];

    const changes = [
      {
        name: 'a weekly save',
        mutate: mockCreateMutate,
        start: (result: Shown) =>
          result.current.handleScheduleSave({
            dayOfWeek: 1,
            startTime: '08:00',
            endTime: '09:00',
            groupId: 'group-1',
          }),
      },
      {
        name: 'a one-off save',
        mutate: mockCreateOneOffMutate,
        start: (result: Shown) =>
          result.current.handleOneOffScheduleSave({
            startAt: '2026-02-23T10:00:00.000Z',
            endAt: '2026-02-23T11:00:00.000Z',
            groupId: 'group-1',
          }),
      },
      {
        name: 'a removal',
        mutate: mockDeleteMutate,
        start: (result: Shown) => result.current.handleConfirmDeleteSchedule(),
      },
    ];

    it.each(changes)(
      'keeps the shown schedules when $name ends late',
      async ({ mutate, start }) => {
        const change = deferred<undefined>();
        mutate.mockReturnValue(change.promise);
        const { result, rerender } = renderShown();
        await waitFor(() => expect(result.current.schedules).toHaveLength(1));
        act(() => {
          result.current.requestScheduleDelete(makeSchedule());
        });
        let ended: Promise<void> = Promise.resolve();
        act(() => {
          ended = start(result);
        });

        rerender({ selectedClassroomId: 'classroom-2' });
        await waitFor(() => expect(result.current.schedules[0]?.id).toBe('of-classroom-2'));
        await act(async () => {
          change.resolve(undefined);
          await ended;
        });

        expect(result.current.schedules.map((schedule) => schedule.id)).toEqual(['of-classroom-2']);
        expect(result.current.loadingSchedules).toBe(false);
      }
    );

    it.each(['answers', 'fails'])(
      'keeps the shown schedules when the previous load %s last',
      async (outcome) => {
        const first = deferred<ReturnType<typeof answerFor>>();
        mockGetByClassroomQuery.mockReturnValueOnce(first.promise);
        const { result, rerender } = renderShown();

        rerender({ selectedClassroomId: 'classroom-2' });
        await waitFor(() => expect(result.current.schedules[0]?.id).toBe('of-classroom-2'));
        await act(async () => {
          if (outcome === 'answers') first.resolve(answerFor('classroom-1'));
          else first.reject(new Error('late'));
          await first.promise.catch(() => undefined);
        });

        expect(result.current.schedules.map((schedule) => schedule.id)).toEqual(['of-classroom-2']);
        expect(result.current.scheduleError).toBe('');
      }
    );

    it('stops loading when no classroom is shown any more', () => {
      mockGetByClassroomQuery.mockReturnValue(deferred().promise);
      const { result, rerender } = renderHook(
        ({ selectedClassroomId }) => useClassroomSchedules({ selectedClassroomId }),
        { initialProps: { selectedClassroomId: 'classroom-1' as string | null } }
      );

      rerender({ selectedClassroomId: null });

      expect(result.current.loadingSchedules).toBe(false);
    });

    it('keeps loading while only the previous classroom has answered', async () => {
      const first = deferred<ReturnType<typeof answerFor>>();
      const second = deferred<ReturnType<typeof answerFor>>();
      mockGetByClassroomQuery
        .mockReturnValueOnce(first.promise)
        .mockReturnValueOnce(second.promise);
      const { result, rerender } = renderShown();

      rerender({ selectedClassroomId: 'classroom-2' });
      await act(async () => {
        first.resolve(answerFor('classroom-1'));
        await first.promise;
      });

      expect(result.current.schedules).toEqual([]);
      expect(result.current.loadingSchedules).toBe(true);
    });
  });
});
