import { execFileSync } from 'node:child_process';
import {
  chmodSync,
  copyFileSync,
  existsSync,
  mkdirSync,
  renameSync,
  rmSync,
  writeFileSync,
} from 'node:fs';
import { homedir } from 'node:os';
import { dirname, join, resolve } from 'node:path';
import { fileURLToPath } from 'node:url';

const __filename = fileURLToPath(import.meta.url);
const __dirname = dirname(__filename);
const projectRoot = resolve(__dirname, '..');
const repoRoot = resolve(projectRoot, '..');

function executableName(): string {
  return process.platform === 'win32' ? 'openpath-native-host.exe' : 'openpath-native-host';
}

/**
 * Resolves the unified Rust native host binary. Uses a staged prebuilt
 * (OPENPATH_NATIVE_HOST_BIN or linux/build-rust) when available, otherwise
 * builds the cargo workspace release binary once.
 */
export function resolveNativeHostBinary(): string {
  const exe = executableName();
  const candidates = [
    process.env.OPENPATH_NATIVE_HOST_BIN
      ? resolve(repoRoot, process.env.OPENPATH_NATIVE_HOST_BIN)
      : '',
    join(repoRoot, 'linux', 'build-rust', exe),
    process.platform === 'win32'
      ? join(repoRoot, 'windows', 'native-host', 'prebuilt', 'OpenPath-NativeHost.exe')
      : '',
    process.platform === 'win32'
      ? join(repoRoot, 'rust', 'target', 'x86_64-pc-windows-msvc', 'release', exe)
      : '',
    join(repoRoot, 'rust', 'target', 'release', exe),
    join(repoRoot, 'rust', 'target', 'debug', exe),
  ].filter((candidate) => candidate.length > 0);

  for (const candidate of candidates) {
    if (existsSync(candidate)) {
      return candidate;
    }
  }

  const cargoCandidates = [
    process.env.CARGO,
    join(homedir(), '.cargo', 'bin', process.platform === 'win32' ? 'cargo.exe' : 'cargo'),
    'cargo',
  ];
  for (const cargo of cargoCandidates) {
    if (!cargo) {
      continue;
    }
    try {
      const rustRoot = join(repoRoot, 'rust');
      execFileSync(
        cargo,
        [
          'build',
          '--locked',
          '--release',
          '--manifest-path',
          join(rustRoot, 'Cargo.toml'),
          '-p',
          'openpath-native-host',
        ],
        { cwd: rustRoot, stdio: 'pipe' }
      );
      break;
    } catch {
      // Try the next cargo candidate.
    }
  }

  const releaseBinary = join(repoRoot, 'rust', 'target', 'release', exe);
  if (existsSync(releaseBinary)) {
    return releaseBinary;
  }
  throw new Error(
    `Unable to resolve or build the openpath-native-host binary (checked ${candidates.join(', ')})`
  );
}

export const NATIVE_HOST_FIXTURE_DESCRIPTOR = 'openpath-native-host.fixture.json';

export interface NativeHostFixture {
  root: string;
  dataDir: string;
  etcDir: string;
  queueDir: string;
  logPath: string;
  activityPath: string;
  updateScriptPath: string;
  updateLockPath: string;
  binaryPath: string;
  descriptorPath: string;
  env: NodeJS.ProcessEnv;
  writeDescriptor: (overrides?: Record<string, unknown>) => void;
}

/**
 * Mounts a production-shaped Linux fixture folder beside a copy of the
 * published binary. The copy is staged under a temporary name in the target
 * folder and renamed so it also works when the source lives on another disk.
 */
export function createNativeHostFixture(rootInput: string): NativeHostFixture {
  const root = resolve(rootInput);
  const dataDir = join(root, 'var', 'lib', 'openpath');
  const etcDir = join(root, 'etc', 'openpath');
  const queueDir = join(dataDir, 'runtime-dependency-queue');
  const logPath = join(root, 'native-host.log');
  const activityPath = join(root, 'browser-activity.json');
  const updateScriptPath = join(root, 'usr', 'local', 'bin', 'openpath-update.sh');
  const updateLockPath = join(root, 'tmp', 'openpath-native-host-update.lock');
  const binaryPath = join(root, executableName());
  const descriptorPath = join(root, NATIVE_HOST_FIXTURE_DESCRIPTOR);

  for (const directory of [
    dataDir,
    etcDir,
    queueDir,
    join(dataDir, 'captive-portal-recovery-queue'),
    join(dataDir, 'captive-portal-recovery-result'),
    join(dataDir, 'captive-portal-recovery-progress'),
    dirname(updateScriptPath),
    dirname(updateLockPath),
    join(root, 'run', 'openpath'),
  ]) {
    mkdirSync(directory, { recursive: true });
  }

  const source = resolveNativeHostBinary();
  const stagedPath = join(
    root,
    `.openpath-native-host.${process.pid.toString()}.${Date.now().toString()}.${Math.random().toString(16).slice(2)}.tmp`
  );
  try {
    copyFileSync(source, stagedPath);
    if (process.platform !== 'win32') {
      chmodSync(stagedPath, 0o755);
    }
    renameSync(stagedPath, binaryPath);
  } catch (error) {
    rmSync(stagedPath, { force: true });
    throw error;
  }

  const descriptor: Record<string, unknown> = {
    root,
    dnsLookup: false,
    portalProbe: false,
    logPath,
    activityPath,
    updateTimeoutMs: 45_000,
    readyTimeoutMs: 8_000,
    readyPollMs: 100,
  };
  const writeDescriptor = (overrides: Record<string, unknown> = {}): void => {
    Object.assign(descriptor, overrides);
    writeFileSync(descriptorPath, `${JSON.stringify(descriptor)}\n`, 'utf8');
  };
  writeDescriptor();

  const env: NodeJS.ProcessEnv = {};
  for (const [key, value] of Object.entries(process.env)) {
    if (key.startsWith('OPENPATH_') || key.startsWith('CAPTIVE_PORTAL_')) {
      continue;
    }
    env[key] = value;
  }
  env.OPENPATH_NATIVE_HOST_BIN = binaryPath;
  env.HOME = join(root, 'home');
  env.XDG_DATA_HOME = join(root, 'xdg-data');
  env.XDG_STATE_HOME = join(root, 'xdg-state');

  return {
    root,
    dataDir,
    etcDir,
    queueDir,
    logPath,
    activityPath,
    updateScriptPath,
    updateLockPath,
    binaryPath,
    descriptorPath,
    env,
    writeDescriptor,
  };
}
