import assert from 'node:assert/strict';
import { readFileSync } from 'node:fs';
import { resolve } from 'node:path';
import { test } from 'node:test';

import {
  APP_CONTROL_GENERATED_TARGETS,
  GENERATED_TARGETS,
  loadAppControlCatalogContract,
  loadContract,
  projectRoot,
} from '../scripts/generate-contract-constants.mjs';

test('contract constants generator matches committed includes', async () => {
  const contract = loadContract(projectRoot);
  for (const target of GENERATED_TARGETS) {
    const expected = await target.build(contract);
    const actual = readFileSync(resolve(projectRoot, target.path), 'utf8');

    assert.equal(actual, expected, `${target.path} should match the generated contract constants`);
  }
});

test('app-control catalog generator matches committed includes', async () => {
  const contract = loadAppControlCatalogContract(projectRoot);
  for (const target of APP_CONTROL_GENERATED_TARGETS) {
    const expected = await target.build(contract);
    const actual = readFileSync(resolve(projectRoot, target.path), 'utf8');

    assert.equal(actual, expected, `${target.path} should match the generated app-control catalog`);
  }
});

test('Rust contract constants and app-control catalog are generated targets', () => {
  assert.ok(
    GENERATED_TARGETS.some(
      (target) => target.path === 'rust/crates/openpath-core/src/contract_constants.rs'
    ),
    'whitelist contract constants must include the Rust target'
  );
  assert.ok(
    APP_CONTROL_GENERATED_TARGETS.some(
      (target) => target.path === 'rust/crates/openpath-core/src/app_control_catalog.rs'
    ),
    'app-control catalog must include the Rust target'
  );
});
