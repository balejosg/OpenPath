/**
 * Error Tracking Middleware
 *
 * Provides structured error logging with request IDs,
 * error categorization, and consistent error responses.
 */

import { v4 as uuidv4 } from 'uuid';
import type { Request, Response, NextFunction, RequestHandler } from 'express';
import { annotateRequestLog, type ErrorOrigin } from '@openpath/shared/request-log';
import { errorOrigin, logger, redactSensitiveUrlText } from './logger.js';

// =============================================================================
// Types
// =============================================================================

interface RequestWithId extends Request {
  id?: string;
}

interface ErrorWithStatus extends Error {
  statusCode?: number;
  status?: number;
  code?: string;
}

interface LogEntry extends ErrorOrigin {
  requestId: string;
  category: ErrorCategory;
  error: {
    message: string;
    name: string;
    code: string | undefined;
    stack: string | undefined;
  };
  [key: string]: unknown;
}

// =============================================================================
// Error Categories
// =============================================================================

export enum ErrorCategory {
  VALIDATION = 'VALIDATION',
  AUTH = 'AUTH',
  NOT_FOUND = 'NOT_FOUND',
  RATE_LIMIT = 'RATE_LIMIT',
  EXTERNAL = 'EXTERNAL',
  INTERNAL = 'INTERNAL',
}

// =============================================================================
// Helper Functions
// =============================================================================

function categorizeError(err: ErrorWithStatus, statusCode: number): ErrorCategory {
  if (statusCode === 401 || statusCode === 403) return ErrorCategory.AUTH;
  if (statusCode === 404) return ErrorCategory.NOT_FOUND;
  if (statusCode === 429) return ErrorCategory.RATE_LIMIT;
  if (statusCode === 400 || err.name === 'ValidationError') return ErrorCategory.VALIDATION;
  if (err.code === 'ECONNREFUSED' || err.code === 'ETIMEDOUT') return ErrorCategory.EXTERNAL;
  return ErrorCategory.INTERNAL;
}

/** The detail of an error; the request line already says what was asked. */
export function logError(
  err: ErrorWithStatus,
  req: RequestWithId,
  category: ErrorCategory
): LogEntry {
  const isServerFailure = (err.statusCode ?? err.status ?? 500) >= 500;
  const origin = isServerFailure ? errorOrigin(err) : {};
  annotateRequestLog(origin);
  const logEntry: LogEntry = {
    requestId: req.id ?? 'unknown',
    category: category,
    ...origin,
    error: {
      message: redactSensitiveUrlText(err.message),
      name: err.name,
      code: err.code,
      stack:
        isServerFailure && err.stack !== undefined ? redactSensitiveUrlText(err.stack) : undefined,
    },
  };

  logger[isServerFailure ? 'error' : 'warn']('Request error', logEntry);
  return logEntry;
}

// =============================================================================
// Middleware
// =============================================================================

const INBOUND_REQUEST_ID = /^[A-Za-z0-9._:-]{1,128}$/u;

export const requestIdMiddleware: RequestHandler = (
  req: RequestWithId,
  res: Response,
  next: NextFunction
): void => {
  const inbound = req.headers['x-request-id'];
  req.id = typeof inbound === 'string' && INBOUND_REQUEST_ID.test(inbound) ? inbound : uuidv4();
  // So that nothing further on reads a value that was refused.
  req.headers['x-request-id'] = req.id;
  res.setHeader('X-Request-ID', req.id);
  next();
};

export function errorTrackingMiddleware(
  err: ErrorWithStatus,
  req: RequestWithId,
  res: Response,
  _next: NextFunction
): void {
  const statusCode = err.statusCode ?? err.status ?? 500;
  const category = categorizeError(err, statusCode);

  logError(err, req, category);

  if (!res.headersSent) {
    res.status(statusCode).json({
      success: false,
      error: statusCode === 500 ? 'Internal server error' : err.message,
      code: err.code ?? category,
      requestId: req.id,
    });
  }
}

export default {
  ErrorCategory,
  requestIdMiddleware,
  errorTrackingMiddleware,
  logError,
};
