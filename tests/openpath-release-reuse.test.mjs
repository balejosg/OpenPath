import assert from 'node:assert/strict';
import { createHash } from 'node:crypto';
import { mkdirSync, mkdtempSync, writeFileSync } from 'node:fs';
import { join } from 'node:path';
import { tmpdir } from 'node:os';
import { describe, test } from 'node:test';

import {
  buildOpenPathPromotionContractV2,
  validateOpenPathPromotionContractV2,
} from '../scripts/openpath-promotion-contract.mjs';
import {
  RELEASE_INPUT_DEFINITIONS,
  computeReleaseInputFingerprint,
} from '../scripts/openpath-release-inputs.mjs';
import {
  resolveOpenPathReleaseReuse,
  verifyReusedLinuxDeb,
  verifyReusedWindowsAssets,
} from '../scripts/resolve-openpath-release-reuse.mjs';

const OPENPATH_SHA = '0123456789abcdef0123456789abcdef01234567';
const PREVIOUS_SHA = 'fedcba9876543210fedcba9876543210fedcba98';
const REPOSITORY = 'balejosg/Openpath';

function sha256(bytes) {
  return createHash('sha256').update(bytes).digest('hex');
}

function createInputFixture() {
  const repoRoot = mkdtempSync(join(tmpdir(), 'openpath-reuse-inputs-'));
  const files = new Set();
  for (const definition of Object.values(RELEASE_INPUT_DEFINITIONS)) {
    for (const relativePath of definition.files) files.add(relativePath);
    for (const relativePath of definition.trees) files.add(`${relativePath}/fixture-input.txt`);
  }
  for (const relativePath of files) {
    const absolutePath = join(repoRoot, relativePath);
    mkdirSync(join(absolutePath, '..'), { recursive: true });
    writeFileSync(absolutePath, `fixture:${relativePath}\n`);
  }
  return repoRoot;
}

function buildPreviousContract(repoRoot) {
  const fingerprints = Object.fromEntries(
    Object.keys(RELEASE_INPUT_DEFINITIONS).map((component) => [
      component,
      computeReleaseInputFingerprint({ repoRoot, component }),
    ])
  );
  const templateBytes = Buffer.from('template-exe-bytes');
  const manifestBytes = Buffer.from(JSON.stringify({ schemaVersion: 1, payloads: [] }));
  const debBytes = Buffer.from('deb-bytes');
  const releaseTag = `scripts-v4.2.1-${PREVIOUS_SHA.slice(0, 7)}`;
  const contract = buildOpenPathPromotionContractV2({
    openpathSha: PREVIOUS_SHA,
    openpathVersion: '4.2.1',
    components: {
      linuxAgent: {
        sourceSha: PREVIOUS_SHA,
        inputsSha256: fingerprints.linuxAgent,
        packageName: 'openpath-dnsmasq',
        packageVersion: '4.2.1-1',
        aptSuite: 'unstable',
        filename: 'pool/unstable/main/openpath-dnsmasq_4.2.1-1_amd64.deb',
        sha256: sha256(debBytes),
      },
      windowsOfflineInstaller: {
        sourceSha: PREVIOUS_SHA,
        inputsSha256: fingerprints.windowsOfflineInstaller,
        version: '4.2.1',
        releaseTag,
        templateAsset: 'OpenPath-Windows-Setup-Template.exe',
        templateSha256: sha256(templateBytes),
        payloadManifestAsset: 'payload-manifest.json',
        payloadManifestSha256: sha256(manifestBytes),
      },
      browserPolicy: {
        sourceSha: PREVIOUS_SHA,
        inputsSha256: fingerprints.browserPolicy,
        firefoxExtensionVersion: '2.0.0',
        browserPolicySpecSha256: '5555555555555555555555555555555555555555555555555555555555555555',
      },
    },
  });
  return { contract, templateBytes, manifestBytes, debBytes, releaseTag };
}

function createPagesFixture({ contract, debBytes }) {
  const pagesRoot = mkdtempSync(join(tmpdir(), 'openpath-reuse-pages-'));
  const contractPath = join(pagesRoot, 'promotion-contracts', 'v2', `${PREVIOUS_SHA}.json`);
  mkdirSync(join(contractPath, '..'), { recursive: true });
  writeFileSync(contractPath, `${JSON.stringify(contract, null, 2)}\n`);

  const linux = contract.components.linuxAgent;
  const aptRoot = join(pagesRoot, 'apt');
  mkdirSync(join(aptRoot, 'dists', linux.aptSuite, 'main', 'binary-amd64'), { recursive: true });
  mkdirSync(join(aptRoot, 'pool', linux.aptSuite, 'main'), { recursive: true });
  writeFileSync(
    join(aptRoot, 'dists', linux.aptSuite, 'Release'),
    `Suite: ${linux.aptSuite}\nCodename: ${linux.aptSuite}\n`
  );
  writeFileSync(
    join(aptRoot, 'dists', linux.aptSuite, 'main', 'binary-amd64', 'Packages'),
    [
      'Package: openpath-dnsmasq',
      `Version: ${linux.packageVersion}`,
      `Filename: ${linux.filename}`,
      `SHA256: ${linux.sha256}`,
      '',
    ].join('\n')
  );
  const debPath = join(aptRoot, linux.filename);
  mkdirSync(join(debPath, '..'), { recursive: true });
  writeFileSync(debPath, debBytes);
  return pagesRoot;
}

function createHarness({ tagTargetSha, checksGreen, mutateRepo = () => undefined } = {}) {
  const repoRoot = createInputFixture();
  const fixture = buildPreviousContract(repoRoot);
  const pagesRoot = createPagesFixture(fixture);
  mutateRepo(repoRoot);

  const greenChecks = {
    'Release%20Scripts%20Success': checksGreen?.releaseScripts ?? true,
    'WEDU%20captive%20portal%20lab': checksGreen?.wedu ?? true,
  };
  const gitCalls = [];
  const ghCalls = [];

  const gitExec = (args) => {
    gitCalls.push(args);
    if (args[0] === 'rev-list') return `${PREVIOUS_SHA}\n`;
    if (args[0] === 'rev-parse') return `${tagTargetSha ?? PREVIOUS_SHA}\n`;
    if (args[0] === 'fetch') return '';
    throw new Error(`unexpected git ${args.join(' ')}`);
  };
  const ghExec = (args) => {
    ghCalls.push(args);
    if (args[0] === 'api') {
      const match = String(args[1]).match(/check_name=([^&]+)/);
      const key = match ? match[1] : '';
      return greenChecks[key] ? '1\n' : '0\n';
    }
    throw new Error(`unexpected gh ${args.join(' ')}`);
  };

  return {
    repoRoot,
    pagesRoot,
    fixture,
    gitCalls,
    ghCalls,
    async run(options = {}) {
      return resolveOpenPathReleaseReuse({
        repoRoot,
        pagesRoot,
        openpathSha: OPENPATH_SHA,
        repository: REPOSITORY,
        gitExec,
        ghExec,
        fetchReleaseAssets: () => ({
          templateBytes: fixture.templateBytes,
          sidecarText: `${fixture.contract.components.windowsOfflineInstaller.templateSha256}  OpenPath-Windows-Setup-Template.exe\n`,
          payloadManifestBytes: fixture.manifestBytes,
        }),
        ...options,
      });
    },
  };
}

describe('OpenPath release reuse resolver', () => {
  test('reuses verified Windows artifacts and APT package when fingerprints are unchanged', async () => {
    const harness = createHarness();

    const result = await harness.run();

    assert.equal(result.reuseWindowsRelease, true);
    assert.equal(result.reuseLinuxDeb, true);
    assert.equal(result.reuseSourceSha, PREVIOUS_SHA);
    assert.equal(result.reuseSourceTag, `scripts-v4.2.1-${PREVIOUS_SHA.slice(0, 7)}`);
    assert.equal(result.reuseSourceLinuxSha, PREVIOUS_SHA);
  });

  test('fails closed on force_rebuild without consulting ancestor evidence', async () => {
    const harness = createHarness();

    const result = await harness.run({ forceRebuild: true });

    assert.equal(result.reuseWindowsRelease, false);
    assert.equal(result.reuseLinuxDeb, false);
    assert.ok(result.reasons.includes('force-rebuild'));
    assert.equal(harness.ghCalls.length, 0);
    assert.equal(harness.gitCalls.length, 0);
  });

  test('does not reuse when no ancestor contract exists', async () => {
    const harness = createHarness();
    const emptyPages = mkdtempSync(join(tmpdir(), 'openpath-reuse-empty-pages-'));

    const result = await harness.run({ pagesRoot: emptyPages });

    assert.equal(result.reuseWindowsRelease, false);
    assert.equal(result.reuseLinuxDeb, false);
    assert.ok(result.reasons.includes('no-previous-contract'));
  });

  test('a change under windows/lib forces a full Windows rebuild', async () => {
    const harness = createHarness({
      mutateRepo: (repoRoot) => {
        writeFileSync(join(repoRoot, 'windows', 'lib', 'fixture-input.txt'), 'changed\n');
      },
    });

    const result = await harness.run();

    assert.equal(result.reuseWindowsRelease, false);
    assert.equal(result.reuseSourceSha, '');
    assert.ok(result.reasons.includes('windows-fingerprints-changed'));
  });

  test('a change to a Linux-only input keeps the Windows reuse but rebuilds the package', async () => {
    const harness = createHarness({
      mutateRepo: (repoRoot) => {
        writeFileSync(join(repoRoot, 'linux', 'debian-package', 'fixture-input.txt'), 'changed\n');
      },
    });

    const result = await harness.run();

    assert.equal(result.reuseWindowsRelease, true);
    assert.equal(result.reuseLinuxDeb, false);
    assert.ok(result.reasons.includes('linux-fingerprints-changed'));
  });

  test('rejects reuse when ancestor checks are not green', async () => {
    for (const checksGreen of [
      { releaseScripts: false, wedu: true },
      { releaseScripts: true, wedu: false },
    ]) {
      const harness = createHarness({ checksGreen });
      const result = await harness.run();
      assert.equal(
        result.reuseWindowsRelease,
        false,
        `expected red checks ${JSON.stringify(checksGreen)} to fail closed`
      );
      assert.ok(result.reasons.some((reason) => reason.startsWith('windows-reuse-rejected')));
    }
  });

  test('rejects reuse when the release tag does not point at the contracted source SHA', async () => {
    const harness = createHarness({ tagTargetSha: OPENPATH_SHA });

    const result = await harness.run();

    assert.equal(result.reuseWindowsRelease, false);
    assert.equal(result.reuseSourceTag, '');
  });

  test('rejects reuse when published Windows asset bytes do not match the contract', async () => {
    const harness = createHarness();

    const result = await harness.run({
      fetchReleaseAssets: () => ({
        templateBytes: Buffer.from('tampered-template'),
        sidecarText: `${harness.fixture.contract.components.windowsOfflineInstaller.templateSha256}  OpenPath-Windows-Setup-Template.exe\n`,
        payloadManifestBytes: harness.fixture.manifestBytes,
      }),
    });

    assert.equal(result.reuseWindowsRelease, false);
  });

  test('rejects reuse when an asset download fails', async () => {
    const harness = createHarness();

    const result = await harness.run({
      fetchReleaseAssets: () => {
        throw new Error('HTTP 404');
      },
    });

    assert.equal(result.reuseWindowsRelease, false);
    assert.ok(result.reasons.some((reason) => reason.includes('HTTP 404')));
  });

  test('rejects Linux deb reuse when the published deb bytes differ from the contract', async () => {
    const harness = createHarness();

    const result = await harness.run({
      pagesRoot: (() => {
        const pagesRoot = mkdtempSync(join(tmpdir(), 'openpath-reuse-tampered-pages-'));
        const contract = harness.fixture.contract;
        const linux = contract.components.linuxAgent;
        const contractPath = join(pagesRoot, 'promotion-contracts', 'v2', `${PREVIOUS_SHA}.json`);
        mkdirSync(join(contractPath, '..'), { recursive: true });
        writeFileSync(contractPath, `${JSON.stringify(contract, null, 2)}\n`);
        const aptRoot = join(pagesRoot, 'apt');
        mkdirSync(join(aptRoot, 'dists', linux.aptSuite, 'main', 'binary-amd64'), {
          recursive: true,
        });
        writeFileSync(
          join(aptRoot, 'dists', linux.aptSuite, 'Release'),
          `Suite: ${linux.aptSuite}\n`
        );
        writeFileSync(
          join(aptRoot, 'dists', linux.aptSuite, 'main', 'binary-amd64', 'Packages'),
          `Package: openpath-dnsmasq\nVersion: ${linux.packageVersion}\nFilename: ${linux.filename}\nSHA256: ${linux.sha256}\n\n`
        );
        const debPath = join(aptRoot, linux.filename);
        mkdirSync(join(debPath, '..'), { recursive: true });
        writeFileSync(debPath, Buffer.from('other-deb-bytes'));
        return pagesRoot;
      })(),
    });

    assert.equal(result.reuseLinuxDeb, false);
    assert.ok(result.reasons.some((reason) => reason.startsWith('linux-deb-reuse-rejected')));
  });

  test('verifyReusedWindowsAssets rejects a mismatched sidecar or manifest schema', () => {
    const harness = createHarness();
    const contract = harness.fixture.contract.components.windowsOfflineInstaller;

    assert.equal(
      verifyReusedWindowsAssets({
        contract,
        templateBytes: harness.fixture.templateBytes,
        sidecarText: `${contract.templateSha256}  OpenPath-Windows-Setup-Template.exe\n`,
        payloadManifestBytes: harness.fixture.manifestBytes,
      }),
      true
    );
    assert.throws(
      () =>
        verifyReusedWindowsAssets({
          contract,
          templateBytes: harness.fixture.templateBytes,
          sidecarText: `${'0'.repeat(64)}  OpenPath-Windows-Setup-Template.exe\n`,
          payloadManifestBytes: harness.fixture.manifestBytes,
        }),
      /sidecar SHA256/
    );
    assert.throws(
      () =>
        verifyReusedWindowsAssets({
          contract,
          templateBytes: harness.fixture.templateBytes,
          sidecarText: `${contract.templateSha256}  OpenPath-Windows-Setup-Template.exe\n`,
          payloadManifestBytes: Buffer.from(JSON.stringify({ schemaVersion: 2, payloads: [] })),
        }),
      /payload manifest SHA256/
    );
  });

  test('verifyReusedLinuxDeb rejects metadata that does not match the contract', () => {
    const harness = createHarness();
    const contract = harness.fixture.contract.components.linuxAgent;
    const releaseText = `Suite: ${contract.aptSuite}\n`;
    const packagesText = `Package: openpath-dnsmasq\nVersion: ${contract.packageVersion}\nFilename: ${contract.filename}\nSHA256: ${contract.sha256}\n\n`;

    assert.equal(
      verifyReusedLinuxDeb({
        contract,
        releaseText,
        packagesText,
        debBytes: harness.fixture.debBytes,
      }),
      true
    );
    assert.throws(
      () =>
        verifyReusedLinuxDeb({
          contract,
          releaseText: 'Suite: stable\n',
          packagesText,
          debBytes: harness.fixture.debBytes,
        }),
      /Release metadata/
    );
    assert.throws(
      () =>
        verifyReusedLinuxDeb({
          contract,
          releaseText,
          packagesText: packagesText.replace(contract.packageVersion, '9.9.9-1'),
          debBytes: harness.fixture.debBytes,
        }),
      /version/
    );
    assert.throws(
      () =>
        verifyReusedLinuxDeb({
          contract,
          releaseText,
          packagesText,
          debBytes: Buffer.from('other-deb'),
        }),
      /package bytes SHA256/
    );
  });

  test('validates the canonical contract shape it reads', () => {
    const harness = createHarness();
    assert.equal(
      validateOpenPathPromotionContractV2(harness.fixture.contract).openpathSha,
      PREVIOUS_SHA
    );
  });
});
