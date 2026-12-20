import assert from 'node:assert/strict';
import { createHash } from 'node:crypto';
import { existsSync, mkdirSync, mkdtempSync, readFileSync, rmSync, writeFileSync } from 'node:fs';
import { tmpdir } from 'node:os';
import path from 'node:path';
import { test } from 'node:test';

import {
  SIGNED_EXECUTABLE_NAME,
  SIGNED_METADATA_NAME,
  fetchSignedNativeHost,
  sha256File,
  signedAssetNames,
  validateSigningMetadata,
} from '../scripts/fetch-native-host-signed-artifact.mjs';
import {
  resolveNativeHostPrebuilt,
  resolveNativeHostSigning,
} from '../scripts/build-payload-manifest.mjs';
import { computeNativeHostSourceSha256 } from '../scripts/native-host-source-hash.mjs';

function sha256(bytes) {
  return createHash('sha256').update(bytes).digest('hex');
}

function withRepo(run) {
  const root = mkdtempSync(path.join(tmpdir(), 'openpath-native-host-signed-'));
  mkdirSync(path.join(root, 'windows', 'native-host'), { recursive: true });
  mkdirSync(path.join(root, 'rust', 'crates', 'openpath-core', 'src'), { recursive: true });
  mkdirSync(path.join(root, 'rust', 'crates', 'openpath-native-host', 'src'), { recursive: true });
  mkdirSync(path.join(root, 'rust', '.cargo'), { recursive: true });
  writeFileSync(path.join(root, 'VERSION'), '4.2.1\n');
  writeFileSync(path.join(root, 'rust', 'Cargo.toml'), '[workspace]\n');
  writeFileSync(path.join(root, 'rust', 'Cargo.lock'), 'version = 4\n');
  writeFileSync(
    path.join(root, 'rust', '.cargo', 'config.toml'),
    '[target.x86_64-pc-windows-msvc]\nrustflags = ["-C", "target-feature=+crt-static"]\n'
  );
  writeFileSync(
    path.join(root, 'rust', 'crates', 'openpath-core', 'src', 'lib.rs'),
    'pub fn core() {}\n'
  );
  writeFileSync(
    path.join(root, 'rust', 'crates', 'openpath-native-host', 'src', 'main.rs'),
    'fn main() {}\n'
  );
  try {
    run({ root });
  } finally {
    rmSync(root, { recursive: true, force: true });
  }
}

test('source hash ignores test-only files and tracks the cargo target configuration', () => {
  withRepo(({ root }) => {
    const baseline = computeNativeHostSourceSha256(root);
    assert.notEqual(baseline, '');

    const coreTests = path.join(root, 'rust', 'crates', 'openpath-core', 'tests');
    const hostTests = path.join(root, 'rust', 'crates', 'openpath-native-host', 'tests');
    mkdirSync(coreTests, { recursive: true });
    mkdirSync(hostTests, { recursive: true });
    writeFileSync(path.join(coreTests, 'contract.rs'), 'fn one() {}\n');
    writeFileSync(path.join(hostTests, 'parity.rs'), 'fn parity() {}\n');
    assert.equal(computeNativeHostSourceSha256(root), baseline);

    writeFileSync(path.join(coreTests, 'contract.rs'), 'fn one() { let _ = 2; }\n');
    rmSync(path.join(hostTests, 'parity.rs'));
    assert.equal(computeNativeHostSourceSha256(root), baseline);

    writeFileSync(
      path.join(root, 'rust', '.cargo', 'config.toml'),
      '[target.x86_64-pc-windows-msvc]\nrustflags = ["-C", "target-feature=-crt-static"]\n'
    );
    assert.notEqual(computeNativeHostSourceSha256(root), baseline);
  });
});

test('names the signed assets by source hash and validates a consistent pair', () => {
  withRepo(({ root }) => {
    const sourceSha256 = computeNativeHostSourceSha256(root);
    const assets = signedAssetNames(sourceSha256);
    assert.equal(assets.executable, `OpenPath-NativeHost-${sourceSha256}.exe`);
    assert.equal(assets.metadata, `OpenPath-NativeHost-${sourceSha256}.signing.json`);

    const executableBytes = Buffer.from('signed-exe');
    const executablePath = path.join(path.join(root, 'windows', 'native-host'), 'signed-test.exe');
    const metadataPath = path.join(path.join(root, 'windows', 'native-host'), 'signed-test.json');
    writeFileSync(executablePath, executableBytes);
    writeFileSync(
      metadataPath,
      JSON.stringify({ sourceSha256, executableSha256: sha256(executableBytes) })
    );
    assert.equal(validateSigningMetadata({ sourceSha256, executablePath, metadataPath }).ok, true);

    writeFileSync(metadataPath, JSON.stringify({ sourceSha256, executableSha256: 'deadbeef' }));
    assert.equal(validateSigningMetadata({ sourceSha256, executablePath, metadataPath }).ok, false);

    writeFileSync(
      metadataPath,
      JSON.stringify({ sourceSha256: 'other', executableSha256: sha256(executableBytes) })
    );
    assert.equal(validateSigningMetadata({ sourceSha256, executablePath, metadataPath }).ok, false);
  });
});

test('fetchSignedNativeHost is a no-op when the release or the hash assets are missing', () => {
  withRepo(({ root }) => {
    const missingRelease = fetchSignedNativeHost({
      repoRoot: root,
      runGh: () => {
        throw new Error('HTTP 404');
      },
      log: () => {},
    });
    assert.equal(missingRelease.signed, false);
    assert.equal(missingRelease.sourceSha256, computeNativeHostSourceSha256(root));

    const missingAssets = fetchSignedNativeHost({
      repoRoot: root,
      runGh: () => 'OpenPath-NativeHost-otherhash.exe\n',
      log: () => {},
    });
    assert.equal(missingAssets.signed, false);
    assert.equal(existsSync(path.join(root, 'windows', 'native-host', 'signed')), false);
  });
});

test('fetchSignedNativeHost stages a validated pair into windows/native-host/signed', () => {
  withRepo(({ root }) => {
    const sourceSha256 = computeNativeHostSourceSha256(root);
    const assets = signedAssetNames(sourceSha256);
    const executableBytes = Buffer.from('signed-exe-bytes');
    const metadata = {
      sourceSha256,
      executableSha256: sha256(executableBytes),
      signerSubject: 'CN=SignPath Foundation',
      signerIssuer: 'CN=SignPath Issuing CA',
      timestamped: true,
    };
    const runGh = (args) => {
      if (args[0] === 'api') {
        return `${assets.executable}\n${assets.metadata}\n`;
      }
      if (args[0] === 'release' && args[1] === 'download') {
        const dir = args[args.indexOf('--dir') + 1];
        writeFileSync(path.join(dir, assets.executable), executableBytes);
        writeFileSync(path.join(dir, assets.metadata), JSON.stringify(metadata));
        return '';
      }
      throw new Error(`unexpected gh args: ${args.join(' ')}`);
    };

    const result = fetchSignedNativeHost({ repoRoot: root, runGh, log: () => {} });
    assert.equal(result.signed, true);
    assert.equal(result.executableSha256, sha256(executableBytes));
    const signedRoot = path.join(root, 'windows', 'native-host', 'signed');
    assert.equal(
      sha256File(path.join(signedRoot, SIGNED_EXECUTABLE_NAME)),
      sha256(executableBytes)
    );
    const stagedMetadata = JSON.parse(
      readFileSync(path.join(signedRoot, SIGNED_METADATA_NAME), 'utf8')
    );
    assert.equal(stagedMetadata.signerSubject, metadata.signerSubject);
  });
});

test('fetchSignedNativeHost rejects a tampered pair instead of staging it', () => {
  withRepo(({ root }) => {
    const sourceSha256 = computeNativeHostSourceSha256(root);
    const assets = signedAssetNames(sourceSha256);
    const runGh = (args) => {
      if (args[0] === 'api') {
        return `${assets.executable}\n${assets.metadata}\n`;
      }
      const dir = args[args.indexOf('--dir') + 1];
      writeFileSync(path.join(dir, assets.executable), Buffer.from('tampered-exe'));
      writeFileSync(
        path.join(dir, assets.metadata),
        JSON.stringify({ sourceSha256, executableSha256: sha256(Buffer.from('original-exe')) })
      );
      return '';
    };

    assert.throws(
      () => fetchSignedNativeHost({ repoRoot: root, runGh, log: () => {} }),
      /does not match its metadata/
    );
    assert.equal(existsSync(path.join(root, 'windows', 'native-host', 'signed')), false);
  });
});

test('resolveNativeHostSigning reports nativeHostSigned for a consistent staged pair', () => {
  withRepo(({ root }) => {
    const sourceSha256 = computeNativeHostSourceSha256(root);
    const signedRoot = path.join(root, 'windows', 'native-host', 'signed');
    mkdirSync(signedRoot, { recursive: true });

    assert.deepEqual(resolveNativeHostSigning(root), {
      nativeHostSigned: false,
      nativeHostSourceSha256: sourceSha256,
    });

    const executableBytes = Buffer.from('signed-exe');
    writeFileSync(path.join(signedRoot, SIGNED_EXECUTABLE_NAME), executableBytes);
    writeFileSync(
      path.join(signedRoot, SIGNED_METADATA_NAME),
      JSON.stringify({
        sourceSha256,
        executableSha256: sha256(executableBytes),
        signerSubject: 'CN=SignPath Foundation',
        signerIssuer: 'CN=SignPath Issuing CA',
        timestamped: true,
      })
    );
    const signed = resolveNativeHostSigning(root);
    assert.equal(signed.nativeHostSigned, true);
    assert.equal(signed.nativeHostExecutableSha256, sha256(executableBytes));
    assert.equal(signed.nativeHostSignerSubject, 'CN=SignPath Foundation');
    assert.equal(signed.nativeHostTimestamped, true);

    writeFileSync(
      path.join(signedRoot, SIGNED_METADATA_NAME),
      JSON.stringify({ sourceSha256: 'other', executableSha256: sha256(executableBytes) })
    );
    const mismatched = resolveNativeHostSigning(root);
    assert.equal(mismatched.nativeHostSigned, false);
    assert.match(mismatched.error, /was built from other/);
  });
});

test('resolveNativeHostPrebuilt validates the Rust prebuilt pair and fails closed on mismatches', () => {
  withRepo(({ root }) => {
    const sourceSha256 = computeNativeHostSourceSha256(root);
    const prebuiltRoot = path.join(root, 'windows', 'native-host', 'prebuilt');
    mkdirSync(prebuiltRoot, { recursive: true });

    assert.deepEqual(resolveNativeHostPrebuilt(root), {
      nativeHostPrebuilt: false,
      nativeHostPrebuiltSourceSha256: '',
    });

    const executableBytes = Buffer.from('rust-prebuilt-exe');
    const executablePath = path.join(prebuiltRoot, 'OpenPath-NativeHost.exe');
    const metadataPath = path.join(prebuiltRoot, 'OpenPath-NativeHost.prebuilt.json');
    writeFileSync(executablePath, executableBytes);
    writeFileSync(
      metadataPath,
      JSON.stringify({
        schemaVersion: 1,
        sourceSha256,
        executableSha256: sha256(executableBytes),
        version: '4.2.1',
      })
    );
    const valid = resolveNativeHostPrebuilt(root);
    assert.equal(valid.nativeHostPrebuilt, true);
    assert.equal(valid.nativeHostPrebuiltSourceSha256, sourceSha256);
    assert.equal(valid.nativeHostPrebuiltExecutableSha256, sha256(executableBytes));
    assert.equal(valid.nativeHostPrebuiltVersion, '4.2.1');

    writeFileSync(executablePath, Buffer.from('tampered-prebuilt-exe'));
    const hashMismatch = resolveNativeHostPrebuilt(root);
    assert.equal(hashMismatch.nativeHostPrebuilt, false);
    assert.match(hashMismatch.error, /does not match its metadata/);

    writeFileSync(executablePath, executableBytes);
    writeFileSync(
      metadataPath,
      JSON.stringify({
        schemaVersion: 1,
        sourceSha256: 'other-source',
        executableSha256: sha256(executableBytes),
        version: '4.2.1',
      })
    );
    const sourceMismatch = resolveNativeHostPrebuilt(root);
    assert.equal(sourceMismatch.nativeHostPrebuilt, false);
    assert.match(sourceMismatch.error, /does not match current source/);

    rmSync(metadataPath);
    const incomplete = resolveNativeHostPrebuilt(root);
    assert.equal(incomplete.nativeHostPrebuilt, false);
    assert.match(incomplete.error, /staged together/);
  });
});
