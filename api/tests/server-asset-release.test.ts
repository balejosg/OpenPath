import { afterEach, beforeEach, describe, test } from 'node:test';
import assert from 'node:assert/strict';
import fs from 'node:fs';
import os from 'node:os';
import path from 'node:path';

process.env.NODE_ENV = 'test';
process.env.JWT_SECRET = 'test-jwt-secret';

const { readFirefoxReleaseMetadata } = await import('../src/lib/server-asset-release.js');

await describe('readFirefoxReleaseMetadata', async () => {
  let releaseRoot: string;
  const previousRoot = process.env.OPENPATH_FIREFOX_RELEASE_ROOT;

  beforeEach(() => {
    releaseRoot = fs.mkdtempSync(path.join(os.tmpdir(), 'openpath-firefox-release-'));
    process.env.OPENPATH_FIREFOX_RELEASE_ROOT = releaseRoot;
  });

  afterEach(() => {
    fs.rmSync(releaseRoot, { recursive: true, force: true });
    if (previousRoot === undefined) {
      delete process.env.OPENPATH_FIREFOX_RELEASE_ROOT;
    } else {
      process.env.OPENPATH_FIREFOX_RELEASE_ROOT = previousRoot;
    }
  });

  function writeXpi(): void {
    fs.writeFileSync(path.join(releaseRoot, 'openpath-firefox-extension.xpi'), 'xpi');
  }

  function writeMetadata(content: string): void {
    fs.writeFileSync(path.join(releaseRoot, 'metadata.json'), content);
  }

  await test('returns the extension id and version of a complete release', () => {
    writeXpi();
    writeMetadata(
      JSON.stringify({ extensionId: 'ext@openpath', version: '2.1.0', extra: 'ignored' })
    );

    assert.deepEqual(readFirefoxReleaseMetadata(), {
      extensionId: 'ext@openpath',
      version: '2.1.0',
    });
  });

  await test('returns null when the XPI is missing', () => {
    writeMetadata(JSON.stringify({ extensionId: 'ext@openpath', version: '2.1.0' }));

    assert.equal(readFirefoxReleaseMetadata(), null);
  });

  await test('returns null when the metadata lacks a version', () => {
    writeXpi();
    writeMetadata(JSON.stringify({ extensionId: 'ext@openpath' }));

    assert.equal(readFirefoxReleaseMetadata(), null);
  });

  await test('returns null when the metadata is not valid JSON', () => {
    writeXpi();
    writeMetadata('{not json');

    assert.equal(readFirefoxReleaseMetadata(), null);
  });
});
