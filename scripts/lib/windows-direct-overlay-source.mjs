import { mkdirSync, mkdtempSync, rmSync, writeFileSync } from 'node:fs';
import { tmpdir } from 'node:os';
import { isAbsolute, join, relative, resolve, sep } from 'node:path';
import { spawnSync } from 'node:child_process';

export const OVERLAY_SOURCE_MANIFEST_NAME = 'local-overlay-source.json';

const RESERVED_WINDOWS_BASENAMES = /^(CON|PRN|AUX|NUL|COM[1-9]|LPT[1-9])$/i;
const INVALID_WINDOWS_CHARACTERS = /[\\:*?"<>|\u0000-\u001f\u007f]/;

function runGit(repoRoot, args, { env } = {}) {
  const result = spawnSync('git', args, {
    cwd: repoRoot,
    encoding: 'utf8',
    env: env ? { ...process.env, ...env } : process.env,
  });

  if (result.status !== 0) {
    const stderr = result.stderr ? `\n${result.stderr.trim()}` : '';
    throw new Error(
      `git ${args.join(' ')} failed with exit code ${result.status ?? 'unknown'}${stderr}`
    );
  }

  return result.stdout;
}

function parseNullSeparated(value) {
  return value.split('\0').filter((entry) => entry.length > 0);
}

function parseNameStatus(output) {
  const fields = output.split('\0');
  const paths = [];
  for (let index = 0; index + 1 < fields.length; index += 2) {
    const status = fields[index];
    if (!status) {
      continue;
    }
    paths.push({ status, path: fields[index + 1] });
  }
  return paths;
}

function segmentUnsafeReason(segment) {
  if (INVALID_WINDOWS_CHARACTERS.test(segment)) {
    return 'invalid-character';
  }
  if (segment.endsWith('.') || segment.endsWith(' ')) {
    return 'trailing-dot-or-space';
  }
  const baseName = segment.split('.')[0];
  if (RESERVED_WINDOWS_BASENAMES.test(baseName)) {
    return 'reserved-name';
  }
  return null;
}

export function findWindowsUnsafeOverlayPaths({ changedPaths, allPaths }) {
  const allPathsByLowercase = new Map();
  for (const path of allPaths) {
    const lowercasePath = path.toLowerCase();
    const entries = allPathsByLowercase.get(lowercasePath) ?? [];
    entries.push(path);
    allPathsByLowercase.set(lowercasePath, entries);
  }

  const findings = [];
  for (const path of changedPaths) {
    let reason = null;
    for (const segment of path.split('/')) {
      reason = segmentUnsafeReason(segment);
      if (reason) {
        break;
      }
    }
    if (!reason) {
      const sameCaseInsensitivePath = allPathsByLowercase.get(path.toLowerCase()) ?? [];
      if (sameCaseInsensitivePath.some((candidate) => candidate !== path)) {
        reason = 'case-collision';
      }
    }
    if (reason) {
      findings.push({ path, reason });
    }
  }
  return findings;
}

export function resolveOverlaySource({ repoRoot, includeWorktree }) {
  const headSha = runGit(repoRoot, ['rev-parse', 'HEAD']).trim();
  const headTreeId = runGit(repoRoot, ['rev-parse', 'HEAD^{tree}']).trim();

  if (!includeWorktree) {
    return { kind: 'head', headSha, treeId: headTreeId, paths: [] };
  }

  const temporaryIndexDir = mkdtempSync(join(tmpdir(), 'openpath-overlay-index-'));
  try {
    const env = { GIT_INDEX_FILE: join(temporaryIndexDir, 'index') };
    runGit(repoRoot, ['read-tree', 'HEAD'], { env });
    runGit(repoRoot, ['add', '-A'], { env });
    const treeId = runGit(repoRoot, ['write-tree'], { env }).trim();

    if (treeId === headTreeId) {
      return { kind: 'head', headSha, treeId, paths: [] };
    }

    const paths = parseNameStatus(
      runGit(repoRoot, ['diff', '--name-status', '-z', '--no-renames', 'HEAD', treeId])
    ).sort((left, right) => (left.path < right.path ? 1 : left.path > right.path ? -1 : 0));
    const allPaths = parseNullSeparated(
      runGit(repoRoot, ['ls-tree', '-r', '-z', '--name-only', treeId])
    );
    const findings = findWindowsUnsafeOverlayPaths({
      changedPaths: paths
        .filter((entry) => entry.status === 'A' || entry.status === 'M')
        .map((entry) => entry.path),
      allPaths,
    });

    if (findings.length > 0) {
      const lines = findings.map((finding) => `  ${finding.path} (${finding.reason})`);
      throw new Error(
        `--dirty cannot ship paths that Windows cannot extract:\n${lines.join('\n')}`
      );
    }

    return { kind: 'worktree', headSha, treeId, paths };
  } finally {
    rmSync(temporaryIndexDir, { recursive: true, force: true });
  }
}

export function assertDirtyArtifactDirAllowed({ repoRoot, artifactDir }) {
  const resolvedRepoRoot = resolve(repoRoot);
  const resolvedArtifactDir = isAbsolute(artifactDir)
    ? resolve(artifactDir)
    : resolve(resolvedRepoRoot, artifactDir);
  const relativeArtifactDir = relative(resolvedRepoRoot, resolvedArtifactDir);
  const isInsideRepo =
    relativeArtifactDir === '' ||
    (!relativeArtifactDir.startsWith(`..${sep}`) &&
      relativeArtifactDir !== '..' &&
      !isAbsolute(relativeArtifactDir));

  if (!isInsideRepo) {
    return;
  }

  const result = spawnSync('git', ['check-ignore', '-q', '--', relativeArtifactDir || '.'], {
    cwd: resolvedRepoRoot,
    encoding: 'utf8',
  });
  if (result.status !== 0) {
    throw new Error(
      `--dirty needs an --artifact-dir outside the checkout or git-ignored: ${resolvedArtifactDir}`
    );
  }
}

export function formatOverlaySourceLines(source) {
  return [
    `source_identity=${source.kind} head=${source.headSha} tree=${source.treeId} dirty_paths=${source.paths.length}`,
    ...source.paths.map((entry) => `source_path=${entry.status} ${entry.path}`),
  ];
}

export function writeOverlaySourceManifest({ artifactDir, source }) {
  const manifestPath = resolve(artifactDir, OVERLAY_SOURCE_MANIFEST_NAME);
  mkdirSync(artifactDir, { recursive: true });
  const manifest = {
    schemaVersion: 1,
    kind: source.kind,
    headSha: source.headSha,
    treeId: source.treeId,
    paths: source.paths,
    createdAt: new Date().toISOString(),
  };
  writeFileSync(manifestPath, `${JSON.stringify(manifest, null, 2)}\n`);
  return manifestPath;
}
