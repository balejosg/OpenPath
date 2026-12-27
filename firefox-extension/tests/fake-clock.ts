/**
 * Virtual time for tests. Timers run in due order, moving `Date.now()` forward,
 * once the asynchronous work started by the previous one has had a chance to run.
 */
export interface FakeClock {
  now: number;
  /** Delays of the timers that have fired, in firing order. */
  readonly delays: number[];
  elapsed(): number;
  advance(ms: number): void;
  /** Drops the pending timers, as unloading the page that set them would. */
  freeze(): void;
  /** Keeps time from passing `elapsedMs`: later timers stay pending. */
  holdAt(elapsedMs: number): void;
  /** True once every timer up to the horizon has fired and a later one waits. */
  isHeld(): boolean;
  setTimeout: (listener: () => void, ms: number) => void;
  delay: (ms: number) => Promise<void>;
  restore(): void;
}

interface Timer {
  due: number;
  ms: number;
  listener: () => void;
}

const TURNS_BETWEEN_TIMERS = 5;

export function installFakeClock(): FakeClock {
  const originalDateNow = Date.now;
  const startedAt = 1_000_000;
  let timers: Timer[] = [];
  let pumping = false;
  let horizon = Number.POSITIVE_INFINITY;

  function isHeld(): boolean {
    return timers.length > 0 && timers.every((timer) => timer.due > horizon);
  }

  function startPump(): void {
    if (!pumping && timers.length > 0) {
      pumping = true;
      pump(TURNS_BETWEEN_TIMERS);
    }
  }

  function pump(turns: number): void {
    setImmediate(() => {
      if (turns > 0) {
        pump(turns - 1);
        return;
      }
      // Stable sort: timers due at the same moment keep their creation order.
      timers.sort((a, b) => a.due - b.due);
      const next = isHeld() ? undefined : timers.shift();
      if (!next) {
        pumping = false;
        return;
      }
      clock.now = Math.max(clock.now, next.due);
      clock.delays.push(next.ms);
      next.listener();
      pump(TURNS_BETWEEN_TIMERS);
    });
  }

  const clock: FakeClock = {
    now: startedAt,
    delays: [],
    elapsed: () => clock.now - startedAt,
    advance: (ms) => {
      clock.now += ms;
    },
    freeze: () => {
      timers = [];
    },
    holdAt: (elapsedMs) => {
      horizon = startedAt + elapsedMs;
      startPump();
    },
    isHeld,
    setTimeout: (listener, ms) => {
      timers.push({ due: clock.now + ms, ms, listener });
      startPump();
    },
    delay: (ms) =>
      new Promise((resolve) => {
        clock.setTimeout(resolve, ms);
      }),
    restore: () => {
      clock.freeze();
      Date.now = originalDateNow;
    },
  };
  Date.now = (): number => clock.now;
  return clock;
}
