import assert from 'node:assert/strict';
import { cpSync, mkdirSync, mkdtempSync, readFileSync, rmSync, writeFileSync } from 'node:fs';
import { tmpdir } from 'node:os';
import { join, resolve } from 'node:path';
import { test } from 'node:test';

import {
  RECOVERY_SCRIPT,
  REGIONS,
  buildRecoveryScript,
  projectRoot,
  replaceRegion,
  syncRecoveryCore,
} from '../scripts/sync-windows-update-recovery-core.mjs';

const SOURCE_FILES = [
  'windows/lib/internal/EndpointLocks.ps1',
  'windows/lib/internal/AgentUpdate.Transaction.ps1',
  RECOVERY_SCRIPT,
];

function makeFixtureRoot() {
  const root = mkdtempSync(join(tmpdir(), 'openpath-recovery-core-'));
  for (const relative of SOURCE_FILES) {
    const destination = resolve(root, relative);
    mkdirSync(resolve(destination, '..'), { recursive: true });
    cpSync(resolve(projectRoot, relative), destination);
  }
  return root;
}

test('standalone recovery script matches the generated leaf regions', () => {
  const expected = buildRecoveryScript(projectRoot);
  const actual = readFileSync(resolve(projectRoot, RECOVERY_SCRIPT), 'utf8');

  assert.equal(actual, expected, `${RECOVERY_SCRIPT} should match the generated leaf regions`);
});

test('generated regions still carry the independence markers', () => {
  const content = readFileSync(resolve(projectRoot, RECOVERY_SCRIPT), 'utf8');

  for (const region of REGIONS) {
    assert.ok(content.includes(region.begin), `missing begin marker for ${region.name}`);
    assert.ok(content.includes(region.end), `missing end marker for ${region.name}`);
  }
  assert.doesNotMatch(content, /Import-Module/);
  assert.doesNotMatch(content, /^\s*\.\s+/m);
  assert.doesNotMatch(content, /^\s*exit(?:\s|$)/m);
});

test('check mode rejects a changed generated region and write mode is idempotent', () => {
  const root = makeFixtureRoot();
  try {
    assert.equal(syncRecoveryCore(root, { check: true }), false);

    const targetPath = resolve(root, RECOVERY_SCRIPT);
    const original = readFileSync(targetPath, 'utf8');
    const region = REGIONS[0];
    const start = original.indexOf(region.begin) + region.begin.length;
    const changed =
      original.slice(0, start) + original.slice(start).replace('Lock order', 'Lock_order');
    writeFileSync(targetPath, changed);

    assert.throws(
      () => syncRecoveryCore(root, { check: true }),
      /out of date; run npm run windows:recovery-core/
    );
    assert.equal(syncRecoveryCore(root), true);
    assert.equal(syncRecoveryCore(root), false);
    assert.equal(readFileSync(targetPath, 'utf8'), original);
  } finally {
    rmSync(root, { recursive: true, force: true });
  }
});

test('missing and duplicate markers fail', () => {
  const root = makeFixtureRoot();
  try {
    const targetPath = resolve(root, RECOVERY_SCRIPT);
    const original = readFileSync(targetPath, 'utf8');
    const region = REGIONS[0];

    writeFileSync(targetPath, original.replace(region.begin, ''));
    assert.throws(() => buildRecoveryScript(root), /Missing generated marker/);

    writeFileSync(targetPath, original.replace(region.begin, `${region.begin}\n${region.begin}`));
    assert.throws(() => buildRecoveryScript(root), /Duplicate generated marker/);
  } finally {
    rmSync(root, { recursive: true, force: true });
  }
});

test('replaceRegion rejects missing and out-of-order markers', () => {
  const region = REGIONS[0];
  assert.throws(
    () => replaceRegion('no markers here', region, 'source'),
    /Missing generated marker/
  );
  assert.throws(
    () => replaceRegion(`${region.end}\n${region.begin}\n`, region, 'source'),
    /Generated markers out of order/
  );
});
