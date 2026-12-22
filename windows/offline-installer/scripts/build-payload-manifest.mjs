#!/usr/bin/env node
import { createHash } from 'node:crypto';
import { existsSync, mkdirSync, readdirSync, readFileSync, statSync, writeFileSync } from 'node:fs';
import { join, relative, resolve } from 'node:path';
import { fileURLToPath } from 'node:url';
import { computeNativeHostSourceSha256 } from './native-host-source-hash.mjs';
import { computeOpenpathdSourceSha256 } from './openpathd-source-hash.mjs';

const REQUIRED_REPO_PATHS = ['VERSION'];
const REQUIRED_EXTENSION_ARTIFACTS = [
  'firefox-release/openpath-firefox-extension.xpi',
  'firefox-release/metadata.json',
];
const REQUIRED_PAYLOAD_FILES = [
  'payloads/acrylic/Acrylic-Portable.zip',
  'payloads/firefox-esr/Firefox-Setup-esr.exe',
];
const TRAY_SOURCE_RELATIVE_PATH = ['windows', 'tray', 'OpenPathTray.cs'];
const NATIVE_HOST_SIGNED_DIRECTORY = ['windows', 'native-host', 'signed'];
const NATIVE_HOST_SIGNED_EXECUTABLE = 'OpenPath-NativeHost.exe';
const NATIVE_HOST_SIGNED_METADATA = 'OpenPath-NativeHost.signing.json';

function sha256File(path) {
  return createHash('sha256').update(readFileSync(path)).digest('hex');
}

// Phase 8: the offline template ships the prebuilt signed native host when the
// signing channel has produced it for the current Rust source. The staged pair
// must be internally consistent or the build fails instead of shipping a
// signed binary whose anchor hash belongs to a different source.
export function resolveNativeHostSigning(repoRoot) {
  const signedRoot = join(repoRoot, ...NATIVE_HOST_SIGNED_DIRECTORY);
  const executablePath = join(signedRoot, NATIVE_HOST_SIGNED_EXECUTABLE);
  const metadataPath = join(signedRoot, NATIVE_HOST_SIGNED_METADATA);
  const sourceSha256 = computeNativeHostSourceSha256(repoRoot);
  const result = { nativeHostSigned: false, nativeHostSourceSha256: sourceSha256 };
  if (!existsSync(executablePath) && !existsSync(metadataPath)) {
    return result;
  }
  if (!existsSync(executablePath) || !existsSync(metadataPath)) {
    return {
      ...result,
      error:
        'staged signed native host is incomplete: the executable and its signing metadata must be staged together',
    };
  }
  const executableSha256 = sha256File(executablePath);
  let metadata;
  try {
    metadata = JSON.parse(readFileSync(metadataPath, 'utf8'));
  } catch (error) {
    return { ...result, error: `unreadable native host signing metadata: ${error.message}` };
  }
  const metadataSource = String(metadata.sourceSha256 ?? '').toLowerCase();
  const metadataExecutable = String(metadata.executableSha256 ?? '').toLowerCase();
  if (metadataSource !== sourceSha256) {
    return {
      ...result,
      error: `staged signed native host was built from ${metadataSource || '<missing>'} but the current source is ${sourceSha256}`,
    };
  }
  if (metadataExecutable !== executableSha256) {
    return {
      ...result,
      error: `staged signed native host sha256 ${executableSha256} does not match its signing metadata ${metadataExecutable || '<missing>'}`,
    };
  }
  return {
    ...result,
    nativeHostSigned: true,
    nativeHostExecutableSha256: executableSha256,
    nativeHostSignerSubject: metadata.signerSubject ?? null,
    nativeHostSignerIssuer: metadata.signerIssuer ?? null,
    nativeHostTimestamped: metadata.timestamped === true,
  };
}

// One set of rules for every Rust executable staged with its prebuilt metadata:
// neither file is fine, anything inconsistent is an error.
function resolveRustPrebuilt(repoRoot, prebuilt) {
  const { keyPrefix, name, directory, baseName, computeSourceSha256 } = prebuilt;
  const executableName = `${baseName}.exe`;
  const metadataName = `${baseName}.prebuilt.json`;
  const executablePath = join(repoRoot, ...directory, executableName);
  const metadataPath = join(repoRoot, ...directory, metadataName);
  const failed = (error) => ({ [keyPrefix]: false, error });
  if (!existsSync(executablePath) && !existsSync(metadataPath)) {
    return { [keyPrefix]: false, [`${keyPrefix}SourceSha256`]: '' };
  }
  if (!existsSync(executablePath) || !existsSync(metadataPath)) {
    return failed(
      `staged Rust prebuilt ${name} is incomplete: ${executableName} and ${metadataName} must be staged together`
    );
  }
  let metadata;
  try {
    metadata = JSON.parse(readFileSync(metadataPath, 'utf8'));
  } catch (error) {
    return failed(`unreadable ${name} prebuilt metadata: ${error.message}`);
  }
  const executableSha256 = sha256File(executablePath);
  const metadataExecutable = String(metadata.executableSha256 ?? '').toLowerCase();
  const metadataSource = String(metadata.sourceSha256 ?? '').toLowerCase();
  const sourceSha256 = computeSourceSha256(repoRoot);
  if (metadata.schemaVersion !== 1) {
    return failed(`${name} prebuilt metadata schemaVersion must be 1`);
  }
  if (!metadataSource || (sourceSha256 && metadataSource !== sourceSha256)) {
    return failed(
      `staged Rust prebuilt ${name} source ${metadataSource || '<missing>'} does not match current source ${sourceSha256}`
    );
  }
  if (metadataExecutable !== executableSha256) {
    return failed(
      `staged Rust prebuilt ${name} sha256 ${executableSha256} does not match its metadata ${metadataExecutable || '<missing>'}`
    );
  }
  return {
    [keyPrefix]: true,
    [`${keyPrefix}SourceSha256`]: metadataSource,
    [`${keyPrefix}ExecutableSha256`]: executableSha256,
    [`${keyPrefix}Version`]: String(metadata.version ?? ''),
  };
}

export function resolveNativeHostPrebuilt(repoRoot) {
  return resolveRustPrebuilt(repoRoot, {
    keyPrefix: 'nativeHostPrebuilt',
    name: 'native host',
    directory: ['windows', 'native-host', 'prebuilt'],
    baseName: 'OpenPath-NativeHost',
    computeSourceSha256: computeNativeHostSourceSha256,
  });
}

export function resolveAgentServicePrebuilt(repoRoot) {
  return resolveRustPrebuilt(repoRoot, {
    keyPrefix: 'agentServicePrebuilt',
    name: 'agent service',
    directory: ['windows', 'agent', 'prebuilt'],
    baseName: 'openpathd',
    computeSourceSha256: computeOpenpathdSourceSha256,
  });
}

function listFilesRecursive(root, excludedPaths = new Set()) {
  const entries = [];
  if (!existsSync(root)) {
    return entries;
  }
  for (const entry of readdirSync(root, { withFileTypes: true })) {
    const fullPath = join(root, entry.name);
    if (excludedPaths.has(fullPath)) continue;
    if (entry.isDirectory()) {
      entries.push(...listFilesRecursive(fullPath, excludedPaths));
    } else if (entry.isFile()) {
      entries.push(fullPath);
    }
  }
  return entries;
}

function toManifestEntry(absolutePath, packageRoot, origin, packagePrefix = '') {
  const relativePath = relative(packageRoot, absolutePath).split('\\').join('/');
  const packagePath = packagePrefix ? `${packagePrefix}/${relativePath}` : relativePath;
  const stats = statSync(absolutePath);
  return {
    path: packagePath,
    size: stats.size,
    sha256: sha256File(absolutePath),
    origin,
  };
}

function fail(message) {
  console.error(`FAIL: ${message}`);
  process.exit(1);
}

function parseArgs(argv) {
  const args = {};
  for (let index = 2; index < argv.length; index += 1) {
    const arg = argv[index];
    if (!arg.startsWith('--')) continue;
    const key = arg.slice(2);
    const value = argv[index + 1];
    args[key] = value;
    index += 1;
  }
  return args;
}

function main() {
  const args = parseArgs(process.argv);

  const repoRoot = resolve(args['repo-root'] ?? '.');
  // The pin paths intentionally include the `payloads/` prefix because that
  // is also the path used inside the NSIS package. Resolve them from the
  // offline-installer build root, not from build/payloads/, or a clean build
  // would look for build/payloads/payloads/<file>.
  const payloadsDir = args['payloads-dir']
    ? resolve(args['payloads-dir'])
    : join(repoRoot, 'windows', 'offline-installer', 'build');
  const extensionBuildDir =
    args['extension-build-dir'] ?? join(repoRoot, 'firefox-extension', 'build');
  const outputPath = args['out']
    ? resolve(args['out'])
    : join(repoRoot, 'windows', 'offline-installer', 'build', 'payload-manifest.json');

  if (!existsSync(repoRoot)) {
    fail(`repo root not found: ${repoRoot}`);
  }

  const errors = [];
  const entries = [];

  for (const requiredPath of REQUIRED_REPO_PATHS) {
    const fullPath = join(repoRoot, requiredPath);
    if (!existsSync(fullPath)) {
      errors.push(`missing required file: ${requiredPath}`);
      continue;
    }
    entries.push(toManifestEntry(fullPath, repoRoot, 'repo'));
  }

  for (const tree of ['windows', 'runtime']) {
    const treeRoot = join(repoRoot, tree);
    if (!existsSync(treeRoot)) {
      errors.push(`missing required source tree: ${tree}/`);
      continue;
    }
    const excludedPaths =
      tree === 'windows'
        ? new Set([
            join(treeRoot, 'offline-installer', 'build'),
            join(treeRoot, 'tests'),
            join(treeRoot, 'offline-installer', 'tests'),
          ])
        : undefined;
    const packagePrefix = tree === 'runtime' ? 'runtime' : '';
    for (const filePath of listFilesRecursive(treeRoot, excludedPaths)) {
      entries.push(toManifestEntry(filePath, treeRoot, `repo:${tree}`, packagePrefix));
    }
  }

  for (const artifact of REQUIRED_EXTENSION_ARTIFACTS) {
    const fullPath = join(extensionBuildDir, artifact);
    if (!existsSync(fullPath)) {
      errors.push(`missing extension artifact: ${artifact} (build the firefox extension first)`);
      continue;
    }
    if (artifact.endsWith('.xpi')) {
      const xpiBytes = readFileSync(fullPath);
      const signatureOffset = xpiBytes.indexOf(Buffer.from('META-INF/mozilla.rsa'));
      if (signatureOffset === -1) {
        errors.push(`${artifact} is not AMO-signed (META-INF/mozilla.rsa absent)`);
        continue;
      }
    }
    entries.push(toManifestEntry(fullPath, extensionBuildDir, 'build'));
  }

  let pins = {};
  const pinsPath = args['pins']
    ? resolve(args['pins'])
    : join(repoRoot, 'windows', 'offline-installer', 'payload-pins.json');
  try {
    pins = JSON.parse(readFileSync(pinsPath, 'utf8'));
  } catch (error) {
    fail(`unreadable payload pins (${pinsPath}): ${error.message}`);
  }

  const pinnedPaths = new Set(Object.values(pins).map((pin) => pin.manifestPath));
  for (const requiredPayload of REQUIRED_PAYLOAD_FILES) {
    if (!pinnedPaths.has(requiredPayload)) {
      errors.push(`missing pin definition for required payload: ${requiredPayload}`);
    }
  }

  for (const [pinName, pin] of Object.entries(pins)) {
    const payloadPath = join(payloadsDir, pin.manifestPath);
    if (!existsSync(payloadPath)) {
      errors.push(`missing pinned payload ${pinName}: ${pin.manifestPath}`);
      continue;
    }
    const actualHash = sha256File(payloadPath);
    if (actualHash !== String(pin.sha256).toLowerCase()) {
      errors.push(
        `sha256 mismatch for pinned payload ${pinName}: expected ${pin.sha256}, got ${actualHash}`
      );
      continue;
    }
    const entry = toManifestEntry(payloadPath, payloadsDir, `pinned:${pinName}`);
    entry.path = pin.manifestPath;
    entry.version = pin.version ?? null;
    entries.push(entry);
  }

  if (errors.length > 0) {
    console.error('Offline installer payload inventory incomplete:');
    for (const error of errors) {
      console.error(`  - ${error}`);
    }
    process.exit(1);
  }

  entries.sort((left, right) => left.path.localeCompare(right.path));

  const nativeHostSigning = resolveNativeHostSigning(repoRoot);
  if (nativeHostSigning.error) {
    errors.push(nativeHostSigning.error);
  }
  const nativeHostPrebuilt = resolveNativeHostPrebuilt(repoRoot);
  if (nativeHostPrebuilt.error) {
    errors.push(nativeHostPrebuilt.error);
  }
  const agentServicePrebuilt = resolveAgentServicePrebuilt(repoRoot);
  if (agentServicePrebuilt.error) {
    errors.push(agentServicePrebuilt.error);
  }
  if (errors.length > 0) {
    console.error('Offline installer payload inventory incomplete:');
    for (const error of errors) {
      console.error(`  - ${error}`);
    }
    process.exit(1);
  }

  const traySourcePath = join(repoRoot, ...TRAY_SOURCE_RELATIVE_PATH);
  const traySourceSha256 = existsSync(traySourcePath) ? sha256File(traySourcePath) : '';

  const manifest = {
    schemaVersion: 1,
    generatedFor: 'OpenPath-Windows-Setup-Template',
    traySourceSha256,
    // Phase 8: whether the prebuilt signed native host for the current source
    // travels in the payload, and the anchor metadata for it.
    nativeHostSigned: nativeHostSigning.nativeHostSigned,
    nativeHostSourceSha256: nativeHostSigning.nativeHostSourceSha256,
    nativeHostPrebuilt: nativeHostPrebuilt.nativeHostPrebuilt,
    ...(nativeHostPrebuilt.nativeHostPrebuilt
      ? {
          nativeHostPrebuiltSourceSha256: nativeHostPrebuilt.nativeHostPrebuiltSourceSha256,
          nativeHostPrebuiltExecutableSha256: nativeHostPrebuilt.nativeHostPrebuiltExecutableSha256,
          nativeHostPrebuiltVersion: nativeHostPrebuilt.nativeHostPrebuiltVersion,
        }
      : {}),
    agentServicePrebuilt: agentServicePrebuilt.agentServicePrebuilt,
    ...(agentServicePrebuilt.agentServicePrebuilt ? agentServicePrebuilt : {}),
    ...(nativeHostSigning.nativeHostSigned
      ? {
          nativeHostExecutableSha256: nativeHostSigning.nativeHostExecutableSha256,
          nativeHostSignerSubject: nativeHostSigning.nativeHostSignerSubject,
          nativeHostSignerIssuer: nativeHostSigning.nativeHostSignerIssuer,
          nativeHostTimestamped: nativeHostSigning.nativeHostTimestamped,
        }
      : {}),
    payloads: entries,
  };

  mkdirSync(resolve(outputPath, '..'), { recursive: true });
  writeFileSync(outputPath, `${JSON.stringify(manifest, null, 2)}\n`);
  console.log(`Wrote payload manifest with ${entries.length} entries to ${outputPath}`);
}

if (process.argv[1] && resolve(process.argv[1]) === fileURLToPath(import.meta.url)) {
  main();
}
