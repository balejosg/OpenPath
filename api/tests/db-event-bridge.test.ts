import { describe, test, after, mock } from 'node:test';
import assert from 'node:assert';
import { sendPgNotification } from '../src/db/notify.js';
import { pool } from '../src/db/pool.js';
import { createDbEventBridge, type DbEventPayload } from '../src/lib/db-event-bridge.js';
import { captureLogLines } from './helpers/log-capture.js';
import { TEST_RUN_ID } from './test-utils.js';

function sanitizeChannel(raw: string): string {
  return raw.replace(/[^a-zA-Z0-9_]/g, '_');
}

await describe('DB Event Bridge', async () => {
  const previous = process.env.OPENPATH_DB_EVENTS_CHANNEL;
  const channel = sanitizeChannel(`openpath_events_${TEST_RUN_ID}`);
  process.env.OPENPATH_DB_EVENTS_CHANNEL = channel;

  after(() => {
    process.env.OPENPATH_DB_EVENTS_CHANNEL = previous;
  });

  await test('delivers LISTEN/NOTIFY payloads to handler and ignores same-origin', async () => {
    const events: DbEventPayload[] = [];
    const bridge = createDbEventBridge({
      instanceId: 'instance-a',
      onEvent: (evt) => {
        events.push(evt);
      },
    });

    await bridge.ensureStarted();

    const gotEvent = new Promise<void>((resolve, reject) => {
      const interval = setInterval(() => {
        const hit = events.find((e) => e.type === 'group' && e.groupId === 'g1');
        if (!hit) return;
        clearInterval(interval);
        clearTimeout(timeout);
        resolve();
      }, 25);
      interval.unref();

      const timeout = setTimeout(() => {
        clearInterval(interval);
        reject(new Error('Timed out waiting for DB event'));
      }, 4000);
    });

    await sendPgNotification(channel, { type: 'group', groupId: 'g1', origin: 'instance-b' });
    await sendPgNotification(channel, { type: 'group', groupId: 'ignored', origin: 'instance-a' });

    await gotEvent;

    assert.ok(events.some((e) => e.type === 'group' && e.groupId === 'g1'));
    assert.ok(!events.some((e) => e.type === 'group' && e.groupId === 'ignored'));

    await bridge.stop();
  });

  await test('notify contains serialization failures instead of rejecting', async () => {
    const events: DbEventPayload[] = [];
    const bridge = createDbEventBridge({
      instanceId: 'instance-a',
      onEvent: (evt) => {
        events.push(evt);
      },
    });
    const circular: Record<string, unknown> = {};
    circular.self = circular;

    await bridge.notify(circular as unknown as DbEventPayload);

    assert.deepEqual(events, []);
  });

  await test('concurrent ensureStarted calls share one listening client', async () => {
    const bridge = createDbEventBridge({
      instanceId: 'instance-a',
      onEvent: () => undefined,
    });

    await Promise.all([bridge.ensureStarted(), bridge.ensureStarted()]);
    await bridge.stop();
  });

  await test('ensureStarted contains connection failures and retries after them', async () => {
    const connect = mock.method(pool, 'connect', () =>
      Promise.reject(new Error('connect refused'))
    );
    const bridge = createDbEventBridge({
      instanceId: 'instance-a',
      onEvent: () => undefined,
    });

    await bridge.ensureStarted();

    connect.mock.restore();

    await bridge.ensureStarted();
    await bridge.stop();
  });

  await test('delivers machine-refresh with sanitized hostnames and ignores unknown event types', async () => {
    const events: DbEventPayload[] = [];
    const bridge = createDbEventBridge({
      instanceId: 'instance-a',
      onEvent: (evt) => {
        events.push(evt);
      },
    });
    await bridge.ensureStarted();

    // An unknown type (mixed-version deploy) must not throw nor reach the handler.
    await sendPgNotification(channel, { type: 'future-event', origin: 'instance-b' });
    await sendPgNotification(channel, {
      type: 'machine-refresh',
      hostnames: ['pc-1', '', 42, 'pc-2'],
      origin: 'instance-b',
    });

    const deadline = Date.now() + 4000;
    while (!events.some((e) => e.type === 'machine-refresh') && Date.now() < deadline) {
      await new Promise((resolve) => setTimeout(resolve, 25));
    }
    await bridge.stop();

    assert.deepStrictEqual(events, [
      { type: 'machine-refresh', hostnames: ['pc-1', 'pc-2'], origin: 'instance-b' },
    ]);
  });

  const listeners = async (): Promise<number[]> => {
    const result = await pool.query<{ pid: number }>(
      'SELECT pid FROM pg_stat_activity WHERE query = $1',
      [`LISTEN ${channel}`]
    );
    return result.rows.map((row) => row.pid);
  };

  async function until(condition: () => boolean | Promise<boolean>): Promise<void> {
    const deadline = Date.now() + 4000;
    while (!(await condition())) {
      assert.ok(Date.now() < deadline, 'timed out');
      await new Promise((resolve) => setTimeout(resolve, 20));
    }
  }

  const pause = (ms: number): Promise<void> => new Promise((resolve) => setTimeout(resolve, ms));
  const count = (text: string, part: string): number => text.split(part).length - 1;

  /** Makes the next `failures` connections for listening fail; queries keep working. */
  function refuseConnections(failures: number): { tries: () => number; restore: () => void } {
    const connect = pool.connect.bind(pool) as (...args: unknown[]) => unknown;
    let tries = 0;
    const mocked = mock.method(pool, 'connect', ((...args: unknown[]) => {
      // `pool.query` connects with a callback, the listener without one.
      if (args.length > 0) return connect(...args);
      tries += 1;
      return tries > failures ? connect() : Promise.reject(new Error('connect refused'));
    }) as typeof pool.connect);
    return {
      tries: () => tries,
      restore: (): void => {
        mocked.mock.restore();
      },
    };
  }

  function recordingBridge(): {
    bridge: ReturnType<typeof createDbEventBridge>;
    events: DbEventPayload[];
  } {
    const events: DbEventPayload[] = [];
    const bridge = createDbEventBridge({
      instanceId: 'instance-a',
      firstRetryMs: 20,
      onEvent: (event) => {
        events.push(event);
      },
    });
    return { bridge, events };
  }

  await test('listens again by itself after the connection is lost, and says so once', async () => {
    const { bridge, events } = recordingBridge();

    const output = await captureLogLines(async () => {
      await Promise.all([bridge.ensureStarted(), bridge.ensureStarted()]);
      const [first, ...others] = await listeners();
      assert.ok(first);
      assert.equal(others.length, 0);
      assert.deepEqual(events, []);

      await pool.query('SELECT pg_terminate_backend($1)', [first]);
      await until(() => events.length > 0);
      await sendPgNotification(channel, { type: 'group', groupId: 'after', origin: 'instance-b' });
      await until(() => events.length > 1);

      const now = await listeners();
      assert.equal(now.length, 1);
      assert.notEqual(now[0], first);
    });
    await bridge.stop();

    assert.deepEqual(events, [
      { type: 'broadcast' },
      { type: 'group', groupId: 'after', origin: 'instance-b' },
    ]);
    assert.equal(count(output, 'DB event bridge connection lost'), 1, output);
    assert.equal(count(output, 'DB event bridge listening again'), 1, output);
    await until(async () => (await listeners()).length === 0);
  });

  await test('retries a failed first start without a caller, warning once', async () => {
    const { bridge, events } = recordingBridge();
    const connections = refuseConnections(3);

    const output = await captureLogLines(async () => {
      await bridge.ensureStarted();
      await until(async () => (await listeners()).length === 1);
    });
    connections.restore();
    await bridge.stop();

    assert.equal(connections.tries(), 4);
    assert.equal(count(output, 'Failed to start DB event bridge'), 1, output);
    // Nothing was listened to before, so there is nothing to refresh.
    assert.deepEqual(events, []);
  });

  await test('stop() cancels a pending retry', async () => {
    const { bridge } = recordingBridge();
    const connections = refuseConnections(Number.POSITIVE_INFINITY);

    await bridge.ensureStarted();
    await bridge.stop();
    await pause(100);
    connections.restore();

    assert.equal(connections.tries(), 1);
  });

  await test('stop() during a refused start schedules no retry', async () => {
    const { bridge } = recordingBridge();
    const connections = refuseConnections(Number.POSITIVE_INFINITY);

    const starting = bridge.ensureStarted();
    await bridge.stop();
    await starting;
    await pause(100);
    connections.restore();

    assert.equal(connections.tries(), 1);
  });

  await test('stop() during a start leaves no listening connection', async () => {
    const { bridge } = recordingBridge();

    const starting = bridge.ensureStarted();
    await bridge.stop();
    await starting;

    await until(async () => (await listeners()).length === 0);
  });
});
