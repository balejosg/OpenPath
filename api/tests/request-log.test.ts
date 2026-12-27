import { after, describe, test } from 'node:test';
import assert from 'node:assert/strict';
import { once } from 'node:events';
import { mkdir, mkdtemp, rm, writeFile } from 'node:fs/promises';
import http from 'node:http';
import type { AddressInfo } from 'node:net';
import { tmpdir } from 'node:os';
import path from 'node:path';
import { setTimeout as delay } from 'node:timers/promises';

import express from 'express';

import { captureLogLines, linesOf, requestLines, type LogLine } from './helpers/log-capture.js';

// Read by the logger when it is loaded.
process.env.SLOW_REQUEST_THRESHOLD_MS = '200';
process.env.OPENPATH_ACCESS_TOKEN_COOKIE_NAME = 'op_access';

const { registerAppErrorHandlers } = await import('../src/app-errors.js');
const { registerAppMiddleware } = await import('../src/app-middleware.js');
const { registerAppRoutes } = await import('../src/app-routes.js');
const { loadConfig, setConfigForTests } = await import('../src/config.js');
const { logger } = await import('../src/lib/logger.js');
const { createAsyncRouteHandler, sendJsonInternalError } =
  await import('../src/routes/route-helpers.js');
const { createRouteHandler } = await import('../src/routes/machines/helpers.js');

const MACHINE_TOKEN = 'machine-token-that-must-stay-out-of-logs';

const root = await mkdtemp(path.join(tmpdir(), 'openpath-request-log-'));
await mkdir(path.join(root, 'react-spa', 'dist'), { recursive: true });
await writeFile(path.join(root, 'react-spa', 'dist', 'index.html'), '<p>spa entry</p>');
await writeFile(path.join(root, 'react-spa', 'dist', 'app.js'), 'void 0;');

const servers: http.Server[] = [];

async function startApp(
  env: Record<string, string> = {},
  addRoutes: (app: express.Express) => void = () => undefined
): Promise<string> {
  const config = loadConfig({
    ...process.env,
    NODE_ENV: 'test',
    JWT_SECRET: 'request-log-test-secret',
    ENABLE_SWAGGER: 'false',
    ...env,
  });
  setConfigForTests(config);
  const app = express();
  registerAppMiddleware(app, config, []);
  registerAppRoutes(app, config, {
    currentDirname: path.join(root, 'api', 'src'),
    getCurrentEvaluationTime: () => new Date(),
    setTestNowOverride: () => undefined,
    getSwaggerSpec: undefined,
    swaggerUi: undefined,
  });
  addRoutes(app);
  registerAppErrorHandlers(app);
  const server = app.listen(0, '127.0.0.1');
  servers.push(server);
  await once(server, 'listening');
  return `http://127.0.0.1:${String((server.address() as AddressInfo).port)}`;
}

function testRoutes(app: express.Express): void {
  app.get('/api/test/stream', (req, res) => {
    // no-transform keeps compression from holding the events back.
    res.writeHead(200, { 'Content-Type': 'text/event-stream', 'Cache-Control': 'no-transform' });
    res.write('data: 1\n\n');
    if (req.query.end === 'true') setTimeout(() => res.end(), 250);
  });
  app.get('/api/test/slow', (_req, res) => {
    setTimeout(() => res.json({}), 250);
  });
  app.get('/api/test/silent', () => undefined);
  app.post('/api/test/echo', (req, res) => {
    res.json(req.body);
  });
  const nested = express.Router();
  nested.get('/:itemId', (_req, res) => {
    res.json({});
  });
  app.use('/api/test/nested', nested);
  const fail = (): Promise<void> =>
    Promise.reject(Object.assign(new Error('gone away'), { code: 'ECONNRESET' }));
  app.get('/api/test/fail', createAsyncRouteHandler('Route failed', sendJsonInternalError, fail));
  app.get(
    '/api/test/fail-machine',
    createRouteHandler('Route failed', sendJsonInternalError, fail)
  );
}

const base = await startApp({}, testRoutes);

after(async () => {
  for (const server of servers) {
    server.closeAllConnections();
    server.close();
  }
  await rm(root, { recursive: true, force: true });
});

async function send(url: string, init?: RequestInit): Promise<Response> {
  const response = await fetch(url, init);
  await response.arrayBuffer();
  return response;
}

async function oneLine(run: () => Promise<unknown>): Promise<LogLine> {
  const lines = await requestLines(run);
  assert.equal(lines.length, 1, JSON.stringify(lines));
  const [line] = lines;
  assert.ok(line);
  return line;
}

function assertFields(line: LogLine, expected: Record<string, unknown>): void {
  assert.deepEqual(
    Object.fromEntries(Object.keys(expected).map((key) => [key, line[key]])),
    expected
  );
}

void describe('one line per request', async () => {
  await test('carries method, route pattern, status and service fields, never the token', async () => {
    const output = await captureLogLines(async () => {
      await send(`${base}/w/${MACHINE_TOKEN}/whitelist.txt`, {
        headers: { 'user-agent': 'test-agent' },
      });
      await delay(50);
    });
    const [line, ...rest] = linesOf(output, 'HTTP request completed');

    assert.equal(rest.length, 0);
    assert.ok(line);
    assertFields(line, {
      service: 'openpath-api',
      'service.name': 'openpath-api',
      'service.version': 'unknown',
      'http.request.method': 'GET',
      'http.route': '/w/:machineToken/whitelist.txt',
      aborted: false,
      path: '/w/[REDACTED]/whitelist.txt',
      userAgent: 'test-agent',
      ip: '127.0.0.1',
    });
    assert.equal(typeof line['http.response.status_code'], 'number');
    assert.equal(typeof line.durationMs, 'number');
    assert.doesNotMatch(output, new RegExp(MACHINE_TOKEN));
  });

  await test('names the route of a mounted router with its mount path', async () => {
    const line = await oneLine(() => send(`${base}/api/test/nested/abc-123`));

    assertFields(line, { 'http.route': '/api/test/nested/:itemId', level: 'info' });
  });

  await test('names static files and the SPA entry "static"', async () => {
    for (const url of ['/app.js', '/classrooms/room-1']) {
      const line = await oneLine(() => send(`${base}${url}`));
      assertFields(line, { 'http.route': 'static', 'http.response.status_code': 200 });
    }
    const etag = (await send(`${base}/app.js`)).headers.get('etag') ?? '';
    const cached = await oneLine(() =>
      // Without a Cache-Control of our own, fetch adds `no-cache` to a conditional request.
      send(`${base}/app.js`, { headers: { 'if-none-match': etag, 'cache-control': 'max-age=0' } })
    );
    assertFields(cached, { 'http.route': 'static', 'http.response.status_code': 304 });
  });

  await test('names a request that nothing matched "unmatched"', async () => {
    for (const [url, method] of [
      ['/api/nothing/here', 'GET'],
      ['/nothing', 'POST'],
    ]) {
      const line = await oneLine(() => send(`${base}${url ?? ''}`, { method: method ?? 'GET' }));
      assertFields(line, {
        'http.route': 'unmatched',
        'http.response.status_code': 404,
        level: 'warn',
      });
    }
  });

  await test('names every tRPC call by the same pattern', async () => {
    for (const url of [
      '/trpc/healthcheck.live',
      '/trpc/healthcheck.live,healthcheck.systemInfo?batch=1&input=%7B%7D',
    ]) {
      const line = await oneLine(() => send(`${base}${url}`));
      assertFields(line, { 'http.route': '/trpc/:procedure' });
    }
  });

  await test('is written for a CSRF refusal', async () => {
    const line = await oneLine(() =>
      send(`${base}/trpc/auth.logout`, {
        method: 'POST',
        headers: { cookie: 'op_access=session', origin: 'https://attacker.example' },
      })
    );

    assertFields(line, {
      'http.route': 'unmatched',
      'http.response.status_code': 403,
      level: 'warn',
    });
  });

  await test('is written for malformed JSON and for a body over the limit', async () => {
    for (const { body, status } of [
      { body: '{"a":', status: 400 },
      { body: JSON.stringify({ a: 'x'.repeat(20_000) }), status: 413 },
    ]) {
      const line = await oneLine(() =>
        send(`${base}/api/test/echo`, {
          method: 'POST',
          headers: { 'content-type': 'application/json' },
          body,
        })
      );
      assertFields(line, { 'http.response.status_code': status, level: 'warn' });
    }
  });

  await test('says which quota a rate limit refusal ran out of', async () => {
    const limits = {
      ENABLE_RATE_LIMIT_IN_TEST: 'true',
      AGENT_DELIVERY_RATE_LIMIT_MAX: '1',
      AUTH_RATE_LIMIT_MAX: '1',
    };
    const global = await startApp({ ...limits, RATE_LIMIT_MAX: '1' });
    const limited = await startApp({ ...limits, RATE_LIMIT_MAX: '1000' });
    const machine = { authorization: `Bearer ${MACHINE_TOKEN}` };
    const cases: [string, string, number, string, 'ip' | 'machine_token', RequestInit?][] = [
      [global, '/api/config', 1, 'global', 'ip'],
      [limited, '/api/agent/none', 1, 'agent_delivery', 'ip'],
      [limited, '/trpc/auth.login', 1, 'auth', 'ip', { method: 'POST' }],
      [limited, '/trpc/requests.create', 5, 'public_request', 'ip', { method: 'POST' }],
      [limited, '/api/enroll/pin/exchange', 10, 'enrollment_pin', 'ip', { method: 'POST' }],
      [limited, '/api/requests/submit', 5, 'unblock_request', 'ip', { method: 'POST' }],
      [
        limited,
        '/api/machines/app-requests',
        5,
        'app_request',
        'machine_token',
        { method: 'POST', headers: machine },
      ],
      [limited, '/api/machines/app-requests/1', 30, 'app_request_status', 'ip'],
    ];

    for (const [app, url, limit, bucket, keyType, init] of cases) {
      for (let used = 0; used < limit; used += 1) await send(`${app}${url}`, init);
      const line = await oneLine(() => send(`${app}${url}`, init));

      assertFields(line, {
        'http.response.status_code': 429,
        level: 'warn',
        'openpath.result.reason': 'rate_limited',
        'openpath.rate_limit.bucket': bucket,
        'openpath.rate_limit.limit': limit,
        'openpath.rate_limit.key_type': keyType,
      });
      assert.equal(typeof line.requestId, 'string');
      assert.ok(!JSON.stringify(line).includes(MACHINE_TOKEN));
    }
  });

  await test('says where the failure of a route comes from', async () => {
    for (const url of ['/api/test/fail', '/api/test/fail-machine']) {
      const output = await captureLogLines(async () => {
        await send(`${base}${url}`);
        await delay(50);
      });
      const [line] = linesOf(output, 'HTTP request completed');
      const [failure] = linesOf(output, 'Route failed');

      for (const entry of [line, failure]) {
        assert.equal(entry?.level, 'error', output);
        assert.equal(entry['error.type'], 'ECONNRESET');
        assert.equal(entry['code.file.path'], 'api/tests/request-log.test.ts');
      }
      assert.match(String(failure?.stack), /gone away/);
      assert.equal(line?.error, undefined);
    }
  });

  await test('is written once for a request the client abandoned', async () => {
    const line = await oneLine(async () => {
      await assert.rejects(fetch(`${base}/api/test/silent`, { signal: AbortSignal.timeout(50) }));
    });

    assertFields(line, { 'http.route': '/api/test/silent', aborted: true, level: 'warn' });
  });

  await test('is written once for a body that never arrived', async () => {
    const line = await oneLine(async () => {
      const request = http.request(`${base}/api/test/echo`, {
        method: 'POST',
        headers: { 'content-type': 'application/json', 'content-length': '100' },
      });
      request.on('error', () => undefined);
      request.write('{"a":');
      await delay(50);
      request.destroy();
    });

    assertFields(line, { aborted: true, level: 'warn' });
  });

  await test('is not "aborted" when the server drops the response', async () => {
    const dropping = await startApp({}, (app) => {
      app.get('/api/test/drop', (_req, res) => {
        res.write('partial');
        setTimeout(() => res.destroy(), 20);
      });
    });

    const line = await oneLine(async () => {
      await assert.rejects(send(`${dropping}/api/test/drop`));
    });

    assertFields(line, { aborted: false });
  });

  await test('is written when Express itself ends the request', async () => {
    const app = express();
    app.use(logger.requestMiddleware);
    app.get('/half', (_req, res, next) => {
      res.write('half');
      next(new Error('gone wrong halfway'));
    });
    const server = app.listen(0, '127.0.0.1');
    servers.push(server);
    await once(server, 'listening');
    const url = `http://127.0.0.1:${String((server.address() as AddressInfo).port)}/half`;

    const line = await oneLine(() => send(url).catch(() => undefined));
    assertFields(line, { 'http.route': '/half', 'http.response.status_code': 200 });
  });

  await test('flags a slow request', async () => {
    const line = await oneLine(() => send(`${base}/api/test/slow`));

    assertFields(line, { slow: true, level: 'warn' });
  });

  await test('keeps a successful health check at debug level', async () => {
    const line = await oneLine(() => send(`${base}/health`));

    assertFields(line, { 'http.route': '/health', level: 'debug' });
  });

  await test('records how an event stream ended, never as a warning', async () => {
    const closedByClient = await oneLine(async () => {
      const controller = new AbortController();
      const response = await fetch(`${base}/api/test/stream`, { signal: controller.signal });
      await response.body?.getReader().read();
      await delay(250);
      controller.abort();
    });
    assertFields(closedByClient, {
      'openpath.sse.close_reason': 'client_closed',
      aborted: false,
      level: 'info',
      slow: undefined,
    });

    const closedByServer = await oneLine(() => send(`${base}/api/test/stream?end=true`));
    assertFields(closedByServer, {
      'openpath.sse.close_reason': 'server_closed',
      aborted: false,
      level: 'info',
      slow: undefined,
    });
  });
});

void describe('request id', async () => {
  await test('keeps a well-formed inbound id', async () => {
    let echoed: string | null = null;
    const line = await oneLine(async () => {
      const response = await send(`${base}/api/config`, {
        headers: { 'x-request-id': 'edge.01:abc_DEF-9' },
      });
      echoed = response.headers.get('x-request-id');
    });

    assert.equal(echoed, 'edge.01:abc_DEF-9');
    assert.equal(line.requestId, 'edge.01:abc_DEF-9');
  });

  await test('replaces an id that is too long or has other characters', async () => {
    for (const hostile of ['a'.repeat(129), 'spaces are not allowed', 'x","level":"error']) {
      let echoed: string | null = null;
      const line = await oneLine(async () => {
        const response = await send(`${base}/api/config`, {
          headers: { 'x-request-id': hostile },
        });
        echoed = response.headers.get('x-request-id');
      });

      assert.match(String(echoed), /^[0-9a-f-]{36}$/);
      assert.equal(line.requestId, echoed);
    }
  });
});

void describe('every line', async () => {
  await test('is scrubbed, however deep the value is', async () => {
    const circular: Record<string, unknown> = { who: 'person@school.example' };
    circular.self = circular;
    const failure = Object.assign(
      new Error('Failed query: insert into users values ($1)\nparams: secret-value'),
      { params: ['other-secret-value'], query: 'insert into users values ($1)' }
    );

    const output = await captureLogLines(() => {
      logger.warn('Cannot reach person@school.example', {
        nested: { list: [`/w/${MACHINE_TOKEN}/whitelist.txt`, 10n], circular },
        failure,
      });
    });

    assert.match(output, /Cannot reach \[REDACTED\]/);
    assert.match(output, /Failed query: insert into users/);
    assert.doesNotMatch(output, new RegExp(`person@school|secret-value|${MACHINE_TOKEN}`));
    assert.match(output, /"service\.name":"openpath-api"/);
  });

  await test('survives a value that cannot be read', async () => {
    const output = await captureLogLines(() => {
      logger.warn('Odd value', {
        odd: {
          get broken(): string {
            throw new Error('no');
          },
        },
      });
    });

    assert.match(output, /Odd value/);
  });
});
