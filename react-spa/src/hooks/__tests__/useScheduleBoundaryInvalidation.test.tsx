import { act, renderHook } from '@testing-library/react';
import { beforeEach, describe, expect, it, vi } from 'vitest';
import {
  getNextScheduleBoundaryAt,
  useScheduleBoundaryInvalidation,
  type ScheduleBoundaryLike,
} from '../useScheduleBoundaryInvalidation';

function makeSchedule(overrides: Partial<ScheduleBoundaryLike> = {}): ScheduleBoundaryLike {
  return {
    dayOfWeek: 1,
    startTime: '10:00',
    endTime: '11:00',
    ...overrides,
  };
}

function makeOneOff(
  overrides: Partial<{ startAt: string; endAt: string }> = {}
): ScheduleBoundaryLike {
  return {
    startAt: '2026-02-23T10:00:00.000Z',
    endAt: '2026-02-23T11:00:00.000Z',
    ...overrides,
  };
}

describe('useScheduleBoundaryInvalidation', () => {
  beforeEach(() => {
    vi.useFakeTimers();
    vi.clearAllMocks();
  });

  describe('getNextScheduleBoundaryAt', () => {
    it('returns the next start boundary when before a block', () => {
      const now = new Date(2026, 1, 23, 9, 0, 0, 0); // Mon
      const next = getNextScheduleBoundaryAt([makeSchedule()], now);
      expect(next?.getTime()).toBe(new Date(2026, 1, 23, 10, 0, 0, 0).getTime());
    });

    it('returns the next end boundary when inside a block', () => {
      const now = new Date(2026, 1, 23, 10, 30, 0, 0); // Mon
      const next = getNextScheduleBoundaryAt([makeSchedule()], now);
      expect(next?.getTime()).toBe(new Date(2026, 1, 23, 11, 0, 0, 0).getTime());
    });

    it('chooses the earliest boundary across schedules', () => {
      const now = new Date(2026, 1, 23, 9, 0, 0, 0); // Mon
      const next = getNextScheduleBoundaryAt(
        [
          makeSchedule({ startTime: '12:00', endTime: '13:00' }),
          makeSchedule({ startTime: '10:15', endTime: '11:00' }),
        ],
        now
      );
      expect(next?.getTime()).toBe(new Date(2026, 1, 23, 10, 15, 0, 0).getTime());
    });

    it('returns the next start boundary for a one-off schedule when before it', () => {
      const now = new Date('2026-02-23T09:00:00.000Z');
      const next = getNextScheduleBoundaryAt([makeOneOff()], now);
      expect(next?.getTime()).toBe(new Date('2026-02-23T10:00:00.000Z').getTime());
    });

    it('returns the next end boundary for a one-off schedule when inside it', () => {
      const now = new Date('2026-02-23T10:30:00.000Z');
      const next = getNextScheduleBoundaryAt([makeOneOff()], now);
      expect(next?.getTime()).toBe(new Date('2026-02-23T11:00:00.000Z').getTime());
    });
  });

  it('fires onBoundary at the next boundary and reschedules', () => {
    const onBoundary = vi.fn();
    const start = new Date(2026, 1, 23, 9, 0, 0, 0);
    vi.setSystemTime(start);

    renderHook(() =>
      useScheduleBoundaryInvalidation({
        schedules: [makeSchedule()],
        onBoundary,
        fireDelayMs: 0,
      })
    );

    act(() => {
      vi.advanceTimersByTime(60 * 60 * 1000 - 1);
    });
    expect(onBoundary).toHaveBeenCalledTimes(0);

    act(() => {
      vi.advanceTimersByTime(1);
    });
    expect(onBoundary).toHaveBeenCalledTimes(1);

    // Next boundary should be the end time (11:00)
    act(() => {
      vi.advanceTimersByTime(60 * 60 * 1000);
    });
    expect(onBoundary).toHaveBeenCalledTimes(2);
  });

  it('does nothing when disabled', () => {
    const onBoundary = vi.fn();
    vi.setSystemTime(new Date(2026, 1, 23, 9, 0, 0, 0));

    renderHook(() =>
      useScheduleBoundaryInvalidation({
        schedules: [makeSchedule()],
        onBoundary,
        enabled: false,
        fireDelayMs: 0,
      })
    );

    act(() => {
      vi.advanceTimersByTime(2 * 60 * 60 * 1000);
    });
    expect(onBoundary).toHaveBeenCalledTimes(0);
  });

  describe('with a boundary further ahead than a browser timer can wait', () => {
    const MAX_TIMER_DELAY_MS = 2 ** 31 - 1;
    const DAY_MS = 24 * 60 * 60 * 1000;
    const now = new Date('2026-02-23T09:00:00.000Z');
    const inDays = (days: number) => new Date(now.getTime() + days * DAY_MS).toISOString();

    const renderFarBoundary = (onBoundary: () => void) => {
      vi.setSystemTime(now);
      const schedules = [makeOneOff({ startAt: inDays(60), endAt: inDays(61) })];

      return renderHook(() =>
        useScheduleBoundaryInvalidation({ schedules, onBoundary, fireDelayMs: 1000 })
      );
    };

    it('calls onBoundary once, when the boundary is reached', () => {
      const onBoundary = vi.fn();
      const setTimeoutSpy = vi.spyOn(window, 'setTimeout');

      renderFarBoundary(onBoundary);
      // A delay over the limit fires at once: fail here, before advancing for days.
      act(() => {
        vi.advanceTimersByTime(1000);
      });
      expect(onBoundary).not.toHaveBeenCalled();

      act(() => {
        vi.advanceTimersByTime(60 * DAY_MS - 1);
      });
      expect(onBoundary).not.toHaveBeenCalled();

      act(() => {
        vi.advanceTimersByTime(1);
      });
      expect(onBoundary).toHaveBeenCalledTimes(1);

      const delays = setTimeoutSpy.mock.calls.map(([, delay]) => Number(delay));
      expect(Math.max(...delays)).toBeLessThanOrEqual(MAX_TIMER_DELAY_MS);
      setTimeoutSpy.mockRestore();
    });

    it('leaves no timer behind when unmounted in the middle of the wait', () => {
      const onBoundary = vi.fn();
      const { unmount } = renderFarBoundary(onBoundary);

      act(() => {
        vi.advanceTimersByTime(1000);
      });
      expect(onBoundary).not.toHaveBeenCalled();

      // Past the first wait, so the pending timer is one for the rest.
      act(() => {
        vi.advanceTimersByTime(30 * DAY_MS);
      });
      expect(vi.getTimerCount()).toBe(1);

      unmount();

      expect(vi.getTimerCount()).toBe(0);
      expect(onBoundary).not.toHaveBeenCalled();
    });
  });
});
