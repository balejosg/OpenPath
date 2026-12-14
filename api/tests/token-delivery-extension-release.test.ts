import { after, before, describe, test } from 'node:test';
import assert from 'node:assert';

import { createHash } from 'node:crypto';

import { agentReleaseRepository } from '../src/services/agent-release.service.js';
import { createFixtureClassroom } from './fixtures.js';
import {
  startTokenDeliveryHarness,
  type TokenDeliveryHarness,
  writeFirefoxReleaseArtifacts,
} from './token-delivery-harness.js';

let harness: TokenDeliveryHarness;

async function publishCanary(build: string, version: string, xpi: string): Promise<void> {
  const files = [
    {
      path: 'browser-extension/firefox-release/metadata.json',
      body: JSON.stringify({ extensionId: 'openpath-block-monitor@openpath', version }),
    },
    { path: 'browser-extension/firefox-release/openpath-firefox-extension.xpi', body: xpi },
  ].map(({ path, body }) => {
    const content = Buffer.from(body);
    return {
      path,
      content,
      sha256: createHash('sha256').update(content).digest('hex'),
      size: content.length,
    };
  });
  const bundle = Buffer.from('zip');
  await agentReleaseRepository.publishRelease(
    { build, ring: 'canary', sourceSha: '0'.repeat(40), signature: 'signature' },
    files,
    {
      content: bundle,
      sha256: createHash('sha256').update(bundle).digest('hex'),
      size: bundle.length,
      fileCount: files.length,
      signature: null,
    }
  );
}

void describe('Extension and release delivery', { timeout: 30000 }, async () => {
  before(async () => {
    harness = await startTokenDeliveryHarness();
  });

  after(async () => {
    await harness.close();
  });

  await describe('Windows bootstrap extension assets', async () => {
    let enrollmentToken = '';
    let classroomId = '';

    before(async () => {
      classroomId = await createFixtureClassroom({
        name: 'WindowsBootstrapClassroom',
        groupId: 'windows-bootstrap-group',
      });
      enrollmentToken = await harness.getEnrollmentToken(classroomId);
    });

    await test('should include Firefox extension assets in the Windows bootstrap manifest', async () => {
      const manifestResponse = await fetch(
        `${harness.apiUrl}/api/agent/windows/bootstrap/manifest`,
        {
          headers: { Authorization: `Bearer ${enrollmentToken}` },
        }
      );

      assert.strictEqual(manifestResponse.status, 200);
      const manifest = (await manifestResponse.json()) as {
        success: boolean;
        files: { path: string; sha256: string; size: number }[];
      };

      assert.strictEqual(manifest.success, true);
      assert.ok(!manifest.files.some((file) => file.path.startsWith('browser-extension/firefox/')));
    });

    await test('should include signed Firefox release artifacts in the Windows bootstrap manifest when available', async () => {
      writeFirefoxReleaseArtifacts('2.0.0', 'fake-signed-firefox-xpi');

      const manifestResponse = await fetch(
        `${harness.apiUrl}/api/agent/windows/bootstrap/manifest`,
        {
          headers: { Authorization: `Bearer ${enrollmentToken}` },
        }
      );

      assert.strictEqual(manifestResponse.status, 200);
      const manifest = (await manifestResponse.json()) as {
        success: boolean;
        files: { path: string; sha256: string; size: number }[];
      };

      assert.strictEqual(manifest.success, true);
      assert.ok(
        manifest.files.some(
          (file) => file.path === 'browser-extension/firefox-release/metadata.json'
        )
      );
      assert.ok(
        manifest.files.some(
          (file) => file.path === 'browser-extension/firefox-release/openpath-firefox-extension.xpi'
        )
      );
    });
  });

  await describe('Public extension release endpoints', async () => {
    await test('should publish Firefox release XPI endpoint when signed artifacts exist', async () => {
      writeFirefoxReleaseArtifacts('2.0.0.23002', 'fake-firefox-release-xpi');

      const xpiResponse = await fetch(`${harness.apiUrl}/api/extensions/firefox/openpath.xpi`);
      assert.strictEqual(xpiResponse.status, 200);
      assert.match(
        xpiResponse.headers.get('content-type') ?? '',
        /application\/x-xpinstall|application\/x-xpinstall;|application\/octet-stream/
      );
      assert.strictEqual(await xpiResponse.text(), 'fake-firefox-release-xpi');
    });

    await test('should serve the canary XPI only for the exact version of the active canary', async () => {
      const buildA = 'a'.repeat(64);
      const buildB = 'b'.repeat(64);
      const fetchXpi = async (query = ''): Promise<string> => {
        const response = await fetch(
          `${harness.apiUrl}/api/extensions/firefox/openpath.xpi${query}`
        );
        assert.strictEqual(response.status, 200);
        assert.match(response.headers.get('content-type') ?? '', /application\/x-xpinstall/);
        return response.text();
      };
      writeFirefoxReleaseArtifacts('2.1.1.10', 'stable-xpi');

      try {
        await publishCanary(buildA, '2.1.2.20', 'canary-a-xpi');
        assert.strictEqual(await fetchXpi('?openpath_version=2.1.2.20'), 'canary-a-xpi');
        for (const query of [
          '',
          '?openpath_version=2.1.1.10',
          '?openpath_version=2.1.9.99',
          '?openpath_version=',
          '?openpath_version=..%2F2.1.2.20',
          '?openpath_version=2.1.2.20&openpath_version=2.1.2.20',
        ]) {
          assert.strictEqual(await fetchXpi(query), 'stable-xpi', query);
        }

        await publishCanary(buildB, '2.1.3.30', 'canary-b-xpi');
        assert.strictEqual(await fetchXpi('?openpath_version=2.1.2.20'), 'stable-xpi');
        assert.strictEqual(await fetchXpi('?openpath_version=2.1.3.30'), 'canary-b-xpi');

        await agentReleaseRepository.retireRelease(buildB);
        assert.strictEqual(await fetchXpi('?openpath_version=2.1.3.30'), 'stable-xpi');
      } finally {
        await agentReleaseRepository.retireRelease(buildA);
        await agentReleaseRepository.retireRelease(buildB);
      }
    });

    await test('should not serve the removed Chromium extension endpoints', async () => {
      for (const path of [
        '/api/extensions/chromium/updates.xml',
        '/api/extensions/chromium/openpath.crx',
      ]) {
        const response = await fetch(`${harness.apiUrl}${path}`);
        assert.notStrictEqual(response.status, 200, path);
      }
    });
  });
});
