import { randomUUID } from 'node:crypto';
import { serializePolicyGroupId } from './classroom-storage.js';

export interface SseStream {
  write: (chunk: string) => boolean;
}

interface ClassroomPolicyContextLike {
  mode: 'grouped' | 'unrestricted';
  groupId: string | null;
}

export type ClassroomGroupContextResolver = (
  classroomId: string,
  now: Date
) => Promise<ClassroomPolicyContextLike | null>;

/** Exempt hostname -> exemption group, or null when the exemption is unrestricted. */
export type ClassroomExemptGroupIdsResolver = (
  classroomId: string,
  now: Date
) => Promise<ReadonlyMap<string, string | null>>;

interface SseClient {
  id: string;
  hostname: string;
  classroomId: string;
  groupId: string;
  stream: SseStream;
  lastWriteAt: number;
}

const KEEP_ALIVE_INTERVAL_MS = 30_000;
const KEEP_ALIVE_IDLE_MS = 25_000;

export interface SseHub {
  registerSseClient: (params: {
    hostname: string;
    classroomId: string;
    groupId: string;
    stream: SseStream;
  }) => () => void;
  getSseClientCount: () => number;
  publishGroupChangedLocal: (groupId: string) => void;
  publishBroadcastLocal: () => void;
  /**
   * Tells the named machines to run an agent self-update check now. The
   * targets are resolved by the caller at emit time (for example the current
   * canary ring), never captured when the stream opened.
   */
  publishAgentUpdateAvailableLocal: (hostnames: ReadonlySet<string>, build?: string) => void;
  /**
   * Tells the named machines to run a cycle now: writes whitelist-changed with
   * each client's current groupId, even though that group did not change.
   */
  publishMachinesRefreshLocal: (hostnames: ReadonlySet<string>) => void;
  publishClassroomChangedLocal: (classroomId: string, now?: Date) => Promise<void>;
}

export function createSseHub(params: {
  resolveClassroomGroupContext: ClassroomGroupContextResolver;
  resolveExemptGroupIdsByClassroom?: ClassroomExemptGroupIdsResolver;
  unrestrictedGroupId?: string;
}): SseHub {
  const clientsById = new Map<string, SseClient>();
  const clientIdsByGroupId = new Map<string, Set<string>>();
  const clientIdsByClassroomId = new Map<string, Set<string>>();

  let keepAliveTimer: NodeJS.Timeout | null = null;

  function indexAdd(index: Map<string, Set<string>>, key: string, id: string): void {
    const set = index.get(key);
    if (set) {
      set.add(id);
      return;
    }
    index.set(key, new Set([id]));
  }

  function indexRemove(index: Map<string, Set<string>>, key: string, id: string): void {
    const set = index.get(key);
    if (!set) return;
    set.delete(id);
    if (set.size === 0) {
      index.delete(key);
    }
  }

  function stopKeepAliveIfIdle(): void {
    if (clientsById.size > 0) return;
    if (!keepAliveTimer) return;
    clearInterval(keepAliveTimer);
    keepAliveTimer = null;
  }

  function removeSseClient(id: string): void {
    const client = clientsById.get(id);
    if (!client) return;

    clientsById.delete(id);
    indexRemove(clientIdsByGroupId, client.groupId, id);
    indexRemove(clientIdsByClassroomId, client.classroomId, id);

    stopKeepAliveIfIdle();
  }

  function ensureKeepAliveRunning(): void {
    if (keepAliveTimer) return;

    keepAliveTimer = setInterval(() => {
      const now = Date.now();
      for (const client of clientsById.values()) {
        if (now - client.lastWriteAt < KEEP_ALIVE_IDLE_MS) continue;
        try {
          client.stream.write(': keep-alive\n\n');
          client.lastWriteAt = now;
        } catch {
          removeSseClient(client.id);
        }
      }
    }, KEEP_ALIVE_INTERVAL_MS);

    keepAliveTimer.unref();
  }

  function tryWrite(client: SseClient, payload: string): void {
    try {
      client.stream.write(payload);
      client.lastWriteAt = Date.now();
    } catch {
      removeSseClient(client.id);
    }
  }

  function registerSseClient(params2: {
    hostname: string;
    classroomId: string;
    groupId: string;
    stream: SseStream;
  }): () => void {
    const id = randomUUID();
    const client: SseClient = {
      id,
      hostname: params2.hostname,
      classroomId: params2.classroomId,
      groupId: params2.groupId,
      stream: params2.stream,
      lastWriteAt: Date.now(),
    };

    clientsById.set(id, client);
    indexAdd(clientIdsByGroupId, client.groupId, id);
    indexAdd(clientIdsByClassroomId, client.classroomId, id);

    ensureKeepAliveRunning();

    return () => {
      removeSseClient(id);
    };
  }

  function getSseClientCount(): number {
    return clientsById.size;
  }

  function publishGroupChangedLocal(groupId: string): void {
    const ids = clientIdsByGroupId.get(groupId);
    if (!ids || ids.size === 0) return;

    const payload = `data: ${JSON.stringify({ event: 'whitelist-changed', groupId })}\n\n`;
    for (const id of Array.from(ids)) {
      const client = clientsById.get(id);
      if (!client) continue;
      tryWrite(client, payload);
    }
  }

  function publishBroadcastLocal(): void {
    for (const client of clientsById.values()) {
      const payload = `data: ${JSON.stringify({
        event: 'whitelist-changed',
        groupId: client.groupId,
      })}\n\n`;
      tryWrite(client, payload);
    }
  }

  function publishAgentUpdateAvailableLocal(hostnames: ReadonlySet<string>, build?: string): void {
    if (hostnames.size === 0) return;
    const payload = `data: ${JSON.stringify({
      event: 'agent-update-available',
      ...(build ? { build } : {}),
    })}\n\n`;
    for (const client of Array.from(clientsById.values())) {
      if (!hostnames.has(client.hostname.trim().toLowerCase())) continue;
      tryWrite(client, payload);
    }
  }

  function publishMachinesRefreshLocal(hostnames: ReadonlySet<string>): void {
    if (hostnames.size === 0) return;
    for (const client of Array.from(clientsById.values())) {
      if (!hostnames.has(client.hostname.trim().toLowerCase())) continue;
      tryWrite(
        client,
        `data: ${JSON.stringify({ event: 'whitelist-changed', groupId: client.groupId })}\n\n`
      );
    }
  }

  async function publishClassroomChangedLocal(
    classroomId: string,
    now: Date = new Date()
  ): Promise<void> {
    const ids = clientIdsByClassroomId.get(classroomId);
    if (!ids || ids.size === 0) return;

    const baseContext = await params.resolveClassroomGroupContext(classroomId, now);
    const exemptGroupIds = params.resolveExemptGroupIdsByClassroom
      ? await params.resolveExemptGroupIdsByClassroom(classroomId, now)
      : null;

    if (!baseContext && (!exemptGroupIds || exemptGroupIds.size === 0)) return;

    const unrestrictedGroupId = params.unrestrictedGroupId ?? '__unrestricted__';
    const baseGroupId = baseContext ? serializePolicyGroupId(baseContext) : null;

    for (const id of Array.from(ids)) {
      const client = clientsById.get(id);
      if (!client) continue;

      const nextGroupId = exemptGroupIds?.has(client.hostname)
        ? (exemptGroupIds.get(client.hostname) ?? unrestrictedGroupId)
        : baseGroupId;
      if (!nextGroupId) continue;

      if (client.groupId === nextGroupId) continue;

      indexRemove(clientIdsByGroupId, client.groupId, id);
      client.groupId = nextGroupId;
      indexAdd(clientIdsByGroupId, client.groupId, id);

      const payload = `data: ${JSON.stringify({
        event: 'whitelist-changed',
        groupId: client.groupId,
      })}\n\n`;
      tryWrite(client, payload);
    }
  }

  return {
    registerSseClient,
    getSseClientCount,
    publishGroupChangedLocal,
    publishBroadcastLocal,
    publishAgentUpdateAvailableLocal,
    publishMachinesRefreshLocal,
    publishClassroomChangedLocal,
  };
}
