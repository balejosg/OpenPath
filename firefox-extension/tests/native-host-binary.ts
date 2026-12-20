import { execFileSync } from 'node:child_process';
import { existsSync } from 'node:fs';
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
