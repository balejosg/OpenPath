#!/usr/bin/env node
// Deterministic source hash for the openpathd Windows service, so a staged
// executable can be matched to the sources it was built from.
import { resolve } from 'node:path';
import { fileURLToPath } from 'node:url';
import {
  NATIVE_HOST_SOURCE_FILES,
  computeRustSourceSha256,
  runSourceHashCli,
} from './native-host-source-hash.mjs';

// openpathd and every local crate it depends on.
const OPENPATHD_SOURCE_TREES = [
  'rust/crates/openpath-core',
  'rust/crates/openpath-dns-forwarder',
  'rust/crates/openpathd',
];

export function computeOpenpathdSourceSha256(repoRoot) {
  return computeRustSourceSha256(repoRoot, {
    sourceFiles: NATIVE_HOST_SOURCE_FILES,
    sourceTrees: OPENPATHD_SOURCE_TREES,
    hashPrefix: 'openpathd-source-v1\0',
  });
}

if (process.argv[1] && resolve(process.argv[1]) === fileURLToPath(import.meta.url)) {
  runSourceHashCli(computeOpenpathdSourceSha256);
}
