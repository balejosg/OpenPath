import assert from 'node:assert/strict';
import { execFile } from 'node:child_process';
import {
  lstat,
  mkdir,
  mkdtemp,
  readdir,
  readFile,
  rm,
  stat,
  symlink,
  truncate,
  utimes,
  writeFile,
} from 'node:fs/promises';
import { tmpdir } from 'node:os';
import path from 'node:path';
import { describe, test } from 'node:test';
import { fileURLToPath } from 'node:url';
import { promisify } from 'node:util';

const child = fileURLToPath(new URL('helpers/log-file-child.ts', import.meta.url));
const tsx = import.meta.resolve('tsx');
const DAY_MS = 24 * 60 * 60 * 1000;

/** Runs the child in a fresh folder; it rejects unless the process ends well. */
async function runService(
  prepare: (folder: string) => Promise<void>,
  env: Record<string, string> = {},
  inspect: (folder: string) => Promise<void> = () => Promise.resolve(),
  options: { timeoutMs?: number } = {}
): Promise<Record<string, unknown>[]> {
  const folder = await mkdtemp(path.join(tmpdir(), 'openpath-log-files-'));
  try {
    await prepare(folder);
    const { stdout } = await promisify(execFile)(process.execPath, ['--import', tsx, child], {
      cwd: folder,
      env: { ...process.env, LOG_LEVEL: 'info', ...env },
      maxBuffer: 64 * 1024 * 1024,
      timeout: options.timeoutMs ?? 60_000,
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
const noon = (day: string): number => Date.parse(`${day}T12:00:00.000Z`);

async function combinedLogLines(folder: string): Promise<Record<string, unknown>[]> {
  const logs = path.join(folder, 'logs');
  const files = (await readdir(logs)).filter((name) => /^combined.*\.log$/u.test(name)).sort();
  const lines: Record<string, unknown>[] = [];
  for (const file of files) {
    const raw = await readFile(path.join(logs, file), 'utf8');
    for (const line of raw.split('\n')) {
      if (line.trim().length > 0) lines.push(JSON.parse(line) as Record<string, unknown>);
    }
  }
  return lines;
}

await describe('log files in production', async () => {
  await test('keeps answering and logs to the console when the folder cannot be used', async () => {
    const lines = await runService((folder) => writeFile(path.join(folder, 'logs'), ''));

    const unavailable = named(lines, UNAVAILABLE);
    assert.equal(unavailable.length, 2);
    assert.match(String(unavailable[0]?.file), /^logs\/error-\d{4}-\d{2}-\d{2}\.log$/u);
    assert.match(String(unavailable[1]?.file), /^logs\/combined-\d{4}-\d{2}-\d{2}\.log$/u);
    assert.equal(named(lines, 'HTTP request completed').length, 2);
  });

  await test('names the daily files with the UTC date and rotates by size within the day', async () => {
    const day = '2031-03-04';
    const lines = await runService(
      () => Promise.resolve(),
      { LOG_CLOCK_START: String(noon(day)), LOG_BULK_LINES: '120' },
      async (folder) => {
        const logs = path.join(folder, 'logs');
        const files = await readdir(logs);
        assert.ok(files.includes(`combined-${day}.log`), files.join(' '));
        assert.ok(files.includes(`error-${day}.log`), files.join(' '));
        assert.ok(!files.includes('combined.log'));
        assert.ok(files.includes(`combined-${day}1.log`), files.join(' '));
        const current = await readFile(path.join(logs, `combined-${day}.log`), 'utf8');
        assert.match(current, /HTTP request completed/u);
        const older = await stat(path.join(logs, `combined-${day}1.log`));
        assert.ok(older.size <= 11 * 1024 * 1024);
        const combined = files.filter((name) => name.startsWith(`combined-${day}`));
        assert.ok(combined.length <= 10, combined.join(' '));
      }
    );
    assert.equal(named(lines, UNAVAILABLE).length, 0);
  });

  await test('writes continuous lines across a day change exactly once', async () => {
    const day1 = '2031-05-01';
    const day2 = '2031-05-02';
    const total = 40;
    await runService(
      () => Promise.resolve(),
      {
        LOG_SCENARIO: 'day-change-manual',
        LOG_CLOCK_START: String(noon(day1)),
        LOG_SECOND_DAY_START: String(noon(day2)),
        LOG_DAY_CHANGE_LINES: String(total),
      },
      async (folder) => {
        const lines = await combinedLogLines(folder);
        const dayLines = lines
          .filter((line) => line.message === 'day-line')
          .map((line) => Number(line.index))
          .sort((left, right) => left - right);
        assert.deepEqual(
          dayLines,
          Array.from({ length: total }, (_, index) => index)
        );
        assert.equal(lines.filter((line) => line.message === 'HTTP request completed').length, 2);
        const files = await readdir(path.join(folder, 'logs'));
        assert.ok(files.includes(`combined-${day1}.log`), files.join(' '));
        assert.ok(files.includes(`combined-${day2}.log`), files.join(' '));
      }
    );
  });

  await test('changes the day from the timer while lines keep arriving, without losing or repeating any', async () => {
    const total = 100;
    const day1 = '2031-05-02';
    const day2 = '2031-05-03';
    await runService(
      () => Promise.resolve(),
      {
        LOG_SCENARIO: 'day-change-timer',
        LOG_CLOCK_START: String(noon(day1)),
        LOG_SECOND_DAY_START: String(noon(day2)),
        LOG_DAY_CHANGE_LINES: String(total),
      },
      async (folder) => {
        const logs = path.join(folder, 'logs');
        const files = (await readdir(logs)).filter((name) => name.startsWith('combined-'));
        assert.ok(files.includes('combined-2031-05-02.log'), files.join(' '));
        assert.ok(files.includes('combined-2031-05-03.log'), files.join(' '));
        const lines = await combinedLogLines(folder);
        const dayLines = lines
          .filter((line) => line.message === 'day-line')
          .map((line) => Number(line.index))
          .sort((left, right) => left - right);
        assert.deepEqual(
          dayLines,
          Array.from({ length: total }, (_, index) => index)
        );
        assert.equal(lines.length, total + 1);
        assert.equal(lines.filter((line) => line.message === 'HTTP request completed').length, 1);
      }
    );
  });

  await test('cleans old dated and legacy files at startup, keeping recent and unrelated entries', async () => {
    const today = '2031-06-15';
    const dayBefore = (days: number): string =>
      new Date(Date.parse(`${today}T00:00:00.000Z`) - days * DAY_MS).toISOString().slice(0, 10);
    const nowMs = noon(today);
    await runService(
      async (folder) => {
        const logs = path.join(folder, 'logs');
        await mkdir(logs);
        const dated = [
          [`combined-${dayBefore(29)}.log`, 'keep'],
          [`combined-${dayBefore(30)}.log`, 'delete'],
          [`combined-${dayBefore(31)}1.log`, 'delete'],
          [`error-${dayBefore(29)}.log`, 'keep'],
          [`error-${dayBefore(30)}.log`, 'delete'],
        ] as const;
        for (const [name, content] of dated) {
          await writeFile(path.join(logs, name), `${content}\n`);
        }
        const legacy = [
          ['combined.log', 'keep', 29],
          ['combined3.log', 'delete', 30],
          ['error.log', 'delete', 30],
          ['error9.log', 'keep', 29],
        ] as const;
        for (const [name, content, age] of legacy) {
          const file = path.join(logs, name);
          await writeFile(file, `${content}\n`);
          const when = new Date(nowMs - age * DAY_MS);
          await utimes(file, when, when);
        }
        for (const name of ['notes.log', 'combined-x.log', 'combined-2031-05-15.log.bak']) {
          const file = path.join(logs, name);
          await writeFile(file, 'keep\n');
          const when = new Date(nowMs - 100 * DAY_MS);
          await utimes(file, when, when);
        }
        await mkdir(path.join(logs, `combined-${dayBefore(45)}.log`));
        const target = path.join(folder, 'target.log');
        await writeFile(target, 'keep\n');
        await symlink('../target.log', path.join(logs, `combined-${dayBefore(40)}.log`));
      },
      { LOG_CLOCK_START: String(nowMs) },
      async (folder) => {
        const logs = path.join(folder, 'logs');
        const files = await readdir(logs);
        for (const kept of [
          `combined-${dayBefore(29)}.log`,
          `error-${dayBefore(29)}.log`,
          'combined.log',
          'error9.log',
          'notes.log',
          'combined-x.log',
          'combined-2031-05-15.log.bak',
          `combined-${dayBefore(45)}.log`,
          `combined-${dayBefore(40)}.log`,
        ]) {
          assert.ok(files.includes(kept), `${kept} should stay: ${files.join(' ')}`);
        }
        for (const gone of [
          `combined-${dayBefore(30)}.log`,
          `combined-${dayBefore(31)}1.log`,
          `error-${dayBefore(30)}.log`,
          'combined3.log',
          'error.log',
        ]) {
          assert.ok(!files.includes(gone), `${gone} should be deleted: ${files.join(' ')}`);
        }
        const linkStats = await lstat(path.join(logs, `combined-${dayBefore(40)}.log`));
        assert.ok(linkStats.isSymbolicLink());
        assert.ok((await lstat(path.join(folder, 'target.log'))).isFile());
      }
    );
  });

  await test('deletes the oldest files over the total limit, never the active file', async () => {
    const day = '2031-07-10';
    const mb = 1024 * 1024;
    const dayOffset = (days: number): string =>
      new Date(Date.parse(`${day}T00:00:00.000Z`) - days * DAY_MS).toISOString().slice(0, 10);
    await runService(
      async (folder) => {
        const logs = path.join(folder, 'logs');
        await mkdir(logs);
        await writeFile(path.join(logs, `combined-${day}.log`), '');
        await truncate(path.join(logs, `combined-${day}.log`), 9 * mb);
        await writeFile(path.join(logs, `combined-${dayOffset(1)}.log`), '');
        await truncate(path.join(logs, `combined-${dayOffset(1)}.log`), 40 * mb);
        await writeFile(path.join(logs, `combined-${dayOffset(2)}.log`), '');
        await truncate(path.join(logs, `combined-${dayOffset(2)}.log`), 40 * mb);
        await writeFile(path.join(logs, `combined-${dayOffset(3)}.log`), '');
        await truncate(path.join(logs, `combined-${dayOffset(3)}.log`), 40 * mb);
        await writeFile(path.join(logs, `error-${day}.log`), '');
        await truncate(path.join(logs, `error-${day}.log`), 4 * mb);
        await writeFile(path.join(logs, `error-${dayOffset(-10)}.log`), '');
        await truncate(path.join(logs, `error-${dayOffset(-10)}.log`), 20 * mb);
        await writeFile(path.join(logs, `error-${dayOffset(-11)}.log`), '');
        await truncate(path.join(logs, `error-${dayOffset(-11)}.log`), 20 * mb);
      },
      { LOG_CLOCK_START: String(noon(day)) },
      async (folder) => {
        const logs = path.join(folder, 'logs');
        const files = await readdir(logs);
        for (const kept of [
          `combined-${day}.log`,
          `combined-${dayOffset(1)}.log`,
          `combined-${dayOffset(2)}.log`,
          `error-${day}.log`,
          `error-${dayOffset(-11)}.log`,
        ]) {
          assert.ok(files.includes(kept), `${kept} should stay: ${files.join(' ')}`);
        }
        for (const gone of [`combined-${dayOffset(3)}.log`, `error-${dayOffset(-10)}.log`]) {
          assert.ok(!files.includes(gone), `${gone} should be deleted: ${files.join(' ')}`);
        }
      }
    );
  });

  await test('keeps every line once when the day changes during a size rotation with many lines pending', async () => {
    const day1 = '2031-11-10';
    const day2 = '2031-11-11';
    const first = 120;
    const second = 30;
    const total = first + second;
    await runService(
      () => Promise.resolve(),
      {
        LOG_SCENARIO: 'rotation-change',
        LOG_CLOCK_START: String(noon(day1)),
        LOG_SECOND_DAY_START: String(noon(day2)),
        LOG_ROTATION_FIRST: String(first),
        LOG_ROTATION_SECOND: String(second),
      },
      async (folder) => {
        const files = await readdir(path.join(folder, 'logs'));
        assert.ok(
          files.some(
            (name) => name.startsWith(`combined-${day1}`) && name !== `combined-${day1}.log`
          ),
          files.join(' ')
        );
        const lines = await combinedLogLines(folder);
        const indices = lines
          .filter((line) => line.message === 'rotation-line')
          .map((line) => Number(line.index))
          .sort((left, right) => left - right);
        assert.deepEqual(
          indices,
          Array.from({ length: total }, (_, index) => index)
        );
        assert.equal(lines.filter((line) => line.message === 'HTTP request completed').length, 2);
      }
    );
  });

  await test('warns once on /dev/full with a synchronous burst and exits on its own', async () => {
    const day = '2031-09-05';
    const lines = await runService(
      async (folder) => {
        const logs = path.join(folder, 'logs');
        await mkdir(logs);
        await symlink('/dev/full', path.join(logs, `combined-${day}.log`));
      },
      {
        LOG_SCENARIO: 'disk-full-burst',
        LOG_CLOCK_START: String(noon(day)),
      },
      undefined,
      { timeoutMs: 10_000 }
    );
    assert.deepEqual(
      named(lines, UNAVAILABLE).map((line) => line.file),
      [`logs/combined-${day}.log`]
    );
    assert.equal(named(lines, 'burst').length, 400);
    assert.equal(named(lines, 'HTTP request completed').length, 1);
  });

  await test('warns once on /dev/full with a burst and a day change just after, and exits on its own', async () => {
    const day1 = '2031-09-05';
    const day2 = '2031-09-06';
    await runService(
      async (folder) => {
        const logs = path.join(folder, 'logs');
        await mkdir(logs);
        await symlink('/dev/full', path.join(logs, `combined-${day1}.log`));
      },
      {
        LOG_SCENARIO: 'disk-full-burst-day-change',
        LOG_CLOCK_START: String(noon(day1)),
        LOG_SECOND_DAY_START: String(noon(day2)),
      },
      async (folder) => {
        const day2Log = await readFile(path.join(folder, 'logs', `combined-${day2}.log`), 'utf8');
        const parsed = day2Log
          .split('\n')
          .filter((line) => line.trim().length > 0)
          .map((line) => JSON.parse(line) as Record<string, unknown>);
        assert.equal(parsed.filter((line) => line.message === 'recovered').length, 5);
        assert.ok(parsed.some((line) => line.message === 'HTTP request completed'));
      },
      { timeoutMs: 10_000 }
    );
  });

  await test('keeps serving when writing fails, warns once, and retries the next day', async () => {
    const day1 = '2031-09-01';
    const day2 = '2031-09-02';
    let errorLog = '';
    const lines = await runService(
      async (folder) => {
        const logs = path.join(folder, 'logs');
        await mkdir(logs);
        await symlink('/dev/full', path.join(logs, `combined-${day1}.log`));
      },
      {
        LOG_SCENARIO: 'fail-recover',
        LOG_CLOCK_START: String(noon(day1)),
        LOG_SECOND_DAY_START: String(noon(day2)),
        LOG_BULK_LINES: '30',
      },
      async (folder) => {
        const logs = path.join(folder, 'logs');
        errorLog = await readFile(path.join(logs, `error-${day1}.log`), 'utf8');
        const day2Log = await readFile(path.join(logs, `combined-${day2}.log`), 'utf8');
        assert.equal(
          day2Log.split('\n').filter((line) => line.includes('"message":"recovered"')).length,
          5
        );
        assert.match(day2Log, /HTTP request completed/u);
      }
    );

    assert.deepEqual(
      named(lines, UNAVAILABLE).map((line) => line.file),
      [`logs/combined-${day1}.log`]
    );
    assert.equal(named(lines, 'bulk').length, 30);
    assert.equal(named(lines, 'HTTP request completed').length, 2);
    assert.match(errorLog, /ENOSPC/u);
  });

  await test('exits on its own without waiting for the day timer and flushes every line', async () => {
    const day = '2031-08-01';
    const startedAt = Date.now();
    await runService(
      () => Promise.resolve(),
      { LOG_CLOCK_START: String(noon(day)), LOG_BULK_LINES: '5' },
      async (folder) => {
        const raw = await readFile(path.join(folder, 'logs', `combined-${day}.log`), 'utf8');
        assert.equal(raw.split('\n').filter((line) => line.includes('"message":"bulk"')).length, 5);
        assert.equal(
          raw.split('\n').filter((line) => line.includes('"message":"HTTP request completed"'))
            .length,
          2
        );
      },
      { timeoutMs: 10_000 }
    );
    assert.ok(Date.now() - startedAt < 5_000);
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
