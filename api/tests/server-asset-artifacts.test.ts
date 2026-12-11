import { test } from 'node:test';
import assert from 'node:assert/strict';
import fs from 'node:fs';
import os from 'node:os';
import path from 'node:path';

import {
  clearLinuxAgentAptMetadataCache,
  getAgentArtifactRoots,
  stableAptMetadataAdvertisesLinuxAgentVersion,
} from '../src/lib/server-asset-artifacts.js';
import { buildWindowsAgentFileManifest } from '../src/lib/server-asset-windows.js';

void test('server-asset-artifacts exposes roots and parses apt metadata', () => {
  clearLinuxAgentAptMetadataCache();

  const roots = getAgentArtifactRoots();
  assert.equal(typeof roots.windowsAgentRoot, 'string');
  assert.equal(
    stableAptMetadataAdvertisesLinuxAgentVersion(
      'Package: openpath-dnsmasq\nVersion: 1.2.3-1\n',
      '1.2.3'
    ),
    true
  );
});

void test('the Windows agent file set ships the canary release public key', () => {
  const files = buildWindowsAgentFileManifest();
  const publicKey = files.find((file) => file.relativePath === 'lib/agent-release-public-key.xml');

  assert.ok(publicKey, 'lib/agent-release-public-key.xml must be part of the agent file set');
  assert.ok(publicKey.size > 0);
});

void test('the Windows runtime manifest includes Uninstall-OpenPath.ps1 and the decommission files', () => {
  const paths = buildWindowsAgentFileManifest().map((file) => file.relativePath);

  assert.ok(paths.includes('Uninstall-OpenPath.ps1'), 'self-update must deliver the uninstaller');
  assert.ok(paths.includes('lib/internal/Decommission.ps1'));
  assert.ok(paths.includes('scripts/Invoke-OpenPathDecommission.ps1'));
});

void test('the Windows agent file set leaves out extension source maps and type declarations', () => {
  const extensionRoot = fs.mkdtempSync(path.join(os.tmpdir(), 'openpath-ext-'));
  const previous = process.env.OPENPATH_FIREFOX_EXTENSION_ROOT;
  try {
    fs.mkdirSync(path.join(extensionRoot, 'dist'), { recursive: true });
    fs.writeFileSync(path.join(extensionRoot, 'manifest.json'), '{}');
    fs.writeFileSync(path.join(extensionRoot, 'dist', 'background.js'), 'void 0;');
    fs.writeFileSync(path.join(extensionRoot, 'dist', 'background.js.map'), '{}');
    fs.writeFileSync(path.join(extensionRoot, 'dist', 'background.d.ts'), 'export {};');
    process.env.OPENPATH_FIREFOX_EXTENSION_ROOT = extensionRoot;

    const paths = buildWindowsAgentFileManifest().map((file) => file.relativePath);

    assert.ok(paths.includes('browser-extension/firefox/dist/background.js'));
    assert.ok(!paths.some((entry) => entry.endsWith('.map')));
    assert.ok(!paths.some((entry) => entry.endsWith('.d.ts')));
  } finally {
    if (previous === undefined) {
      delete process.env.OPENPATH_FIREFOX_EXTENSION_ROOT;
    } else {
      process.env.OPENPATH_FIREFOX_EXTENSION_ROOT = previous;
    }
    fs.rmSync(extensionRoot, { recursive: true, force: true });
  }
});
