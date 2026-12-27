import compression from 'compression';
import cors from 'cors';
import express from 'express';
import helmet from 'helmet';
import rateLimit, { type Options } from 'express-rate-limit';
import { annotateRequestLog } from '@openpath/shared/request-log';

import type { Config } from './config.js';
import { isAgentReleaseTokenAuthorized } from './lib/agent-release-auth.js';
import { requestIdMiddleware } from './lib/error-tracking.js';
import { logger, redactSensitiveUrlText } from './lib/logger.js';
import { hashMachineToken } from './lib/machine-download-token.js';
import { parseSubmitRequestPayload } from './lib/public-request-input.js';
import { getBearerTokenValue } from './lib/server-request-auth.js';
import { isCookieAuthenticatedMutation, isTrustedCsrfOrigin } from './lib/server-request-auth.js';
import { shouldBypassCompression, shouldForceCompression } from './app-bootstrap-helpers.js';

const DOMAIN_REQUEST_LIMIT = {
  windowMs: 60 * 1000,
  max: 5,
  message: {
    success: false,
    error: 'Too many domain requests, please try again later',
    code: 'REQUEST_RATE_LIMITED',
  },
  standardHeaders: true,
  legacyHeaders: false,
};

type RateLimitKeyType = 'ip' | 'machine_token';

/** A limiter whose refusals say on the request line which quota ran out. */
function createRateLimiter(
  bucket: string,
  options: Partial<Options>,
  keyType: (req: express.Request) => RateLimitKeyType = () => 'ip'
): express.RequestHandler {
  return rateLimit({
    ...options,
    // The answer is the one of the library's own handler.
    handler: (req, res, _next, applied) => {
      annotateRequestLog({
        'openpath.result.reason': 'rate_limited',
        'openpath.rate_limit.bucket': bucket,
        'openpath.rate_limit.limit': Number(applied.limit),
        'openpath.rate_limit.key_type': keyType(req),
      });
      res.status(applied.statusCode).send(applied.message);
    },
  });
}

/** One quota per machine token, or per address when there is none. */
function tokenOrIpKey(token: string | null | undefined, req: express.Request): string {
  return token ? `token:${hashMachineToken(token)}` : `ip:${req.ip ?? 'unknown'}`;
}

function keyTypeOf(key: string): RateLimitKeyType {
  return key.startsWith('token:') ? 'machine_token' : 'ip';
}

export function getTrustedBrowserOrigins(runtimeConfig: Config): string[] {
  return [
    ...runtimeConfig.corsAllowedOrigins,
    ...(runtimeConfig.publicUrl ? [new URL(runtimeConfig.publicUrl).origin] : []),
  ];
}

export function registerAppMiddleware(
  app: express.Express,
  runtimeConfig: Config,
  trustedBrowserOrigins: string[]
): void {
  if (runtimeConfig.trustProxy !== undefined) {
    app.set('trust proxy', runtimeConfig.trustProxy);
    logger.info('Express trust proxy configured', { trustProxy: runtimeConfig.trustProxy });
  }

  // First, so that a request refused by anything below still gets its line.
  app.use(requestIdMiddleware);
  app.use(logger.requestMiddleware);
  registerSecurityHeaders(app, runtimeConfig);
  registerExtensionRequestCors(app, runtimeConfig);
  registerCors(app, runtimeConfig);
  registerRateLimits(app, runtimeConfig);

  // A canary agent release uploads the complete file set (about 2.6 MB of
  // source) in one request. Only that internal, release-token-protected route
  // gets the larger parser, and only after the token matches, so an
  // unauthenticated caller can never make the API buffer and parse 12 MB.
  // Every other JSON request keeps the 10 kb limit.
  const releasePublishJson = express.json({ limit: '12mb' });
  app.use((req, res, next) => {
    if (req.method === 'POST' && req.path === '/api/agent/windows/releases') {
      if (!isAgentReleaseTokenAuthorized(runtimeConfig.agentReleaseToken, req)) {
        res.status(403).json({ success: false, error: 'Invalid release token' });
        return;
      }
      releasePublishJson(req, res, next);
      return;
    }
    next();
  });
  app.use(express.json({ limit: '10kb' }));
  registerCsrfProtection(app, trustedBrowserOrigins);
  registerUnblockRequestRateLimit(app, runtimeConfig);

  app.use(
    compression({
      filter: (req, res) => {
        if (shouldBypassCompression(req.path)) {
          return false;
        }
        if (shouldForceCompression(req.path)) {
          return true;
        }

        return compression.filter(req, res);
      },
    })
  );
}

function registerSecurityHeaders(app: express.Express, runtimeConfig: Config): void {
  const connectSrcDirectives = ["'self'", 'https://accounts.google.com'];
  if (!runtimeConfig.isProduction) {
    connectSrcDirectives.push('http://localhost:*', 'ws://localhost:*');
  }

  app.use(
    helmet({
      contentSecurityPolicy: {
        directives: {
          defaultSrc: ["'self'"],
          styleSrc: [
            "'self'",
            "'unsafe-inline'",
            'https://fonts.googleapis.com',
            'https://accounts.google.com',
          ],
          fontSrc: ["'self'", 'https://fonts.gstatic.com'],
          scriptSrc: ["'self'", 'https://accounts.google.com/gsi/client'],
          frameSrc: ["'self'", 'https://accounts.google.com'],
          imgSrc: ["'self'", 'data:', 'https:'],
          connectSrc: connectSrcDirectives,
        },
      },
      frameguard: { action: 'deny' },
      crossOriginEmbedderPolicy: false,
      crossOriginResourcePolicy: { policy: 'cross-origin' },
      crossOriginOpenerPolicy: { policy: 'same-origin-allow-popups' },
    })
  );
}

function registerCors(app: express.Express, runtimeConfig: Config): void {
  const corsOrigins = runtimeConfig.corsAllowedOrigins;

  if (runtimeConfig.isProduction) {
    if (corsOrigins.length === 0) {
      logger.warn('CORS_ORIGINS not set in production - all cross-origin requests will be blocked');
    } else if (corsOrigins.includes('*')) {
      logger.warn('CORS_ORIGINS="*" in production - this is insecure, set explicit origins');
    }
  }

  app.use(
    cors({
      origin(origin, callback) {
        if (!origin) {
          callback(null, true);
          return;
        }

        callback(null, corsOrigins.includes(origin));
      },
      methods: ['GET', 'POST', 'PATCH', 'DELETE', 'OPTIONS'],
      allowedHeaders: ['Content-Type', 'Authorization', 'trpc-batch-mode'],
      credentials: true,
    })
  );
}

function registerExtensionRequestCors(app: express.Express, runtimeConfig: Config): void {
  const corsOrigins = runtimeConfig.corsAllowedOrigins;

  app.use(
    '/api/requests/submit',
    cors({
      origin(origin, callback) {
        if (!origin) {
          callback(null, true);
          return;
        }

        callback(null, corsOrigins.includes(origin) || isTrustedExtensionOrigin(origin));
      },
      methods: ['POST', 'OPTIONS'],
      allowedHeaders: ['Content-Type'],
      credentials: false,
    })
  );
}

function isTrustedExtensionOrigin(origin: string): boolean {
  try {
    const parsed = new URL(origin);
    return (
      (parsed.protocol === 'moz-extension:' || parsed.protocol === 'chrome-extension:') &&
      parsed.hostname.length > 0
    );
  } catch {
    return false;
  }
}

function registerRateLimits(app: express.Express, runtimeConfig: Config): void {
  const rateLimitDisabled = runtimeConfig.isTest && !runtimeConfig.enableRateLimitInTest;

  const globalLimiter = createRateLimiter('global', {
    windowMs: runtimeConfig.globalRateLimitWindowMs,
    max: runtimeConfig.globalRateLimitMax,
    message: {
      success: false,
      error: 'Too many requests from this IP, please try again later',
      code: 'GLOBAL_RATE_LIMITED',
    },
    standardHeaders: true,
    legacyHeaders: false,
    skip: (req) =>
      req.path === '/health' || req.path.startsWith('/api/agent/') || rateLimitDisabled,
  });
  app.use(globalLimiter);

  const agentDeliveryLimiter = createRateLimiter('agent_delivery', {
    windowMs: runtimeConfig.agentDeliveryRateLimitWindowMs,
    max: runtimeConfig.agentDeliveryRateLimitMax,
    message: {
      success: false,
      error: 'Too many agent delivery requests from this IP, please try again later',
      code: 'AGENT_DELIVERY_RATE_LIMITED',
    },
    standardHeaders: true,
    legacyHeaders: false,
    keyGenerator: (req) => req.ip ?? 'unknown',
    skip: () => rateLimitDisabled,
  });
  app.use('/api/agent', agentDeliveryLimiter);

  const authLimiter = createRateLimiter('auth', {
    windowMs: runtimeConfig.authRateLimitWindowMs,
    max: runtimeConfig.authRateLimitMax,
    message: {
      success: false,
      error: 'Too many authentication attempts, please try again later',
      code: 'AUTH_RATE_LIMITED',
    },
    standardHeaders: true,
    legacyHeaders: false,
    keyGenerator: (req) => req.ip ?? 'unknown',
    skip: () => rateLimitDisabled,
  });

  const publicRequestLimiter = createRateLimiter('public_request', {
    ...DOMAIN_REQUEST_LIMIT,
    keyGenerator: (req) => req.ip ?? 'unknown',
    skip: () => rateLimitDisabled,
  });

  const enrollmentPinExchangeLimiter = createRateLimiter('enrollment_pin', {
    windowMs: 15 * 60 * 1000,
    max: 10,
    skipSuccessfulRequests: true,
    message: {
      success: false,
      error: 'Too many enrollment PIN attempts, please try again later',
      code: 'ENROLLMENT_PIN_RATE_LIMITED',
    },
    standardHeaders: true,
    legacyHeaders: false,
    keyGenerator: (req) => req.ip ?? 'unknown',
    skip: () => rateLimitDisabled,
  });
  app.use('/api/enroll/pin/exchange', enrollmentPinExchangeLimiter);

  app.use('/trpc/auth.login', authLimiter);
  app.use('/trpc/auth.register', authLimiter);
  app.use('/trpc/auth.googleLogin', authLimiter);
  app.use('/trpc/auth.resetPassword', authLimiter);
  app.use('/trpc/setup.createFirstAdmin', authLimiter);
  app.use('/api/setup/first-admin', authLimiter);

  app.use('/trpc/requests.create', publicRequestLimiter);

  const machineAppRequestKey = (req: express.Request): string =>
    tokenOrIpKey(getBearerTokenValue(req.headers.authorization), req);
  const machineAppRequestKeyType = (req: express.Request): RateLimitKeyType =>
    keyTypeOf(machineAppRequestKey(req));

  const machineAppRequestLimiter = createRateLimiter(
    'app_request',
    {
      windowMs: 60 * 1000,
      max: 5,
      message: {
        success: false,
        error: 'Too many app unlock requests, please try again later',
        code: 'APP_REQUEST_RATE_LIMITED',
      },
      standardHeaders: true,
      legacyHeaders: false,
      keyGenerator: machineAppRequestKey,
      skip: () => rateLimitDisabled,
    },
    machineAppRequestKeyType
  );

  const machineAppRequestStatusLimiter = createRateLimiter(
    'app_request_status',
    {
      windowMs: 60 * 1000,
      max: 30,
      message: {
        success: false,
        error: 'Too many app request status checks, please try again later',
        code: 'APP_REQUEST_STATUS_RATE_LIMITED',
      },
      standardHeaders: true,
      legacyHeaders: false,
      keyGenerator: machineAppRequestKey,
      skip: () => rateLimitDisabled,
    },
    machineAppRequestKeyType
  );

  app.use('/api/machines/app-requests', (req, res, next) => {
    if (req.method === 'POST') {
      machineAppRequestLimiter(req, res, next);
      return;
    }
    if (req.method === 'GET') {
      machineAppRequestStatusLimiter(req, res, next);
      return;
    }
    next();
  });
}

/**
 * A whole classroom usually shares one public IP, so unblock requests are
 * limited per machine. The token travels in the body: register this after the
 * JSON parser. Made-up tokens open new quotas, but they are rejected later and
 * the global per-IP limit still bounds them.
 */
function registerUnblockRequestRateLimit(app: express.Express, runtimeConfig: Config): void {
  // Trimmed like the token check does, so padding cannot open a new quota.
  const key = (req: express.Request): string =>
    tokenOrIpKey(parseSubmitRequestPayload(req.body).token.trim(), req);

  app.use(
    '/api/requests/submit',
    createRateLimiter(
      'unblock_request',
      {
        ...DOMAIN_REQUEST_LIMIT,
        keyGenerator: key,
        skip: () => runtimeConfig.isTest && !runtimeConfig.enableRateLimitInTest,
      },
      (req) => keyTypeOf(key(req))
    )
  );
}

function registerCsrfProtection(app: express.Express, trustedBrowserOrigins: string[]): void {
  app.use((req, res, next) => {
    if (!isCookieAuthenticatedMutation(req)) {
      next();
      return;
    }

    if (isTrustedCsrfOrigin(req, trustedBrowserOrigins)) {
      next();
      return;
    }

    const referer = req.get('referer');
    logger.warn('Rejected cookie-authenticated request with invalid CSRF origin', {
      path: redactSensitiveUrlText(req.originalUrl || req.url),
      method: req.method,
      origin: req.get('origin'),
      referer: referer === undefined ? undefined : redactSensitiveUrlText(referer),
      requestOrigin: `${req.protocol}://${req.get('host') ?? 'localhost'}`,
    });

    res.status(403).json({
      success: false,
      error: 'Invalid CSRF origin',
      code: 'FORBIDDEN',
      requestId: (req as typeof req & { id?: string }).id,
    });
  });
}
