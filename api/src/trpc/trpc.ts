import { getTRPCErrorFromUnknown, initTRPC, TRPCError } from '@trpc/server';
import { getHTTPStatusCodeFromError } from '@trpc/server/http';
import { currentRequestLog, readReason } from '@openpath/shared/request-log';
import type { Context } from './context.js';
import * as auth from '../lib/auth.js';
import { errorOrigin, logger, redactSensitiveUrlText } from '../lib/logger.js';
import {
  getBearerTokenValue,
  resolveMachineTokenAccess,
  validateMachineHostnameAccess,
  type AuthenticatedMachine,
} from '../lib/server-request-auth.js';
import EnrollmentService from '../services/enrollment.service.js';
import type { Reason } from '../lib/reasons.js';
import { refusal, toServiceTrpcError } from '../lib/trpc-errors.js';

function getRequestId(ctx?: Context): string | undefined {
  const raw = ctx?.req.headers['x-request-id'];
  return Array.isArray(raw) ? raw[0] : raw;
}

const t = initTRPC.context<Context>().create({
  errorFormatter({ shape, ctx }) {
    return {
      ...shape,
      data: {
        ...shape.data,
        requestId: getRequestId(ctx),
      },
    };
  },
});

// So that `logTrpcError` records only what failed before reaching a procedure.
const recordedErrors = new WeakSet<Error>();

// Every exported procedure derives from this one.
const recordedProcedure = t.procedure.use(async ({ path, next }) => {
  const finish = currentRequestLog()?.startTrpcCall(path);
  const result = await next();
  if (result.ok) {
    finish?.('OK');
  } else {
    recordedErrors.add(result.error);
    finish?.(result.error.code, readReason(result.error));
  }
  return result;
});

export const router = t.router;
export const publicProcedure = recordedProcedure;

// Authenticated procedure middleware
export const protectedProcedure = recordedProcedure.use(({ ctx, next }) => {
  if (!ctx.user) {
    throw new TRPCError({ code: 'UNAUTHORIZED', message: 'Authentication required' });
  }
  return next({ ctx: { ...ctx, user: ctx.user } });
});

// Admin-only procedure middleware
export const adminProcedure = protectedProcedure.use(({ ctx, next }) => {
  if (!auth.isAdminToken(ctx.user)) {
    throw refusal('FORBIDDEN', 'Admin access required', 'role_not_allowed');
  }
  return next({ ctx });
});

// Teacher/Admin procedure middleware
export const teacherProcedure = protectedProcedure.use(({ ctx, next }) => {
  const roles = ctx.user.roles.map((r) => r.role);
  if (!roles.includes('admin') && !roles.includes('teacher')) {
    throw refusal('FORBIDDEN', 'Teacher access required', 'role_not_allowed');
  }
  return next({ ctx });
});

function getBearerToken(req: Context['req'], missingMessage: string, reason: Reason): string {
  const token = getBearerTokenValue(req.headers.authorization);
  if (!token) {
    throw refusal('UNAUTHORIZED', missingMessage, reason);
  }

  return token;
}

export async function requireEnrollmentTokenAccess(
  req: Context['req']
): Promise<{ classroomId: string; classroomName: string }> {
  const token = getBearerToken(req, 'Enrollment token required', 'missing_enrollment_token');
  const access = await EnrollmentService.resolveEnrollmentTokenAccess(`Bearer ${token}`);
  if (!access.ok) {
    const code =
      access.error.code === 'FORBIDDEN'
        ? 'UNAUTHORIZED'
        : access.error.code === 'MISCONFIGURED'
          ? 'INTERNAL_SERVER_ERROR'
          : access.error.code;
    throw toServiceTrpcError({ ...access.error, code });
  }

  return access.data;
}

export async function requireMachineTokenAccess(
  req: Context['req']
): Promise<AuthenticatedMachine> {
  const token = getBearerToken(req, 'Machine token required', 'missing_machine_token');
  const machine = await resolveMachineTokenAccess(token);
  if (!machine) {
    throw refusal('UNAUTHORIZED', 'Invalid machine token', 'invalid_machine_token');
  }

  return machine;
}

export function machineMatchesHostname(
  machine: Pick<AuthenticatedMachine, 'hostname' | 'reportedHostname'>,
  hostname: string
): boolean {
  return validateMachineHostnameAccess(machine, hostname).ok;
}

// Shared secret procedure (for machines)
export const sharedSecretProcedure = recordedProcedure.use(({ ctx, next }) => {
  const secret = process.env.SHARED_SECRET;
  if (secret !== undefined && secret !== '') {
    const authHeader = ctx.req.headers.authorization;
    if (authHeader !== `Bearer ${secret}`) {
      logger.warn('Failed shared secret authentication attempt', {
        path: ctx.req.path,
        ip: ctx.req.ip,
      });
      throw new TRPCError({ code: 'UNAUTHORIZED', message: 'Invalid or missing shared secret' });
    }
  }
  return next({ ctx });
});

/** For the adapter's `onError`: a refusal with a reason is told by the request line alone. */
export function logTrpcError(params: {
  path: string | undefined;
  ctx: Context | undefined;
  error: Error;
  /** The router's procedures, to tell a real name from one the caller made up. */
  procedures?: object;
}): void {
  const { path, procedures } = params;
  const error = getTRPCErrorFromUnknown(params.error);

  if (!recordedErrors.has(error)) {
    const known = path !== undefined && procedures !== undefined && Object.hasOwn(procedures, path);
    currentRequestLog()?.startTrpcCall(known ? path : 'unknown')(error.code, readReason(error));
  }

  if (getHTTPStatusCodeFromError(error) < 500) {
    // Without a reason, only the error text says what was wrong.
    if (readReason(error) === undefined && error.code !== 'UNAUTHORIZED') {
      logger.warn('tRPC request failed', {
        requestId: getRequestId(params.ctx),
        path,
        code: error.code,
        error: redactSensitiveUrlText(error.message),
      });
    }
    return;
  }

  const stack = error.cause?.stack ?? error.stack;
  const origin = errorOrigin(error);
  currentRequestLog()?.annotate(origin);
  logger.error('tRPC request failed', {
    requestId: getRequestId(params.ctx),
    path,
    code: error.code,
    ...origin,
    error: redactSensitiveUrlText(error.message),
    stack: stack === undefined ? undefined : redactSensitiveUrlText(stack),
  });
}
