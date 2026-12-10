import { BROWSER_ACTIVITY_INTERVAL_MS } from './runtime-dependency-protocol.js';

export interface BrowserActivityReporterOptions {
  send: () => Promise<unknown>;
  isCapable: () => boolean;
  intervalMs?: number;
  now?: () => number;
  onError?: (error: unknown) => void;
}

export interface BrowserActivityReporter {
  noteActivity: () => void;
}

/**
 * Throttled local browser-activity heartbeat. Sends at most one
 * `record-browser-activity` pulse per `intervalMs` while the persistent native
 * host announces the `browser-activity` capability. Never throws and never
 * includes URLs or domains.
 */
export function createBrowserActivityReporter(
  options: BrowserActivityReporterOptions
): BrowserActivityReporter {
  const intervalMs = Math.max(1, options.intervalMs ?? BROWSER_ACTIVITY_INTERVAL_MS);
  const now = options.now ?? ((): number => Date.now());
  let lastSentAt: number | null = null;
  let inFlight = false;

  function noteActivity(): void {
    if (!options.isCapable() || inFlight) {
      return;
    }
    const current = now();
    if (lastSentAt !== null && current - lastSentAt < intervalMs) {
      return;
    }
    inFlight = true;
    lastSentAt = current;
    void options
      .send()
      .catch((error: unknown) => {
        options.onError?.(error);
      })
      .finally(() => {
        inFlight = false;
      });
  }

  return {
    noteActivity,
  };
}
