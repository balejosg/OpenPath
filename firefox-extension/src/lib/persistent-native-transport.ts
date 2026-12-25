import type { Browser, Runtime } from 'webextension-polyfill';

import { getErrorMessage } from './logger.js';
import { recordExtensionDiagnostic } from './extension-diagnostics.js';
import {
  NATIVE_HOST_PROTOCOL_VERSION,
  NATIVE_TRANSPORT_LIVENESS_PING_TIMEOUT_MS,
  NATIVE_TRANSPORT_LIVENESS_STALE_MS,
  NATIVE_TRANSPORT_PROBE_TIMEOUT_MS,
  NATIVE_TRANSPORT_RECONNECT_BASE_DELAY_MS,
  NATIVE_TRANSPORT_RECONNECT_MAX_DELAY_MS,
  NATIVE_TRANSPORT_REQUEST_TIMEOUT_MS,
} from './runtime-dependency-protocol.js';

export interface PersistentNativeTransportLogger {
  error: (message: string, context?: Record<string, unknown>) => void;
  info: (message: string, context?: Record<string, unknown>) => void;
}

export interface PersistentNativeTransportOptions {
  browserApi: Browser;
  hostName: string;
  logger: PersistentNativeTransportLogger;
  /** Capability probe timeout after connectNative (covers a cold host start). */
  probeTimeoutMs?: number;
  /**
   * Default per-request timeout for calls without an action-specific one. A
   * timed-out call is rejected but does not disconnect the port by itself
   * (Phase 2D); only the liveness rule can tear it down.
   */
  requestTimeoutMs?: number;
  /** A timed-out call only probes liveness after this much host silence. */
  livenessStaleMs?: number;
  /** Liveness probe ping timeout: if it also expires the port is considered dead. */
  livenessPingTimeoutMs?: number;
  reconnectBaseDelayMs?: number;
  reconnectMaxDelayMs?: number;
  now?: () => number;
}

export type PersistentNativeTransportState =
  | 'idle'
  /** Port opening / capability probe in flight. */
  | 'connecting'
  /** Port open and the host announced capabilities. */
  | 'ready'
  /** Port open but the host is an older agent without capabilities. */
  | 'legacy'
  /** Port dropped or unhealthy; reconnect is throttled by exponential backoff. */
  | 'backoff';

export interface PersistentNativeTransport {
  /** Opens the port when idle (or when the backoff window has elapsed) and probes capabilities. */
  ensureConnected: () => Promise<boolean>;
  /** True while the port/capability probe is in flight (decision not known yet). */
  isConnecting: () => boolean;
  /** Waits for an in-flight connection for at most `timeoutMs`; true only when ready. */
  waitUntilReady: (timeoutMs: number) => Promise<boolean>;
  isReady: () => boolean;
  supports: (capability: string) => boolean;
  getProtocolVersion: () => number;
  /** Current lifecycle state, for diagnostics and tests. */
  getState: () => PersistentNativeTransportState;
  getLastDisconnectError: () => string | null;
  getCapabilities: () => ReadonlySet<string>;
  /** Subscribes to the port becoming ready: the first connection and every reconnection. */
  onReady: (listener: () => void) => () => void;
  /** Sends an id-correlated message over the port; rejects when the port is unusable. */
  call: (message: Record<string, unknown>, options?: { timeoutMs?: number }) => Promise<unknown>;
  /** Forces a reconnect; used when a caller detects a broken exchange. */
  markUnhealthy: (reason: string) => void;
  shutdown: () => void;
}

interface PendingCall {
  reject: (error: unknown) => void;
  resolve: (response: unknown) => void;
  timer: ReturnType<typeof setTimeout>;
}

function resolveResponseId(response: unknown): number | null {
  if (!response || typeof response !== 'object') {
    return null;
  }
  const id = (response as { id?: unknown }).id;
  return typeof id === 'number' && Number.isFinite(id) ? id : null;
}

function extractResponseCapabilities(response: unknown): {
  capabilities: Set<string>;
  protocolVersion: number;
  success: boolean;
} {
  if (!response || typeof response !== 'object') {
    return { capabilities: new Set(), protocolVersion: 0, success: false };
  }
  const candidate = response as {
    success?: unknown;
    protocolVersion?: unknown;
    capabilities?: unknown;
  };
  const protocolVersion =
    typeof candidate.protocolVersion === 'number' && Number.isFinite(candidate.protocolVersion)
      ? candidate.protocolVersion
      : 0;
  const capabilities = new Set<string>();
  if (Array.isArray(candidate.capabilities)) {
    for (const capability of candidate.capabilities) {
      if (typeof capability === 'string' && capability.length > 0) {
        capabilities.add(capability);
      }
    }
  }
  return { capabilities, protocolVersion, success: candidate.success === true };
}

export function createPersistentNativeTransport(
  options: PersistentNativeTransportOptions
): PersistentNativeTransport {
  const browserApi = options.browserApi;
  const logger = options.logger;
  const probeTimeoutMs = options.probeTimeoutMs ?? NATIVE_TRANSPORT_PROBE_TIMEOUT_MS;
  const requestTimeoutMs = options.requestTimeoutMs ?? NATIVE_TRANSPORT_REQUEST_TIMEOUT_MS;
  const livenessStaleMs = options.livenessStaleMs ?? NATIVE_TRANSPORT_LIVENESS_STALE_MS;
  const livenessPingTimeoutMs =
    options.livenessPingTimeoutMs ?? NATIVE_TRANSPORT_LIVENESS_PING_TIMEOUT_MS;
  const reconnectBaseDelayMs =
    options.reconnectBaseDelayMs ?? NATIVE_TRANSPORT_RECONNECT_BASE_DELAY_MS;
  const reconnectMaxDelayMs =
    options.reconnectMaxDelayMs ?? NATIVE_TRANSPORT_RECONNECT_MAX_DELAY_MS;
  const now = options.now ?? ((): number => Date.now());

  let state: PersistentNativeTransportState = 'idle';
  let stateChangedAt = now();
  const readyListeners = new Set<() => void>();

  function notifyReady(): void {
    for (const listener of [...readyListeners]) {
      try {
        listener();
      } catch (error) {
        logger.error('[Monitor] Error notifying native transport readiness', {
          error: getErrorMessage(error),
        });
      }
    }
  }

  function setState(next: PersistentNativeTransportState): void {
    if (next === state) {
      return;
    }
    const previous = state;
    const elapsed = Math.max(0, now() - stateChangedAt);
    state = next;
    stateChangedAt = now();
    recordExtensionDiagnostic({
      kind: 'transport',
      ts: Date.now(),
      from: previous,
      to: next,
      ms: elapsed,
    });
    if (next === 'ready') {
      notifyReady();
    }
  }
  let port: Runtime.Port | null = null;
  let capabilities = new Set<string>();
  let protocolVersion = 0;
  let nextRequestId = 1;
  let connectPromise: Promise<boolean> | null = null;
  let reconnectAttempts = 0;
  let nextReconnectAt = 0;
  let reconnectTimer: ReturnType<typeof setTimeout> | null = null;
  let stopped = false;
  let lastHostMessageAt = now();
  let lastDisconnectError: string | null = null;
  let livenessProbeInFlight = false;
  const pendingCalls = new Map<number, PendingCall>();

  function rejectAllPendingCalls(reason: string): void {
    for (const [requestId, pending] of pendingCalls) {
      clearTimeout(pending.timer);
      pending.reject(
        new Error(`native transport call ${requestId.toString()} rejected: ${reason}`)
      );
    }
    pendingCalls.clear();
  }

  function clearReconnectTimer(): void {
    if (reconnectTimer !== null) {
      clearTimeout(reconnectTimer);
      reconnectTimer = null;
    }
  }

  function scheduleReconnect(): void {
    clearReconnectTimer();
    const delay = Math.min(
      reconnectMaxDelayMs,
      reconnectBaseDelayMs * Math.pow(2, Math.max(0, reconnectAttempts))
    );
    reconnectAttempts += 1;
    nextReconnectAt = now() + delay;
    if (!stopped) {
      reconnectTimer = setTimeout(() => {
        reconnectTimer = null;
        if (stopped || state !== 'backoff' || now() < nextReconnectAt) {
          return;
        }
        void ensureConnected();
      }, delay);
      if (
        typeof reconnectTimer === 'object' &&
        'unref' in reconnectTimer &&
        typeof reconnectTimer.unref === 'function'
      ) {
        reconnectTimer.unref();
      }
    }
  }

  function markBackoff(reason: string): void {
    const activePort = port;
    port = null;
    if (activePort) {
      try {
        activePort.disconnect();
      } catch {
        // already disconnected
      }
    }
    if (state !== 'backoff') {
      setState('backoff');
      scheduleReconnect();
    }
    rejectAllPendingCalls(reason);
  }

  function handleDisconnect(target: Runtime.Port): void {
    if (port !== target) {
      // Stale listener from a port we already replaced/tore down.
      return;
    }
    const rawPortError = (target as Runtime.Port & { error?: unknown }).error;
    lastDisconnectError =
      rawPortError instanceof Error
        ? rawPortError.toString()
        : typeof rawPortError === 'string'
          ? rawPortError
          : null;
    port = null;
    capabilities = new Set();
    protocolVersion = 0;
    setState('backoff');
    scheduleReconnect();
    rejectAllPendingCalls('native port disconnected');
    logger.info('[Monitor] Native host port disconnected', {
      ...(lastDisconnectError ? { portError: lastDisconnectError } : {}),
    });
  }

  function handleMessage(target: Runtime.Port, message: unknown): void {
    if (port !== target) {
      return;
    }
    // Any message from the current port proves the host is alive; the liveness
    // probe uses this timestamp to avoid declaring a live-but-busy host dead.
    lastHostMessageAt = now();

    const responseId = resolveResponseId(message);
    if (responseId !== null) {
      const pending = pendingCalls.get(responseId);
      if (pending) {
        pendingCalls.delete(responseId);
        clearTimeout(pending.timer);
        pending.resolve(message);
        return;
      }
      logger.info('[Monitor] Native port response without a matching call', { responseId });
      return;
    }

    // A legacy host does not echo ids; when exactly one call is outstanding the
    // response can only belong to it (the capability probe is the only such call).
    if (pendingCalls.size === 1) {
      const onlyCall = pendingCalls.entries().next().value;
      if (onlyCall) {
        const [requestId, pending] = onlyCall;
        pendingCalls.delete(requestId);
        clearTimeout(pending.timer);
        pending.resolve(message);
        return;
      }
    }

    logger.info('[Monitor] Native port response without an id while multiple calls are in flight');
  }

  function attachPort(newPort: Runtime.Port): void {
    port = newPort;
    lastHostMessageAt = now();
    newPort.onDisconnect.addListener(() => {
      handleDisconnect(newPort);
    });
    newPort.onMessage.addListener((message: unknown) => {
      handleMessage(newPort, message);
    });
  }

  /**
   * Liveness rule (Phase 2D D1): a request timeout is not proof of death. Only
   * when the port produced no message for `livenessStaleMs` and a probe ping
   * also times out is the connection torn down with backoff.
   */
  function probeLivenessAfterTimeout(): void {
    if (stopped || !port || state !== 'ready' || livenessProbeInFlight) {
      return;
    }
    if (now() - lastHostMessageAt < livenessStaleMs) {
      // Recent host traffic (or the just-answered call) proves it is alive.
      return;
    }
    livenessProbeInFlight = true;
    callOnPort({ action: 'ping' }, livenessPingTimeoutMs, true)
      .catch(() => {
        if (stopped) {
          return;
        }
        logger.info('[Monitor] Native host liveness probe timed out; reconnecting', {
          staleMs: now() - lastHostMessageAt,
        });
        markBackoff('liveness probe timed out');
      })
      .finally(() => {
        livenessProbeInFlight = false;
      });
  }

  function callOnPort(
    message: Record<string, unknown>,
    timeoutMs: number,
    internal = false
  ): Promise<unknown> {
    if (!port) {
      return Promise.reject(new Error('native transport port is not open'));
    }
    const target = port;
    const requestId = nextRequestId;
    nextRequestId += 1;
    return new Promise((resolve, reject) => {
      const timer = setTimeout(() => {
        pendingCalls.delete(requestId);
        reject(new Error(`native transport call ${requestId.toString()} timed out`));
        if (!internal) {
          probeLivenessAfterTimeout();
        }
      }, timeoutMs);
      pendingCalls.set(requestId, { reject, resolve, timer });
      try {
        target.postMessage({ ...message, id: requestId });
      } catch (error) {
        clearTimeout(timer);
        pendingCalls.delete(requestId);
        reject(error instanceof Error ? error : new Error(String(error)));
        markBackoff('postMessage failed');
      }
    });
  }

  function connectionUnusable(): boolean {
    if (state === 'backoff' && now() < nextReconnectAt) {
      return true;
    }
    return false;
  }

  function connectOnce(): Promise<boolean> {
    clearReconnectTimer();
    if (connectPromise) {
      return connectPromise;
    }
    if (stopped) {
      return Promise.resolve(false);
    }
    setState('connecting');
    capabilities = new Set();
    protocolVersion = 0;
    connectPromise = (async (): Promise<boolean> => {
      try {
        const newPort = browserApi.runtime.connectNative(options.hostName);
        attachPort(newPort);
        const probeResponse = await callOnPort({ action: 'ping' }, probeTimeoutMs);
        const parsed = extractResponseCapabilities(probeResponse);
        if (!parsed.success) {
          logger.error('[Monitor] Native host capability probe failed', {
            error: getErrorMessage((probeResponse as { error?: unknown }).error),
          });
          markBackoff('capability probe failed');
          return false;
        }
        capabilities = parsed.capabilities;
        protocolVersion = parsed.protocolVersion;
        reconnectAttempts = 0;
        nextReconnectAt = 0;
        setState(capabilities.size > 0 ? 'ready' : 'legacy');
        logger.info('[Monitor] Native host capabilities probed', {
          protocolVersion,
          capabilities: [...capabilities],
          persistent: state === 'ready',
        });
        return true;
      } catch (error) {
        logger.error('[Monitor] Error connecting persistent native transport', {
          error: getErrorMessage(error),
        });
        markBackoff('connect failed');
        return false;
      } finally {
        connectPromise = null;
      }
    })();
    return connectPromise;
  }

  async function ensureConnected(): Promise<boolean> {
    if (stopped) {
      return false;
    }
    if (state === 'ready' || state === 'legacy') {
      return true;
    }
    if (state === 'connecting' && connectPromise) {
      return connectPromise;
    }
    if (connectionUnusable()) {
      return false;
    }
    return connectOnce();
  }

  function waitForSettledConnection(timeoutMs: number): Promise<boolean> {
    const active = connectPromise;
    if (!active) {
      return Promise.resolve(state === 'ready');
    }
    return new Promise((resolve) => {
      let settled = false;
      const timer = setTimeout(() => {
        if (settled) {
          return;
        }
        settled = true;
        resolve(false);
      }, timeoutMs);
      void active.then(
        (connected) => {
          if (settled) {
            return;
          }
          settled = true;
          clearTimeout(timer);
          resolve(connected && state === 'ready');
        },
        () => {
          if (settled) {
            return;
          }
          settled = true;
          clearTimeout(timer);
          resolve(false);
        }
      );
    });
  }

  async function waitUntilReady(timeoutMs: number): Promise<boolean> {
    if (stopped) {
      return false;
    }
    if (state === 'ready') {
      return true;
    }
    if (state === 'legacy') {
      return false;
    }
    if (state === 'connecting') {
      return waitForSettledConnection(timeoutMs);
    }
    if (state === 'backoff' && connectionUnusable()) {
      return false;
    }
    const started = connectOnce();
    void started;
    return waitForSettledConnection(timeoutMs);
  }

  function call(
    message: Record<string, unknown>,
    callOptions?: { timeoutMs?: number }
  ): Promise<unknown> {
    if (stopped) {
      return Promise.reject(new Error('native transport is shut down'));
    }
    if (!port || (state !== 'ready' && state !== 'connecting')) {
      return Promise.reject(new Error('native transport is not ready'));
    }
    return callOnPort(message, callOptions?.timeoutMs ?? requestTimeoutMs);
  }

  return {
    ensureConnected,
    waitUntilReady,
    isConnecting: (): boolean => state === 'connecting',
    isReady: (): boolean => state === 'ready',
    supports: (capability: string): boolean => state === 'ready' && capabilities.has(capability),
    getProtocolVersion: (): number => protocolVersion,
    getCapabilities: (): ReadonlySet<string> => capabilities,
    getLastDisconnectError: (): string | null => lastDisconnectError,
    getState: (): PersistentNativeTransportState => state,
    onReady: (listener: () => void): (() => void) => {
      readyListeners.add(listener);
      return () => {
        readyListeners.delete(listener);
      };
    },
    call,
    markUnhealthy: (reason: string): void => {
      markBackoff(reason);
    },
    shutdown: (): void => {
      stopped = true;
      clearReconnectTimer();
      rejectAllPendingCalls('transport shut down');
      const activePort = port;
      port = null;
      if (activePort) {
        try {
          activePort.disconnect();
        } catch {
          // already disconnected
        }
      }
      setState('idle');
    },
  };
}

export function isProtocolVersionSupported(protocolVersion: number): boolean {
  return protocolVersion >= NATIVE_HOST_PROTOCOL_VERSION;
}
