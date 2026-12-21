import type { ApprovalDuration } from '@openpath/shared/schemas';
import { getLocalAccessRule } from '@openpath/shared/domain';
import type { ProductT } from '../i18n/product-i18n';
import { DEFAULT_APPROVAL_DURATION } from './approval-duration';

/** Name shown for a request: `file://` and `localhost` are rules, not domains. */
export function getRequestDisplayName(domain: string, t: ProductT): string {
  switch (getLocalAccessRule(domain)) {
    case 'file://':
      return t('domainRequests.local.files');
    case 'localhost':
      return t('domainRequests.local.servers');
    case null:
      return domain;
  }
}

/** What approving a local request opens beyond the item that was blocked. */
export function getLocalApprovalWarning(domain: string, t: ProductT): string | null {
  switch (getLocalAccessRule(domain)) {
    case 'file://':
      return t('domainRequests.local.filesWarning');
    case 'localhost':
      return t('domainRequests.local.serversWarning');
    case null:
      return null;
  }
}

/** Local rules open everything of their kind, so they start limited to the class. */
export function getInitialApprovalDuration(request: {
  domain: string;
  classDurationAvailable?: boolean;
}): ApprovalDuration {
  return getLocalAccessRule(request.domain) !== null && request.classDurationAvailable === true
    ? 'class'
    : DEFAULT_APPROVAL_DURATION;
}
