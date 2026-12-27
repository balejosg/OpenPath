import assert from 'node:assert';
import { describe, test } from 'node:test';

import {
  LOCAL_CHECK_INTERVAL_MS,
  REQUEST_STATUS_WAIT_LIMIT_MS,
  getServerCheckDelayMs,
  waitForRequestDecision,
  type RequestDecision,
} from '../src/lib/request-status-wait.js';
import { installFakeClock, type FakeClock } from './fake-clock.js';

type Answer = () => Response;

function reply(payload: unknown, status = 200, headers: Record<string, string> = {}): Answer {
  return () => new Response(JSON.stringify(payload), { status, headers });
}

const pending = reply({ success: true, status: 'pending' });
const approved = reply({ success: true, status: 'approved', domain: 'approved.example' });
const networkError: Answer = () => {
  throw new TypeError('NetworkError when attempting to fetch resource.');
};

interface WaitRun {
  decision: RequestDecision;
  /** Elapsed time since submission at each server check, version read and local check. */
  serverChecks: number[];
  versionReads: number[];
  localChecks: number[];
}

interface FakePolicy {
  version: (clock: FakeClock, call: number) => Promise<string | null>;
  allowed: (clock: FakeClock, call: number) => Promise<boolean | null>;
}

/** Runs a wait on fake time. The last answer of each list repeats. */
async function runWait(options: {
  server: Answer[];
  local?: FakePolicy;
  localCheckTimeoutMs?: number;
  startElapsedMs?: number;
}): Promise<WaitRun> {
  const clock = installFakeClock();
  const submittedAt = clock.now;
  clock.advance(options.startElapsedMs ?? 0);
  const serverChecks: number[] = [];
  const versionReads: number[] = [];
  const localChecks: number[] = [];
  const local = options.local;

  try {
    const decision = await waitForRequestDecision({
      submittedAt,
      checkServer: () => {
        const answer = options.server[Math.min(serverChecks.length, options.server.length - 1)];
        serverChecks.push(clock.now - submittedAt);
        return Promise.resolve().then(answer ?? pending);
      },
      ...(local
        ? {
            localPolicy: {
              readVersion: (): Promise<string | null> => {
                versionReads.push(clock.now - submittedAt);
                return local.version(clock, versionReads.length);
              },
              isAllowed: (): Promise<boolean | null> => {
                localChecks.push(clock.now - submittedAt);
                return local.allowed(clock, localChecks.length);
              },
            },
          }
        : {}),
      ...(options.localCheckTimeoutMs !== undefined
        ? { localCheckTimeoutMs: options.localCheckTimeoutMs }
        : {}),
      delay: clock.delay,
      random: () => 0,
    });
    const run = {
      decision,
      serverChecks: [...serverChecks],
      versionReads: [...versionReads],
      localChecks: [...localChecks],
    };

    // Both loops must have stopped: run whatever was still scheduled.
    await new Promise((resolve) => setTimeout(resolve, 30));
    assert.equal(serverChecks.length, run.serverChecks.length);
    assert.equal(versionReads.length, run.versionReads.length);
    assert.equal(localChecks.length, run.localChecks.length);
    return run;
  } finally {
    clock.restore();
  }
}

/** Successive answers; the last one repeats. */
function answers<T>(...list: T[]): (clock: FakeClock, call: number) => Promise<T> {
  return (_clock, call) => Promise.resolve(list[Math.min(call, list.length) - 1] as T);
}

/** A policy that changes before every read, so that every read leads to a check. */
function changingPolicy(allowed: FakePolicy['allowed']): FakePolicy {
  return { version: (_clock, call) => Promise.resolve(`v${call.toString()}`), allowed };
}

void describe('server check delay', () => {
  void test('is 15 s with at most 20 % of random jitter', () => {
    assert.equal(
      getServerCheckDelayMs(() => 0),
      15_000
    );
    assert.equal(
      getServerCheckDelayMs(() => 0.5),
      16_500
    );
    assert.equal(
      getServerCheckDelayMs(() => 1),
      18_000
    );
    for (let i = 0; i < 100; i += 1) {
      const delay = getServerCheckDelayMs();
      assert.ok(delay >= 15_000 && delay <= 18_000, String(delay));
    }
  });
});

void describe('waiting for a request decision', () => {
  void test('asks the server at once and then every 15 s', async () => {
    const { decision, serverChecks } = await runWait({
      server: [pending, pending, pending, pending, approved],
    });

    assert.deepEqual(decision, { kind: 'approved', domain: 'approved.example' });
    assert.deepEqual(serverChecks, [0, 15_000, 30_000, 45_000, 60_000]);
  });

  void test('makes at most 26 server calls in 5 minutes', async () => {
    const { serverChecks } = await runWait({
      server: [pending],
      local: changingPolicy(answers(false)),
    });

    const firstFiveMinutes = serverChecks.filter((elapsed) => elapsed <= 300_000).length;
    assert.ok(firstFiveMinutes <= 26, String(firstFiveMinutes));
  });

  void test('returns a rejection and stops the local check', async () => {
    const { decision, localChecks } = await runWait({
      server: [pending, reply({ success: true, status: 'rejected' })],
      local: changingPolicy(answers(false)),
    });

    assert.deepEqual(decision, { kind: 'rejected' });
    assert.ok(localChecks.length > 1);
  });

  void test('checks the computer once in 10 minutes without policy changes', async () => {
    const { decision, versionReads, localChecks } = await runWait({
      server: [...Array.from({ length: 40 }, () => pending), approved],
      local: { version: answers('v1'), allowed: answers(false) },
    });

    assert.equal(decision.kind, 'approved');
    assert.deepEqual(localChecks, [0]);
    assert.ok(versionReads.length >= 300, String(versionReads.length));
    assert.equal(LOCAL_CHECK_INTERVAL_MS, 2_000);
  });

  void test('ends as soon as a new policy version allows the page', async () => {
    const { decision, serverChecks, versionReads, localChecks } = await runWait({
      server: [pending],
      local: { version: answers('v1', 'v1', 'v1', 'v2'), allowed: answers(false, true) },
    });

    assert.deepEqual(decision, { kind: 'allowed-locally' });
    assert.deepEqual(serverChecks, [0]);
    assert.deepEqual(versionReads, [0, 2_000, 4_000, 6_000]);
    assert.deepEqual(localChecks, [0, 6_000]);
  });

  void test('looks once at each new version, and keeps waiting on an unrelated one', async () => {
    const { decision, localChecks } = await runWait({
      server: [pending, pending, approved],
      local: { version: answers('v1', 'v2'), allowed: answers(false) },
    });

    assert.equal(decision.kind, 'approved');
    assert.deepEqual(localChecks, [0, 2_000]);
  });

  void test('ignores the local check when it was already allowed at the start', async () => {
    const { decision, localChecks } = await runWait({
      server: [pending, pending, approved],
      local: changingPolicy(answers(true, false, true)),
    });

    assert.equal(decision.kind, 'approved');
    assert.equal(localChecks.length, 1);
  });

  void test('takes the first answered local check as the baseline', async () => {
    const allowedAtFirstAnswer = await runWait({
      server: [pending, pending, approved],
      local: { version: answers('v1'), allowed: answers(null, null, true) },
    });
    assert.equal(allowedAtFirstAnswer.decision.kind, 'approved');
    assert.deepEqual(allowedAtFirstAnswer.localChecks, [0, 2_000, 4_000]);

    const blockedAtFirstAnswer = await runWait({
      server: [pending],
      local: { version: answers('v1', 'v1', 'v2'), allowed: answers(null, false, true) },
    });
    assert.equal(blockedAtFirstAnswer.decision.kind, 'allowed-locally');
    assert.deepEqual(blockedAtFirstAnswer.localChecks, [0, 2_000, 4_000]);
  });

  void test('repeats a check that cannot tell at most 5 times per version', async () => {
    const { localChecks } = await runWait({
      server: [...Array.from({ length: 8 }, () => pending), approved],
      local: {
        version: (clock) => Promise.resolve(clock.elapsed() < 60_000 ? 'v1' : 'v2'),
        allowed: answers(null),
      },
    });

    const attempts = [0, 2_000, 4_000, 6_000, 8_000, 10_000];
    assert.deepEqual(localChecks, [...attempts, ...attempts.map((at) => at + 60_000)]);
  });

  void test('does not check the computer while the version is unavailable', async () => {
    const { decision, localChecks } = await runWait({
      server: [pending, pending, approved],
      local: { version: answers(null), allowed: answers(false, true) },
    });

    assert.equal(decision.kind, 'approved');
    assert.deepEqual(localChecks, [0]);
  });

  void test('checks again once a version becomes available', async () => {
    const { decision, localChecks } = await runWait({
      server: [pending],
      local: { version: answers(null, null, 'v1'), allowed: answers(false, true) },
    });

    assert.deepEqual(decision, { kind: 'allowed-locally' });
    assert.deepEqual(localChecks, [0, 4_000]);
  });

  void test('still hears the server when the computer never answers', async () => {
    const unavailable = (): Promise<never> => Promise.reject(new Error('native host unavailable'));
    const { decision } = await runWait({
      server: [pending, pending, approved],
      local: { version: unavailable, allowed: unavailable },
    });

    assert.equal(decision.kind, 'approved');
  });

  void test('does not overlap local checks and gives up on an unanswered one', async () => {
    let inFlight = 0;
    let maxInFlight = 0;
    const tracked = <T>(value: T): Promise<T> => {
      inFlight += 1;
      maxInFlight = Math.max(maxInFlight, inFlight);
      return new Promise((resolve) => {
        setImmediate(() => {
          inFlight -= 1;
          resolve(value);
        });
      });
    };
    const { decision } = await runWait({
      server: [pending],
      localCheckTimeoutMs: 5,
      local: {
        version: (_clock, call) =>
          call === 2 ? new Promise<string>(() => undefined) : tracked(`v${call.toString()}`),
        allowed: (_clock, call) =>
          call === 1 ? new Promise<boolean>(() => undefined) : tracked(call > 3),
      },
    });

    assert.deepEqual(decision, { kind: 'allowed-locally' });
    assert.equal(maxInFlight, 1);
  });

  void test('settles once when both signals arrive at the same moment', async () => {
    const { decision } = await runWait({
      server: [pending, approved],
      local: changingPolicy((clock) => Promise.resolve(clock.elapsed() >= 14_000)),
    });

    assert.ok(decision.kind === 'approved' || decision.kind === 'allowed-locally');
  });

  void test('keeps waiting through transient failures', async () => {
    const { decision, serverChecks } = await runWait({
      server: [
        networkError,
        reply({ success: false, error: 'timeout' }, 408),
        reply({ success: false, error: 'Too many requests' }, 429),
        reply({ success: false }, 500),
        reply({}, 503),
        (): Response => new Response('<html>Bad gateway</html>', { status: 502 }),
        approved,
      ],
    });

    assert.equal(decision.kind, 'approved');
    assert.equal(serverChecks.length, 7);
  });

  void test('honours Retry-After in seconds, capped at 60 s', async () => {
    const limited = (retryAfter: string): Answer => reply({}, 429, { 'Retry-After': retryAfter });
    const { serverChecks } = await runWait({
      server: [
        limited('7'),
        limited('600'),
        reply({}, 503, { 'Retry-After': '30' }),
        limited('Wed, 21 Oct 2026 07:28:00 GMT'),
        limited('0'),
        approved,
      ],
    });

    // The last two are unusable, so the normal delay applies.
    const gaps = serverChecks.slice(1).map((at, index) => at - (serverChecks[index] ?? 0));
    assert.deepEqual(gaps, [7_000, 60_000, 30_000, 15_000, 15_000]);
  });

  void test('ends on any other client error', async () => {
    const { decision, serverChecks } = await runWait({
      server: [pending, reply({ success: false, error: 'Request not found' }, 404), approved],
    });

    assert.deepEqual(decision, { kind: 'failed', httpStatus: 404, error: 'Request not found' });
    assert.equal(serverChecks.length, 2);
  });

  void test('ends on an unsuccessful payload with an ok status', async () => {
    const { decision } = await runWait({ server: [reply({ success: false }), approved] });

    assert.deepEqual(decision, { kind: 'failed', httpStatus: 200 });
  });

  void test('gives up 60 minutes after submission, checking the server once at the limit', async () => {
    assert.equal(REQUEST_STATUS_WAIT_LIMIT_MS, 3_600_000);

    const { decision, serverChecks } = await runWait({ server: [pending] });

    assert.deepEqual(decision, { kind: 'timeout' });
    assert.equal(serverChecks.at(-1), REQUEST_STATUS_WAIT_LIMIT_MS);
  });

  void test('counts the limit from submission, not from the start of the wait', async () => {
    const { decision, serverChecks } = await runWait({
      server: [pending],
      startElapsedMs: REQUEST_STATUS_WAIT_LIMIT_MS - 20_000,
    });

    assert.deepEqual(decision, { kind: 'timeout' });
    assert.deepEqual(serverChecks, [3_580_000, 3_595_000, 3_600_000]);
  });
});
