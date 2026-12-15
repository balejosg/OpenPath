import assert from 'node:assert/strict';
import { createHash, generateKeyPairSync, sign, type KeyObject } from 'node:crypto';
import express from 'express';
import type { Server } from 'node:http';
import { after, before, describe, test } from 'node:test';

import {
  computeAgentBuild,
  getActiveAgentRelease,
  getActiveCanaryFirefoxXpi,
  getAgentReleaseFile,
  listAgentRingHostnames,
  publishAgentRelease,
  type PublishedAgentRelease,
  retireAgentRelease,
  setMachineAgentRing,
  validateAgentReleaseInput,
  type ActiveAgentRelease,
  type AgentReleaseBundleRecord,
  type AgentReleaseBundleWrite,
  type AgentReleaseFileRecord,
  type AgentReleaseManifestFile,
  type AgentReleaseRepository,
  type AgentRing,
} from '../src/services/agent-release.service.js';
import {
  getWindowsAgentBundle,
  getWindowsAgentFile,
  getWindowsAgentManifest,
} from '../src/services/machine-agent-delivery.service.js';
import { sendMachineServiceError } from '../src/routes/machines/helpers.js';
import {
  buildAgentReleaseBundleCanonicalText,
  buildAgentReleaseBundleUrl,
  buildAgentReleaseCanonicalText,
  AGENT_RELEASE_BUNDLE_PATH,
} from '../src/lib/agent-release-signature.js';
import { buildStoredZip } from '../src/lib/server-asset-windows.js';
import { getAvailablePort } from './test-utils.js';

const noopSeen = (): Promise<void> => Promise.resolve();

class FakeRepository implements AgentReleaseRepository {
  ring: AgentRing | null = 'stable';
  active: ActiveAgentRelease | null = null;
  files = new Map<string, AgentReleaseFileRecord>();
  bundles = new Map<string, AgentReleaseBundleWrite>();

  getActiveRelease(): Promise<ActiveAgentRelease | null> {
    return Promise.resolve(this.active);
  }

  getMachineRing(): Promise<AgentRing | null> {
    return Promise.resolve(this.ring);
  }

  listMachineHostnamesByRing(ring: AgentRing): Promise<string[]> {
    return Promise.resolve(this.ring === ring ? ['PC-Canary'] : []);
  }

  getReleaseFile(build: string, path: string): Promise<AgentReleaseFileRecord | null> {
    return Promise.resolve(this.files.get(`${build}:${path}`) ?? null);
  }

  getReleaseBundle(build: string): Promise<AgentReleaseBundleRecord | null> {
    const bundle = this.bundles.get(build);
    if (!bundle) {
      return Promise.resolve(null);
    }
    return Promise.resolve({
      content: bundle.content,
      sha256: bundle.sha256,
      size: bundle.size,
      fileCount: bundle.fileCount,
    });
  }

  publishRelease(
    release: Omit<ActiveAgentRelease, 'files' | 'ring' | 'bundle' | 'bundleSignature'> & {
      ring: AgentRing;
    },
    files: (AgentReleaseManifestFile & { content: Buffer })[],
    bundle: AgentReleaseBundleWrite,
    options: { ifNoneActive?: boolean | undefined } = {}
  ): Promise<{ published: boolean }> {
    if (options.ifNoneActive && this.active !== null) {
      return Promise.resolve({ published: false });
    }
    this.active = {
      build: release.build,
      ring: 'canary',
      sourceSha: release.sourceSha,
      signature: release.signature,
      ...(bundle.signature
        ? {
            bundle: {
              path: AGENT_RELEASE_BUNDLE_PATH,
              url: buildAgentReleaseBundleUrl(release.build),
              sha256: bundle.sha256,
              size: bundle.size,
              fileCount: bundle.fileCount,
            },
            bundleSignature: bundle.signature,
          }
        : {}),
      publishedAt: new Date().toISOString(),
      files: files.map((file) => ({ path: file.path, sha256: file.sha256, size: file.size })),
    };
    this.bundles.set(release.build, bundle);
    for (const file of files) {
      this.files.set(`${release.build}:${file.path}`, {
        content: file.content,
        sha256: file.sha256,
        size: file.size,
      });
    }
    return Promise.resolve({ published: true });
  }

  retireRelease(build: string): Promise<boolean> {
    if (this.active?.build === build) {
      this.active = null;
      return Promise.resolve(true);
    }
    return Promise.resolve(false);
  }

  setMachineRing(_hostname: string, ring: AgentRing): Promise<boolean> {
    this.ring = ring;
    return Promise.resolve(true);
  }
}

function fileInput(
  path: string,
  body: string
): { path: string; sha256: string; contentBase64: string } {
  const content = Buffer.from(body);
  return {
    path,
    sha256: createHash('sha256').update(content).digest('hex'),
    contentBase64: content.toString('base64'),
  };
}

const SOURCE_SHA = '0123456789abcdef0123456789abcdef01234567';
const { privateKey: testPrivateKey, publicKey: testPublicKey } = generateKeyPairSync('rsa', {
  modulusLength: 2048,
});
const { privateKey: otherPrivateKey, publicKey: otherPublicKey } = generateKeyPairSync('rsa', {
  modulusLength: 2048,
});

function signRelease(
  files: { path: string; sha256: string }[],
  privateKey: KeyObject = testPrivateKey
): string {
  const canonical = buildAgentReleaseCanonicalText({
    ring: 'canary',
    build: computeAgentBuild(files),
    sourceSha: SOURCE_SHA,
    files,
  });
  return sign('sha256', Buffer.from(canonical, 'utf8'), privateKey).toString('base64');
}

function fixtureBundle(files: { path: string; sha256: string; contentBase64: string }[]): {
  path: string;
  url: string;
  sha256: string;
  size: number;
  fileCount: number;
  content: Buffer;
} {
  const content = buildStoredZip(
    files.map((file) => ({
      relativePath: file.path,
      body: Buffer.from(file.contentBase64, 'base64'),
    }))
  );
  const build = computeAgentBuild(files);
  return {
    path: AGENT_RELEASE_BUNDLE_PATH,
    url: buildAgentReleaseBundleUrl(build),
    sha256: createHash('sha256').update(content).digest('hex'),
    size: content.length,
    fileCount: files.length,
    content,
  };
}

function signBundleRelease(
  files: { path: string; sha256: string }[],
  bundle: { path: string; url: string; sha256: string; size: number },
  privateKey: KeyObject = testPrivateKey
): string {
  const canonical = buildAgentReleaseBundleCanonicalText({
    ring: 'canary',
    build: computeAgentBuild(files),
    sourceSha: SOURCE_SHA,
    files,
    bundle,
  });
  return sign('sha256', Buffer.from(canonical, 'utf8'), privateKey).toString('base64');
}

function fixtureFiles(): { path: string; sha256: string; contentBase64: string }[] {
  return [fileInput('lib/Alpha.psm1', 'alpha'), fileInput('scripts/Run.ps1', 'run')];
}

async function publishFixture(repository: FakeRepository): Promise<PublishedAgentRelease> {
  const files = fixtureFiles();
  const signature = signRelease(files);
  const result = await publishAgentRelease(
    { sourceSha: SOURCE_SHA, signature, files },
    repository,
    { publicKey: testPublicKey }
  );
  assert.ok(result.ok);
  return result.data;
}

let server: Server | undefined;
let baseUrl = '';

await describe('canary agent releases', { concurrency: false }, async () => {
  before(async () => {
    const { config, setConfigForTests } = await import('../src/config.js');
    setConfigForTests({ ...config, agentReleaseToken: 'release-token' });

    const { registerMachineDeliveryRoutes } = await import('../src/routes/machines/delivery.js');
    const app = express();
    app.use(express.json({ limit: '1mb' }));
    registerMachineDeliveryRoutes(app, { getCurrentEvaluationTime: () => new Date() });
    const port = await getAvailablePort();
    baseUrl = `http://127.0.0.1:${String(port)}`;
    server = app.listen(port);
    await new Promise<void>((resolve) => {
      server?.once('listening', () => {
        resolve();
      });
    });
  });

  after(async () => {
    await new Promise<void>((resolve, reject) => {
      if (!server) {
        resolve();
        return;
      }
      server.close((error) => {
        if (error) {
          reject(error);
          return;
        }
        resolve();
      });
    });
  });

  await test('a stable machine never sees a canary build', async () => {
    const repository = new FakeRepository();
    repository.ring = 'stable';
    await publishFixture(repository);

    const manifest = await getWindowsAgentManifest('pc-stable', {
      capabilityHeader: 'signed-release-v1',
      repository,
      onMachineSeen: noopSeen,
    });

    assert.ok(manifest.ok);
    assert.equal(manifest.data.ring, undefined);
    assert.equal(manifest.data.signature, undefined);
    assert.notEqual(manifest.data.build, repository.active?.build);
  });

  await test('a canary machine sees the active signed release', async () => {
    const repository = new FakeRepository();
    repository.ring = 'canary';
    const published = await publishFixture(repository);

    const manifest = await getWindowsAgentManifest('pc-canary', {
      capabilityHeader: 'signed-release-v1',
      repository,
      onMachineSeen: noopSeen,
    });

    assert.ok(manifest.ok);
    assert.equal(manifest.data.ring, 'canary');
    assert.equal(manifest.data.build, published.build);
    assert.equal(manifest.data.sourceSha, '0123456789abcdef0123456789abcdef01234567');
    assert.equal(manifest.data.signature, signRelease(fixtureFiles()));
    assert.deepEqual(
      manifest.data.files.map((file) => file.path),
      ['lib/Alpha.psm1', 'scripts/Run.ps1']
    );
  });

  await test('a canary machine that advertises bundle support gets the signed zip metadata', async () => {
    const repository = new FakeRepository();
    repository.ring = 'canary';
    const files = fixtureFiles();
    const bundle = fixtureBundle(files);
    const bundleSignature = signBundleRelease(files, bundle);
    const published = await publishAgentRelease(
      {
        sourceSha: SOURCE_SHA,
        signature: signRelease(files),
        bundleSignature,
        bundle,
        files,
      },
      repository,
      { publicKey: testPublicKey }
    );
    assert.ok(published.ok);

    const bundleManifest = await getWindowsAgentManifest('pc-canary', {
      capabilityHeader: 'signed-release-v1,agent-bundle-v1',
      repository,
      onMachineSeen: noopSeen,
    });
    assert.ok(bundleManifest.ok);
    assert.equal(bundleManifest.data.ring, 'canary');
    assert.equal(bundleManifest.data.signature, bundleSignature);
    assert.deepEqual(bundleManifest.data.bundle, {
      path: AGENT_RELEASE_BUNDLE_PATH,
      url: buildAgentReleaseBundleUrl(published.data.build),
      sha256: bundle.sha256,
      size: bundle.size,
      fileCount: files.length,
    });

    const legacyManifest = await getWindowsAgentManifest('pc-canary', {
      capabilityHeader: 'signed-release-v1',
      repository,
      onMachineSeen: noopSeen,
    });
    assert.ok(legacyManifest.ok);
    assert.equal(legacyManifest.data.bundle, undefined);
    assert.equal(legacyManifest.data.signature, signRelease(files));

    const served = await getWindowsAgentBundle('pc-canary', {
      build: published.data.build,
      capabilityHeader: 'signed-release-v1,agent-bundle-v1',
      repository,
      onMachineSeen: noopSeen,
    });
    assert.ok(served.ok);
    assert.equal(createHash('sha256').update(served.data.body).digest('hex'), bundle.sha256);
    assert.equal(served.data.size, bundle.size);

    const stale = await getWindowsAgentBundle('pc-canary', {
      build: 'f'.repeat(64),
      capabilityHeader: 'signed-release-v1,agent-bundle-v1',
      repository,
      onMachineSeen: noopSeen,
    });
    assert.equal(stale.ok, false);
    assert.equal(stale.error.code, 'CONFLICT');
  });

  await test('a bundle hash or signature that does not match is rejected at publish', async () => {
    const repository = new FakeRepository();
    const files = fixtureFiles();
    const bundle = fixtureBundle(files);
    const wrongHash = await publishAgentRelease(
      {
        sourceSha: SOURCE_SHA,
        signature: signRelease(files),
        bundleSignature: signBundleRelease(files, bundle),
        bundle: { ...bundle, sha256: 'f'.repeat(64) },
        files,
      },
      repository,
      { publicKey: testPublicKey }
    );
    assert.equal(wrongHash.ok, false);
    assert.equal(wrongHash.error.code, 'BAD_REQUEST');
    assert.match(wrongHash.error.message, /bundle sha256/);

    const badSignature = await publishAgentRelease(
      {
        sourceSha: SOURCE_SHA,
        signature: signRelease(files),
        bundleSignature: signBundleRelease(files, bundle, otherPrivateKey),
        bundle,
        files,
      },
      repository,
      { publicKey: testPublicKey }
    );
    assert.equal(badSignature.ok, false);
    assert.equal(badSignature.error.code, 'BAD_REQUEST');
    assert.match(badSignature.error.message, /bundle signature/);
    assert.equal(repository.active, null);
  });

  await test('the stable manifest advertises a reproducible bundle and the files endpoint keeps working', async () => {
    const repository = new FakeRepository();
    repository.ring = 'stable';
    const manifest = await getWindowsAgentManifest('pc-stable', {
      capabilityHeader: 'signed-release-v1,agent-bundle-v1',
      repository,
      onMachineSeen: noopSeen,
    });
    assert.ok(manifest.ok);
    assert.ok(manifest.data.bundle);
    assert.equal(manifest.data.bundle.path, AGENT_RELEASE_BUNDLE_PATH);
    assert.match(manifest.data.bundle.sha256, /^[0-9a-f]{64}$/);
    assert.ok(manifest.data.bundle.size > 0);

    const bundle = await getWindowsAgentBundle('pc-stable', {
      build: manifest.data.build,
      capabilityHeader: 'signed-release-v1,agent-bundle-v1',
      repository,
      onMachineSeen: noopSeen,
    });
    assert.ok(bundle.ok);
    assert.equal(bundle.data.sha256, manifest.data.bundle.sha256);
    assert.equal(bundle.data.size, manifest.data.bundle.size);
    assert.equal(bundle.data.body.subarray(0, 2).toString('utf8'), 'PK');

    const file = await getWindowsAgentFile('pc-stable', 'OpenPath.ps1', {
      build: manifest.data.build,
      repository,
      onMachineSeen: noopSeen,
    });
    assert.ok(file.ok);
    assert.ok(file.data.body.length > 0);
  });

  await test('a canary machine without an active release gets stable', async () => {
    const repository = new FakeRepository();
    repository.ring = 'canary';

    const manifest = await getWindowsAgentManifest('pc-canary', {
      capabilityHeader: 'signed-release-v1',
      repository,
      onMachineSeen: noopSeen,
    });

    assert.ok(manifest.ok);
    assert.equal(manifest.data.ring, undefined);
  });

  await test('an agent without the capability header stays on stable', async () => {
    const repository = new FakeRepository();
    repository.ring = 'canary';
    await publishFixture(repository);

    const manifest = await getWindowsAgentManifest('pc-canary', {
      repository,
      onMachineSeen: noopSeen,
    });

    assert.ok(manifest.ok);
    assert.equal(manifest.data.ring, undefined);
  });

  await test('a bad publish token is rejected before any release is read', async () => {
    const response = await fetch(`${baseUrl}/api/agent/windows/releases`, {
      method: 'POST',
      headers: { 'Content-Type': 'application/json', 'x-openpath-release-token': 'wrong' },
      body: JSON.stringify({ sourceSha: 'a'.repeat(40), signature: 'x', files: [] }),
    });

    assert.equal(response.status, 403);
    assert.deepEqual(await response.json(), { success: false, error: 'Invalid release token' });
  });

  await test('the stable release endpoint reports the build stable machines are served', async () => {
    const repository = new FakeRepository();
    repository.ring = 'stable';
    const manifest = await getWindowsAgentManifest('pc-stable', {
      repository,
      onMachineSeen: noopSeen,
    });
    assert.ok(manifest.ok);

    const response = await fetch(`${baseUrl}/api/agent/windows/releases/stable`, {
      headers: { 'x-openpath-release-token': 'release-token' },
    });

    assert.equal(response.status, 200);
    assert.equal(response.headers.get('cache-control'), 'no-store, max-age=0');
    assert.deepEqual(await response.json(), {
      success: true,
      release: {
        build: manifest.data.build,
        ring: 'stable',
        version: manifest.data.version,
        fileCount: manifest.data.files.length,
      },
    });
  });

  await test('the stable release endpoint needs the release token', async () => {
    const missing = await fetch(`${baseUrl}/api/agent/windows/releases/stable`);
    assert.equal(missing.status, 403);

    const wrong = await fetch(`${baseUrl}/api/agent/windows/releases/stable`, {
      headers: { 'x-openpath-release-token': 'wrong' },
    });
    assert.equal(wrong.status, 403);
    assert.deepEqual(await wrong.json(), { success: false, error: 'Invalid release token' });
  });

  await test('a missing publish token is rejected', async () => {
    const response = await fetch(`${baseUrl}/api/agent/windows/releases`, {
      method: 'POST',
      headers: { 'Content-Type': 'application/json' },
      body: JSON.stringify({ sourceSha: 'a'.repeat(40), signature: 'x', files: [] }),
    });

    assert.equal(response.status, 403);
  });

  await test('a file hash mismatch at publish is rejected', async () => {
    const repository = new FakeRepository();
    const result = await publishAgentRelease(
      {
        sourceSha: '0123456789abcdef0123456789abcdef01234567',
        signature: 'test-signature',
        files: [
          {
            path: 'lib/Alpha.psm1',
            sha256: 'f'.repeat(64),
            contentBase64: Buffer.from('alpha').toString('base64'),
          },
        ],
      },
      repository,
      { publicKey: testPublicKey }
    );

    assert.equal(result.ok, false);
    assert.equal(result.error.code, 'BAD_REQUEST');
    assert.match(result.error.message, /sha256 mismatch/);
    assert.equal(repository.active, null);
  });

  await test('a signature that does not verify is rejected at publish', async () => {
    const repository = new FakeRepository();
    const files = fixtureFiles();
    const result = await publishAgentRelease(
      { sourceSha: SOURCE_SHA, signature: signRelease(files), files },
      repository,
      { publicKey: otherPublicKey }
    );

    assert.equal(result.ok, false);
    assert.equal(result.error.code, 'BAD_REQUEST');
    assert.match(result.error.message, /signature/);
    assert.equal(repository.active, null);
  });

  await test('a signature signed over another file set is rejected at publish', async () => {
    const repository = new FakeRepository();
    const files = fixtureFiles();
    const tampered = [
      fileInput('lib/Alpha.psm1', 'alpha-changed'),
      fileInput('scripts/Run.ps1', 'run'),
    ];
    const result = await publishAgentRelease(
      { sourceSha: SOURCE_SHA, signature: signRelease(files), files: tampered },
      repository,
      { publicKey: testPublicKey }
    );

    assert.equal(result.ok, false);
    assert.equal(repository.active, null);
  });

  await test('a base64-encoded-twice signature is rejected at publish', async () => {
    const repository = new FakeRepository();
    const files = fixtureFiles();
    const doubleEncoded = Buffer.from(signRelease(files), 'utf8').toString('base64');
    const result = await publishAgentRelease(
      { sourceSha: SOURCE_SHA, signature: doubleEncoded, files },
      repository,
      { publicKey: testPublicKey }
    );

    assert.equal(result.ok, false);
    assert.equal(result.error.code, 'BAD_REQUEST');
    assert.equal(repository.active, null);
  });

  await test('a publish without a usable public key is refused as unavailable', async () => {
    const repository = new FakeRepository();
    const files = fixtureFiles();
    const result = await publishAgentRelease(
      { sourceSha: SOURCE_SHA, signature: signRelease(files), files },
      repository,
      { publicKey: null }
    );

    assert.equal(result.ok, false);
    assert.equal(result.error.code, 'UNAVAILABLE');
    assert.equal(repository.active, null);
  });

  await test('the shipped public key verifies nothing signed by a test key', async () => {
    const repository = new FakeRepository();
    const files = fixtureFiles();
    const result = await publishAgentRelease(
      { sourceSha: SOURCE_SHA, signature: signRelease(files), files },
      repository
    );

    assert.equal(result.ok, false);
    assert.equal(result.error.code, 'BAD_REQUEST');
  });

  await test('the canary ring hostnames are listed lower-cased', async () => {
    const repository = new FakeRepository();
    repository.ring = 'canary';
    assert.deepEqual(await listAgentRingHostnames('canary', repository), ['pc-canary']);
    assert.deepEqual(await listAgentRingHostnames('stable', repository), []);
  });

  await test('retiring the active release returns its machines to stable', async () => {
    const repository = new FakeRepository();
    repository.ring = 'canary';
    const published = await publishFixture(repository);

    const retired = await retireAgentRelease(published.build, repository);
    assert.ok(retired.ok);

    const manifest = await getWindowsAgentManifest('pc-canary', {
      capabilityHeader: 'signed-release-v1',
      repository,
      onMachineSeen: noopSeen,
    });
    assert.ok(manifest.ok);
    assert.equal(manifest.data.ring, undefined);
  });

  await test('an old build during a download is a conflict and maps to 409', async () => {
    const repository = new FakeRepository();
    repository.ring = 'canary';
    const published = await publishFixture(repository);

    const result = await getWindowsAgentFile('pc-canary', 'lib/Alpha.psm1', {
      build: 'f'.repeat(64),
      capabilityHeader: 'signed-release-v1',
      repository,
      onMachineSeen: noopSeen,
    });

    assert.equal(result.ok, false);
    assert.equal(result.error.code, 'CONFLICT');
    const status = { code: 0 };
    sendMachineServiceError(
      {
        status(code: number): { json: () => void } {
          status.code = code;
          return { json: (): void => undefined };
        },
      } as never,
      result.error
    );
    assert.equal(status.code, 409);

    const pinned = await getWindowsAgentFile('pc-canary', 'lib/Alpha.psm1', {
      build: published.build,
      capabilityHeader: 'signed-release-v1',
      repository,
      onMachineSeen: noopSeen,
    });
    assert.ok(pinned.ok);
    assert.equal(pinned.data.body.toString('utf8'), 'alpha');
  });

  await test('a file request for the stable build is served from the local package', async () => {
    const repository = new FakeRepository();
    repository.ring = 'stable';
    const stable = await getWindowsAgentManifest('pc-stable', {
      repository,
      onMachineSeen: noopSeen,
    });
    assert.ok(stable.ok);

    const result = await getWindowsAgentFile('pc-stable', 'OpenPath.ps1', {
      build: stable.data.build,
      repository,
      onMachineSeen: noopSeen,
    });

    assert.ok(result.ok);
    assert.ok(result.data.body.length > 0);
  });

  await test('release validation rejects every malformed input branch', () => {
    const validFile = fileInput('lib/Alpha.psm1', 'alpha');
    const validBundle = fixtureBundle([validFile]);
    const cases: {
      input: Parameters<typeof validateAgentReleaseInput>[0];
      message: RegExp;
    }[] = [
      {
        input: { sourceSha: 'not-a-commit', signature: 'sig', files: [validFile] },
        message: /sourceSha/,
      },
      {
        input: { sourceSha: SOURCE_SHA, signature: '   ', files: [validFile] },
        message: /signature/,
      },
      {
        input: { sourceSha: SOURCE_SHA, signature: 'sig', files: [] },
        message: /files/,
      },
      {
        input: {
          sourceSha: SOURCE_SHA,
          signature: 'sig',
          files: [{ ...validFile, path: '../escape' }],
        },
        message: /unsafe release path/,
      },
      {
        input: {
          sourceSha: SOURCE_SHA,
          signature: 'sig',
          files: [{ ...validFile, path: '/absolute' }],
        },
        message: /unsafe release path/,
      },
      {
        input: {
          sourceSha: SOURCE_SHA,
          signature: 'sig',
          files: [{ ...validFile, path: 'lib//nested' }],
        },
        message: /unsafe release path/,
      },
      {
        input: {
          sourceSha: SOURCE_SHA,
          signature: 'sig',
          files: [validFile, { ...validFile }],
        },
        message: /duplicate release path/,
      },
      {
        input: {
          sourceSha: SOURCE_SHA,
          signature: 'sig',
          files: [{ ...validFile, sha256: 'zz' }],
        },
        message: /invalid sha256/,
      },
      {
        input: {
          sourceSha: SOURCE_SHA,
          signature: 'sig',
          files: [{ ...validFile, contentBase64: '' }],
        },
        message: /empty content/,
      },
      {
        input: {
          sourceSha: SOURCE_SHA,
          signature: 'sig',
          files: [validFile],
          build: 'not-hex',
        },
        message: /invalid build fingerprint/,
      },
      {
        input: {
          sourceSha: SOURCE_SHA,
          signature: 'sig',
          files: [validFile],
          build: 'f'.repeat(64),
        },
        message: /declared build does not match/,
      },
      {
        input: {
          sourceSha: SOURCE_SHA,
          signature: 'sig',
          files: [validFile],
          bundle: { sha256: 'zz', size: 10 },
        },
        message: /invalid bundle sha256/,
      },
      {
        input: {
          sourceSha: SOURCE_SHA,
          signature: 'sig',
          files: [validFile],
          bundle: { sha256: 'f'.repeat(64), size: 10 },
        },
        message: /bundle sha256 does not match/,
      },
      {
        input: {
          sourceSha: SOURCE_SHA,
          signature: 'sig',
          files: [validFile],
          bundle: { ...validBundle, path: '/elsewhere' },
        },
        message: /invalid bundle path/,
      },
      {
        input: {
          sourceSha: SOURCE_SHA,
          signature: 'sig',
          files: [validFile],
          bundle: { ...validBundle, url: '/elsewhere' },
        },
        message: /invalid bundle url/,
      },
      {
        input: {
          sourceSha: SOURCE_SHA,
          signature: 'sig',
          files: [validFile],
          bundle: { ...validBundle, fileCount: 2 },
        },
        message: /bundle fileCount/,
      },
      {
        input: {
          sourceSha: SOURCE_SHA,
          signature: 'sig',
          files: [validFile],
          bundle: { ...validBundle, size: validBundle.size + 1 },
        },
        message: /bundle size does not match/,
      },
    ];

    for (const { input, message } of cases) {
      const result = validateAgentReleaseInput(input);
      assert.equal(result.ok, false);
      assert.match(result.error.message, message);
    }
  });

  await test('release and ring helpers report unknown builds and machines', async () => {
    const repository = new FakeRepository();
    repository.ring = 'canary';
    const published = await publishFixture(repository);

    const active = await getActiveAgentRelease('canary', repository);
    assert.ok(active);
    assert.equal(active.build, published.build);
    assert.equal(typeof active.publishedAt, 'string');

    const conflict = await publishAgentRelease(
      {
        sourceSha: SOURCE_SHA,
        signature: signRelease(fixtureFiles()),
        ifNoneActive: true,
        files: fixtureFiles(),
      },
      repository,
      { publicKey: testPublicKey }
    );
    assert.equal(conflict.ok, false);
    assert.equal(conflict.error.code, 'CONFLICT');

    const file = await getAgentReleaseFile(
      published.build.toUpperCase(),
      'lib/Alpha.psm1',
      repository
    );
    assert.ok(file.ok);
    assert.equal(file.data.content.toString('utf8'), 'alpha');

    const missingFile = await getAgentReleaseFile(published.build, 'missing.ps1', repository);
    assert.equal(missingFile.ok, false);
    assert.equal(missingFile.error.code, 'NOT_FOUND');

    const invalidBuild = await retireAgentRelease('not-a-build', repository);
    assert.equal(invalidBuild.ok, false);

    const missingBuild = await retireAgentRelease('f'.repeat(64), repository);
    assert.equal(missingBuild.ok, false);
    assert.equal(missingBuild.error.code, 'NOT_FOUND');

    const updated = await setMachineAgentRing('  PC-Canary  ', 'canary', repository);
    assert.ok(updated.ok);
    assert.deepEqual(updated.data, { hostname: 'pc-canary', ring: 'canary' });

    const blankHostname = await setMachineAgentRing('   ', 'canary', repository);
    assert.equal(blankHostname.ok, false);

    const badRing = await setMachineAgentRing('pc-canary', 'beta', repository);
    assert.equal(badRing.ok, false);

    repository.setMachineRing = (): Promise<boolean> => Promise.resolve(false);
    const unknownMachine = await setMachineAgentRing('pc-ghost', 'stable', repository);
    assert.equal(unknownMachine.ok, false);
    assert.equal(unknownMachine.error.code, 'NOT_FOUND');
  });

  await describe('active canary Firefox extension', async () => {
    const extensionId = 'openpath-block-monitor@openpath';
    const metadataPath = 'browser-extension/firefox-release/metadata.json';
    const xpiPath = 'browser-extension/firefox-release/openpath-firefox-extension.xpi';
    const xpi = Buffer.from([0x50, 0x4b, 0x03, 0x04, 0x00, 0xff]);

    async function publish(entries: Record<string, string | Buffer>): Promise<FakeRepository> {
      const repository = new FakeRepository();
      const files = Object.entries(entries).map(([path, body]) => {
        const content = Buffer.from(body);
        return {
          path,
          content,
          sha256: createHash('sha256').update(content).digest('hex'),
          size: content.length,
        };
      });
      await repository.publishRelease(
        { build: 'a'.repeat(64), ring: 'canary', sourceSha: SOURCE_SHA, signature: 'signature' },
        files,
        {
          content: Buffer.from('zip'),
          sha256: 'b'.repeat(64),
          size: 3,
          fileCount: 1,
          signature: null,
        }
      );
      return repository;
    }

    const metadata = JSON.stringify({ extensionId, version: '2.1.2.5' });

    await test('returns the exact signed bytes for the version of the active canary', async () => {
      const repository = await publish({ [metadataPath]: metadata, [xpiPath]: xpi });
      assert.deepEqual(await getActiveCanaryFirefoxXpi('2.1.2.5', extensionId, repository), xpi);
    });

    await test('returns nothing for another version', async () => {
      const repository = await publish({ [metadataPath]: metadata, [xpiPath]: xpi });
      assert.equal(await getActiveCanaryFirefoxXpi('2.1.2.6', extensionId, repository), null);
    });

    await test('returns nothing without an active canary', async () => {
      const repository = await publish({ [metadataPath]: metadata, [xpiPath]: xpi });
      await repository.retireRelease('a'.repeat(64));
      assert.equal(await getActiveCanaryFirefoxXpi('2.1.2.5', extensionId, repository), null);
    });

    for (const [name, entries] of [
      ['the XPI is missing', { [metadataPath]: metadata }],
      ['the metadata is missing', { [xpiPath]: xpi }],
      ['the metadata is not JSON', { [metadataPath]: '{', [xpiPath]: xpi }],
      ['the metadata is null', { [metadataPath]: 'null', [xpiPath]: xpi }],
      [
        'the extension id differs',
        {
          [metadataPath]: JSON.stringify({ extensionId: 'x@y', version: '2.1.2.5' }),
          [xpiPath]: xpi,
        },
      ],
    ] as [string, Record<string, string | Buffer>][]) {
      await test(`returns nothing when ${name}`, async () => {
        const repository = await publish(entries);
        assert.equal(await getActiveCanaryFirefoxXpi('2.1.2.5', extensionId, repository), null);
      });
    }
  });
});
