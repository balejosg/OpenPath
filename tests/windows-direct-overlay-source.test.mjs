import assert from 'node:assert/strict';
import { spawnSync } from 'node:child_process';
import { mkdirSync, mkdtempSync, readFileSync, readdirSync, rmSync, writeFileSync } from 'node:fs';
import { tmpdir } from 'node:os';
import { join } from 'node:path';
import { test } from 'node:test';

import {
  OVERLAY_SOURCE_MANIFEST_NAME,
  assertDirtyArtifactDirAllowed,
  findWindowsUnsafeOverlayPaths,
  formatOverlaySourceLines,
  resolveOverlaySource,
  writeOverlaySourceManifest,
} from '../scripts/lib/windows-direct-overlay-source.mjs';

function git(repoRoot, args, { env } = {}) {
  const result = spawnSync('git', args, {
    cwd: repoRoot,
    encoding: 'utf8',
    env: env ? { ...process.env, ...env } : process.env,
  });
  assert.equal(result.status, 0, `git ${args.join(' ')} failed:\n${result.stderr}`);
  return result.stdout;
}

function createFixtureRepo(t) {
  const repoRoot = mkdtempSync(join(tmpdir(), 'openpath-overlay-source-test-'));
  t.after(() => rmSync(repoRoot, { recursive: true, force: true }));
  git(repoRoot, ['init', '-q', '-b', 'main']);
  git(repoRoot, ['config', 'user.email', 'test@example.invalid']);
  git(repoRoot, ['config', 'user.name', 'OpenPath Test']);
  writeFileSync(join(repoRoot, 'a.txt'), 'v1');
  writeFileSync(join(repoRoot, 'b.txt'), 'b');
  writeFileSync(join(repoRoot, 'foo.ps1'), 'Write-Output "foo"\n');
  writeFileSync(join(repoRoot, '.gitignore'), 'ignored/\n');
  git(repoRoot, ['add', '-A']);
  git(repoRoot, ['commit', '-qm', 'initial']);
  return repoRoot;
}

test('worktree tree carries modified, new and deleted files but not ignored ones', (t) => {
  const repoRoot = createFixtureRepo(t);
  writeFileSync(join(repoRoot, 'a.txt'), 'v2');
  rmSync(join(repoRoot, 'b.txt'));
  writeFileSync(join(repoRoot, 'c.txt'), 'c');
  mkdirSync(join(repoRoot, 'ignored'));
  writeFileSync(join(repoRoot, 'ignored/x.txt'), 'ignored');

  const source = resolveOverlaySource({ repoRoot, includeWorktree: true });

  assert.equal(source.kind, 'worktree');
  assert.equal(git(repoRoot, ['show', `${source.treeId}:a.txt`]), 'v2');
  const treePaths = git(repoRoot, ['ls-tree', '-r', '--name-only', source.treeId])
    .split('\n')
    .filter(Boolean);
  assert.ok(treePaths.includes('c.txt'));
  assert.ok(!treePaths.includes('b.txt'));
  assert.ok(!treePaths.includes('ignored/x.txt'));
  assert.deepEqual(source.paths, [
    { status: 'A', path: 'c.txt' },
    { status: 'D', path: 'b.txt' },
    { status: 'M', path: 'a.txt' },
  ]);
});

test('leaves the real index, HEAD and worktree untouched', (t) => {
  const repoRoot = createFixtureRepo(t);
  writeFileSync(join(repoRoot, 'a.txt'), 'v2');
  git(repoRoot, ['add', 'a.txt']);
  writeFileSync(join(repoRoot, 'a.txt'), 'v3');
  const headBefore = git(repoRoot, ['rev-parse', 'HEAD']);
  const cachedBefore = git(repoRoot, ['diff', '--cached']);
  const statusBefore = git(repoRoot, ['status', '--porcelain']);

  const source = resolveOverlaySource({ repoRoot, includeWorktree: true });

  assert.equal(git(repoRoot, ['rev-parse', 'HEAD']), headBefore);
  assert.equal(git(repoRoot, ['diff', '--cached']), cachedBefore);
  assert.equal(git(repoRoot, ['status', '--porcelain']), statusBefore);
  assert.equal(git(repoRoot, ['show', `${source.treeId}:a.txt`]), 'v3');
});

test('clean worktree resolves to the HEAD tree', (t) => {
  const repoRoot = createFixtureRepo(t);

  const source = resolveOverlaySource({ repoRoot, includeWorktree: true });

  assert.equal(source.kind, 'head');
  assert.equal(source.treeId, git(repoRoot, ['rev-parse', 'HEAD^{tree}']).trim());
  assert.deepEqual(source.paths, []);
});

test('rejects paths Windows cannot extract and leaves no temporary index', (t) => {
  const repoRoot = createFixtureRepo(t);
  const badPaths = ['C:\\x\\log.txt', 'con.txt', 'trail.'];
  for (const path of badPaths) {
    writeFileSync(join(repoRoot, path), 'bad');
  }
  const countTemporaryIndexes = () =>
    readdirSync(tmpdir()).filter((name) => name.startsWith('openpath-overlay-index-')).length;
  const before = countTemporaryIndexes();

  assert.throws(
    () => resolveOverlaySource({ repoRoot, includeWorktree: true }),
    (error) => {
      assert.ok(
        error.message.startsWith('--dirty cannot ship paths that Windows cannot extract:'),
        error.message
      );
      for (const path of badPaths) {
        assert.ok(error.message.includes(path), error.message);
      }
      return true;
    }
  );
  assert.equal(countTemporaryIndexes(), before);
});

test('findWindowsUnsafeOverlayPaths flags each reason', () => {
  assert.deepEqual(
    findWindowsUnsafeOverlayPaths({
      changedPaths: ['a:b.txt'],
      allPaths: ['a:b.txt'],
    }),
    [{ path: 'a:b.txt', reason: 'invalid-character' }]
  );
  assert.deepEqual(
    findWindowsUnsafeOverlayPaths({
      changedPaths: ['dir./x.txt'],
      allPaths: ['dir./x.txt'],
    }),
    [{ path: 'dir./x.txt', reason: 'trailing-dot-or-space' }]
  );
  assert.deepEqual(
    findWindowsUnsafeOverlayPaths({
      changedPaths: ['docs/LPT1.md'],
      allPaths: ['docs/LPT1.md'],
    }),
    [{ path: 'docs/LPT1.md', reason: 'reserved-name' }]
  );
  assert.deepEqual(
    findWindowsUnsafeOverlayPaths({
      changedPaths: ['Foo.ps1'],
      allPaths: ['foo.ps1'],
    }),
    [{ path: 'Foo.ps1', reason: 'case-collision' }]
  );
  assert.deepEqual(
    findWindowsUnsafeOverlayPaths({
      changedPaths: ['docs/readme.md'],
      allPaths: ['docs/readme.md', 'a.txt'],
    }),
    []
  );
});

test('assertDirtyArtifactDirAllowed accepts ignored or external dirs only', (t) => {
  const repoRoot = createFixtureRepo(t);
  const outsideDir = mkdtempSync(join(tmpdir(), 'openpath-overlay-artifacts-'));
  t.after(() => rmSync(outsideDir, { recursive: true, force: true }));

  assert.doesNotThrow(() =>
    assertDirtyArtifactDirAllowed({
      repoRoot,
      artifactDir: join(repoRoot, 'ignored/run1'),
    })
  );
  assert.doesNotThrow(() => assertDirtyArtifactDirAllowed({ repoRoot, artifactDir: outsideDir }));
  assert.throws(
    () =>
      assertDirtyArtifactDirAllowed({
        repoRoot,
        artifactDir: join(repoRoot, 'out/run1'),
      }),
    (error) => {
      assert.ok(
        error.message.includes(
          '--dirty needs an --artifact-dir outside the checkout or git-ignored:'
        ),
        error.message
      );
      assert.ok(error.message.includes(join(repoRoot, 'out/run1')), error.message);
      return true;
    }
  );
});

test('formats and writes the source identity', (t) => {
  const artifactDir = mkdtempSync(join(tmpdir(), 'openpath-overlay-manifest-'));
  t.after(() => rmSync(artifactDir, { recursive: true, force: true }));
  const worktreeSource = {
    kind: 'worktree',
    headSha: 'a'.repeat(40),
    treeId: 'b'.repeat(40),
    paths: [
      { status: 'A', path: 'c.txt' },
      { status: 'M', path: 'a.txt' },
    ],
  };
  const headSource = {
    kind: 'head',
    headSha: 'a'.repeat(40),
    treeId: 'c'.repeat(40),
    paths: [],
  };

  assert.deepEqual(formatOverlaySourceLines(worktreeSource), [
    `source_identity=worktree head=${'a'.repeat(40)} tree=${'b'.repeat(40)} dirty_paths=2`,
    'source_path=A c.txt',
    'source_path=M a.txt',
  ]);
  assert.deepEqual(formatOverlaySourceLines(headSource), [
    `source_identity=head head=${'a'.repeat(40)} tree=${'c'.repeat(40)} dirty_paths=0`,
  ]);

  const manifestPath = writeOverlaySourceManifest({ artifactDir, source: worktreeSource });
  assert.equal(manifestPath, join(artifactDir, OVERLAY_SOURCE_MANIFEST_NAME));
  assert.equal(OVERLAY_SOURCE_MANIFEST_NAME, 'local-overlay-source.json');
  const manifest = JSON.parse(readFileSync(manifestPath, 'utf8'));
  assert.equal(manifest.schemaVersion, 1);
  assert.equal(manifest.kind, 'worktree');
  assert.equal(manifest.headSha, worktreeSource.headSha);
  assert.equal(manifest.treeId, worktreeSource.treeId);
  assert.deepEqual(manifest.paths, worktreeSource.paths);
  assert.ok(Number.isFinite(Date.parse(manifest.createdAt)));
});
