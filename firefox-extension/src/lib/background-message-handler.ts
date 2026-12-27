import type { Runtime } from 'webextension-polyfill';

import {
  GET_BLOCKED_PAGE_CONTEXT_ACTION,
  GET_RECENT_BLOCKED_DOMAIN_REQUEST_STATUS_ACTION,
  SUBMIT_BLOCKED_DOMAIN_REQUEST_ACTION,
  isGetBlockedPageContextMessage,
  isGetRecentBlockedDomainRequestStatusMessage,
  isSubmitBlockedDomainRequestMessage,
} from './blocked-screen-contract.js';
import { withTimeoutOrFallback } from './async-timeout.js';
import type { NativeResponse, VerifyResponse } from './native-messaging-client.js';
import type { SubmitBlockedDomainInput, SubmitBlockedDomainResult } from './request-api.js';
import type {
  OpenPathDependencyObservationDiagnostics,
  OpenPathDependencyObservationEventInput,
} from './dependency-observation-diagnostics.js';

interface BackgroundMessage {
  action?: string;
  blockedAt?: number;
  domain?: string;
  domains?: string[];
  error?: string;
  enabled?: boolean;
  frameId?: number;
  hostname?: string;
  kind?: string;
  maxEvents?: number;
  origin?: string;
  pageUrl?: string;
  phase?: string;
  reason?: string;
  resourceUrl?: string;
  tabId?: number;
  type?: string;
  url?: string;
}

const RECENT_BLOCKED_DOMAIN_REQUEST_STATUS_TTL_MS = 120_000;
/** How long a `check` answer waits for the navigation policy before going out without it. */
export const VERIFY_NAVIGATION_POLICY_WAIT_MS = 1_500;

interface RecentBlockedDomainRequestStatus {
  request: SubmitBlockedDomainResult;
  storedAt: number;
}

function normalizeRecentBlockedDomainKey(domain: unknown): string | null {
  const normalized = typeof domain === 'string' ? domain.trim().toLowerCase() : '';
  return normalized.length > 0 ? normalized : null;
}

function extractMessageHostname(url: unknown): string | undefined {
  if (typeof url !== 'string' || url.length === 0) {
    return undefined;
  }
  try {
    const parsed = new URL(url);
    if (parsed.protocol !== 'http:' && parsed.protocol !== 'https:') {
      return undefined;
    }
    return parsed.hostname.toLowerCase();
  } catch {
    return undefined;
  }
}

export interface BackgroundMessageHandlerDeps {
  clearBlockedDomains: (tabId: number) => void;
  evaluateBlockedPathDebug: (input: { type: string; url: string }) => unknown;
  evaluateBlockedSubdomainDebug: (input: { type: string; url: string }) => unknown;
  forceBlockedPathRulesRefresh: () => Promise<{ success: boolean; error?: string }>;
  forceBlockedSubdomainRulesRefresh: () => Promise<{ success: boolean; error?: string }>;
  getBlockedDomainsForTab: (tabId: number) => Record<string, unknown>;
  getDomainStatusesForTab: (tabId: number) => Record<string, unknown>;
  getBlockedPageContext: (
    tabId: number | null,
    domain: string
  ) => { originalUrl?: string; domain: string } | null;
  getErrorMessage: (error: unknown) => string;
  getNavigationPolicy: (
    hosts: string[]
  ) => Promise<ReadonlyMap<string, { embeddedOnly: boolean }> | null>;
  getMachineToken: () => Promise<unknown>;
  getNativeBlockedPathsDebug: () => Promise<unknown>;
  getNativeBlockedSubdomainsDebug: () => Promise<unknown>;
  getPathRulesDebug: () => {
    compiledPatterns: string[];
    count: number;
    rawRules: string[];
    success: true;
    version: string;
  };
  getSubdomainRulesDebug: () => {
    count: number;
    rawRules: string[];
    success: true;
    version: string;
  };
  getOpenPathDiagnostics: (domains: string[]) => Promise<unknown>;
  configureOpenPathDependencyObservationDiagnostics: (options: {
    enabled: boolean;
    phase?: string;
    maxEvents?: number;
  }) => OpenPathDependencyObservationDiagnostics;
  getOpenPathDependencyObservationDiagnostics: () => OpenPathDependencyObservationDiagnostics;
  clearOpenPathDependencyObservationDiagnostics: () => OpenPathDependencyObservationDiagnostics;
  recordOpenPathDependencyObservationEvent: (
    event: OpenPathDependencyObservationEventInput
  ) => void;
  getSystemHostname: () => Promise<unknown>;
  isNativeHostAvailable: () => Promise<boolean>;
  retryLocalUpdate: (tabId: number, hostname: string) => Promise<{ success: boolean }>;
  submitBlockedDomainRequest: (
    input: SubmitBlockedDomainInput
  ) => Promise<SubmitBlockedDomainResult>;
  triggerWhitelistUpdate: (domains?: string[]) => Promise<NativeResponse>;
  /** Cheap to ask often; `null` when the version cannot be read. */
  getLocalPolicyVersion: () => Promise<string | null>;
  verifyDomains: (domains: string[]) => Promise<VerifyResponse>;
  verifyLocalContentAccess: () => Promise<{ success: boolean; allowed: boolean; error?: string }>;
}

export function buildSubmitBlockedDomainInput(
  message: BackgroundMessage
): SubmitBlockedDomainInput {
  const input: SubmitBlockedDomainInput = {};
  if (message.domain !== undefined) {
    input.domain = message.domain;
  }
  if (message.reason !== undefined) {
    input.reason = message.reason;
  }
  if (message.origin !== undefined) {
    input.origin = message.origin;
  }
  if (message.error !== undefined) {
    input.error = message.error;
  }

  return input;
}

export function createBackgroundMessageHandler(
  deps: BackgroundMessageHandlerDeps
): (message: unknown, sender: Runtime.MessageSender) => Promise<unknown> {
  const recentBlockedDomainRequestStatuses = new Map<string, RecentBlockedDomainRequestStatus>();

  function saveRecentBlockedDomainRequestStatus(
    input: SubmitBlockedDomainInput,
    request: SubmitBlockedDomainResult
  ): void {
    const domainKey = normalizeRecentBlockedDomainKey(input.domain);
    if (!domainKey || !request.success) {
      return;
    }

    recentBlockedDomainRequestStatuses.set(domainKey, {
      request,
      storedAt: Date.now(),
    });
  }

  function readRecentBlockedDomainRequestStatus(domain: string): SubmitBlockedDomainResult | null {
    const domainKey = normalizeRecentBlockedDomainKey(domain);
    if (!domainKey) {
      return null;
    }

    const cached = recentBlockedDomainRequestStatuses.get(domainKey);
    if (!cached) {
      return null;
    }

    if (Date.now() - cached.storedAt > RECENT_BLOCKED_DOMAIN_REQUEST_STATUS_TTL_MS) {
      recentBlockedDomainRequestStatuses.delete(domainKey);
      return null;
    }

    return cached.request;
  }

  async function verifyDomains(domains: string[]): Promise<VerifyResponse> {
    // Asked alongside the check; a failed query only leaves `embeddedOnly` out.
    const policyQuery = deps.getNavigationPolicy(domains).catch(() => null);
    const response = await deps.verifyDomains(domains);
    if (!response.success) {
      return response;
    }

    const policy = await withTimeoutOrFallback(policyQuery, VERIFY_NAVIGATION_POLICY_WAIT_MS, null);
    if (!policy) {
      return response;
    }

    const normalizeHost = (host: string): string => host.trim().toLowerCase().replace(/\.+$/, '');
    const normalizedPolicy = new Map<string, { embeddedOnly: boolean }>();
    for (const [host, verdict] of policy.entries()) {
      normalizedPolicy.set(normalizeHost(host), verdict);
    }

    return {
      ...response,
      results: response.results.map((result) => {
        const verdict =
          policy.get(result.domain) ?? normalizedPolicy.get(normalizeHost(result.domain));
        return verdict ? { ...result, embeddedOnly: verdict.embeddedOnly } : result;
      }),
    };
  }

  return async (message: unknown, sender: Runtime.MessageSender): Promise<unknown> => {
    const msg = message as BackgroundMessage;
    const tabId = typeof msg.tabId === 'number' ? msg.tabId : 0;

    switch (msg.action) {
      case 'openpathPageActivity':
        deps.recordOpenPathDependencyObservationEvent({
          source: 'openpathPageActivity',
          tabId: msg.tabId ?? sender.tab?.id,
          frameId: msg.frameId ?? sender.frameId,
        });
        return { success: true };

      case 'openpathPageResourceCandidate':
        deps.recordOpenPathDependencyObservationEvent({
          source: 'openpathPageResourceCandidate',
          tabId: msg.tabId ?? sender.tab?.id,
          frameId: msg.frameId ?? sender.frameId,
          ...(typeof msg.kind === 'string' ? { kind: msg.kind } : {}),
          ...(extractMessageHostname(msg.pageUrl)
            ? { anchorHost: extractMessageHostname(msg.pageUrl) }
            : {}),
          ...(extractMessageHostname(msg.resourceUrl ?? msg.url)
            ? { dependencyHost: extractMessageHostname(msg.resourceUrl ?? msg.url) }
            : {}),
        });
        return { success: true };

      case 'configureOpenPathDependencyObservationDiagnostics':
        return {
          success: true,
          diagnostics: deps.configureOpenPathDependencyObservationDiagnostics({
            enabled: msg.enabled === true,
            ...(msg.phase !== undefined ? { phase: msg.phase } : {}),
            ...(typeof msg.maxEvents === 'number' ? { maxEvents: msg.maxEvents } : {}),
          }),
        };

      case 'getOpenPathDependencyObservationDiagnostics':
        return {
          success: true,
          diagnostics: deps.getOpenPathDependencyObservationDiagnostics(),
        };

      case 'clearOpenPathDependencyObservationDiagnostics':
        return {
          success: true,
          diagnostics: deps.clearOpenPathDependencyObservationDiagnostics(),
        };

      case 'getBlockedDomains':
        return {
          domains: deps.getBlockedDomainsForTab(tabId),
        };

      case 'getDomainStatuses':
        return {
          statuses: deps.getDomainStatusesForTab(tabId),
        };

      case 'getBlockedPathRulesDebug':
        return deps.getPathRulesDebug();

      case 'getBlockedSubdomainRulesDebug':
        return deps.getSubdomainRulesDebug();

      case 'getNativeBlockedPathsDebug':
        try {
          return await deps.getNativeBlockedPathsDebug();
        } catch (error) {
          return {
            success: false,
            error: deps.getErrorMessage(error),
          };
        }

      case 'getNativeBlockedSubdomainsDebug':
        try {
          return await deps.getNativeBlockedSubdomainsDebug();
        } catch (error) {
          return {
            success: false,
            error: deps.getErrorMessage(error),
          };
        }

      case 'getOpenPathDiagnostics':
        try {
          return await deps.getOpenPathDiagnostics(Array.isArray(msg.domains) ? msg.domains : []);
        } catch (error) {
          return {
            success: false,
            error: deps.getErrorMessage(error),
          };
        }

      case 'evaluateBlockedPathDebug':
        return {
          success: true,
          outcome: deps.evaluateBlockedPathDebug({
            type: msg.type ?? '',
            url: msg.url ?? '',
          }),
        };

      case 'evaluateBlockedSubdomainDebug':
        return {
          success: true,
          outcome: deps.evaluateBlockedSubdomainDebug({
            type: msg.type ?? '',
            url: msg.url ?? '',
          }),
        };

      case 'clearBlockedDomains':
        deps.clearBlockedDomains(tabId);
        return { success: true };

      case 'checkWithNative':
      case 'verifyDomains':
        try {
          return await verifyDomains(Array.isArray(msg.domains) ? msg.domains : []);
        } catch (error) {
          return {
            success: false,
            results: [],
            error: deps.getErrorMessage(error),
          };
        }

      case 'isNativeAvailable':
      case 'checkNative':
        try {
          const available = await deps.isNativeHostAvailable();
          return { available, success: available };
        } catch {
          return { available: false, success: false };
        }

      case 'getHostname':
        try {
          return await deps.getSystemHostname();
        } catch (error) {
          return { success: false, error: deps.getErrorMessage(error) };
        }

      case 'getMachineToken':
        try {
          return await deps.getMachineToken();
        } catch (error) {
          return { success: false, error: deps.getErrorMessage(error) };
        }

      case SUBMIT_BLOCKED_DOMAIN_REQUEST_ACTION:
        try {
          if (!isSubmitBlockedDomainRequestMessage(message)) {
            return { success: false, error: 'domain and reason are required' };
          }

          const input = buildSubmitBlockedDomainInput(msg);
          const result = await deps.submitBlockedDomainRequest(input);
          saveRecentBlockedDomainRequestStatus(input, result);
          return result;
        } catch (error) {
          return { success: false, error: deps.getErrorMessage(error) };
        }

      case GET_RECENT_BLOCKED_DOMAIN_REQUEST_STATUS_ACTION:
        if (!isGetRecentBlockedDomainRequestStatusMessage(message)) {
          return { success: false, error: 'domain is required' };
        }

        return {
          success: true,
          request: readRecentBlockedDomainRequestStatus(message.domain),
        };

      case GET_BLOCKED_PAGE_CONTEXT_ACTION:
        if (!isGetBlockedPageContextMessage(message)) {
          return { success: false, error: 'domain is required' };
        }

        return {
          success: true,
          context: deps.getBlockedPageContext(sender.tab?.id ?? null, message.domain),
        };

      case 'triggerWhitelistUpdate':
        try {
          return await deps.triggerWhitelistUpdate(Array.isArray(msg.domains) ? msg.domains : []);
        } catch (error) {
          return { success: false, error: deps.getErrorMessage(error) };
        }

      case 'getLocalPolicyVersion': {
        const version = await deps.getLocalPolicyVersion().catch(() => null);
        return version === null ? { success: false } : { success: true, version };
      }

      case 'verifyLocalContentAccess':
        try {
          return await deps.verifyLocalContentAccess();
        } catch (error) {
          return { success: false, allowed: false, error: deps.getErrorMessage(error) };
        }

      case 'refreshBlockedPathRules':
        return deps.forceBlockedPathRulesRefresh();

      case 'refreshBlockedSubdomainRules':
        return deps.forceBlockedSubdomainRulesRefresh();

      case 'retryLocalUpdate':
        if (!msg.hostname) {
          return { success: false, error: 'hostname is required' };
        }
        return deps.retryLocalUpdate(tabId, msg.hostname);

      default:
        return { error: 'Unknown action' };
    }
  };
}
