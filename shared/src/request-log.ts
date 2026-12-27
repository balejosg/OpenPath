/**
 * What one HTTP request ends up saying in its log line, for Node services only
 * (exported as `@openpath/shared/request-log`, never from the package index:
 * the browser imports the index).
 *
 * Dotted field names are coded data that may leave the machine: never put free
 * text, addresses, names, URLs, tokens or error messages under them.
 */
import { AsyncLocalStorage } from 'node:async_hooks';
import path from 'node:path';
import { fileURLToPath } from 'node:url';

export interface RequestLogFields {
  'http.route'?: string | undefined;
  'openpath.result.reason'?: string | undefined;
  'openpath.machine.id'?: string | undefined;
  'openpath.classroom.id'?: string | undefined;
  'openpath.group.id'?: string | undefined;
  'openpath.request.id'?: string | undefined;
  'openpath.sse.close_reason'?: 'client_closed' | 'server_closed' | undefined;
  'openpath.rate_limit.bucket'?: string | undefined;
  'openpath.rate_limit.limit'?: number | undefined;
  'openpath.rate_limit.key_type'?: 'ip' | 'machine_token' | undefined;
  'user.id'?: string | undefined;
  'user.role'?: 'admin' | 'teacher' | undefined;
  'error.type'?: string | undefined;
  'db.response.status_code'?: string | undefined;
  'code.file.path'?: string | undefined;
  'code.line.number'?: number | undefined;
  'code.function.name'?: string | undefined;
}

export type ErrorOrigin = Pick<
  RequestLogFields,
  | 'error.type'
  | 'db.response.status_code'
  | 'code.file.path'
  | 'code.line.number'
  | 'code.function.name'
>;

export interface RequestLog {
  annotate: (fields: RequestLogFields) => void;
  /** Call when a procedure starts, so the line keeps call order; close it with its result. */
  startTrpcCall: (procedure: string) => (code: string, reason?: string) => void;
  fields: () => RequestLogFields & {
    'trpc.procedures'?: string;
    'trpc.result_codes'?: string;
  };
}

interface TrpcCall {
  procedure: string;
  code?: string;
  reason?: string | undefined;
}

const storage = new AsyncLocalStorage<RequestLog>();

export function createRequestLog(): RequestLog {
  const annotated: Record<string, unknown> = {};
  const calls: TrpcCall[] = [];

  return {
    annotate(fields) {
      for (const [key, value] of Object.entries(fields)) {
        if (value !== undefined) annotated[key] = value;
      }
    },
    startTrpcCall(procedure) {
      const call: TrpcCall = { procedure };
      calls.push(call);
      return (code, reason) => {
        call.code = code;
        call.reason = reason;
      };
    },
    fields() {
      if (calls.length === 0) return { ...annotated };

      const reasons = new Set(calls.flatMap((call) => call.reason ?? []));
      return {
        ...annotated,
        'trpc.procedures': calls.map((call) => call.procedure).join(','),
        // A call still open when the line is written was abandoned by the client.
        'trpc.result_codes': calls.map((call) => call.code ?? 'CLIENT_CLOSED_REQUEST').join(','),
        ...(reasons.size > 0 && { 'openpath.result.reason': [...reasons].join(',') }),
      };
    },
  };
}

export function runWithRequestLog<T>(log: RequestLog, run: () => T): T {
  return storage.run(log, run);
}

/** Keep the result to annotate from event callbacks, which may run outside the request. */
export function currentRequestLog(): RequestLog | undefined {
  return storage.getStore();
}

export function annotateRequestLog(fields: RequestLogFields): void {
  storage.getStore()?.annotate(fields);
}

// Symbol.for, so that two copies of this package still understand each other.
const REASON = Symbol.for('openpath.result.reason');

/** Tags an error with a reason code, leaving its message, cause and JSON shape alone. */
export function withReason<E extends object>(error: E, reason: string): E {
  return Object.defineProperty(error, REASON, { value: reason, configurable: true });
}

export function readReason(error: unknown): string | undefined {
  if (typeof error !== 'object' || error === null) return undefined;
  const reason = (error as { [REASON]?: unknown })[REASON];
  return typeof reason === 'string' ? reason : undefined;
}

const SYSTEM_ERROR_CODE = /^(?:E[A-Z]+|EAI_[A-Z]+|ERR_[A-Z0-9_]+|UND_ERR_[A-Z0-9_]+)$/u;
const POSTGRES_ERROR_CODE = /^[0-9A-Z]{5}$/u;
const STACK_LOCATION = /:(\d+):\d+$/u;
const MAX_CAUSES = 10;

function causeChain(error: Error): Error[] {
  const chain: Error[] = [];
  let next: unknown = error;
  while (next instanceof Error && chain.length < MAX_CAUSES && !chain.includes(next)) {
    chain.push(next);
    next = next.cause;
  }
  return chain;
}

function ownFrame(error: Error, appRoot: string): ErrorOrigin | undefined {
  const stack = error.stack ?? '';
  // The message is printed above the frames and may hold anything, frames included.
  const messageAt = error.message ? stack.indexOf(error.message) : -1;
  const frames = messageAt === -1 ? stack : stack.slice(messageAt + error.message.length);

  for (const rawLine of frames.split('\n')) {
    let location = rawLine.trim();
    if (!location.startsWith('at ')) continue;
    location = location.slice(3);

    let functionName: string | undefined;
    const open = location.endsWith(')') ? location.lastIndexOf(' (') : -1;
    if (open !== -1) {
      functionName = location.slice(0, open).replace(/^(?:async |new )+/u, '');
      location = location.slice(open + 2, -1);
    } else if (location.startsWith('async ')) {
      location = location.slice(6);
    }

    const position = STACK_LOCATION.exec(location);
    if (!position || location.startsWith('node:')) continue;
    let file = location.slice(0, position.index);
    if (file.startsWith('file://')) {
      try {
        file = fileURLToPath(file);
      } catch {
        // A frame that cannot be read must not break the logging of the error.
        continue;
      }
    }
    if (!path.isAbsolute(file)) continue;

    const relative = path.relative(appRoot, file).split(path.sep);
    if (relative[0] === '..' || relative.includes('node_modules')) continue;

    return {
      'code.file.path': relative.join('/'),
      'code.line.number': Number(position[1]),
      ...(functionName !== undefined && { 'code.function.name': functionName }),
    };
  }
  return undefined;
}

/** Where a server failure came from, as coded data; the message and stack are not included. */
export function describeErrorOrigin(error: unknown, appRoot: string): ErrorOrigin {
  if (!(error instanceof Error)) return { 'error.type': 'NonError' };

  const chain = causeChain(error);
  let systemCode: string | undefined;
  let databaseCode: string | undefined;
  for (const link of chain) {
    const { code, severity } = link as { code?: unknown; severity?: unknown };
    if (typeof code !== 'string') continue;
    // EPIPE also looks like a PostgreSQL code; only the database driver sets a severity.
    if (typeof severity === 'string' && POSTGRES_ERROR_CODE.test(code)) databaseCode ??= code;
    else if (SYSTEM_ERROR_CODE.test(code)) systemCode ??= code;
  }

  // tRPC wraps whatever a procedure threw, which would hide the real class.
  const thrown = chain.find((link) => link.name !== 'TRPCError') ?? error;
  let frame: ErrorOrigin | undefined;
  for (let index = chain.length - 1; index >= 0 && !frame; index -= 1) {
    const link = chain[index];
    if (link) frame = ownFrame(link, appRoot);
  }

  return {
    'error.type': systemCode ?? thrown.constructor.name,
    ...(databaseCode !== undefined && { 'db.response.status_code': databaseCode }),
    ...frame,
  };
}

const REDACTED = '[REDACTED]';

// Every pattern here must stay linear: the text may be long and chosen by a client.
const URL_TOKEN_PATTERNS = [
  // `:machineToken` is the route pattern, not a token.
  /(\/w\/)(?!:machineToken(?![^/?#\s"'<>]))[^/?#\s"'<>]+/giu,
  /([?&](?:ref|token|access_token|accessToken|enrollmentToken|jwt|authorization|cookie)=)[^&#\s"'<>]*/giu,
  // tRPC GET requests carry their arguments, secrets included, in `input`.
  /([?&]input=)[^&#\s]*/giu,
];
// The lookbehind makes a match start only where a name starts, which keeps it linear.
const EMAIL_PATTERN =
  /(?<![\p{L}\p{N}._%+-])[\p{L}\p{N}._%+-]+(?:@|%40)(?:[\p{L}\p{N}-]+\.)+\p{L}{2,}/gu;
// PostgreSQL quotes the offending values in its messages and details.
const KEY_VALUES_PATTERN = /(\)=\()([^\n]*)/gu;
const ROW_VALUES_PATTERN = /(Failing row contains \()([^\n]*)/gu;
const INVALID_INPUT_PATTERN =
  /(invalid input (?:syntax for type|value for enum) [\w ]{1,64}: ")[^\n]*/gu;
const STACK_FRAME_LINE = /^ {4}at /u;

function redactUpToLastParenthesis(_match: string, head: string, rest: string): string {
  const end = rest.lastIndexOf(')');
  return `${head}${REDACTED}${end === -1 ? '' : rest.slice(end)}`;
}

/** Drizzle appends `params: ...` to the query it reports: drop all of it but the stack. */
function redactQueryParams(text: string): string {
  const at = text.indexOf('\nparams:');
  if (at === -1) return text;

  const lines = text.slice(at + 1).split('\n');
  let stackStart = lines.length;
  while (stackStart > 1 && STACK_FRAME_LINE.test(lines[stackStart - 1] ?? '')) stackStart -= 1;
  return [`${text.slice(0, at)}\nparams: ${REDACTED}`, ...lines.slice(stackStart)].join('\n');
}

/** Removes URL tokens, email addresses and SQL values from text that is about to be logged. */
export function scrubLogText(text: string): string {
  let scrubbed = redactQueryParams(text);
  for (const pattern of URL_TOKEN_PATTERNS) {
    scrubbed = scrubbed.replace(pattern, `$1${REDACTED}`);
  }
  return scrubbed
    .replace(EMAIL_PATTERN, REDACTED)
    .replace(KEY_VALUES_PATTERN, redactUpToLastParenthesis)
    .replace(ROW_VALUES_PATTERN, redactUpToLastParenthesis)
    .replace(INVALID_INPUT_PATTERN, `$1${REDACTED}"`);
}

const MAX_SCRUB_DEPTH = 8;

/** Returns the value itself when there is nothing to change in it. */
function scrubValue(value: unknown, depth: number, ancestors: Set<object>): unknown {
  if (typeof value === 'string') return scrubLogText(value);
  if (typeof value === 'bigint') return value.toString();
  if (typeof value !== 'object' || value === null) return value;
  if (ancestors.has(value)) return '[Circular]';
  if (depth >= MAX_SCRUB_DEPTH) return '[Truncated]';
  if (ArrayBuffer.isView(value)) return '[Binary]';

  ancestors.add(value);
  try {
    return scrubObject(value, depth, ancestors);
  } catch {
    return '[Unreadable]';
  } finally {
    ancestors.delete(value);
  }
}

function scrubObject(value: object, depth: number, ancestors: Set<object>): unknown {
  if (value instanceof Error) {
    // Only these: other properties of an error can hold values, such as the
    // query parameters that Drizzle keeps.
    const { name, message, stack, cause } = value;
    const { code } = value as { code?: unknown };
    return scrubObject({ name, message, stack, code, cause }, depth, ancestors);
  }
  if ('toJSON' in value && typeof value.toJSON === 'function') {
    return scrubValue((value as { toJSON: () => unknown }).toJSON(), depth + 1, ancestors);
  }

  const record = value as Record<string, unknown>;
  const entries = Object.keys(value).map((key): [string, unknown] => [
    key,
    scrubValue(record[key], depth + 1, ancestors),
  ]);
  if (entries.every(([key, next]) => next === record[key])) return value;
  return Array.isArray(value) ? entries.map(([, item]) => item) : Object.fromEntries(entries);
}

/** `scrubLogText` for every string inside a value, in a form that is always safe to print as JSON. */
export function scrubLogValue(value: unknown): unknown {
  return scrubValue(value, 0, new Set());
}
