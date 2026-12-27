import type { Notification, PoolClient } from 'pg';
import { getErrorMessage } from '@openpath/shared';
import { listenToPgChannel, sendPgNotification, stopListeningToPgChannel } from '../db/notify.js';
import { logger } from './logger.js';

export type DbEventPayload =
  | { type: 'group'; groupId: string; origin?: string }
  | { type: 'classroom'; classroomId: string; origin?: string }
  | { type: 'agent-update'; build?: string; hostnames?: string[]; origin?: string }
  | { type: 'machine-refresh'; hostnames: string[]; origin?: string }
  | { type: 'broadcast'; origin?: string };

export interface DbEventBridge {
  ensureStarted: () => Promise<void>;
  stop: () => Promise<void>;
  notify: (event: DbEventPayload) => Promise<void>;
}

function resolveDbEventChannel(): string {
  const raw = process.env.OPENPATH_DB_EVENTS_CHANNEL ?? 'openpath_events';
  return /^[a-zA-Z0-9_]+$/.test(raw) ? raw : 'openpath_events';
}

const MAX_RETRY_MS = 30_000;

export function createDbEventBridge(params: {
  instanceId: string;
  /** Delay before the first retry of a lost or refused LISTEN connection. */
  firstRetryMs?: number;
  onEvent: (event: DbEventPayload) => void;
}): DbEventBridge {
  const channel = resolveDbEventChannel();

  const firstRetryMs = params.firstRetryMs ?? 1000;
  let client: PoolClient | null = null;
  let startPromise: Promise<void> | null = null;
  let retryTimer: NodeJS.Timeout | undefined;
  let retryMs = firstRetryMs;
  let failing = false;
  let hasListened = false;
  let stopped = false;

  async function notify(event: DbEventPayload): Promise<void> {
    try {
      await sendPgNotification(channel, event);
    } catch (error: unknown) {
      logger.warn('Failed to NOTIFY DB event channel', {
        channel,
        error: getErrorMessage(error),
      });
    }
  }

  function handleNotificationPayload(payload: string | null): void {
    if (!payload) return;
    let parsed: unknown;
    try {
      parsed = JSON.parse(payload);
    } catch {
      return;
    }

    const evt = parsed as Partial<DbEventPayload>;

    if (evt.origin && evt.origin === params.instanceId) {
      return;
    }

    if (evt.type === 'group' && typeof evt.groupId === 'string' && evt.groupId.length > 0) {
      const origin = evt.origin;
      params.onEvent(
        origin
          ? { type: 'group', groupId: evt.groupId, origin }
          : { type: 'group', groupId: evt.groupId }
      );
      return;
    }

    if (
      evt.type === 'classroom' &&
      typeof evt.classroomId === 'string' &&
      evt.classroomId.length > 0
    ) {
      const origin = evt.origin;
      params.onEvent(
        origin
          ? { type: 'classroom', classroomId: evt.classroomId, origin }
          : { type: 'classroom', classroomId: evt.classroomId }
      );
      return;
    }

    if (evt.type === 'broadcast') {
      const origin = evt.origin;
      params.onEvent(origin ? { type: 'broadcast', origin } : { type: 'broadcast' });
      return;
    }

    if (evt.type === 'machine-refresh') {
      if (!Array.isArray(evt.hostnames)) return;
      const event: Extract<DbEventPayload, { type: 'machine-refresh' }> = {
        type: 'machine-refresh',
        hostnames: evt.hostnames.filter(
          (hostname): hostname is string => typeof hostname === 'string' && hostname.length > 0
        ),
      };
      if (evt.origin) {
        event.origin = evt.origin;
      }
      params.onEvent(event);
      return;
    }

    if (evt.type === 'agent-update') {
      const event: Extract<DbEventPayload, { type: 'agent-update' }> = { type: 'agent-update' };
      if (typeof evt.build === 'string' && evt.build.length > 0) {
        event.build = evt.build;
      }
      if (Array.isArray(evt.hostnames)) {
        event.hostnames = evt.hostnames.filter(
          (hostname): hostname is string => typeof hostname === 'string' && hostname.length > 0
        );
      }
      if (evt.origin) {
        event.origin = evt.origin;
      }
      params.onEvent(event);
    }
  }

  function scheduleRetry(): void {
    if (stopped) return;
    retryTimer = setTimeout(() => {
      void start();
    }, retryMs);
    retryTimer.unref();
    retryMs = Math.min(retryMs * 2, MAX_RETRY_MS);
  }

  function handleConnectionLost(lost: PoolClient, error?: Error): void {
    // One loss may be told twice ('error', then 'end').
    if (client !== lost) return;
    client = null;
    failing = true;
    logger.warn('DB event bridge connection lost', {
      channel,
      error: error && getErrorMessage(error),
    });
    stopListeningToPgChannel(lost);
    scheduleRetry();
  }

  async function connect(): Promise<void> {
    try {
      client = await listenToPgChannel({
        channel,
        onNotification: (msg: Notification) => {
          handleNotificationPayload(msg.payload ?? null);
        },
        onLost: handleConnectionLost,
      });
    } catch (error: unknown) {
      if (!failing) {
        failing = true;
        logger.warn('Failed to start DB event bridge', { error: getErrorMessage(error) });
      }
      scheduleRetry();
      return;
    }

    logger.info(failing ? 'DB event bridge listening again' : 'DB event bridge listening', {
      channel,
    });
    failing = false;
    retryMs = firstRetryMs;

    // Events sent while nothing was listening are lost: have everyone look again.
    if (hasListened) params.onEvent({ type: 'broadcast' });
    hasListened = true;
  }

  function start(): Promise<void> {
    clearTimeout(retryTimer);
    startPromise ??= connect().finally(() => {
      startPromise = null;
    });
    return startPromise;
  }

  async function ensureStarted(): Promise<void> {
    stopped = false;
    if (client) return;
    await start();
  }

  async function stop(): Promise<void> {
    stopped = true;
    clearTimeout(retryTimer);
    await startPromise;

    if (client) stopListeningToPgChannel(client);
    client = null;
    retryMs = firstRetryMs;
    failing = false;
    hasListened = false;
  }

  return {
    ensureStarted,
    stop,
    notify,
  };
}
