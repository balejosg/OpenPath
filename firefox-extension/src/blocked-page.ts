import {
  NATIVE_HOST_TAMPERED_REASON,
  buildBlockedScreenContextFromSearch,
  buildGetBlockedPageContextMessage,
  buildGetRecentBlockedDomainRequestStatusMessage,
  buildSubmitBlockedDomainRequestMessage,
  EMBEDDED_ONLY_NAVIGATION_ERROR,
} from './lib/blocked-screen-contract.js';
import { buildBlockedDomainSubmitBody } from './lib/blocked-request.js';
import {
  getRequestApiEndpoints,
  loadRequestConfigWithNativeFallback,
} from './lib/config-storage.js';
import { loadNativeRequestConfigWithSender } from './lib/config-storage-native.js';
import {
  startBrowsingActivityConsentRequest,
  type DataCollectionPermissionsApi,
} from './lib/data-collection-consent.js';
import { submitBlockedDomainRequest as submitBlockedDomainRequestViaApi } from './lib/request-api.js';
import { fetchWithFallback } from './lib/request-api.js';
import { localizeDocument, t } from './lib/i18n.js';
import { unwrapViewerUrl } from './lib/path-blocking.js';
import { withTimeoutOrThrow } from './lib/async-timeout.js';
import { REQUEST_STATUS_WAIT_LIMIT_MS, waitForRequestDecision } from './lib/request-status-wait.js';
import { applyBranding, type BrandingStorage } from './lib/branding.js';
import {
  isLocalContentBlockedError,
  isLoopbackBlockedError,
  resolveUnblockRequestDomain,
} from './lib/local-access-request.js';

interface BlockedPageRuntime {
  sendMessage(message: unknown): Promise<unknown>;
}

interface CallbackRuntime {
  lastError?: { message?: string } | null;
  sendMessage(message: unknown, callback: (response: unknown) => void): void;
}

interface NativeRuntime {
  getManifest?: () => { version?: string };
  sendNativeMessage?: (hostName: string, message: unknown) => Promise<unknown>;
}

interface BrowserPermissionsGlobal {
  permissions?: Partial<DataCollectionPermissionsApi>;
}

type RequestStatusType = 'success' | 'error' | 'pending';

const RECENT_REQUEST_STATUS_TTL_MS = 120_000;
const BACKGROUND_REQUEST_STATUS_RESTORE_WINDOW_MS = 30_000;
const BACKGROUND_REQUEST_STATUS_RESTORE_INTERVAL_MS = 500;
const SUBMIT_REQUEST_TIMEOUT_MS = 15_000;
const LOCAL_CONTENT_ACCESS_POLL_INTERVAL_MS = 2_000;
const LOCAL_CONTENT_ACCESS_POLL_TIMEOUT_MS = 60_000;
const NATIVE_CONFIG_TIMEOUT_MS = 3_000;
const NATIVE_HOST_NAME = 'whitelist_native_host';
const NATIVE_POLICY_BLOCKED_ERROR = 'OPENPATH_NATIVE_POLICY_BLOCKED';

interface RequestStatusResult {
  success?: boolean;
  status?: 'pending' | 'approved' | 'rejected';
  domain?: string;
  error?: string;
}

/** A submitted request still waiting for its decision. */
interface PendingRequest {
  id: string;
  submittedAt: number;
  domain?: string;
}

interface StoredRequestStatus {
  storedAt?: unknown;
  text?: unknown;
  type?: unknown;
  request?: Partial<Record<keyof PendingRequest, unknown>>;
  approved?: unknown;
}

interface LocalAccessScope {
  domains: string[];
  /** The page to open. An allowed ancestor does not open it while it is embedded-only. */
  destinationHost: string;
}

interface VerifyDomainsResponse {
  success?: boolean;
  results?: { domain?: string; inWhitelist?: boolean; embeddedOnly?: boolean }[];
  error?: unknown;
}

function getElement(id: string): HTMLElement | null {
  return document.getElementById(id);
}

function setText(id: string, value: string): void {
  const el = getElement(id);
  if (!el) return;
  el.textContent = value;
}

function setFeedback(text: string): void {
  setText('copy-feedback', text);
}

function applyBlockedReasonMessage(error: string): void {
  let messageKey: string | null = null;
  if (error === NATIVE_HOST_TAMPERED_REASON) {
    messageKey = 'blockedNativeHostTamperedMessage';
  } else if (isLocalContentBlockedError(error)) {
    messageKey = 'blockedLocalContentMessage';
  } else if (isLoopbackBlockedError(error)) {
    messageKey = 'blockedLoopbackMessage';
  } else if (error === EMBEDDED_ONLY_NAVIGATION_ERROR) {
    messageKey = 'blockedEmbeddedOnlyMessage';
  }
  if (!messageKey) {
    return;
  }
  const messages =
    typeof document.getElementsByClassName === 'function'
      ? document.getElementsByClassName('message')
      : null;
  const message = messages ? (messages.item(0) as HTMLElement | null) : null;
  if (message) {
    message.textContent = t(messageKey);
  }
}

function setRequestStatus(text: string, type?: RequestStatusType): void {
  const el = getElement('request-status');
  if (!el) return;
  el.textContent = text;
  el.classList.remove('success', 'error', 'pending');
  if (type) {
    el.classList.add(type);
  }
  if (text.trim().length > 0) {
    el.scrollIntoView({ block: 'nearest' });
  }
}

function buildRecentRequestStatusKey(domain: string): string {
  return `openpath:blocked-request-status:${encodeURIComponent(domain)}`;
}

function getSessionStorage(): Storage | null {
  try {
    return window.sessionStorage;
  } catch {
    return null;
  }
}

function clearRecentRequestStatus(domain: string): void {
  try {
    getSessionStorage()?.removeItem(buildRecentRequestStatusKey(domain));
  } catch {
    // Best effort only; the visible page state is still updated directly.
  }
}

function readStoredRequestStatus(domain: string): StoredRequestStatus | null {
  try {
    const raw = getSessionStorage()?.getItem(buildRecentRequestStatusKey(domain));
    return raw ? (JSON.parse(raw) as StoredRequestStatus) : null;
  } catch {
    return null;
  }
}

function readPendingRequest(domain: string): PendingRequest | null {
  const request = readStoredRequestStatus(domain)?.request;
  if (
    typeof request?.id !== 'string' ||
    typeof request.submittedAt !== 'number' ||
    Date.now() - request.submittedAt >= REQUEST_STATUS_WAIT_LIMIT_MS
  ) {
    return null;
  }

  return {
    id: request.id,
    submittedAt: request.submittedAt,
    ...(typeof request.domain === 'string' ? { domain: request.domain } : {}),
  };
}

/** A pending request outlives the status texts saved after it. */
function saveRecentRequestStatus(
  domain: string,
  text: string,
  type: RequestStatusType,
  request: PendingRequest | null = readPendingRequest(domain),
  approved = false
): void {
  try {
    getSessionStorage()?.setItem(
      buildRecentRequestStatusKey(domain),
      JSON.stringify({
        storedAt: Date.now(),
        text,
        type,
        ...(request ? { request } : {}),
        ...(approved ? { approved: true } : {}),
      })
    );
  } catch {
    // Best effort only; the visible page state is still updated directly.
  }
}

function showSubmittedRequestStatus(domain: string): void {
  const message = t('blockedRequestSubmittedSuccess');
  setRequestStatus(message, 'success');
  saveRecentRequestStatus(domain, message, 'success');
}

function showApprovedRequestStatus(domain: string): void {
  const message = t('blockedRequestApprovedOpenSite');
  setRequestStatus(message, 'success');
  saveRecentRequestStatus(domain, message, 'success', null, true);
}

/** Returns whether the restored page says the request was approved. */
function restoreRecentRequestStatus(domain: string): boolean {
  const status = readStoredRequestStatus(domain);
  if (
    typeof status?.storedAt !== 'number' ||
    Date.now() - status.storedAt > RECENT_REQUEST_STATUS_TTL_MS ||
    typeof status.text !== 'string' ||
    !['success', 'error', 'pending'].includes(String(status.type))
  ) {
    if (!readPendingRequest(domain)) {
      clearRecentRequestStatus(domain);
    }
    return false;
  }

  setRequestStatus(status.text, status.type as RequestStatusType);
  return status.approved === true;
}

function delay(ms: number): Promise<void> {
  return new Promise((resolve) => {
    window.setTimeout(resolve, ms);
  });
}

function getBrowserRuntime(): BlockedPageRuntime | null {
  const globalWithRuntime = globalThis as {
    browser?: { runtime?: Partial<BlockedPageRuntime> };
    chrome?: { runtime?: Partial<CallbackRuntime> };
  };

  const runtime = globalWithRuntime.browser?.runtime;
  if (typeof runtime?.sendMessage === 'function') {
    return { sendMessage: runtime.sendMessage.bind(runtime) };
  }

  const callbackRuntime = globalWithRuntime.chrome?.runtime;
  if (typeof callbackRuntime?.sendMessage === 'function') {
    const sendMessage = callbackRuntime.sendMessage.bind(callbackRuntime);
    return {
      sendMessage: (message: unknown) =>
        new Promise((resolve, reject) => {
          try {
            sendMessage(message, (response: unknown) => {
              const lastError = callbackRuntime.lastError;
              if (lastError) {
                reject(new Error(lastError.message ?? 'runtime.sendMessage failed'));
                return;
              }

              resolve(response);
            });
          } catch (error) {
            reject(error instanceof Error ? error : new Error(String(error)));
          }
        }),
    };
  }

  return null;
}

function getNativeRuntime(): NativeRuntime | null {
  const globalWithRuntime = globalThis as {
    browser?: { runtime?: NativeRuntime };
  };
  const runtime = globalWithRuntime.browser?.runtime;
  if (typeof runtime?.sendNativeMessage === 'function') {
    return runtime;
  }

  return null;
}

function getDataCollectionPermissionsApi(): DataCollectionPermissionsApi | null {
  const globalWithPermissions = globalThis as {
    browser?: BrowserPermissionsGlobal;
  };
  const permissions = globalWithPermissions.browser?.permissions;
  if (typeof permissions?.contains === 'function') {
    return {
      contains: permissions.contains.bind(permissions),
    };
  }

  return null;
}

async function copyText(text: string): Promise<boolean> {
  if (!text) {
    return false;
  }

  try {
    await navigator.clipboard.writeText(text);
    return true;
  } catch {
    return false;
  }
}

function buildFallbackMessage(error: unknown): string {
  void error;
  return t('blockedFallbackMessage', '');
}

function formatUnknownError(error: unknown, fallback: string): string {
  if (typeof error === 'string' && error.trim().length > 0) {
    return error;
  }
  if (error instanceof Error) {
    return error.message;
  }
  return fallback;
}

async function submitUnblockRequest(input: {
  domain: string;
  reason: string;
  origin: string | null;
  error: string;
}): Promise<unknown> {
  const nativeRuntime = getNativeRuntime();
  if (nativeRuntime?.sendNativeMessage) {
    return withTimeoutOrThrow(
      submitUnblockRequestWithNativeRuntime(input, nativeRuntime),
      SUBMIT_REQUEST_TIMEOUT_MS,
      t('blockedRequestTimeout')
    );
  }

  const runtime = getBrowserRuntime();
  if (runtime) {
    return withTimeoutOrThrow(
      runtime.sendMessage(buildSubmitBlockedDomainRequestMessage(input)),
      SUBMIT_REQUEST_TIMEOUT_MS,
      t('blockedExtensionTimeout')
    );
  }

  return {
    success: false,
    error: t('blockedExtensionUnavailable'),
  };
}

async function getBlockedPageOriginalUrl(domain: string): Promise<string | null> {
  const runtime = getBrowserRuntime();
  if (!runtime) {
    return null;
  }

  try {
    const response = (await runtime.sendMessage(buildGetBlockedPageContextMessage(domain))) as {
      success?: boolean;
      context?: { originalUrl?: unknown } | null;
    } | null;
    return response?.success === true && typeof response.context?.originalUrl === 'string'
      ? response.context.originalUrl
      : null;
  } catch {
    return null;
  }
}

function getHostnameFromUrl(url: string | null): string | null {
  if (!url) {
    return null;
  }

  try {
    return new URL(unwrapViewerUrl(url)).hostname.toLowerCase();
  } catch {
    return null;
  }
}

function buildAncestorHosts(host: string): string[] {
  const labels = host.split('.').filter(Boolean);
  const hosts: string[] = [];

  for (let index = 0; index <= labels.length - 2; index += 1) {
    hosts.push(labels.slice(index).join('.'));
  }

  if (hosts.length === 0 && host) {
    hosts.push(host);
  }

  return hosts;
}

function normalizeHostKey(host: string): string {
  return host.trim().toLowerCase().replace(/\.+$/, '');
}

function buildLocalAccessScope(
  originalUrl: string | null,
  approvedDomain: string
): LocalAccessScope {
  const rawOriginalHost = getHostnameFromUrl(originalUrl);
  const originalHost = rawOriginalHost ? normalizeHostKey(rawOriginalHost) : null;
  const approved = normalizeHostKey(approvedDomain);

  return {
    domains: Array.from(
      new Set([
        ...buildAncestorHosts(approved),
        ...(originalHost ? buildAncestorHosts(originalHost) : []),
      ])
    ),
    destinationHost: normalizeHostKey(originalHost ?? approved),
  };
}

function isAllowedByLocalPolicy(
  results: NonNullable<VerifyDomainsResponse['results']>,
  scope: LocalAccessScope
): boolean {
  const destinationEmbeddedOnly = results.some(
    (result) =>
      typeof result.domain === 'string' &&
      normalizeHostKey(result.domain) === scope.destinationHost &&
      result.embeddedOnly === true
  );
  const verified = scope.domains.some((domain) =>
    results.some(
      (result) =>
        typeof result.domain === 'string' &&
        normalizeHostKey(result.domain) === domain &&
        result.inWhitelist === true &&
        result.embeddedOnly !== true
    )
  );
  return verified && !destinationEmbeddedOnly;
}

async function readLocalPolicyVersion(runtime: BlockedPageRuntime): Promise<string | null> {
  const response = (await runtime.sendMessage({ action: 'getLocalPolicyVersion' })) as {
    success?: boolean;
    version?: unknown;
  } | null;
  return response?.success === true && typeof response.version === 'string' && response.version
    ? response.version
    : null;
}

async function checkLocalAccess(
  runtime: BlockedPageRuntime,
  scope: LocalAccessScope
): Promise<boolean | null> {
  const verify = (await runtime.sendMessage({
    action: 'verifyDomains',
    domains: scope.domains,
  })) as VerifyDomainsResponse | null;
  const results = verify?.success === true ? (verify.results ?? []) : [];
  // Without the destination's `embeddedOnly` verdict, "whitelisted" may not open the page.
  const judged = results.some(
    (result) =>
      typeof result.domain === 'string' &&
      normalizeHostKey(result.domain) === scope.destinationHost &&
      typeof result.embeddedOnly === 'boolean'
  );
  return judged ? isAllowedByLocalPolicy(results, scope) : null;
}

async function waitForApproval(input: {
  request: PendingRequest;
  blockedDomain: string;
  originalUrl: string | null;
  isLocalContent: boolean;
}): Promise<RequestStatusResult> {
  const nativeRuntime = getNativeRuntime();
  const sendNativeMessage = (message: unknown): Promise<unknown> =>
    nativeRuntime?.sendNativeMessage?.(NATIVE_HOST_NAME, message) ??
    Promise.reject(new Error('Native messaging unavailable'));
  const nativeFallback = nativeRuntime?.sendNativeMessage
    ? await loadNativeRequestConfigWithSender(sendNativeMessage)
    : {};
  const config = await loadRequestConfigWithNativeFallback(nativeFallback);
  const endpoints = getRequestApiEndpoints({
    ...config,
    debugMode: false,
    sharedSecret: '',
  });
  if (!config.enableRequests || endpoints.length === 0) {
    return { success: false, error: t('blockedRequestStatusConfigIncomplete') };
  }

  // The computer cannot check `file://`, so local content only asks the server.
  const runtime = input.isLocalContent ? null : getBrowserRuntime();
  const scope = buildLocalAccessScope(input.originalUrl, input.blockedDomain);
  const decision = await waitForRequestDecision({
    submittedAt: input.request.submittedAt,
    checkServer: (): Promise<Response> =>
      fetchWithFallback(
        endpoints,
        `/api/requests/status/${encodeURIComponent(input.request.id)}`,
        { method: 'GET' },
        config.requestTimeout
      ),
    ...(runtime
      ? {
          localPolicy: {
            readVersion: (): Promise<string | null> => readLocalPolicyVersion(runtime),
            isAllowed: (): Promise<boolean | null> => checkLocalAccess(runtime, scope),
          },
        }
      : {}),
    delay,
  });

  switch (decision.kind) {
    case 'allowed-locally':
      return { success: true, status: 'approved', domain: input.blockedDomain };
    case 'approved':
      return {
        success: true,
        status: 'approved',
        ...(decision.domain ? { domain: decision.domain } : {}),
      };
    case 'rejected':
      return { success: true, status: 'rejected' };
    case 'failed':
      return {
        success: false,
        error: decision.error ?? t('blockedRequestStatusFailed', decision.httpStatus.toString()),
      };
    case 'timeout':
      return { success: false, error: t('blockedRequestStillPendingRetry') };
  }
}

async function refreshAndVerifyLocalAccess(input: {
  originalUrl: string | null;
  approvedDomain: string;
}): Promise<{ success: boolean; error?: string }> {
  const runtime = getBrowserRuntime();
  if (!runtime) {
    return { success: false, error: t('blockedPermissionsExtensionUnavailable') };
  }

  const approvedDomain = normalizeHostKey(input.approvedDomain);
  const scope = buildLocalAccessScope(input.originalUrl, approvedDomain);
  const updateDomains = approvedDomain ? [approvedDomain] : scope.domains;

  const update = (await runtime.sendMessage({
    action: 'triggerWhitelistUpdate',
    domains: updateDomains,
  })) as {
    success?: boolean;
    error?: unknown;
  } | null;
  if (update?.success !== true) {
    return {
      success: false,
      error: formatUnknownError(update?.error, t('blockedLocalAllowlistUpdateFailed')),
    };
  }

  const expiresAt = Date.now() + LOCAL_CONTENT_ACCESS_POLL_TIMEOUT_MS;
  do {
    const verify = (await runtime.sendMessage({
      action: 'verifyDomains',
      domains: scope.domains,
    })) as VerifyDomainsResponse | null;
    if (verify?.success !== true) {
      return {
        success: false,
        error: formatUnknownError(verify?.error, t('blockedLocalAllowlistVerifyFailed')),
      };
    }

    const results = verify.results ?? [];
    if (isAllowedByLocalPolicy(results, scope)) {
      return { success: true };
    }
    // Only a learned entry that the update has not replaced yet is worth waiting for.
    if (!results.some((result) => result.embeddedOnly === true)) {
      break;
    }
    await delay(LOCAL_CONTENT_ACCESS_POLL_INTERVAL_MS);
  } while (Date.now() < expiresAt);

  return { success: false, error: t('blockedLocalAllowlistStillBlocked') };
}

/**
 * Wait until the local policy allows files. `file://` is not a host, so the native
 * host cannot confirm it through `update-whitelist` or `check`: the approved rule
 * arrives with the regular policy delivery and the local-content verdict shows it.
 */
async function waitForLocalContentAccess(): Promise<boolean> {
  const runtime = getBrowserRuntime();
  if (!runtime) {
    return false;
  }

  const expiresAt = Date.now() + LOCAL_CONTENT_ACCESS_POLL_TIMEOUT_MS;
  await runtime.sendMessage({ action: 'triggerWhitelistUpdate' });
  do {
    const response = (await runtime.sendMessage({ action: 'verifyLocalContentAccess' })) as {
      success?: boolean;
      allowed?: boolean;
    } | null;
    if (response?.success === true && response.allowed === true) {
      return true;
    }
    await delay(LOCAL_CONTENT_ACCESS_POLL_INTERVAL_MS);
  } while (Date.now() < expiresAt);

  return false;
}

async function submitUnblockRequestWithNativeRuntime(
  input: {
    domain: string;
    reason: string;
    origin: string | null;
    error: string;
  },
  nativeRuntime: NativeRuntime
): Promise<unknown> {
  const submitInput = {
    domain: input.domain,
    reason: input.reason,
    ...(input.origin !== null ? { origin: input.origin } : {}),
    error: input.error,
  };

  const sendNativeMessage = (message: unknown): Promise<unknown> =>
    nativeRuntime.sendNativeMessage?.(NATIVE_HOST_NAME, message) ??
    Promise.reject(new Error('Native messaging unavailable'));

  return submitBlockedDomainRequestViaApi(submitInput, {
    buildBlockedDomainSubmitBody,
    getClientVersion: () => nativeRuntime.getManifest?.().version ?? 'unknown',
    getRequestApiEndpoints: (config) =>
      getRequestApiEndpoints({
        ...config,
        debugMode: false,
        sharedSecret: '',
      }),
    loadRequestConfig: async () =>
      loadRequestConfigWithNativeFallback(
        await loadNativeRequestConfigWithSender(sendNativeMessage)
      ),
    sendNativeMessage,
  });
}

async function restoreRecentRequestStatusFromBackground(domain: string): Promise<void> {
  const runtime = getBrowserRuntime();
  if (!runtime) {
    return;
  }

  const expiresAt = Date.now() + BACKGROUND_REQUEST_STATUS_RESTORE_WINDOW_MS;
  do {
    const response = (await runtime.sendMessage(
      buildGetRecentBlockedDomainRequestStatusMessage(domain)
    )) as { success?: boolean; request?: { success?: boolean } | null } | null;

    if (response?.success === true && response.request?.success === true) {
      showSubmittedRequestStatus(domain);
      return;
    }

    if (Date.now() >= expiresAt) {
      return;
    }

    await delay(BACKGROUND_REQUEST_STATUS_RESTORE_INTERVAL_MS);
  } while (Date.now() < expiresAt);
}

/** Returns the address it opens. */
function openApprovedDestination(originalUrl: string | null, approvedDomain: string): string {
  // Firefox refuses to send an extension page to `view-source:`. Without a saved
  // address, open the bare domain as typing it would: Firefox upgrades to https
  // by itself and still falls back to http.
  const destination = originalUrl ? unwrapViewerUrl(originalUrl) : `http://${approvedDomain}/`;
  window.location.replace(destination);
  return destination;
}

/** Everything after the request id is known, for a new or a resumed request. */
async function followPendingRequest(input: {
  request: PendingRequest;
  blockedDomain: string;
  isLocalContent: boolean;
  reasonInput: HTMLInputElement;
  onOpening: (destination: string) => void;
}): Promise<void> {
  const { request, blockedDomain, isLocalContent, reasonInput } = input;
  setRequestStatus(t('blockedWaitingApproval'), 'pending');
  saveRecentRequestStatus(blockedDomain, t('blockedWaitingApproval'), 'pending', request);
  const originalUrl = isLocalContent ? null : await getBlockedPageOriginalUrl(blockedDomain);

  const status = await waitForApproval({ request, blockedDomain, originalUrl, isLocalContent });
  if (status.status === 'rejected') {
    clearRecentRequestStatus(blockedDomain);
    setRequestStatus(t('blockedRequestRejected'), 'error');
    return;
  }
  if (status.status !== 'approved') {
    clearRecentRequestStatus(blockedDomain);
    setRequestStatus(status.error ?? t('blockedRequestStillPending'), 'pending');
    return;
  }

  clearRecentRequestStatus(blockedDomain);
  setRequestStatus(t('blockedRequestApprovedUpdating'), 'pending');
  if (isLocalContent) {
    // An extension page cannot navigate to a file: URL, so the student reopens it.
    const allowed = await waitForLocalContentAccess();
    const message = t(
      allowed ? 'blockedLocalContentApproved' : 'blockedLocalContentApprovedWaiting'
    );
    const type = allowed ? 'success' : 'pending';
    setRequestStatus(message, type);
    saveRecentRequestStatus(blockedDomain, message, type);
    reasonInput.value = '';
    return;
  }

  const approvedDomain = status.domain ?? request.domain ?? blockedDomain;
  const localAccess = await refreshAndVerifyLocalAccess({ originalUrl, approvedDomain });
  if (!localAccess.success) {
    clearRecentRequestStatus(blockedDomain);
    setRequestStatus(localAccess.error ?? t('blockedLocalPermissionVerifyFailed'), 'error');
    return;
  }

  showApprovedRequestStatus(blockedDomain);
  reasonInput.value = '';
  input.onOpening(openApprovedDestination(originalUrl, approvedDomain));
}

function getLocalStorageArea(): BrandingStorage | null {
  const globalWithStorage = globalThis as {
    browser?: { storage?: { local?: BrandingStorage } };
  };
  return globalWithStorage.browser?.storage?.local ?? null;
}

async function showBranding(): Promise<void> {
  const row = getElement('brand-row');
  const name = getElement('brand-name');
  const logo = getElement('brand-logo') as HTMLImageElement | null;
  const storage = getLocalStorageArea();
  const nativeRuntime = getNativeRuntime();
  if (!row || !name || !logo || !storage || !nativeRuntime?.sendNativeMessage) {
    return;
  }

  const sendNativeMessage = nativeRuntime.sendNativeMessage.bind(nativeRuntime);
  await applyBranding(
    { row, name, logo },
    {
      storage,
      loadEndpoints: () =>
        withTimeoutOrThrow(
          loadNativeRequestConfigWithSender((message) =>
            sendNativeMessage(NATIVE_HOST_NAME, message)
          )
            .then(loadRequestConfigWithNativeFallback)
            .then(getRequestApiEndpoints),
          NATIVE_CONFIG_TIMEOUT_MS,
          'Native request config timed out'
        ),
    }
  );
}

export function main(): void {
  localizeDocument();
  void showBranding();
  const context = buildBlockedScreenContextFromSearch(window.location.search);

  setText('blocked-error', context.error);
  setText('blocked-origin', context.displayOrigin);
  applyBlockedReasonMessage(context.error);

  // Set once the approved site is loading; this page stays on screen until it answers.
  let openingDestination: string | null = null;
  let requestApproved = false;
  if (typeof window.addEventListener === 'function') {
    window.addEventListener('pageshow', (event: Event) => {
      if ((event as { persisted?: boolean }).persisted !== true || !requestApproved) {
        return;
      }
      openingDestination = null;
      showApprovedRequestStatus(context.blockedDomain);
    });
  }
  getElement('go-back')?.addEventListener('click', () => {
    if (openingDestination !== null) {
      window.location.replace(openingDestination);
      return;
    }

    if (window.history.length > 1) {
      window.history.back();
      return;
    }

    window.location.replace('about:blank');
  });

  getElement('copy-domain')?.addEventListener('click', () => {
    void (async (): Promise<void> => {
      const ok = await copyText(context.blockedDomain);
      setFeedback(ok ? t('blockedDomainCopied') : t('blockedDomainCopyFailed'));
    })();
  });

  const isLocalContent = isLocalContentBlockedError(context.error);
  const reasonInput = getElement('request-reason') as HTMLInputElement | null;
  const submitBtn = getElement('submit-unblock-request') as HTMLButtonElement | null;
  if (context.error === NATIVE_HOST_TAMPERED_REASON) {
    if (reasonInput) {
      reasonInput.hidden = true;
      reasonInput.disabled = true;
    }
    if (submitBtn) {
      submitBtn.hidden = true;
      submitBtn.disabled = true;
    }
    setText('blocked-domain', context.blockedDomain);
    return;
  }
  if (!reasonInput || !submitBtn) {
    setText('blocked-domain', context.blockedDomain);
    return;
  }

  // One submission or wait at a time, with the button disabled meanwhile.
  let busy = false;
  const runExclusively = async (task: () => Promise<void>): Promise<void> => {
    busy = true;
    submitBtn.disabled = true;
    try {
      await task();
    } catch (requestError) {
      clearRecentRequestStatus(context.blockedDomain);
      setRequestStatus(buildFallbackMessage(requestError), 'error');
    } finally {
      busy = false;
      submitBtn.disabled = false;
    }
  };
  const follow = (request: PendingRequest): Promise<void> =>
    followPendingRequest({
      request,
      blockedDomain: context.blockedDomain,
      isLocalContent,
      reasonInput,
      onOpening: (destination) => {
        openingDestination = destination;
        requestApproved = true;
      },
    });

  requestApproved = restoreRecentRequestStatus(context.blockedDomain);
  const pendingRequest = readPendingRequest(context.blockedDomain);
  if (context.error === NATIVE_POLICY_BLOCKED_ERROR && !pendingRequest && !requestApproved) {
    void restoreRecentRequestStatusFromBackground(context.blockedDomain);
  }

  submitBtn.addEventListener('click', () => {
    if (busy) {
      return;
    }
    const reason = reasonInput.value.trim();
    if (reason.length < 3) {
      setRequestStatus(t('blockedBriefReasonRequired'), 'error');
      return;
    }

    requestApproved = false;
    openingDestination = null;
    const consentPromise = startBrowsingActivityConsentRequest(getDataCollectionPermissionsApi());
    clearRecentRequestStatus(context.blockedDomain);
    setRequestStatus(t('blockedCheckingFirefoxPermission'), 'pending');

    void runExclusively(async () => {
      const consent = await consentPromise;
      if (!consent.granted) {
        clearRecentRequestStatus(context.blockedDomain);
        setRequestStatus(consent.error, 'error');
        return;
      }

      setRequestStatus(t('blockedSendingRequest'), 'pending');
      const response = (await submitUnblockRequest({
        domain: resolveUnblockRequestDomain(context.blockedDomain, [context.error]),
        reason,
        origin: context.origin,
        error: context.error,
      })) as {
        success?: boolean;
        id?: unknown;
        status?: string;
        domain?: string;
        error?: unknown;
      } | null;
      if (response?.success !== true) {
        clearRecentRequestStatus(context.blockedDomain);
        setRequestStatus(buildFallbackMessage(response?.error), 'error');
        return;
      }

      if (typeof response.id !== 'string' || response.id.length === 0) {
        if (response.status === 'pending') {
          showSubmittedRequestStatus(context.blockedDomain);
          reasonInput.value = '';
          return;
        }

        clearRecentRequestStatus(context.blockedDomain);
        setRequestStatus(t('blockedRequestSentWithoutId'), 'error');
        return;
      }

      await follow({
        id: response.id,
        submittedAt: Date.now(),
        ...(response.domain !== undefined ? { domain: response.domain } : {}),
      });
    });
  });

  if (pendingRequest) {
    void runExclusively(() => follow(pendingRequest));
  }

  setText('blocked-domain', context.blockedDomain);
}

if (typeof document !== 'undefined' && typeof window !== 'undefined') {
  main();
}
