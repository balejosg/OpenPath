import type { ProductT } from '../i18n/product-i18n';
import { formatMachineName } from './machine-name';

/** Requester the API stores when a computer, not a signed-in person, sent the request. */
const ANONYMOUS_REQUESTER = 'anonymous';

/** Who sent a request: the computer when there is one, otherwise the person. */
export function getRequestRequesterName(
  request: { requesterEmail?: string | null; machineHostname?: string | null },
  t: ProductT
): string {
  if (request.machineHostname) {
    return formatMachineName(request.machineHostname);
  }
  if (request.requesterEmail && request.requesterEmail !== ANONYMOUS_REQUESTER) {
    return request.requesterEmail;
  }
  return t('domainRequests.machine.unknown');
}
