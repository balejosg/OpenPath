import { getErrorMessage, logger } from './logger.js';
import { createCachedPolicyRefreshScheduler } from './background-loopback-policy.js';

export const LOCAL_CONTENT_NOT_ALLOWED_REASON = 'LOCAL_CONTENT_NOT_ALLOWED';

const LOCAL_CONTENT_POLICY_REFRESH_INTERVAL_MS = 60000;
const LOCAL_CONTENT_POLICY_INITIAL_RETRY_DELAY_MS = 2000;
const LOCAL_CONTENT_POLICY_MAX_RETRIES = 3;
const DEFAULT_VERDICT_WAIT_MS = 2000;

const SAFE_FILE_EXTENSIONS = new Set([
  'txt',
  'pdf',
  'png',
  'jpg',
  'jpeg',
  'gif',
  'webp',
  'bmp',
  'mp3',
  'mp4',
  'webm',
  'ogg',
  'wav',
  'csv',
  'json',
]);

const GOVERNED_DATA_MIME_TYPES = new Set([
  'text/html',
  'application/xhtml+xml',
  'image/svg+xml',
  'text/xml',
  'application/xml',
]);

export type LocalDocumentClass = 'none' | 'safe' | 'governed';

export function classifyLocalDocument(rawUrl: string): LocalDocumentClass {
  let parsed: URL;
  try {
    parsed = new URL(rawUrl);
  } catch {
    return 'none';
  }

  if (parsed.protocol === 'file:') {
    const pathname = parsed.pathname;
    if (pathname.endsWith('/')) {
      return 'safe';
    }
    const lastSegment = pathname.slice(pathname.lastIndexOf('/') + 1);
    const dotIndex = lastSegment.lastIndexOf('.');
    const extension = dotIndex >= 0 ? lastSegment.slice(dotIndex + 1).toLowerCase() : '';
    return SAFE_FILE_EXTENSIONS.has(extension) ? 'safe' : 'governed';
  }

  if (parsed.protocol === 'jar:') {
    return 'governed';
  }

  if (parsed.protocol === 'data:') {
    const source = rawUrl.slice(rawUrl.indexOf(':') + 1);
    const mime = (source.split(/[;,]/, 1)[0] ?? '').trim().toLowerCase();
    return GOVERNED_DATA_MIME_TYPES.has(mime) ? 'governed' : 'none';
  }

  return 'none';
}

export function getLocalContentDisplayName(rawUrl: string): string {
  try {
    const parsed = new URL(rawUrl);
    if (parsed.protocol === 'file:' || parsed.protocol === 'jar:') {
      if (!parsed.pathname.endsWith('/')) {
        const segment = parsed.pathname.slice(parsed.pathname.lastIndexOf('/') + 1);
        if (segment) {
          try {
            return decodeURIComponent(segment);
          } catch {
            return segment;
          }
        }
      }
    }
    if (parsed.protocol === 'data:') {
      return 'data:';
    }
    if (parsed.protocol === 'blob:') {
      return 'blob:';
    }
    if (parsed.protocol === 'about:') {
      return parsed.href;
    }
  } catch {
    // Fall through to the generic label.
  }
  return 'local-content';
}

export interface LocalContentPolicyVerdict {
  decision: 'allowed' | 'blocked';
  reason: string;
  version: string;
}

export interface LocalContentPolicyResponse {
  success?: boolean;
  action?: string;
  policy_decision?: string;
  policy_reason?: string;
  policy_version?: string;
  error?: string;
}

export interface NativeLocalContentPolicyVersionResponse {
  success: boolean;
  version?: string;
  error?: string;
}

export interface BackgroundLocalContentPolicyController {
  applyVerifiedVerdict: (nextVerdict: LocalContentPolicyVerdict) => void;
  forceRefresh: () => Promise<{ success: boolean; error?: string }>;
  getVerdict: () => LocalContentPolicyVerdict | null;
  init: () => Promise<void>;
  refresh: (force?: boolean) => Promise<boolean>;
  startRefreshLoop: () => void;
  waitForVerdict: (timeoutMs?: number) => Promise<LocalContentPolicyVerdict | null>;
}

export function createBackgroundLocalContentPolicyController(options: {
  getLocalContentPolicy: () => Promise<LocalContentPolicyResponse | null>;
  getPolicyVersion?: () => Promise<NativeLocalContentPolicyVersionResponse>;
}): BackgroundLocalContentPolicyController {
  let verdict: LocalContentPolicyVerdict | null = null;
  let inFlightRefresh: Promise<boolean> | null = null;
  const waiters = new Set<(value: LocalContentPolicyVerdict | null) => void>();

  function notifyWaiters(): void {
    if (!verdict) {
      return;
    }
    const resolved = verdict;
    for (const waiter of Array.from(waiters)) {
      waiters.delete(waiter);
      waiter(resolved);
    }
  }

  function extractVerdict(response: LocalContentPolicyResponse): LocalContentPolicyVerdict | null {
    if (response.success !== true) {
      return null;
    }
    const decision = response.policy_decision;
    const version = typeof response.policy_version === 'string' ? response.policy_version : '';
    if ((decision !== 'allowed' && decision !== 'blocked') || version.length === 0) {
      return null;
    }
    return {
      decision,
      reason: typeof response.policy_reason === 'string' ? response.policy_reason : '',
      version,
    };
  }

  async function performRefresh(force = false): Promise<boolean> {
    try {
      if (!force && verdict) {
        if (!options.getPolicyVersion) {
          return true;
        }
        const versionResponse = await options.getPolicyVersion();
        if (!versionResponse.success) {
          logger.warn(
            '[Monitor] No se pudo consultar la versión de política para contenido local',
            { error: versionResponse.error }
          );
          return false;
        }
        if (versionResponse.version === verdict.version) {
          return true;
        }
      }

      const response = await options.getLocalContentPolicy();
      if (response?.success !== true) {
        logger.warn('[Monitor] No se pudo obtener veredicto de contenido local', {
          error: response?.error,
        });
        return false;
      }

      const nextVerdict = extractVerdict(response);
      if (!nextVerdict) {
        logger.warn('[Monitor] Veredicto de contenido local no disponible', {
          error: response.error,
        });
        return true;
      }

      const changed =
        verdict?.decision !== nextVerdict.decision || verdict.version !== nextVerdict.version;
      verdict = nextVerdict;
      if (changed) {
        logger.info('[Monitor] Local content policy updated', {
          decision: verdict.decision,
          reason: verdict.reason,
          version: verdict.version,
        });
      }
      notifyWaiters();
      return true;
    } catch (error) {
      logger.warn('[Monitor] Fallo al refrescar la política de contenido local', {
        error: getErrorMessage(error),
      });
      return false;
    }
  }

  function refresh(force = false): Promise<boolean> {
    if (inFlightRefresh) {
      if (!force) {
        return inFlightRefresh;
      }
      return inFlightRefresh.then(() => refresh(true));
    }
    const promise = performRefresh(force).finally(() => {
      if (inFlightRefresh === promise) {
        inFlightRefresh = null;
      }
    });
    inFlightRefresh = promise;
    return promise;
  }

  function waitForVerdict(
    timeoutMs = DEFAULT_VERDICT_WAIT_MS
  ): Promise<LocalContentPolicyVerdict | null> {
    if (verdict) {
      return Promise.resolve(verdict);
    }
    return new Promise((resolve) => {
      let settled = false;
      let timer: ReturnType<typeof setTimeout> | null = null;
      const finish = (value: LocalContentPolicyVerdict | null): void => {
        if (settled) {
          return;
        }
        settled = true;
        waiters.delete(waiter);
        if (timer) {
          clearTimeout(timer);
        }
        resolve(value);
      };
      const waiter = (value: LocalContentPolicyVerdict | null): void => {
        finish(value);
      };
      waiters.add(waiter);
      timer = setTimeout(() => {
        finish(null);
      }, timeoutMs);
      if (!inFlightRefresh) {
        void refresh(true);
      }
    });
  }

  const scheduler = createCachedPolicyRefreshScheduler({
    initialRetryDelayMs: LOCAL_CONTENT_POLICY_INITIAL_RETRY_DELAY_MS,
    intervalMs: LOCAL_CONTENT_POLICY_REFRESH_INTERVAL_MS,
    maxRetries: LOCAL_CONTENT_POLICY_MAX_RETRIES,
    refresh,
    logLabel: 'contenido local',
  });

  async function forceRefresh(): Promise<{ success: boolean; error?: string }> {
    try {
      const success = await refresh(true);
      return success
        ? { success: true }
        : { success: false, error: 'No se pudo refrescar la política de contenido local' };
    } catch (error) {
      return { success: false, error: getErrorMessage(error) };
    }
  }

  function applyVerifiedVerdict(nextVerdict: LocalContentPolicyVerdict): void {
    verdict = nextVerdict;
    notifyWaiters();
  }

  return {
    applyVerifiedVerdict,
    forceRefresh,
    getVerdict: () => verdict,
    init: scheduler.init,
    refresh,
    startRefreshLoop: scheduler.startRefreshLoop,
    waitForVerdict,
  };
}
