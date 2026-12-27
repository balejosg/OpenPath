import type { Request, Response } from 'express';
import { annotateRequestLog } from '@openpath/shared/request-log';

import { errorOrigin, logger } from '../lib/logger.js';

export type AsyncRouteHandler = (req: Request, res: Response) => Promise<void>;
export type RouteErrorResponder = (res: Response) => void;

/** A route that threw: where from goes on the request line, the detail stays here. */
export function logRouteFailure(logMessage: string, error: unknown): void {
  const origin = errorOrigin(error);
  annotateRequestLog(origin);
  logger.error(logMessage, {
    ...origin,
    error: error instanceof Error ? error.message : String(error),
    stack: error instanceof Error ? error.stack : undefined,
  });
}

export function sendJsonError(
  res: Response,
  statusCode: number,
  error: string,
  extra: Record<string, unknown> = {}
): void {
  res.status(statusCode).json({
    success: false,
    error,
    ...extra,
  });
}

export function sendTextError(res: Response, statusCode: number, error: string): void {
  res.status(statusCode).send(error);
}

export function sendJsonInternalError(res: Response, message = 'Internal error'): void {
  sendJsonError(res, 500, message);
}

export function sendTextInternalError(res: Response, message = 'Internal error'): void {
  sendTextError(res, 500, message);
}

export function createAsyncRouteHandler(
  logMessage: string,
  onError: RouteErrorResponder,
  handler: AsyncRouteHandler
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
