import assert from 'node:assert/strict';
import { execFileSync, spawnSync } from 'node:child_process';
import { createHash } from 'node:crypto';
import {
  appendFileSync,
  copyFileSync,
  existsSync,
  mkdirSync,
  mkdtempSync,
  readFileSync,
  rmSync,
  writeFileSync,
} from 'node:fs';
import { tmpdir } from 'node:os';
import path from 'node:path';
import { test } from 'node:test';
import { fileURLToPath } from 'node:url';

import { readAction } from '../../../tests/repo-config/helpers/workflow-yaml.mjs';
import {
  resolveAgentServicePrebuilt,
  resolveNativeHostPrebuilt,
} from '../scripts/build-payload-manifest.mjs';
import { computeNativeHostSourceSha256 } from '../scripts/native-host-source-hash.mjs';
import { computeOpenpathdSourceSha256 } from '../scripts/openpathd-source-hash.mjs';

const projectRoot = path.resolve(path.dirname(fileURLToPath(import.meta.url)), '../../..');
const scriptsDir = path.join(projectRoot, 'windows', 'offline-installer', 'scripts');

const OPENPATHD_CRATES = ['openpath-core', 'openpath-dns-forwarder', 'openpathd'];

function sha256(bytes) {
  return createHash('sha256').update(bytes).digest('hex');
}

function writeFixtureFile(root, relativePath, content) {
  const absolutePath = path.join(root, relativePath);
  mkdirSync(path.dirname(absolutePath), { recursive: true });
  writeFileSync(absolutePath, content);
}

function withRepo(run) {
  const root = mkdtempSync(path.join(tmpdir(), 'openpath-openpathd-prebuilt-'));
  writeFixtureFile(root, 'VERSION', '4.2.1\n');
  writeFixtureFile(root, 'rust/Cargo.toml', '[workspace]\n');
  writeFixtureFile(root, 'rust/Cargo.lock', 'version = 4\n');
  writeFixtureFile(root, 'rust/.cargo/config.toml', '[target.x86_64-pc-windows-msvc]\n');
  for (const crate of [...OPENPATHD_CRATES, 'openpath-native-host']) {
    writeFixtureFile(root, `rust/crates/${crate}/src/lib.rs`, `// ${crate}\n`);
  }
  try {
    run({ root });
  } finally {
    rmSync(root, { recursive: true, force: true });
  }
}

const AGENT_EXECUTABLE = 'windows/agent/prebuilt/openpathd.exe';
const AGENT_METADATA = 'windows/agent/prebuilt/openpathd.prebuilt.json';

function writeAgentPrebuilt(root, overrides = {}) {
  const executable = Buffer.from('MZ-openpathd');
  writeFixtureFile(root, AGENT_EXECUTABLE, executable);
  writeFixtureFile(
    root,
    AGENT_METADATA,
    JSON.stringify({
      schemaVersion: 1,
      sourceSha256: computeOpenpathdSourceSha256(root),
      executableSha256: sha256(executable),
      version: '4.2.1',
      ...overrides,
    })
  );
  return executable;
}

test('the openpathd hash tracks its three crates and not the native host', () => {
  withRepo(({ root }) => {
    let previous = computeOpenpathdSourceSha256(root);
    assert.match(previous, /^[0-9a-f]{64}$/);

    for (const crate of OPENPATHD_CRATES) {
      appendFileSync(path.join(root, 'rust', 'crates', crate, 'src', 'lib.rs'), '// changed\n');
      const next = computeOpenpathdSourceSha256(root);
      assert.notEqual(next, previous, `a change in ${crate} must change the openpathd hash`);
      previous = next;
    }

    const nativeHost = computeNativeHostSourceSha256(root);
    appendFileSync(
      path.join(root, 'rust', 'crates', 'openpath-native-host', 'src', 'lib.rs'),
      '// changed\n'
    );
    writeFixtureFile(root, 'rust/crates/openpathd/tests/agent.rs', 'fn test_only() {}\n');
    assert.equal(computeOpenpathdSourceSha256(root), previous);
    assert.notEqual(computeNativeHostSourceSha256(root), nativeHost);

    rmSync(path.join(root, 'rust', 'crates', 'openpath-dns-forwarder'), { recursive: true });
    assert.equal(computeOpenpathdSourceSha256(root), '', 'a missing crate must not hash');
  });
});

test('the openpathd hash CLI prints the same fields as the native host one', () => {
  withRepo(({ root }) => {
    const script = path.join(scriptsDir, 'openpathd-source-hash.mjs');
    const run = (...args) =>
      execFileSync(process.execPath, [script, '--repo-root', root, ...args], { encoding: 'utf8' });

    assert.deepEqual(JSON.parse(run()), {
      sourceSha256: computeOpenpathdSourceSha256(root),
      version: '4.2.1',
    });
    assert.equal(run('--field', 'version'), '4.2.1\n');
  });
});

test('every local crate that openpathd builds from is part of its hash', () => {
  const pending = ['openpathd'];
  const crates = new Set();
  while (pending.length > 0) {
    const crate = pending.pop();
    if (crates.has(crate)) continue;
    crates.add(crate);
    const manifest = readFileSync(
      path.join(projectRoot, 'rust', 'crates', crate, 'Cargo.toml'),
      'utf8'
    );
    pending.push(...[...manifest.matchAll(/path = "\.\.\/([^"]+)"/gu)].map((match) => match[1]));
  }
  assert.deepEqual([...crates].sort(), OPENPATHD_CRATES);
});

// Downstream image builds copy this one script, so it must run on its own.
test('the native host hash script has no sibling imports', () => {
  withRepo(({ root }) => {
    const alone = mkdtempSync(path.join(tmpdir(), 'openpath-native-host-hash-'));
    try {
      const script = path.join(alone, 'native-host-source-hash.mjs');
      copyFileSync(path.join(scriptsDir, 'native-host-source-hash.mjs'), script);
      const output = execFileSync(
        process.execPath,
        [script, '--repo-root', root, '--field', 'sourceSha256'],
        { encoding: 'utf8' }
      );
      assert.equal(output, `${computeNativeHostSourceSha256(root)}\n`);
    } finally {
      rmSync(alone, { recursive: true, force: true });
    }
  });
});

test('resolveAgentServicePrebuilt validates the openpathd pair and fails closed', () => {
  withRepo(({ root }) => {
    assert.deepEqual(resolveAgentServicePrebuilt(root), {
      agentServicePrebuilt: false,
      agentServicePrebuiltSourceSha256: '',
    });

    const executable = writeAgentPrebuilt(root);
    assert.deepEqual(resolveAgentServicePrebuilt(root), {
      agentServicePrebuilt: true,
      agentServicePrebuiltSourceSha256: computeOpenpathdSourceSha256(root),
      agentServicePrebuiltExecutableSha256: sha256(executable),
      agentServicePrebuiltVersion: '4.2.1',
    });

    const failure = (pattern) => {
      const result = resolveAgentServicePrebuilt(root);
      assert.equal(result.agentServicePrebuilt, false);
      assert.match(result.error, pattern);
    };

    writeFixtureFile(root, AGENT_EXECUTABLE, 'tampered');
    failure(/agent service sha256 .* does not match its metadata/u);

    writeAgentPrebuilt(root, { sourceSha256: computeNativeHostSourceSha256(root) });
    failure(/agent service source .* does not match current source/u);

    writeAgentPrebuilt(root, { schemaVersion: 2 });
    failure(/agent service prebuilt metadata schemaVersion must be 1/u);

    writeFixtureFile(root, AGENT_METADATA, 'not json');
    failure(/unreadable agent service prebuilt metadata/u);

    rmSync(path.join(root, AGENT_METADATA));
    failure(/openpathd\.exe and openpathd\.prebuilt\.json must be staged together/u);

    writeAgentPrebuilt(root);
    rmSync(path.join(root, AGENT_EXECUTABLE));
    failure(/must be staged together/u);
  });
});

function buildPayloadManifest(root) {
  const payloads = {
    acrylic: 'payloads/acrylic/Acrylic-Portable.zip',
    firefox: 'payloads/firefox-esr/Firefox-Setup-esr.exe',
  };
  const pins = {};
  for (const [name, manifestPath] of Object.entries(payloads)) {
    writeFixtureFile(root, `payload-root/${manifestPath}`, name);
    pins[name] = { manifestPath, sha256: sha256(Buffer.from(name)) };
  }
  writeFixtureFile(root, 'pins.json', JSON.stringify(pins));
  writeFixtureFile(root, 'extension/firefox-release/metadata.json', '{}');
  writeFixtureFile(
    root,
    'extension/firefox-release/openpath-firefox-extension.xpi',
    'META-INF/mozilla.rsa'
  );
  mkdirSync(path.join(root, 'windows'), { recursive: true });
  writeFixtureFile(root, 'runtime/browser-policy-spec.json', '{}');

  const out = path.join(root, 'payload-manifest.json');
  rmSync(out, { force: true });
  const result = spawnSync(
    process.execPath,
    [
      path.join(scriptsDir, 'build-payload-manifest.mjs'),
      '--repo-root',
      root,
      '--payloads-dir',
      path.join(root, 'payload-root'),
      '--extension-build-dir',
      path.join(root, 'extension'),
      '--pins',
      path.join(root, 'pins.json'),
      '--out',
      out,
    ],
    { encoding: 'utf8' }
  );
  return {
    status: result.status,
    stderr: result.stderr,
    manifest: existsSync(out) ? JSON.parse(readFileSync(out, 'utf8')) : null,
  };
}

test('the payload manifest records the openpathd prebuilt and rejects a stale one', () => {
  withRepo(({ root }) => {
    const absent = buildPayloadManifest(root);
    assert.equal(absent.status, 0, absent.stderr);
    assert.equal(absent.manifest.agentServicePrebuilt, false);
    assert.ok(!('agentServicePrebuiltSourceSha256' in absent.manifest));

    const executable = writeAgentPrebuilt(root);
    const present = buildPayloadManifest(root);
    assert.equal(present.status, 0, present.stderr);
    assert.equal(present.manifest.agentServicePrebuilt, true);
    assert.equal(
      present.manifest.agentServicePrebuiltSourceSha256,
      computeOpenpathdSourceSha256(root)
    );
    assert.equal(present.manifest.agentServicePrebuiltExecutableSha256, sha256(executable));
    assert.equal(present.manifest.agentServicePrebuiltVersion, '4.2.1');
    assert.ok(
      present.manifest.payloads.some((entry) => entry.path === 'agent/prebuilt/openpathd.exe')
    );

    appendFileSync(path.join(root, 'rust', 'crates', 'openpathd', 'src', 'lib.rs'), '// newer\n');
    const stale = buildPayloadManifest(root);
    assert.equal(stale.status, 1);
    assert.match(stale.stderr, /agent service source .* does not match current source/u);
  });
});

// Runs the composite action's own metadata step, the one CI and self-hosted runners execute.
function runStageMetadataStep(root) {
  const action = readAction('.github/actions/build-rust-windows/action.yml');
  const step = action.runs.steps.find((entry) => entry.name === 'Stage prebuilt metadata');
  for (const script of ['native-host-source-hash.mjs', 'openpathd-source-hash.mjs']) {
    const target = path.join(root, 'windows', 'offline-installer', 'scripts', script);
    mkdirSync(path.dirname(target), { recursive: true });
    copyFileSync(path.join(scriptsDir, script), target);
  }
  return spawnSync('bash', ['-c', step.run], {
    cwd: root,
    encoding: 'utf8',
    env: { ...process.env, ...step.env },
  });
}

const NATIVE_HOST_EXECUTABLE = 'windows/native-host/prebuilt/OpenPath-NativeHost.exe';

test('the build action stages metadata that the validators accept for both executables', () => {
  withRepo(({ root }) => {
    writeFixtureFile(root, NATIVE_HOST_EXECUTABLE, 'MZ-native-host');
    writeFixtureFile(root, AGENT_EXECUTABLE, 'MZ-openpathd');

    const result = runStageMetadataStep(root);
    assert.equal(result.status, 0, result.stderr);
    assert.equal(resolveNativeHostPrebuilt(root).nativeHostPrebuilt, true);
    assert.equal(resolveAgentServicePrebuilt(root).agentServicePrebuilt, true);
  });
});

test('the build action fails when either executable is missing', () => {
  for (const present of [NATIVE_HOST_EXECUTABLE, AGENT_EXECUTABLE]) {
    withRepo(({ root }) => {
      writeFixtureFile(root, present, 'MZ');
      assert.notEqual(runStageMetadataStep(root).status, 0, `only ${present} was staged`);
    });
  }
});
