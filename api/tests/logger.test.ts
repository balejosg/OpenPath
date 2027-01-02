import { describe, mock, test } from 'node:test';
import assert from 'node:assert/strict';
import { once } from 'node:events';
import type { AddressInfo } from 'node:net';
import { stripVTControlCharacters } from 'node:util';

import { withReason } from '@openpath/shared/request-log';
import express from 'express';
import { TRPCError } from '@trpc/server';
import { OAuth2Client } from 'google-auth-library';

import { createApp } from '../src/app.js';
import { loadConfig, setConfigForTests } from '../src/config.js';
import { ErrorCategory, logError } from '../src/lib/error-tracking.js';
import { logger, redactSensitiveUrlText } from '../src/lib/logger.js';
import GoogleAuthService from '../src/services/auth-google.service.js';
import { logTrpcError } from '../src/trpc/trpc.js';
import { requestLines, type LogLine } from './helpers/log-capture.js';

const MACHINE_TOKEN = 'machine-token-that-must-stay-out-of-logs';

async function captureLogLines(run: () => unknown): Promise<string> {
  const originalWrite = process.stdout.write.bind(process.stdout);
  let output = '';
  process.stdout.write = ((chunk: string | Uint8Array, ...rest: never[]) => {
    // The logger writes strings; the test runner reports to its parent in binary.
    if (typeof chunk !== 'string') return originalWrite(chunk, ...rest);
    output += chunk;
    return true;
  }) as typeof process.stdout.write;

  try {
    await run();
    return stripVTControlCharacters(output);
  } finally {
    process.stdout.write = originalWrite;
  }
}

void describe('secrets in logged URLs', async () => {
  await test('redacts the machine token of a whitelist path, however it is written', () => {
    assert.equal(
      redactSensitiveUrlText(`/w/${MACHINE_TOKEN}/whitelist.txt?v=1`),
      '/w/[REDACTED]/whitelist.txt?v=1'
    );
    // Express matches routes without regard to case, so /W/ also delivers.
    assert.equal(
      redactSensitiveUrlText(`/W/${MACHINE_TOKEN}/whitelist.txt`),
      '/W/[REDACTED]/whitelist.txt'
    );
    assert.equal(
      redactSensitiveUrlText(`fetch "https://school.example/w/${MACHINE_TOKEN}" failed`),
      'fetch "https://school.example/w/[REDACTED]" failed'
    );
  });

  await test('redacts credential query values and keeps the rest', () => {
    assert.equal(
      redactSensitiveUrlText(`/api/machines/events?token=${MACHINE_TOKEN}&keep=visible`),
      '/api/machines/events?token=[REDACTED]&keep=visible'
    );
    assert.equal(redactSensitiveUrlText('/api/requests/status/abc'), '/api/requests/status/abc');
  });

  await test('redacts the whole input of a tRPC query', () => {
    const input = encodeURIComponent(JSON.stringify({ 0: { token: 'invite-token-value' } }));
    assert.equal(
      redactSensitiveUrlText(`/trpc/some.query?batch=1&input=${input}&keep=visible`),
      '/trpc/some.query?batch=1&input=[REDACTED]&keep=visible'
    );
    // A client that does not encode the JSON leaves its quotes in the URL.
    assert.equal(
      redactSensitiveUrlText('/trpc/some.query?input={"token":"invite-token-value"}'),
      '/trpc/some.query?input=[REDACTED]'
    );
  });

  await test('error log keeps the token out of the path, message and stack', async () => {
    const previousNodeEnv = process.env.NODE_ENV;
    process.env.NODE_ENV = 'development';
    try {
      const path = `/w/${MACHINE_TOKEN}/whitelist.txt`;
      const output = await captureLogLines(() =>
        logError(
          new Error(`Cannot serve ${path}`),
          { id: 'req-1', method: 'GET', path, headers: {}, ip: '203.0.113.8' } as never,
          ErrorCategory.INTERNAL
        )
      );

      assert.match(output, /Request error/);
      assert.match(output, /\/w\/\[REDACTED\]\/whitelist\.txt/);
      assert.doesNotMatch(output, new RegExp(MACHINE_TOKEN));
    } finally {
      process.env.NODE_ENV = previousNodeEnv;
    }
  });

  await test('requests and CSRF rejections keep tokens out of the log', async () => {
    const previousCookieName = process.env.OPENPATH_ACCESS_TOKEN_COOKIE_NAME;
    process.env.OPENPATH_ACCESS_TOKEN_COOKIE_NAME = 'op_access';
    const config = loadConfig({
      ...process.env,
      NODE_ENV: 'test',
      JWT_SECRET: 'logger-test-secret',
      ENABLE_SWAGGER: 'false',
    });
    setConfigForTests(config);
    const { app } = await createApp(config);
    const server = app.listen(0, '127.0.0.1');
    await once(server, 'listening');
    const base = `http://127.0.0.1:${String((server.address() as AddressInfo).port)}`;

    try {
      const output = await captureLogLines(async () => {
        // Not a GET: where the SPA is built, any unknown page answers with it.
        const notFound = await fetch(`${base}/W/${MACHINE_TOKEN}/missing`, { method: 'POST' });
        assert.equal(notFound.status, 404);

        const rejected = await fetch(`${base}/trpc/auth.logout?token=${MACHINE_TOKEN}`, {
          method: 'POST',
          headers: {
            cookie: 'op_access=session',
            origin: 'https://attacker.example',
            referer: `https://attacker.example/w/${MACHINE_TOKEN}/page?token=${MACHINE_TOKEN}`,
          },
        });
        assert.equal(rejected.status, 403);
      });

      assert.match(output, /invalid CSRF origin/);
      assert.match(output, /\/W\/\[REDACTED\]\/missing/);
      assert.doesNotMatch(output, new RegExp(MACHINE_TOKEN));
    } finally {
      server.close();
      if (previousCookieName === undefined) delete process.env.OPENPATH_ACCESS_TOKEN_COOKIE_NAME;
      else process.env.OPENPATH_ACCESS_TOKEN_COOKIE_NAME = previousCookieName;
    }
  });
});

function logged(error: Error): Promise<string> {
  return captureLogLines(() => {
    logTrpcError({ path: 'groups.list', ctx: undefined, error });
  });
}

void describe('log levels', async () => {
  await test('a refusal with a reason gets no line besides the request line', async () => {
    const refusal = new TRPCError({ code: 'NOT_FOUND', message: 'No such group' });
    const output = await logged(withReason(refusal, 'group_not_found'));

    assert.equal(output, '');
  });

  await test('a refusal without a reason says what was wrong, without a stack', async () => {
    const output = await logged(
      new TRPCError({ code: 'BAD_REQUEST', message: 'domain is required' })
    );

    assert.equal(output.trim().split('\n').length, 1, output);
    assert.match(output, /warn: +tRPC request failed/);
    assert.match(output, /"path":"groups\.list"/);
    assert.match(output, /"code":"BAD_REQUEST"/);
    assert.match(output, /"error":"domain is required"/);
    assert.doesNotMatch(output, /"stack"/);
  });

  await test('a missing session gets no line besides the request line', async () => {
    const output = await logged(new TRPCError({ code: 'UNAUTHORIZED', message: 'Sign in' }));

    assert.equal(output, '');
  });

  await test('an unexpected tRPC error is an error with the stack of its cause', async () => {
    const cause = new Error(`Cannot serve /w/${MACHINE_TOKEN}/whitelist.txt`);
    cause.name = 'StorageError';
    const output = await logged(
      new TRPCError({ code: 'INTERNAL_SERVER_ERROR', message: cause.message, cause })
    );

    assert.match(output, /error: +tRPC request failed/);
    assert.match(output, /"code":"INTERNAL_SERVER_ERROR"/);
    assert.match(
      output,
      /"stack":"StorageError: Cannot serve \/w\/\[REDACTED\]\/whitelist\.txt\\n +at /
    );
    assert.doesNotMatch(output, new RegExp(MACHINE_TOKEN));
  });

  await test('a plain Error counts as a server failure', async () => {
    const output = await logged(new Error('boom'));

    assert.match(output, /error: +tRPC request failed/);
    assert.match(output, /"stack":"Error: boom/);
  });

  for (const { fields, level } of [
    { fields: { status: 404 }, level: 'warn' },
    { fields: { statusCode: 413 }, level: 'warn' },
    { fields: {}, level: 'error' },
  ]) {
    await test(`request error ${JSON.stringify(fields)} is logged as ${level}`, async () => {
      const output = await captureLogLines(() =>
        logError(
          Object.assign(new Error('request failed'), fields),
          {
            method: 'POST',
            path: '/upload',
            headers: {},
            user: { id: 'user-7', email: 'person@school.example' },
          } as never,
          ErrorCategory.INTERNAL
        )
      );

      assert.match(output, new RegExp(`${level}: .*Request error`));
      // Who asked is on the request line, not repeated here.
      assert.doesNotMatch(output, /user-7/);
      assert.equal(output.includes('"stack"'), level === 'error');
      assert.doesNotMatch(output, /person@school\.example/);
    });
  }

  await test('a rejected Google sign-in logs no email address', async () => {
    setConfigForTests(
      loadConfig({
        ...process.env,
        NODE_ENV: 'test',
        JWT_SECRET: 'logger-test-secret',
        GOOGLE_CLIENT_ID: 'client-id',
      })
    );
    const verify = mock.method(OAuth2Client.prototype, 'verifyIdToken', () =>
      Promise.resolve({
        getPayload: () => ({ sub: 'unknown-google-subject', email: 'stranger@school.example' }),
      })
    );

    try {
      const output = await captureLogLines(() => GoogleAuthService.loginWithGoogle('id-token'));

      assert.match(output, /looking up user/);
      assert.match(output, /rejected unknown Google account/);
      assert.doesNotMatch(output, /stranger@school\.example/);
    } finally {
      verify.mock.restore();
    }
  });
});

async function requestLine(
  status: number,
  mode: 'normal' | 'slow' | 'aborted' = 'normal'
): Promise<LogLine> {
  const app = express();
  app.use(logger.requestMiddleware);
  app.get('/test', (_req, res): void => {
    if (mode === 'aborted') return;
    if (mode === 'slow') slowClockOffset = 5_000;
    res.status(status).end();
  });
  const server = app.listen(0, '127.0.0.1');
  await once(server, 'listening');
  const { port } = server.address() as AddressInfo;
  const url = `http://127.0.0.1:${String(port)}/test`;

  let slowClockOffset = 0;
  const realNow = Date.now;
  if (mode === 'slow') Date.now = (): number => realNow() + slowClockOffset;
  try {
    const lines = await requestLines(async (): Promise<void> => {
      if (mode === 'aborted') {
        await assert.rejects(fetch(url, { signal: AbortSignal.timeout(30) }));
      } else {
        const response = await fetch(url);
        await response.arrayBuffer();
      }
    });
    assert.equal(lines.length, 1, JSON.stringify(lines));
    const [line] = lines;
    assert.ok(line);
    return line;
  } finally {
    Date.now = realNow;
    server.closeAllConnections();
    server.close();
  }
}

void describe('request line client address', async () => {
  await test('is left out of successful, cached, slow and client-aborted requests', async () => {
    for (const status of [200, 304]) {
      const line = await requestLine(status);
      assert.equal(line['http.response.status_code'], status);
      assert.equal(Object.hasOwn(line, 'ip'), false, JSON.stringify(line));
      assert.equal(line.ip, undefined);
    }

    const slow = await requestLine(200, 'slow');
    assert.equal(slow.slow, true);
    assert.equal(slow.ip, undefined);

    const aborted = await requestLine(200, 'aborted');
    assert.equal(aborted.aborted, true);
    assert.equal(aborted.ip, undefined);
  });

  await test('is included when the response is 400 or more', async () => {
    for (const status of [401, 403, 404, 429, 500]) {
      const line = await requestLine(status);
      assert.equal(line['http.response.status_code'], status);
      assert.equal(line.ip, '127.0.0.1', JSON.stringify(line));
    }
  });
});
