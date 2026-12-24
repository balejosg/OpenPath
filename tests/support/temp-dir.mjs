import { mkdtempSync, rmSync } from 'node:fs';
import { tmpdir } from 'node:os';
import { join } from 'node:path';

const created = new Set();

// `node --test` runs each file in its own process, so this also covers failed tests.
process.once('exit', () => {
  for (const directory of created) {
    try {
      rmSync(directory, { recursive: true, force: true });
    } catch {
      // Best effort: on Windows a dying child may still hold a file open.
    }
  }
});

/** Create a unique temporary directory that is removed when the test process exits. */
export function makeTempDir(prefix) {
  const directory = mkdtempSync(join(tmpdir(), prefix));
  created.add(directory);
  return directory;
}
