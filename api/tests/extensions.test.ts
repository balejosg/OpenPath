import { describe, test } from 'node:test';
import assert from 'node:assert/strict';
import { mkdtempSync, rmSync, writeFileSync } from 'node:fs';
import type { AddressInfo } from 'node:net';
import { tmpdir } from 'node:os';
import { join } from 'node:path';
import express from 'express';

process.env.NODE_ENV = 'test';
process.env.JWT_SECRET = 'test-jwt-secret';

function getRegisteredRoutes(app: express.Express): string[] {
  return (
    app.router.stack as unknown as {
      route?: { path: string; methods: Record<string, boolean> };
    }[]
  )
    .filter((layer) => layer.route)
    .flatMap((layer) =>
      Object.keys(layer.route?.methods ?? {}).map(
        (method) => `${method.toUpperCase()} ${layer.route?.path ?? ''}`
      )
    );
}

await describe('extension routes', async () => {
  await test('registers only the Firefox distribution endpoint', async () => {
    const { registerExtensionRoutes } = await import('../src/routes/extensions.js');

    const app = express();
    registerExtensionRoutes(app);

    const routes = getRegisteredRoutes(app);
    assert.ok(routes.includes('GET /api/extensions/firefox/openpath.xpi'));
    assert.ok(!routes.some((route) => route.includes('/api/extensions/chromium/')));
  });

  await describe('extension version lookup', async () => {
    const stableVersion = '2.1.1.10';
    const previousRoot = process.env.OPENPATH_FIREFOX_RELEASE_ROOT;

    async function request(
      query: string,
      options: { stable?: boolean; canary?: () => Promise<Buffer | null> } = {}
    ): Promise<{ status: number; body: string; lookups: string[][] }> {
      const { registerExtensionRoutes } = await import('../src/routes/extensions.js');
      const root = mkdtempSync(join(tmpdir(), 'openpath-extension-route-'));
      process.env.OPENPATH_FIREFOX_RELEASE_ROOT = root;
      if (options.stable !== false) {
        writeFileSync(
          join(root, 'metadata.json'),
          JSON.stringify({ extensionId: 'openpath-block-monitor@openpath', version: stableVersion })
        );
        writeFileSync(join(root, 'openpath-firefox-extension.xpi'), 'stable');
      }

      const lookups: string[][] = [];
      const app = express();
      registerExtensionRoutes(app, {
        getCanaryXpi: (...args) => {
          lookups.push(args);
          return options.canary?.() ?? Promise.resolve(null);
        },
      });
      const server = app.listen(0);
      try {
        await new Promise<void>((resolve) => server.once('listening', resolve));
        const { port } = server.address() as AddressInfo;
        const response = await fetch(
          `http://127.0.0.1:${String(port)}/api/extensions/firefox/openpath.xpi${query}`
        );
        return { status: response.status, body: await response.text(), lookups };
      } finally {
        await new Promise<void>((resolve) => {
          server.close(() => {
            resolve();
          });
        });
        rmSync(root, { recursive: true, force: true });
        if (previousRoot === undefined) {
          delete process.env.OPENPATH_FIREFOX_RELEASE_ROOT;
        } else {
          process.env.OPENPATH_FIREFOX_RELEASE_ROOT = previousRoot;
        }
      }
    }

    for (const query of [
      '',
      `?openpath_version=${stableVersion}`,
      '?openpath_version=',
      '?openpath_version=2',
      '?openpath_version=1.2.3.4.5',
      '?openpath_version=2.1.2-beta',
      `?openpath_version=2.${'1'.repeat(64)}`,
      '?openpath_version=2.1.2&openpath_version=2.1.2',
      '?openpath_version[a]=2.1.2',
    ]) {
      await test(`serves the deployed XPI without a canary lookup for "${query.slice(0, 50)}"`, async () => {
        const result = await request(query);
        assert.deepEqual(result, { status: 200, body: 'stable', lookups: [] });
      });
    }

    await test('looks up the requested version with the deployed extension id', async () => {
      const result = await request('?openpath_version=2.1.2.20', {
        canary: () => Promise.resolve(Buffer.from('canary')),
      });
      assert.deepEqual(result, {
        status: 200,
        body: 'canary',
        lookups: [['2.1.2.20', 'openpath-block-monitor@openpath']],
      });
    });

    await test('serves the deployed XPI when the canary lookup fails', async () => {
      const result = await request('?openpath_version=2.1.2.20', {
        canary: () => Promise.reject(new Error('database down')),
      });
      assert.equal(result.status, 200);
      assert.equal(result.body, 'stable');
    });

    await test('answers 404 without a deployed XPI', async () => {
      const versioned = await request('?openpath_version=2.1.2.20', { stable: false });
      assert.equal(versioned.status, 404);
      assert.deepEqual(versioned.lookups, []);
      assert.equal((await request('', { stable: false })).status, 404);
    });
  });
});
