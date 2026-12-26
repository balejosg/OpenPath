import { test } from 'node:test';
import assert from 'node:assert/strict';
import { mkdir, mkdtemp, rm, writeFile } from 'node:fs/promises';
import type { AddressInfo } from 'node:net';
import { tmpdir } from 'node:os';
import path from 'node:path';

import express from 'express';

import { registerAppRoutes } from '../src/app-routes.js';
import { loadConfig, setConfigForTests } from '../src/config.js';

void test('serves the SPA entry for a deep link from a folder under a dot directory', async (t) => {
  const testConfig = loadConfig({
    ...process.env,
    NODE_ENV: 'test',
    JWT_SECRET: 'app-test-secret',
    ENABLE_SWAGGER: 'false',
  });
  setConfigForTests(testConfig);

  const root = await mkdtemp(path.join(tmpdir(), 'openpath-spa-'));
  const checkout = path.join(root, '.checkouts', 'openpath');
  await mkdir(path.join(checkout, 'react-spa', 'dist'), { recursive: true });
  await writeFile(path.join(checkout, 'react-spa', 'dist', 'index.html'), '<p>spa entry</p>');

  const app = express();
  registerAppRoutes(app, testConfig, {
    currentDirname: path.join(checkout, 'api', 'src'),
    getCurrentEvaluationTime: () => new Date(),
    setTestNowOverride: () => undefined,
    getSwaggerSpec: undefined,
    swaggerUi: undefined,
  });
  const server = app.listen(0);
  t.after(async () => {
    server.close();
    await rm(root, { recursive: true, force: true });
  });
  await new Promise((resolve) => server.once('listening', resolve));

  const { port } = server.address() as AddressInfo;
  const response = await fetch(`http://127.0.0.1:${String(port)}/classrooms/room-1`);

  assert.equal(response.status, 200);
  assert.equal(await response.text(), '<p>spa entry</p>');
});
