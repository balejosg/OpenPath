/**
 * OpenPath - Strict Internet Access Control
 * Copyright (C) 2025 OpenPath Authors
 *
 * Structured logging with Winston
 * Provides consistent log format across the application
 */

import { accessSync, constants, mkdirSync } from 'node:fs';
import path from 'node:path';
import { fileURLToPath } from 'node:url';

import winston from 'winston';
import type { Request, Response, NextFunction } from 'express';
import {
  createRequestLog,
  describeErrorOrigin,
  runWithRequestLog,
  scrubLogText,
  scrubLogValue,
  type ErrorOrigin,
} from '@openpath/shared/request-log';

// =============================================================================
// Types
// =============================================================================

interface LogMeta {
  requestId?: string;
  [key: string]: unknown;
}

interface ChildLogger {
  info: (msg: string, extra?: Record<string, unknown>) => void;
  warn: (msg: string, extra?: Record<string, unknown>) => void;
  error: (msg: string, extra?: Record<string, unknown>) => void;
  debug: (msg: string, extra?: Record<string, unknown>) => void;
}

interface RequestWithId extends Request {
  id?: string;
}

// =============================================================================
// Configuration
// =============================================================================

const isProduction = process.env.NODE_ENV === 'production';
const logLevel = process.env.LOG_LEVEL ?? (isProduction ? 'info' : 'debug');

// Slow request threshold (configurable via env, default 1000ms)
const SLOW_REQUEST_THRESHOLD_MS = parseInt(process.env.SLOW_REQUEST_THRESHOLD_MS ?? '1000', 10);

const SERVICE_NAME = 'openpath-api';
const SERVICE_VERSION = /^[A-Za-z0-9._-]{1,64}$/u.test(process.env.SERVICE_VERSION ?? '')
  ? process.env.SERVICE_VERSION
  : 'unknown';

// Container health checks call these all the time.
const HEALTH_CHECK_PATHS = new Set(['/health', '/ready']);

// The folder that holds api/, whether this runs from src or from dist.
const moduleDir = path.dirname(fileURLToPath(import.meta.url));
const APP_ROOT = path.resolve(
  moduleDir,
  moduleDir.includes(`${path.sep}dist${path.sep}`) ? '../../../..' : '../../..'
);

/** Where an internal error comes from, as safe fields. */
export function errorOrigin(error: unknown): ErrorOrigin {
  return describeErrorOrigin(error, APP_ROOT);
}

// =============================================================================
// Redaction
// =============================================================================

/** Removes credentials and personal values from a URL or from free text. */
export const redactSensitiveUrlText = scrubLogText;

// Every line passes through here, so that no call site can forget it.
const scrubFormat = winston.format((info) => {
  for (const key of Object.keys(info)) {
    info[key] = scrubLogValue(info[key]);
  }
  info['service.name'] = SERVICE_NAME;
  info['service.version'] = SERVICE_VERSION;
  return info;
});

// =============================================================================
// Formats
// =============================================================================

// Custom format for development (colorized, readable)
const devFormat = winston.format.combine(
  scrubFormat(),
  winston.format.timestamp({ format: 'YYYY-MM-DD HH:mm:ss' }),
  winston.format.colorize(),
  winston.format.printf(({ timestamp, level, message, requestId, ...meta }) => {
    const reqId = requestId !== undefined && requestId !== null ? `[${requestId as string}]` : '';
    const metaStr = Object.keys(meta).length > 0 ? ` ${JSON.stringify(meta)}` : '';
    return `${timestamp as string} ${level}: ${reqId} ${message as string}${metaStr}`;
  })
);

// Custom format for production (JSON for log aggregation)
const prodFormat = winston.format.combine(
  scrubFormat(),
  winston.format.timestamp(),
  winston.format.json()
);

// =============================================================================
// Logger Instance
// =============================================================================

const baseLogger = winston.createLogger({
  level: logLevel,
  format: isProduction ? prodFormat : devFormat,
  defaultMeta: { service: SERVICE_NAME },
  transports: [
    new winston.transports.Console({
      handleExceptions: true,
      handleRejections: true,
    }),
  ],
});

interface FileStreamFactory {
  _createStream: (source: unknown) => NodeJS.EventEmitter;
}

/**
 * A log file that cannot be written must not stop the service. Winston throws
 * for a folder it cannot create, and hides the errors of the file stream while
 * it holds every later line in memory: drop the file at the first failure.
 */
function addLogFile(options: winston.transports.FileTransportOptions & { filename: string }): void {
  let transport: winston.transports.FileTransportInstance | undefined;
  let reported = false;
  const fail = (error: unknown): void => {
    if (transport) baseLogger.remove(transport);
    if (reported) return;
    reported = true;
    baseLogger.error('Log file unavailable, logging to the console only', {
      file: options.filename,
      error,
    });
  };

  try {
    const folder = path.dirname(options.filename);
    mkdirSync(folder, { recursive: true });
    accessSync(folder, constants.W_OK);
    transport = new winston.transports.File(options);
  } catch (error) {
    fail(error);
    return;
  }

  // The file is opened later, and again at each rotation.
  const files = transport as unknown as FileStreamFactory;
  const createStream = files._createStream.bind(transport);
  files._createStream = (source): NodeJS.EventEmitter => createStream(source).on('error', fail);
  baseLogger.add(transport);
  transport.on('error', fail);
}

// Add file transport in production. `tailable` keeps the current file name.
if (isProduction) {
  // Winston emits the error of a transport on the logger too.
  baseLogger.on('error', () => undefined);
  addLogFile({
    filename: 'logs/error.log',
    level: 'error',
    maxsize: 5 * 1024 * 1024,
    maxFiles: 5,
    tailable: true,
  });
  addLogFile({
    filename: 'logs/combined.log',
    maxsize: 10 * 1024 * 1024,
    maxFiles: 10,
    tailable: true,
  });
}

// =============================================================================
// Logger API
// =============================================================================

/**
 * Create a child logger with request context
 */
function createChildLogger(meta: LogMeta): ChildLogger {
  return {
    info: (msg: string, extra: Record<string, unknown> = {}): void => {
      baseLogger.info(msg, { ...meta, ...extra });
    },
    warn: (msg: string, extra: Record<string, unknown> = {}): void => {
      baseLogger.warn(msg, { ...meta, ...extra });
    },
    error: (msg: string, extra: Record<string, unknown> = {}): void => {
      baseLogger.error(msg, { ...meta, ...extra });
    },
    debug: (msg: string, extra: Record<string, unknown> = {}): void => {
      baseLogger.debug(msg, { ...meta, ...extra });
    },
  };
}

/** The pattern Express matched, never the URL the caller sent. */
function requestRoute(req: Request): string {
  // A mount path is matched without regard to case. It is unset, whatever the
  // type says, when the answer comes from the Express final handler.
  const mount = (req.baseUrl as string | undefined)?.toLowerCase() ?? '';
  if (mount === '/trpc' || mount.startsWith('/trpc/')) return '/trpc/:procedure';
  const route = req.route as { path: string | RegExp } | undefined;
  if (route === undefined) return mount === '' ? 'unmatched' : mount;
  // The only regular expression route serves the SPA entry.
  return route.path instanceof RegExp ? 'static' : `${mount}${route.path}`;
}

/**
 * Writes one line per request, when the answer is sent or the connection is
 * gone, and keeps what the rest of the request learns about it.
 */
function requestMiddleware(req: RequestWithId, res: Response, next: NextFunction): void {
  const start = Date.now();
  const log = createRequestLog();
  const { socket } = req;
  // Read now: mounts rewrite the path, and a closed socket has no address.
  const requestPath = req.path;
  const ip = req.ip;
  let done = false;

  const complete = (): void => {
    if (done) return;
    done = true;

    const durationMs = Date.now() - start;
    const status = res.statusCode;
    const clientGone = !res.writableFinished && (socket.readableEnded || socket.errored !== null);
    // An event stream is meant to stay open until one side leaves.
    const isEventStream = String(res.getHeader('content-type')).startsWith('text/event-stream');
    const aborted = !isEventStream && clientGone;
    const slow = !isEventStream && durationMs > SLOW_REQUEST_THRESHOLD_MS;
    const recorded = log.fields();

    let level: 'error' | 'warn' | 'info' | 'debug' = 'info';
    if (status >= 500) {
      level = 'error';
    } else if (!isEventStream && (status >= 400 || aborted || slow)) {
      level = 'warn';
    } else if (HEALTH_CHECK_PATHS.has(requestPath)) {
      level = 'debug';
    }

    baseLogger[level]('HTTP request completed', {
      requestId: req.id,
      'http.request.method': req.method,
      ...recorded,
      'http.route': recorded['http.route'] ?? requestRoute(req),
      'http.response.status_code': status,
      durationMs,
      aborted,
      ...(isEventStream
        ? { 'openpath.sse.close_reason': clientGone ? 'client_closed' : 'server_closed' }
        : {}),
      path: requestPath,
      ip,
      userAgent: req.get('user-agent'),
      ...(slow ? { slow, threshold: SLOW_REQUEST_THRESHOLD_MS } : {}),
    });
  };

  res.once('finish', complete);
  res.once('close', complete);
  runWithRequestLog(log, next);
}

// =============================================================================
// Logger Object (compatible with existing API)
// =============================================================================

export const logger = {
  info: (message: string, meta?: Record<string, unknown>): void => {
    baseLogger.info(message, meta);
  },
  warn: (message: string, meta?: Record<string, unknown>): void => {
    baseLogger.warn(message, meta);
  },
  error: (message: string, meta?: Record<string, unknown>): void => {
    baseLogger.error(message, meta);
  },
  debug: (message: string, meta?: Record<string, unknown>): void => {
    baseLogger.debug(message, meta);
  },
  child: createChildLogger,
  requestMiddleware,
};
