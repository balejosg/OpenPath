import type { Request, Response } from 'express';

import {
  FAIL_OPEN_RESPONSE,
  type MachineWhitelistDelivery,
} from '../../services/machine-policy.service.js';
import { annotateRequestLog } from '@openpath/shared/request-log';
import type { Reason } from '../../lib/reasons.js';
import { logRouteFailure } from '../route-helpers.js';

export interface MachineRouteDeps {
  getCurrentEvaluationTime: () => Date;
}

export function getWildcardPathParam(value: string | string[] | undefined): string {
  if (Array.isArray(value)) {
    return value
      .map((segment) => segment.trim())
      .filter(Boolean)
      .join('/');
  }

  return value?.trim() ?? '';
}

export function sendMachineServiceError(
  res: Response,
  error: { code: string; message: string; reason?: Reason | undefined }
): void {
  annotateRequestLog({ 'openpath.result.reason': error.reason });
  const statusMap: Record<string, number> = {
    UNAUTHORIZED: 401,
    FORBIDDEN: 403,
    NOT_FOUND: 404,
    BAD_REQUEST: 400,
    CONFLICT: 409,
    UNAVAILABLE: 503,
  };

  res.status(statusMap[error.code] ?? 400).json({ success: false, error: error.message });
}

export function sendJsonInternalError(res: Response, message = 'Internal error'): void {
  res.status(500).json({ success: false, error: message });
}

/** Agents require both the status and the header: a bare 403 is just a failed download. */
export function sendRejectedMachineToken(res: Response): void {
  res.setHeader('Cache-Control', 'no-store');
  res.setHeader('X-OpenPath-Token-Status', 'rejected');
  res
    .status(403)
    .json({ success: false, code: 'MACHINE_TOKEN_REJECTED', error: 'Invalid machine token' });
}

export function sendWhitelistDelivery(res: Response, delivery: MachineWhitelistDelivery): void {
  if (delivery.kind === 'rejected') {
    sendRejectedMachineToken(res);
    return;
  }

  res.setHeader('Cache-Control', delivery.cacheControl);
  if ('pragma' in delivery && delivery.pragma) {
    res.setHeader('Pragma', delivery.pragma);
  }
  if ('etag' in delivery && delivery.etag) {
    res.setHeader('ETag', delivery.etag);
  }

  if (delivery.kind === 'not-modified') {
    res.status(304).end();
    return;
  }

  res.type('text/plain').send(delivery.body);
}

export function sendFailOpenWhitelist(res: Response): void {
  res.setHeader('Cache-Control', 'no-store, max-age=0');
  res.setHeader('Pragma', 'no-cache');
  res.type('text/plain').send(FAIL_OPEN_RESPONSE);
}

export function sendWhitelistUnavailable(res: Response): void {
  res.setHeader('Cache-Control', 'no-store');
  res.status(503).json({ success: false, error: 'Whitelist temporarily unavailable' });
}

export function createRouteHandler(
  logMessage: string,
  onError: (res: Response) => void,
  handler: (req: Request, res: Response) => Promise<void>
): (req: Request, res: Response) => void {
  return (req: Request, res: Response): void => {
    void handler(req, res).catch((error: unknown) => {
      logRouteFailure(logMessage, error);
      if (!res.headersSent) {
        onError(res);
      }
    });
  };
}
