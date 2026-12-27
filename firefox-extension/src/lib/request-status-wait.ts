/**
 * Waits for the decision on a submitted unblock request, listening to two
 * independent signals: the computer's own policy (no server traffic) and the
 * request status on the server (rejections, and approvals the computer has
 * not received).
 */
import { withTimeoutOrFallback } from './async-timeout.js';

export const REQUEST_STATUS_WAIT_LIMIT_MS = 60 * 60_000;
export const SERVER_CHECK_INTERVAL_MS = 15_000;
export const LOCAL_CHECK_INTERVAL_MS = 2_000;
const LOCAL_CHECK_TIMEOUT_MS = 10_000;
/** The first look at a policy version, plus 5 repeats while it cannot tell. */
const LOCAL_CHECK_ATTEMPTS = 6;
const SERVER_CHECK_JITTER_RATIO = 0.2;
const MAX_RETRY_AFTER_MS = 60_000;

export type RequestDecision =
  | { kind: 'allowed-locally' }
  | { kind: 'approved'; domain?: string }
  | { kind: 'rejected' }
  | { kind: 'failed'; httpStatus: number; error?: string }
  | { kind: 'timeout' };

interface ServerAnswer {
  decision?: RequestDecision;
  retryAfterMs?: number | null;
}

export interface LocalPolicyProbe {
  /** The version of the computer's policy. Cheap to ask; `null` when unknown. */
  readVersion: () => Promise<string | null>;
  /** Whether the computer allows the page now. Costs a host process; `null` when it cannot tell. */
  isAllowed: () => Promise<boolean | null>;
}

export interface RequestDecisionWaitInput {
  /** The time limit counts from here, so a resumed wait does not extend it. */
  submittedAt: number;
  checkServer: () => Promise<Response>;
  localPolicy?: LocalPolicyProbe;
  delay: (ms: number) => Promise<void>;
  random?: () => number;
  localCheckTimeoutMs?: number;
}

/** Jittered, so that a class sharing one public address does not ask in step. */
export function getServerCheckDelayMs(random: () => number = Math.random): number {
  return Math.round(SERVER_CHECK_INTERVAL_MS * (1 + random() * SERVER_CHECK_JITTER_RATIO));
}

function parseRetryAfterMs(value: string | null): number | null {
  const seconds = /^\d+$/.test(value ?? '') ? Number(value) : 0;
  return seconds > 0 ? Math.min(seconds * 1_000, MAX_RETRY_AFTER_MS) : null;
}

async function askServer(checkServer: () => Promise<Response>): Promise<ServerAnswer> {
  let response: Response;
  try {
    response = await checkServer();
  } catch {
    return {};
  }
  if (response.status === 408 || response.status === 429 || response.status >= 500) {
    return { retryAfterMs: parseRetryAfterMs(response.headers.get('Retry-After')) };
  }

  const payload = (await response.json().catch(() => ({}))) as {
    success?: boolean;
    status?: string;
    domain?: string;
    error?: string;
  };
  if (!response.ok || payload.success === false) {
    return {
      decision: {
        kind: 'failed',
        httpStatus: response.status,
        ...(payload.error !== undefined ? { error: payload.error } : {}),
      },
    };
  }
  if (payload.status === 'approved') {
    return {
      decision: { kind: 'approved', ...(payload.domain ? { domain: payload.domain } : {}) },
    };
  }
  return payload.status === 'rejected' ? { decision: { kind: 'rejected' } } : {};
}

export function waitForRequestDecision(input: RequestDecisionWaitInput): Promise<RequestDecision> {
  const deadline = input.submittedAt + REQUEST_STATUS_WAIT_LIMIT_MS;
  let settled = false;
  const isOver = (): boolean => settled;

  async function watchServer(): Promise<RequestDecision> {
    for (;;) {
      const answer = await askServer(input.checkServer);
      if (answer.decision) {
        return answer.decision;
      }
      const remaining = deadline - Date.now();
      if (isOver() || remaining <= 0) {
        return { kind: 'timeout' };
      }
      await input.delay(
        Math.min(answer.retryAfterMs ?? getServerCheckDelayMs(input.random), remaining)
      );
      if (isOver()) {
        return { kind: 'timeout' };
      }
    }
  }

  /**
   * True once the computer goes from not allowing the page to allowing it. A
   * page already allowed at the start is blocked for another reason (a path or
   * subdomain rule), so this signal says nothing about it.
   *
   * The page is checked at the start and then only when the policy version
   * changes, because each check starts a host process.
   */
  async function watchLocal(probe: LocalPolicyProbe): Promise<boolean> {
    const bounded = <T>(query: Promise<T | null>): Promise<T | null> =>
      withTimeoutOrFallback(query, input.localCheckTimeoutMs ?? LOCAL_CHECK_TIMEOUT_MS, null);
    // Read before the first check, so that a change in between is not missed.
    let examined = await bounded(probe.readVersion());
    let attemptsLeft = LOCAL_CHECK_ATTEMPTS;
    let due = true;
    let hasBaseline = false;
    while (!isOver() && Date.now() < deadline) {
      if (due) {
        const allowed = await bounded(probe.isAllowed());
        if (isOver()) {
          break;
        }
        if (allowed === true) {
          return hasBaseline;
        }
        hasBaseline ||= allowed === false;
        attemptsLeft = allowed === null ? attemptsLeft - 1 : 0;
      }
      await input.delay(LOCAL_CHECK_INTERVAL_MS);
      if (isOver()) {
        break;
      }
      const version = await bounded(probe.readVersion());
      if (version !== null && version !== examined) {
        examined = version;
        attemptsLeft = LOCAL_CHECK_ATTEMPTS;
      }
      due = version !== null && attemptsLeft > 0;
    }
    return false;
  }

  return new Promise((resolve, reject) => {
    const settle = (decision: RequestDecision): void => {
      if (!settled) {
        settled = true;
        resolve(decision);
      }
    };
    watchServer().then(settle, reject);
    if (input.localPolicy) {
      void watchLocal(input.localPolicy).then((allowed) => {
        if (allowed) {
          settle({ kind: 'allowed-locally' });
        }
      }, reject);
    }
  });
}
