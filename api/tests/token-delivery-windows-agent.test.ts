import { after, before, describe, test } from 'node:test';
import assert from 'node:assert';
import { createHash } from 'node:crypto';

import { createFixtureClassroom } from './fixtures.js';
import {
  extractMachineToken,
  startTokenDeliveryHarness,
  type TokenDeliveryHarness,
} from './token-delivery-harness.js';

let harness: TokenDeliveryHarness;

void describe('Windows agent delivery', { timeout: 30000 }, async () => {
  before(async () => {
    harness = await startTokenDeliveryHarness();
  });

  after(async () => {
    await harness.close();
  });

  await describe('GET /api/agent/windows/*', async () => {
    let machineToken = '';

    before(async () => {
      await createFixtureClassroom({
        name: 'WindowsAgentClassroom',
        groupId: 'windows-agent-group',
      });

      const registerResponse = await fetch(`${harness.apiUrl}/api/machines/register`, {
        method: 'POST',
        headers: {
          'Content-Type': 'application/json',
          Authorization: `Bearer ${harness.registrationToken}`,
        },
        body: JSON.stringify({
          hostname: 'windows-agent-test-pc',
          classroomName: 'WindowsAgentClassroom',
          version: '4.0.0',
        }),
      });

      assert.strictEqual(registerResponse.status, 200);
      const registerData = (await registerResponse.json()) as { whitelistUrl: string };
      machineToken = extractMachineToken(registerData.whitelistUrl);
    });

    await test('should require machine bearer token for manifest', async () => {
      const response = await fetch(`${harness.apiUrl}/api/agent/windows/manifest`);
      assert.strictEqual(response.status, 401);
    });

    await test('should require machine bearer token for the agent bundle', async () => {
      const response = await fetch(`${harness.apiUrl}/api/agent/windows/bundle.zip`);
      assert.strictEqual(response.status, 401);
    });

    await test('should return manifest using server version and file hashes', async () => {
      const response = await fetch(`${harness.apiUrl}/api/agent/windows/manifest`, {
        headers: { Authorization: `Bearer ${machineToken}` },
      });

      assert.strictEqual(response.status, 200);
      const data = (await response.json()) as {
        success: boolean;
        version: string;
        files: { path: string; sha256: string; size: number }[];
      };

      assert.strictEqual(data.success, true);
      assert.ok(data.version.length > 0);
      assert.ok(data.files.length > 0);
      assert.ok(data.files.some((file) => file.path === 'scripts/Update-OpenPath.ps1'));
      assert.ok(data.files.some((file) => file.path === 'runtime/browser-policy-spec.json'));
      assert.ok(data.files.every((file) => file.sha256.length === 64));
      // Phase 5.2 D1: the native host source ships so install/update can compile
      // it; nothing else from native-host/ is published.
      const nativeHostSource = data.files.find(
        (file) => file.path === 'native-host/OpenPathNativeHost.cs'
      );
      assert.ok(nativeHostSource, 'native-host/OpenPathNativeHost.cs must be in the manifest');
      assert.strictEqual(nativeHostSource.sha256.length, 64);
      assert.ok(
        data.files.every(
          (file) => !file.path.startsWith('native-host/') || file.path.endsWith('.cs')
        ),
        'only .cs files may ship from native-host/'
      );
    });

    await test('should publish a stable build fingerprint of the file set', async () => {
      const fetchManifest = async (): Promise<{
        build: string;
        files: { path: string; sha256: string }[];
      }> => {
        const response = await fetch(`${harness.apiUrl}/api/agent/windows/manifest`, {
          headers: { Authorization: `Bearer ${machineToken}` },
        });
        assert.strictEqual(response.status, 200);
        return (await response.json()) as {
          build: string;
          files: { path: string; sha256: string }[];
        };
      };

      const first = await fetchManifest();
      const second = await fetchManifest();
      assert.match(first.build, /^[0-9a-f]{64}$/);
      assert.strictEqual(second.build, first.build);

      const expected = createHash('sha256')
        .update(first.files.map((file) => `${file.path}\t${file.sha256}\n`).join(''))
        .digest('hex');
      assert.strictEqual(first.build, expected);
    });

    await test('should serve the stable zip bundle advertised by the manifest', async () => {
      const manifestResponse = await fetch(`${harness.apiUrl}/api/agent/windows/manifest`, {
        headers: {
          Authorization: `Bearer ${machineToken}`,
          'X-OpenPath-Agent-Capabilities': 'signed-release-v1,agent-bundle-v1',
        },
      });
      assert.strictEqual(manifestResponse.status, 200);
      const manifest = (await manifestResponse.json()) as {
        build: string;
        files: { path: string; sha256: string }[];
        bundle: { path: string; url: string; sha256: string; size: number; fileCount: number };
      };

      assert.strictEqual(manifest.bundle.path, '/api/agent/windows/bundle.zip');
      assert.match(manifest.bundle.url, /\/api\/agent\/windows\/bundle\.zip\?build=[0-9a-f]{64}$/);
      assert.strictEqual(manifest.bundle.fileCount, manifest.files.length);

      const bundleResponse = await fetch(`${harness.apiUrl}${manifest.bundle.url}`, {
        headers: { Authorization: `Bearer ${machineToken}`, 'Accept-Encoding': 'gzip' },
      });
      assert.strictEqual(bundleResponse.status, 200);
      assert.match(bundleResponse.headers.get('content-type') ?? '', /application\/zip/);
      // The stored zip is gzipped on the wire; fetch decompresses it, so the
      // bytes below are still the zip the manifest hash covers.
      assert.strictEqual(bundleResponse.headers.get('content-encoding'), 'gzip');
      assert.strictEqual(bundleResponse.headers.get('etag'), `"${manifest.bundle.sha256}"`);

      const bundleBytes = Buffer.from(await bundleResponse.arrayBuffer());
      assert.strictEqual(bundleBytes.length, manifest.bundle.size);
      assert.strictEqual(
        createHash('sha256').update(bundleBytes).digest('hex'),
        manifest.bundle.sha256
      );
      const bundleText = bundleBytes.toString('latin1');
      assert.match(bundleText, /OpenPath\.ps1/);
      assert.match(bundleText, /runtime\/browser-policy-spec\.json/);

      const cachedResponse = await fetch(`${harness.apiUrl}${manifest.bundle.url}`, {
        headers: {
          Authorization: `Bearer ${machineToken}`,
          'If-None-Match': `"${manifest.bundle.sha256}"`,
        },
      });
      assert.strictEqual(cachedResponse.status, 304);
      assert.strictEqual(await cachedResponse.text(), '');

      const legacyResponse = await fetch(`${harness.apiUrl}/api/agent/windows/manifest`, {
        headers: { Authorization: `Bearer ${machineToken}` },
      });
      assert.strictEqual(legacyResponse.status, 200);
      const legacyManifest = (await legacyResponse.json()) as { bundle?: unknown };
      assert.strictEqual(legacyManifest.bundle, undefined);

      const filePath = manifest.files[0]?.path;
      assert.ok(filePath);
      const fileResponse = await fetch(
        `${harness.apiUrl}/api/agent/windows/files/${filePath
          .split('/')
          .map((segment) => encodeURIComponent(segment))
          .join('/')}?build=${manifest.build}`,
        { headers: { Authorization: `Bearer ${machineToken}` } }
      );
      assert.strictEqual(fileResponse.status, 200);
      assert.ok((await fileResponse.arrayBuffer()).byteLength > 0);
    });

    await test('should download manifest file by relative path', async () => {
      const manifestResponse = await fetch(`${harness.apiUrl}/api/agent/windows/manifest`, {
        headers: { Authorization: `Bearer ${machineToken}` },
      });
      assert.strictEqual(manifestResponse.status, 200);

      const manifest = (await manifestResponse.json()) as {
        files: { path: string }[];
      };
      const filePath = manifest.files[0]?.path;
      assert.ok(filePath);

      const response = await fetch(
        `${harness.apiUrl}/api/agent/windows/files/${filePath
          .split('/')
          .map((segment) => encodeURIComponent(segment))
          .join('/')}`,
        {
          headers: { Authorization: `Bearer ${machineToken}` },
        }
      );

      assert.strictEqual(response.status, 200);
      assert.ok((await response.text()).length > 0);
    });

    await test('should include Firefox browser extension assets in the Windows agent manifest', async () => {
      const response = await fetch(`${harness.apiUrl}/api/agent/windows/manifest`, {
        headers: { Authorization: `Bearer ${machineToken}` },
      });

      assert.strictEqual(response.status, 200);
      const data = (await response.json()) as {
        success: boolean;
        files: { path: string; sha256: string; size: number }[];
      };

      assert.strictEqual(data.success, true);
      assert.ok(data.files.some((file) => file.path === 'browser-extension/firefox/manifest.json'));
      assert.ok(
        data.files.some((file) => file.path === 'browser-extension/firefox/dist/background.js')
      );
      assert.ok(
        data.files.some((file) => file.path === 'browser-extension/firefox/popup/popup.html')
      );
    });
  });
});
