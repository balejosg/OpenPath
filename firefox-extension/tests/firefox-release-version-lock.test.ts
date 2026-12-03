import { describe, test } from 'node:test';
import assert from 'node:assert/strict';
import { execFileSync } from 'node:child_process';
import { readFileSync } from 'node:fs';
import path from 'node:path';

import {
  assertVersionLock,
  bumpPatchVersion,
  computeFreshPayloadHash,
} from '../firefox-release-version-lock.mjs';
import type { FirefoxReleaseVersionLock } from '../firefox-release-version-lock.mjs';

const extensionRoot = path.resolve(import.meta.dirname, '..');

function readJson(name: string): unknown {
  return JSON.parse(readFileSync(path.join(extensionRoot, name), 'utf8'));
}

void describe('Firefox release version lock', () => {
  void test('the manifest version was bumped for the current payload', () => {
    assertVersionLock({
      lock: readJson('firefox-release-version.lock.json') as FirefoxReleaseVersionLock,
      manifestVersion: (readJson('manifest.json') as { version: string }).version,
      payloadHash: computeFreshPayloadHash(),
    });
  });

  void test('payload files are checked out with LF on every platform', () => {
    const git = (args: string[]): string =>
      execFileSync('git', args, { cwd: extensionRoot, encoding: 'utf8' });
    const files = git(['ls-files', 'manifest.json', '_locales', 'src', 'popup', 'blocked', 'icons'])
      .trim()
      .split('\n');
    const attributes = git(['check-attr', 'eol', '--', ...files])
      .trim()
      .split('\n');

    assert.ok(files.length > 10);
    assert.deepEqual(
      attributes.filter((line) => !line.endsWith(': eol: lf')),
      []
    );
  });

  void test('a payload change without a bump is rejected with the command to run', () => {
    const lock = { version: '2.1.1', payloadHash: 'a' };
    assert.throws(() => {
      assertVersionLock({ lock, manifestVersion: '2.1.1', payloadHash: 'b' });
    }, /release:bump-version/);
    assert.throws(() => {
      assertVersionLock({ lock, manifestVersion: '2.1.2', payloadHash: 'a' });
    }, /release:bump-version/);
  });

  void test('bumpPatchVersion raises the patch numerically', () => {
    assert.equal(bumpPatchVersion('2.1.9'), '2.1.10');
    assert.throws(() => bumpPatchVersion('2.1'), /major\.minor\.patch/);
  });
});
