import assert from 'node:assert/strict';
import { execFile } from 'node:child_process';
import { mkdir, mkdtemp, readdir, readFile, rm, stat, symlink, writeFile } from 'node:fs/promises';
import { tmpdir } from 'node:os';
import path from 'node:path';
import { describe, test } from 'node:test';
import { fileURLToPath } from 'node:url';
import { promisify } from 'node:util';

const child = fileURLToPath(new URL('helpers/log-file-child.ts', import.meta.url));
const tsx = import.meta.resolve('tsx');

/** Runs the child in a fresh folder; it rejects unless the process ends well. */
async function runService(
  prepare: (folder: string) => Promise<void>,
  env: Record<string, string> = {},
  inspect: (folder: string) => Promise<void> = () => Promise.resolve()
): Promise<Record<string, unknown>[]> {
  const folder = await mkdtemp(path.join(tmpdir(), 'openpath-log-files-'));
  try {
    await prepare(folder);
    const { stdout } = await promisify(execFile)(process.execPath, ['--import', tsx, child], {
      cwd: folder,
      env: { ...process.env, LOG_LEVEL: 'info', ...env },
      maxBuffer: 64 * 1024 * 1024,
      timeout: 60_000,
    });
    assert.match(stdout, /^ANSWERED pong$/mu);
    await inspect(folder);
    return stdout
      .split('\n')
      .filter((line) => line.startsWith('{'))
      .map((line) => JSON.parse(line) as Record<string, unknown>);
  } finally {
    await rm(folder, { recursive: true, force: true });
  }
}

const named = (lines: Record<string, unknown>[], message: string): Record<string, unknown>[] =>
  lines.filter((line) => line.message === message);

const UNAVAILABLE = 'Log file unavailable, logging to the console only';

await describe('log files in production', async () => {
  await test('keeps answering and logs to the console when the folder cannot be used', async () => {
    const lines = await runService((folder) => writeFile(path.join(folder, 'logs'), ''));

    assert.deepEqual(
      named(lines, UNAVAILABLE).map((line) => line.file),
      ['logs/error.log', 'logs/combined.log']
    );
    assert.equal(named(lines, 'HTTP request completed').length, 2);
  });

  await test('keeps answering and reports once when writing to the file fails', async () => {
    let errorLog = '';
    const lines = await runService(
      async (folder) => {
        await mkdir(path.join(folder, 'logs'));
        // Every write to /dev/full fails as on a full disk.
        await symlink('/dev/full', path.join(folder, 'logs/combined.log'));
      },
      { LOG_BULK_LINES: '30' },
      async (folder) => {
        errorLog = await readFile(path.join(folder, 'logs/error.log'), 'utf8');
      }
    );

    assert.deepEqual(
      named(lines, UNAVAILABLE).map((line) => line.file),
      ['logs/combined.log']
    );
    assert.equal(named(lines, 'bulk').length, 30);
    assert.equal(named(lines, 'HTTP request completed').length, 2);
    assert.match(errorLog, /ENOSPC/u);
  });

  await test('rotates while the current file keeps its name', async () => {
    await runService(
      () => Promise.resolve(),
      { LOG_BULK_LINES: '120' },
      async (folder) => {
        const files = await readdir(path.join(folder, 'logs'));
        assert.ok(files.includes('combined1.log'), files.join());
        const current = await readFile(path.join(folder, 'logs/combined.log'), 'utf8');
        // The last request was written after the rotation.
        assert.match(current, /HTTP request completed/u);
        const older = await stat(path.join(folder, 'logs/combined1.log'));
        assert.ok(older.size <= 11 * 1024 * 1024);
      }
    );
  });

  await test('puts the given version on every line, and "unknown" for a malformed one', async () => {
    for (const [given, expected] of [
      ['4.1.0-rc.1', '4.1.0-rc.1'],
      ['not a version"', 'unknown'],
    ] as const) {
      const lines = await runService(() => Promise.resolve(), { SERVICE_VERSION: given });

      assert.ok(lines.length > 0);
      for (const line of lines) {
        assert.equal(line['service.name'], 'openpath-api');
        assert.equal(line['service.version'], expected);
      }
    }
  });
});
