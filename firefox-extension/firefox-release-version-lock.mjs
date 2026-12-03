#!/usr/bin/env node

/**
 * Keeps the signed Firefox extension version increasing.
 *
 * `firefox-release-version.lock.json` records the payload hash that belongs to
 * the current manifest version. A payload change without a manifest version
 * bump fails `--check`; `--bump` raises the patch number and refreshes the lock.
 */

import fs from 'node:fs';
import path from 'node:path';
import { createRequire } from 'node:module';
import { execFileSync } from 'node:child_process';
import { tmpdir } from 'node:os';
import { fileURLToPath } from 'node:url';

import { computeFirefoxReleasePayloadHash } from './sign-firefox-release.mjs';

const __filename = fileURLToPath(import.meta.url);
const extensionRoot = path.dirname(__filename);
const repoRoot = path.dirname(extensionRoot);
const manifestPath = path.join(extensionRoot, 'manifest.json');
const lockPath = path.join(extensionRoot, 'firefox-release-version.lock.json');
const buildInputs = [
  'manifest.json',
  '_locales',
  'popup',
  'blocked',
  'icons',
  'src',
  'package.json',
  'tsconfig.json',
  'tsconfig.build.json',
];

function readJson(filePath) {
  return JSON.parse(fs.readFileSync(filePath, 'utf8'));
}

/** Builds in a scratch copy, so a stale local dist/ cannot change the result. */
export function computeFreshPayloadHash() {
  const scratchRoot = fs.mkdtempSync(path.join(tmpdir(), 'openpath-firefox-version-lock-'));
  const scratchExtension = path.join(scratchRoot, 'firefox-extension');

  try {
    fs.mkdirSync(scratchExtension);
    fs.copyFileSync(
      path.join(repoRoot, 'tsconfig.base.json'),
      path.join(scratchRoot, 'tsconfig.base.json')
    );
    for (const entry of buildInputs) {
      fs.cpSync(path.join(extensionRoot, entry), path.join(scratchExtension, entry), {
        recursive: true,
      });
    }
    for (const [from, to] of [
      [repoRoot, scratchRoot],
      [extensionRoot, scratchExtension],
    ]) {
      const modules = path.join(from, 'node_modules');
      if (fs.existsSync(modules)) {
        fs.symlinkSync(modules, path.join(to, 'node_modules'), 'junction');
      }
    }

    const tsc = createRequire(import.meta.url).resolve('typescript/bin/tsc');
    execFileSync(process.execPath, [tsc, '-p', 'tsconfig.build.json'], {
      cwd: scratchExtension,
      stdio: ['ignore', 'inherit', 'inherit'],
    });

    return computeFirefoxReleasePayloadHash({ sourceDir: scratchExtension });
  } finally {
    fs.rmSync(scratchRoot, { recursive: true, force: true });
  }
}

export function assertVersionLock({ lock, manifestVersion, payloadHash }) {
  if (lock.version === manifestVersion && lock.payloadHash === payloadHash) {
    return;
  }

  throw new Error(
    [
      'The Firefox extension payload changed without a version bump.',
      'Installed browsers would refuse the new build if its version is not higher.',
      'Run: npm run release:bump-version --workspace=@openpath/firefox-extension',
      `lock=${lock.version}/${lock.payloadHash} current=${manifestVersion}/${payloadHash}`,
    ].join('\n')
  );
}

export function bumpPatchVersion(version) {
  const match = /^(\d+)\.(\d+)\.(\d+)$/.exec(version);
  if (!match) {
    throw new Error(`manifest.json version must be major.minor.patch, found "${version}"`);
  }

  return `${match[1]}.${match[2]}.${Number(match[3]) + 1}`;
}

function bump() {
  const lock = fs.existsSync(lockPath) ? readJson(lockPath) : null;
  const { version } = readJson(manifestPath);

  if (lock && lock.version === version && lock.payloadHash === computeFreshPayloadHash()) {
    console.log(`Firefox extension payload unchanged; keeping ${version}`);
    return;
  }

  // A version already raised by hand (minor or major release) is kept.
  const nextVersion = lock && lock.version !== version ? version : bumpPatchVersion(version);
  if (nextVersion !== version) {
    const manifest = fs.readFileSync(manifestPath, 'utf8');
    fs.writeFileSync(
      manifestPath,
      manifest.replace(`"version": "${version}"`, `"version": "${nextVersion}"`)
    );
  }

  const nextLock = { version: nextVersion, payloadHash: computeFreshPayloadHash() };
  fs.writeFileSync(lockPath, `${JSON.stringify(nextLock, null, 2)}\n`);
  console.log(`Firefox extension version is now ${nextVersion}`);
}

if (process.argv[1] && path.resolve(process.argv[1]) === __filename) {
  try {
    const mode = process.argv[2];
    if (mode === '--bump') {
      bump();
    } else if (mode === '--check') {
      assertVersionLock({
        lock: readJson(lockPath),
        manifestVersion: readJson(manifestPath).version,
        payloadHash: computeFreshPayloadHash(),
      });
      console.log('Firefox extension version lock is current');
    } else {
      throw new Error('Usage: node firefox-release-version-lock.mjs --check | --bump');
    }
  } catch (error) {
    console.error(
      `[firefox-release-version-lock] ${error instanceof Error ? error.message : String(error)}`
    );
    process.exitCode = 1;
  }
}
