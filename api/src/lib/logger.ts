/**
 * OpenPath - Strict Internet Access Control
 * Copyright (C) 2025 OpenPath Authors
 *
 * Structured logging with Winston
 * Provides consistent log format across the application
 */

import { accessSync, constants, lstatSync, mkdirSync, readdirSync, unlinkSync } from 'node:fs';
import type { Stats } from 'node:fs';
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

const LOG_FOLDER = 'logs';
const LOG_RETENTION_MS = 30 * 24 * 60 * 60 * 1000;
const LOG_TOTAL_LIMITS = { combined: 100 * 1024 * 1024, error: 25 * 1024 * 1024 } as const;
const LOG_FILE_OPTIONS = {
  error: { level: 'error', maxsize: 5 * 1024 * 1024, maxFiles: 5 },
  combined: { maxsize: 10 * 1024 * 1024, maxFiles: 10 },
} as const;
const LOG_WAIT_RETRY_MS = 10;
const LOG_WAIT_MAX_ATTEMPTS = 500;
type LogKind = keyof typeof LOG_TOTAL_LIMITS;
type FileTransport = winston.transports.FileTransportInstance;
interface InternalFileTransport extends FileTransport {
  _rotate?: boolean;
  _opening?: boolean;
  _pendingSize?: number;
  _stream?: { readableLength?: number };
  _endStream?: (callback?: () => void) => void;
}

const utcDay = (timestamp = Date.now()): string => new Date(timestamp).toISOString().slice(0, 10);
const logFilePath = (kind: LogKind, day: string): string =>
  path.join(LOG_FOLDER, `${kind}-${day}.log`);
const dayStart = (day: string): number => Date.parse(`${day}T00:00:00.000Z`);

function removeLogFile(filePath: string): boolean {
  try {
    unlinkSync(filePath);
    return true;
  } catch (error) {
    const code = (error as NodeJS.ErrnoException).code;
    if (code !== 'ENOENT') {
      baseLogger.warn('Could not delete old log file', { file: filePath, error });
    }
    return code === 'ENOENT';
  }
}

function cleanupLogFiles(day: string): void {
  let entries: string[];
  try {
    entries = readdirSync(LOG_FOLDER);
  } catch {
    return;
  }
  const now = Date.now();
  const current = dayStart(day);
  const active = new Set([logFilePath('combined', day), logFilePath('error', day)]);
  const kept: [string, LogKind, number, number][] = [];
  for (const name of entries) {
    const dated = /^(combined|error)-(\d{4}-\d{2}-\d{2})(\d*)\.log$/u.exec(name);
    const legacy = dated ? null : /^(combined|error)\d*\.log$/u.exec(name);
    if (!dated && !legacy) continue;
    const file = path.join(LOG_FOLDER, name);
    let stats: Stats;
    try {
      stats = lstatSync(file);
    } catch {
      continue;
    }
    if (!stats.isFile() || stats.isSymbolicLink()) continue;
    const dateText = dated?.[2] ?? '';
    const dayMs = dayStart(dateText);
    if (dated && (!Number.isFinite(dayMs) || utcDay(dayMs) !== dateText)) continue;
    const kind = (dated?.[1] ?? legacy?.[1]) as LogKind;
    const time = dated ? dayMs : stats.mtimeMs;
    const age = dated ? current - dayMs : now - stats.mtimeMs;
    if (!active.has(file) && age >= LOG_RETENTION_MS) removeLogFile(file);
    else kept.push([file, kind, stats.size, time]);
  }
  for (const kind of ['combined', 'error'] as const) {
    const files = kept.filter(([, fileKind]) => fileKind === kind).sort((a, b) => a[3] - b[3]);
    let total = files.reduce((sum, file) => sum + file[2], 0);
    for (const file of files) {
      if (total <= LOG_TOTAL_LIMITS[kind]) break;
      if (active.has(file[0])) continue;
      if (removeLogFile(file[0])) total -= file[2];
    }
  }
}

interface FileStreamFactory {
  _createStream: (source: unknown) => NodeJS.EventEmitter;
}

const closingLogFiles = new Set<FileTransport>();
let activeTransports: FileTransport[] = [];
let openDay = '';

function retireLogFile(transport: FileTransport): void {
  if (!transport.writableFinished && !transport.destroyed) {
    closingLogFiles.add(transport);
    const done = (): void => {
      closingLogFiles.delete(transport);
    };
    for (const event of ['finish', 'error', 'close'] as const) transport.once(event, done);
  }
  baseLogger.remove(transport);
}

function deferWhile(
  waits: Set<NodeJS.Timeout>,
  stopped: () => boolean,
  busy: () => boolean,
  run: () => void,
  attempt = 0
): void {
  if (stopped()) return;
  if (!busy() || attempt >= LOG_WAIT_MAX_ATTEMPTS) {
    run();
    return;
  }
  const timer = setTimeout(() => {
    waits.delete(timer);
    deferWhile(waits, stopped, busy, run, attempt + 1);
  }, LOG_WAIT_RETRY_MS);
  waits.add(timer);
}

/**
 * A log file that cannot be written must not stop the service. Winston throws
 * for a folder it cannot create, and hides the errors of the file stream while
 * it holds every later line in memory: drop the file at the first failure.
 */
function addLogFile(
  options: winston.transports.FileTransportOptions & { filename: string }
): FileTransport | undefined {
  let transport: FileTransport | undefined;
  let reported = false;
  let failed = false;
  let originalClosed = false;
  let originalClose: (() => void) | undefined;
  const waits = new Set<NodeJS.Timeout>();
  const closeOriginal = (): void => {
    if (originalClosed) return;
    originalClosed = true;
    originalClose?.();
  };
  const fail = (error: unknown): void => {
    if (!failed) {
      failed = true;
      for (const timer of waits) clearTimeout(timer);
      waits.clear();
      if (transport !== undefined) {
        closingLogFiles.delete(transport);
        activeTransports = activeTransports.filter((current) => current !== transport);
        transport.close = closeOriginal;
        baseLogger.remove(transport);
        closeOriginal();
      }
    }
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
    const created = new winston.transports.File(options);
    transport = created;
    originalClose = created.close?.bind(created);
    const internal = created as InternalFileTransport;
    // The installed File transport drops buffered bytes when it unpipes for rotation.
    const endStream = internal._endStream?.bind(created);
    if (endStream !== undefined) {
      internal._endStream = (callback: () => void = (): void => undefined): void => {
        deferWhile(
          waits,
          () => failed,
          () => (internal._stream?.readableLength ?? 0) > 0 && !created.destroyed,
          () => {
            if (!failed) endStream(callback);
          }
        );
      };
    }
    // File.close() cuts its pending stream; wait for rotation and end() lets _final flush it.
    created.close = (): void => {
      deferWhile(
        waits,
        () => failed,
        () =>
          !created.writableEnded &&
          !created.destroyed &&
          (internal._rotate === true ||
            internal._opening === true ||
            (internal._pendingSize ?? 0) > 0 ||
            created.writableLength > 0),
        () => {
          if (!failed && !created.writableEnded && !created.destroyed) created.end();
        }
      );
    };
  } catch (error) {
    fail(error);
    return undefined;
  }

  // The file is opened later, and again at each rotation.
  const files = transport as unknown as FileStreamFactory;
  const createStream = files._createStream.bind(transport);
  files._createStream = (source): NodeJS.EventEmitter => createStream(source).on('error', fail);
  baseLogger.add(transport);
  transport.on('error', fail);
  return transport;
}

function openLogFiles(day: string): void {
  const previous = activeTransports;
  openDay = day;
  activeTransports = (['error', 'combined'] as const)
    .map((kind) =>
      addLogFile({
        filename: logFilePath(kind, day),
        ...LOG_FILE_OPTIONS[kind],
        tailable: true,
      })
    )
    .filter((transport): transport is FileTransport => transport !== undefined);
  for (const transport of previous) retireLogFile(transport);
  cleanupLogFiles(day);
}

// Add file transports in production; look for a new UTC day every minute.
if (isProduction) {
  // Winston emits the error of a transport on the logger too.
  baseLogger.on('error', () => undefined);
  openLogFiles(utcDay());
  setInterval(() => {
    const day = utcDay();
    if (day !== openDay) openLogFiles(day);
  }, 60_000).unref();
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
      ...(status >= 400 ? { ip } : {}),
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
