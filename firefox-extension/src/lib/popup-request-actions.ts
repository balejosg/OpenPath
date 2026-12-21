import type { BlockedDomainsData } from './popup-state.js';
import {
  BROWSING_ACTIVITY_DATA_COLLECTION_PERMISSION,
  type DataCollectionConsentResult,
} from './data-collection-consent.js';
import { t } from './i18n.js';
import { resolveUnblockRequestDomain } from './local-access-request.js';

export interface SubmitRequestResult {
  success: boolean;
  id?: string;
  domain?: string;
  status?: 'pending' | 'approved' | 'rejected';
  groupId?: string;
  source?: string;
  error?: string;
}

export function buildRequestDomainOptions(
  blockedDomainsData: BlockedDomainsData
): { hostname: string; origin: string }[] {
  return Object.keys(blockedDomainsData)
    .sort()
    .flatMap((hostname) => {
      const data = blockedDomainsData[hostname];
      if (!data) {
        return [];
      }

      return [
        {
          hostname,
          origin: data.origin ?? t('popupUnknownOrigin'),
        },
      ];
    });
}

export function shouldEnableSubmitRequest(input: {
  hasSelectedDomain: boolean;
  hasValidReason: boolean;
  isNativeAvailable: boolean;
  isRequestConfigured: boolean;
}): boolean {
  return (
    input.hasSelectedDomain &&
    input.hasValidReason &&
    input.isNativeAvailable &&
    input.isRequestConfigured
  );
}

export async function submitPopupDomainRequest(input: {
  blockedDomainsData: BlockedDomainsData;
  buildSubmitMessage: (payload: {
    domain: string;
    error?: string;
    origin?: string;
    reason: string;
  }) => unknown;
  domain: string;
  isNativeAvailable: boolean;
  isRequestConfigured: boolean;
  reason: string;
  requestBrowsingActivityConsent?: (
    payload: typeof BROWSING_ACTIVITY_DATA_COLLECTION_PERMISSION
  ) => Promise<DataCollectionConsentResult>;
  sendMessage: (message: unknown) => Promise<unknown>;
}): Promise<{
  errorMessage?: string;
  shouldReloadDomainStatuses: boolean;
  shouldResetForm: boolean;
  success: boolean;
  userMessage: string;
}> {
  const reason = input.reason.trim();
  const selectedInfo = input.blockedDomainsData[input.domain];

  if (!input.domain || reason.length < 3) {
    return {
      success: false,
      shouldReloadDomainStatuses: false,
      shouldResetForm: false,
      userMessage: `❌ ${t('popupSelectDomainAndReason')}`,
    };
  }

  if (!input.isRequestConfigured || !input.isNativeAvailable) {
    return {
      success: false,
      shouldReloadDomainStatuses: false,
      shouldResetForm: false,
      userMessage: `❌ ${t('popupIncompleteRequestConfig')}`,
    };
  }

  try {
    const consent = input.requestBrowsingActivityConsent
      ? await input.requestBrowsingActivityConsent(BROWSING_ACTIVITY_DATA_COLLECTION_PERMISSION)
      : {
          granted: false as const,
          error: t('popupFirefoxDataPermissionUnsupported'),
        };
    if (!consent.granted) {
      return {
        success: false,
        errorMessage: consent.error,
        shouldReloadDomainStatuses: false,
        shouldResetForm: false,
        userMessage: `❌ ${consent.error}`,
      };
    }

    const payload = (await input.sendMessage(
      input.buildSubmitMessage({
        domain: resolveUnblockRequestDomain(input.domain, selectedInfo?.errors ?? []),
        reason,
        ...(selectedInfo?.origin !== undefined && selectedInfo.origin !== null
          ? { origin: selectedInfo.origin }
          : {}),
        ...(selectedInfo?.errors?.[0] !== undefined ? { error: selectedInfo.errors[0] } : {}),
      })
    )) as Partial<SubmitRequestResult>;

    // A request already pending for the same rule comes back without an id.
    if (payload.success === true && (payload.id || payload.status === 'pending')) {
      return {
        success: true,
        shouldReloadDomainStatuses: true,
        shouldResetForm: true,
        userMessage: `✅ ${t('requestSentForDomain', input.domain)}`,
      };
    }

    const errorMessage = payload.error ?? t('popupUnknownError');
    return {
      success: false,
      errorMessage,
      shouldReloadDomainStatuses: false,
      shouldResetForm: false,
      userMessage: `❌ ${errorMessage}`,
    };
  } catch (error) {
    const err = error instanceof Error ? error : new Error(String(error));
    const errorMessage =
      err.name === 'AbortError'
        ? t('popupTimeoutServerNoResponse')
        : err.message || t('popupConnectionError');

    return {
      success: false,
      errorMessage,
      shouldReloadDomainStatuses: false,
      shouldResetForm: false,
      userMessage: `❌ ${errorMessage}`,
    };
  }
}

export async function retryPopupDomainLocalUpdate(input: {
  hostname: string;
  sendMessage: (message: unknown) => Promise<unknown>;
  tabId: number | null;
}): Promise<{ success: boolean }> {
  if (input.tabId === null) {
    return { success: false };
  }

  const response = await input.sendMessage({
    action: 'retryLocalUpdate',
    tabId: input.tabId,
    hostname: input.hostname,
  });

  return response as { success: boolean };
}
