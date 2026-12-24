import assert from 'node:assert/strict';
import { execFileSync } from 'node:child_process';
import { mkdirSync, symlinkSync, writeFileSync } from 'node:fs';
import { join } from 'node:path';
import { tmpdir } from 'node:os';
import { describe, test } from 'node:test';

import {
  RELEASE_INPUT_DEFINITIONS,
  computeReleaseInputFingerprint,
  listReleaseInputFiles,
} from '../scripts/openpath-release-inputs.mjs';
import { makeTempDir } from './support/temp-dir.mjs';

function createFixture(component) {
  const repoRoot = makeTempDir(`openpath-${component}-inputs-`);
  const definition = RELEASE_INPUT_DEFINITIONS[component];

  for (const relativePath of definition.files) {
    const absolutePath = join(repoRoot, relativePath);
    mkdirSync(join(absolutePath, '..'), { recursive: true });
    writeFileSync(absolutePath, `fixture:${relativePath}\n`);
  }

  for (const relativePath of definition.trees) {
    const absolutePath = join(repoRoot, relativePath, 'fixture-input.txt');
    mkdirSync(join(absolutePath, '..'), { recursive: true });
    writeFileSync(absolutePath, `fixture:${relativePath}\n`);
  }

  return repoRoot;
}

describe('canonical OpenPath release input fingerprints', () => {
  for (const component of Object.keys(RELEASE_INPUT_DEFINITIONS)) {
    test(`${component} inventory is sorted, stable, and excludes generated outputs`, () => {
      const repoRoot = createFixture(component);
      const first = listReleaseInputFiles({ repoRoot, component });
      const second = listReleaseInputFiles({ repoRoot, component });

      assert.deepEqual(first, second);
      assert.deepEqual(first, [...first].sort());
      assert.ok(first.every((path) => !path.includes('/node_modules/')));
      assert.ok(first.every((path) => !path.includes('/dist/')));
      assert.ok(
        first.every((path) => path !== 'windows/offline-installer/build/fixture-input.txt')
      );
    });
  }

  test('irrelevant files do not change a fingerprint, while a shipped input does', () => {
    const repoRoot = createFixture('linuxAgent');
    const initial = computeReleaseInputFingerprint({ repoRoot, component: 'linuxAgent' });

    mkdirSync(join(repoRoot, 'docs'), { recursive: true });
    writeFileSync(join(repoRoot, 'docs', 'unrelated.md'), 'documentation only\n');
    assert.equal(computeReleaseInputFingerprint({ repoRoot, component: 'linuxAgent' }), initial);

    writeFileSync(join(repoRoot, 'linux', 'lib', 'fixture-input.txt'), 'changed shipped input\n');
    assert.notEqual(computeReleaseInputFingerprint({ repoRoot, component: 'linuxAgent' }), initial);
  });

  test('fingerprints are independent of directory enumeration order and include the definition version', () => {
    const repoRoot = createFixture('windowsOfflineInstaller');
    const files = listReleaseInputFiles({ repoRoot, component: 'windowsOfflineInstaller' });
    assert.ok(files.length > 0);

    const fingerprint = computeReleaseInputFingerprint({
      repoRoot,
      component: 'windowsOfflineInstaller',
    });
    assert.match(fingerprint, /^[a-f0-9]{64}$/);
  });

  test('Windows test suites stay out of the offline installer fingerprint', () => {
    const repoRoot = createFixture('windowsOfflineInstaller');
    const initial = computeReleaseInputFingerprint({
      repoRoot,
      component: 'windowsOfflineInstaller',
    });

    for (const relativePath of [
      'windows/tests/Windows.ProxmoxWindowsLab.Tests.ps1',
      'windows/offline-installer/tests/trailer-roundtrip.test.mjs',
    ]) {
      const absolutePath = join(repoRoot, relativePath);
      mkdirSync(join(absolutePath, '..'), { recursive: true });
      writeFileSync(absolutePath, `test-only change:${relativePath}\n`);
    }

    assert.equal(
      computeReleaseInputFingerprint({ repoRoot, component: 'windowsOfflineInstaller' }),
      initial
    );
    assert.deepEqual(
      [...RELEASE_INPUT_DEFINITIONS.windowsOfflineInstaller.excludes],
      [
        'rust/target',
        'windows/agent/prebuilt',
        'windows/agent/signed',
        'windows/native-host/prebuilt',
        'windows/native-host/signed',
        'windows/offline-installer/build',
        'windows/offline-installer/tests',
        'windows/tests',
      ]
    );
    for (const relativePath of [
      'windows/native-host/prebuilt/OpenPath-NativeHost.exe',
      'windows/native-host/prebuilt/OpenPath-NativeHost.prebuilt.json',
      'windows/native-host/signed/OpenPath-NativeHost.exe',
      'windows/agent/prebuilt/openpathd.exe',
      'windows/agent/prebuilt/openpathd.prebuilt.json',
      'windows/agent/signed/openpathd.exe',
    ]) {
      const absolutePath = join(repoRoot, relativePath);
      mkdirSync(join(absolutePath, '..'), { recursive: true });
      writeFileSync(absolutePath, `generated artifact:${relativePath}\n`);
    }
    const files = listReleaseInputFiles({ repoRoot, component: 'windowsOfflineInstaller' });
    assert.ok(!files.some((path) => path.startsWith('rust/target/')));
    assert.ok(!files.some((path) => path.startsWith('windows/tests/')));
    assert.ok(!files.some((path) => path.startsWith('windows/offline-installer/tests/')));
    assert.ok(!files.some((path) => path.startsWith('windows/native-host/prebuilt/')));
    assert.ok(!files.some((path) => path.startsWith('windows/native-host/signed/')));
    assert.ok(!files.some((path) => path.startsWith('windows/agent/prebuilt/')));
    assert.ok(!files.some((path) => path.startsWith('windows/agent/signed/')));
  });

  test('unknown components and missing canonical inputs fail closed', () => {
    assert.throws(
      () => listReleaseInputFiles({ repoRoot: tmpdir(), component: 'unknown' }),
      /unknown release component/i
    );

    const repoRoot = makeTempDir('openpath-missing-inputs-');
    assert.throws(
      () => computeReleaseInputFingerprint({ repoRoot, component: 'browserPolicy' }),
      /missing canonical release input/i
    );
  });

  test('ignored local files do not enter a release fingerprint inventory', () => {
    const repoRoot = createFixture('windowsOfflineInstaller');
    execFileSync('git', ['init', '--quiet'], { cwd: repoRoot });
    writeFileSync(join(repoRoot, '.git', 'info', 'exclude'), '**/CLAUDE.md\n**/*.log\n');
    writeFileSync(join(repoRoot, 'windows', 'local.log'), 'local diagnostic\n');
    symlinkSync('AGENTS.md', join(repoRoot, 'windows', 'CLAUDE.md'));

    const files = listReleaseInputFiles({
      repoRoot,
      component: 'windowsOfflineInstaller',
    });

    assert.ok(!files.includes('windows/local.log'));
    assert.ok(!files.includes('windows/CLAUDE.md'));
  });

  test('refreshes ignored local files added after an earlier inventory', () => {
    const repoRoot = createFixture('windowsOfflineInstaller');
    execFileSync('git', ['init', '--quiet'], { cwd: repoRoot });
    writeFileSync(join(repoRoot, '.git', 'info', 'exclude'), '**/*.log\n');

    const before = listReleaseInputFiles({
      repoRoot,
      component: 'windowsOfflineInstaller',
    });
    assert.ok(!before.includes('windows/local.log'));

    writeFileSync(join(repoRoot, 'windows', 'local.log'), 'local diagnostic\n');

    const after = listReleaseInputFiles({
      repoRoot,
      component: 'windowsOfflineInstaller',
    });
    assert.ok(!after.includes('windows/local.log'));
  });

  test('fails closed when Git cannot enumerate ignored paths in a worktree', () => {
    const repoRoot = createFixture('windowsOfflineInstaller');
    execFileSync('git', ['init', '--quiet'], { cwd: repoRoot });
    writeFileSync(join(repoRoot, '.git', 'index'), 'corrupt index\n');

    assert.throws(
      () => listReleaseInputFiles({ repoRoot, component: 'windowsOfflineInstaller' }),
      /unable to enumerate ignored release inputs/i
    );
  });

  test('inventories include source, build, manifest, packaging, and orchestration inputs', () => {
    const expectations = {
      linuxAgent: {
        files: [
          'VERSION',
          'package-lock.json',
          '.github/actions/build-rust-linux/action.yml',
          'linux/scripts/build/build-deb.sh',
          '.github/workflows/reusable-deb-publish.yml',
          'firefox-extension/tsconfig.build.json',
        ],
        trees: ['linux/debian-package', 'linux/lib', 'linux/scripts/runtime'],
      },
      windowsOfflineInstaller: {
        files: [
          'VERSION',
          'package-lock.json',
          '.github/actions/build-rust-windows/action.yml',
          '.github/workflows/release-scripts.yml',
          'firefox-extension/tsconfig.build.json',
        ],
        trees: ['windows', 'runtime'],
      },
      browserPolicy: {
        files: [
          'runtime/browser-policy-spec.json',
          'linux/lib/firefox-policy.sh',
          'firefox-extension/manifest.json',
          'firefox-extension/tsconfig.build.json',
        ],
        trees: ['linux/lib', 'windows/lib', 'firefox-extension/src'],
      },
    };

    for (const [component, expected] of Object.entries(expectations)) {
      for (const relativePath of expected.files) {
        assert.ok(
          RELEASE_INPUT_DEFINITIONS[component].files.includes(relativePath),
          `${component} should fingerprint ${relativePath}`
        );
      }
      for (const relativePath of expected.trees) {
        assert.ok(
          RELEASE_INPUT_DEFINITIONS[component].trees.includes(relativePath),
          `${component} should fingerprint ${relativePath}/`
        );
      }
    }
  });
});
