import { useEffect, useRef } from 'react';
import type { OneOffScheduleWithPermissions, ScheduleWithPermissions } from '../types';
import { parseTimeOfDayToMinutes } from '../lib/time-of-day';

/** A browser timer asked to wait longer than this fires at once. */
const MAX_TIMER_DELAY_MS = 2 ** 31 - 1;

export type ScheduleBoundaryLike =
  | Pick<ScheduleWithPermissions, 'dayOfWeek' | 'startTime' | 'endTime'>
  | Pick<OneOffScheduleWithPermissions, 'startAt' | 'endAt'>;

function parseIsoToDate(value: string): Date | null {
  const d = new Date(value);
  if (!Number.isFinite(d.getTime())) return null;
  return d;
}

function computeNextOccurrenceAt(now: Date, dayOfWeek: number, time: string): Date | null {
  const minutes = parseTimeOfDayToMinutes(time);
  if (minutes === null) return null;

  // JS Date.getDay(): 0=Sun..6=Sat. Our schedule uses 1=Mon..5=Fri.
  const normalizedDay = dayOfWeek === 7 ? 0 : dayOfWeek;
  if (!Number.isInteger(normalizedDay) || normalizedDay < 0 || normalizedDay > 6) return null;

  const hours = Math.floor(minutes / 60);
  const mins = minutes % 60;

  const nowDay = now.getDay();
  const daysUntil = (normalizedDay - nowDay + 7) % 7;

  const candidate = new Date(now);
  candidate.setDate(now.getDate() + daysUntil);
  candidate.setHours(hours, mins, 0, 0);

  if (candidate.getTime() <= now.getTime()) {
    candidate.setDate(candidate.getDate() + 7);
  }

  return candidate;
}

export function getNextScheduleBoundaryAt(
  schedules: readonly ScheduleBoundaryLike[],
  now: Date
): Date | null {
  let best: Date | null = null;

  for (const s of schedules) {
    if ('startAt' in s && 'endAt' in s) {
      const start = parseIsoToDate(s.startAt);
      const end = parseIsoToDate(s.endAt);
      const candidates = [start, end].filter(
        (d): d is Date => d !== null && d.getTime() > now.getTime()
      );

      for (const c of candidates) {
        if (!best || c.getTime() < best.getTime()) {
          best = c;
        }
      }
      continue;
    }

    const startMin = parseTimeOfDayToMinutes(s.startTime);
    const endMin = parseTimeOfDayToMinutes(s.endTime);
    if (startMin === null || endMin === null) continue;
    if (endMin <= startMin) continue;

    const candidates = [
      computeNextOccurrenceAt(now, s.dayOfWeek, s.startTime),
      computeNextOccurrenceAt(now, s.dayOfWeek, s.endTime),
    ].filter((d): d is Date => d !== null);

    for (const c of candidates) {
      if (!best || c.getTime() < best.getTime()) {
        best = c;
      }
    }
  }

  return best;
}

interface UseScheduleBoundaryInvalidationParams {
  schedules: readonly ScheduleBoundaryLike[];
  enabled?: boolean;
  onBoundary: () => void;
  /** Extra delay after boundary to avoid firing early (ms). */
  fireDelayMs?: number;
}

export function useScheduleBoundaryInvalidation({
  schedules,
  enabled = true,
  onBoundary,
  fireDelayMs = 1000,
}: UseScheduleBoundaryInvalidationParams): void {
  const onBoundaryRef = useRef(onBoundary);
  onBoundaryRef.current = onBoundary;

  useEffect(() => {
    if (!enabled) return;
    if (schedules.length === 0) return;

    let cancelled = false;
    let timeoutId: number | undefined;

    // Waits in as many steps as a browser timer needs.
    const waitUntil = (fireAt: number) => {
      const delay = Math.min(Math.max(fireAt - Date.now(), 0), MAX_TIMER_DELAY_MS);

      timeoutId = window.setTimeout(() => {
        if (cancelled) return;
        if (Date.now() < fireAt) {
          waitUntil(fireAt);
          return;
        }
        try {
          onBoundaryRef.current();
        } finally {
          scheduleNext();
        }
      }, delay);
    };

    const scheduleNext = () => {
      if (cancelled) return;

      const nextAt = getNextScheduleBoundaryAt(schedules, new Date());
      if (!nextAt) return;

      waitUntil(nextAt.getTime() + fireDelayMs);
    };

    scheduleNext();

    return () => {
      cancelled = true;
      if (timeoutId !== undefined) {
        window.clearTimeout(timeoutId);
      }
    };
  }, [enabled, schedules, fireDelayMs]);
}
