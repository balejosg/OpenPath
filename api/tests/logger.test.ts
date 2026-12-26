import { describe, test } from 'node:test';
import assert from 'node:assert/strict';
import { once } from 'node:events';
import type { AddressInfo } from 'node:net';

import { createApp } from '../src/app.js';
import { loadConfig, setConfigForTests } from '../src/config.js';
import { ErrorCategory, logError } from '../src/lib/error-tracking.js';
import { redactSensitiveUrlText } from '../src/lib/logger.js';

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
    return output;
  } finally {
    process.stdout.write = originalWrite;
  }
}

await describe('secrets in logged URLs', async () => {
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
        const notFound = await fetch(`${base}/W/${MACHINE_TOKEN}/missing`);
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
