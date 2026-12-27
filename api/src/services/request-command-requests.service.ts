import * as push from '../lib/push.js';
import * as storage from '../lib/storage.js';
import { logger } from '../lib/logger.js';
import { normalizeRequestHost } from '@openpath/shared/domain';
import { resolveRequestGroupId } from '../lib/request-storage-legacy.js';

import type { RequestResult } from './request-service-shared.js';
import {
  annotateAccessRequest,
  createStoredRequest,
  toErrorMessage,
  type RequestCreationInput,
  type StoredDomainRequest,
} from './request-command-shared.js';
import { reasonOf } from '../lib/reasons.js';

export async function createRequest(
  input: RequestCreationInput
): Promise<RequestResult<StoredDomainRequest>> {
  const normalizedInput = {
    ...input,
    domain: normalizeRequestHost(input.domain),
  };

  // Resolve (and thereby validate) the request-eligible group BEFORE the pending
  // dedupe check. An unknown/ineligible group is rejected up front rather than
  // surfacing as a generic conflict, and the resolved id lets us scope dedupe per
  // group so a pending request in one group cannot suppress (or be probed via
  // CONFLICT from) another group's request for the same domain.
  let resolvedGroupId: string;
  try {
    resolvedGroupId = await resolveRequestGroupId(normalizedInput);
  } catch (error) {
    return {
      ok: false,
      error: { code: 'BAD_REQUEST', message: toErrorMessage(error), ...reasonOf(error) },
    };
  }

  if (
    await storage.hasPendingRequest(
      normalizedInput.domain,
      resolvedGroupId,
      normalizedInput.machineHostname
    )
  ) {
    return {
      ok: false,
      error: {
        code: 'CONFLICT',
        message: 'Pending request exists for this domain',
        reason: 'request_already_pending',
      },
    };
  }

  try {
    const request = await createStoredRequest({ ...normalizedInput, groupId: resolvedGroupId });

    annotateAccessRequest(request);
    push.notifyTeachersOfNewRequest(request).catch((error: unknown) => {
      logger.error('Failed to notify teachers of new request', {
        requestId: request.id,
        error: toErrorMessage(error),
      });
    });

    return { ok: true, data: request };
  } catch (error) {
    return {
      ok: false,
      error: { code: 'BAD_REQUEST', message: toErrorMessage(error) },
    };
  }
}

export async function deleteRequest(id: string): Promise<RequestResult<{ success: boolean }>> {
  const deleted = await storage.deleteRequest(id);
  if (!deleted) {
    return {
      ok: false,
      error: { code: 'NOT_FOUND', message: 'Request not found', reason: 'request_not_found' },
    };
  }
  return { ok: true, data: { success: true } };
}
