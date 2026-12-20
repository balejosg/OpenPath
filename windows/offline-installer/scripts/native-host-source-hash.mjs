#!/usr/bin/env node
// Deterministic source hash for the unified Rust native host (openpath-core +
// openpath-native-host). Shared by the signed/prebuilt staging scripts and the
// Windows signing workflow so one source revision maps to one artifact set.
import { createHash } from 'node:crypto';
import { existsSync, readdirSync, readFileSync, statSync } from 'node:fs';
import { join, relative, resolve } from 'node:path';
import { fileURLToPath } from 'node:url';

export const NATIVE_HOST_SOURCE_FILES = [
  'VERSION',
  'rust/Cargo.toml',
  'rust/Cargo.lock',
  'rust/.cargo/config.toml',
];
export const NATIVE_HOST_SOURCE_TREES = [
  'rust/crates/openpath-core',
  'rust/crates/openpath-native-host',
];

function normalizePath(value) {
  return value.split('\\').join('/');
}

function collectTree(rootDir, treePath, files) {
  const absoluteTree = join(rootDir, treePath);
  if (!existsSync(absoluteTree)) {
    return;
  }
  const stats = statSync(absoluteTree);
  if (stats.isFile()) {
    files.push(normalizePath(relative(rootDir, absoluteTree)));
    return;
  }
  if (!stats.isDirectory()) {
    return;
  }
  for (const entry of readdirSync(absoluteTree, { withFileTypes: true })) {
    const childRelative = `${treePath}/${entry.name}`;
    if (entry.name === 'target' || entry.name === 'tests') {
      continue;
    }
    if (entry.isDirectory()) {
      collectTree(rootDir, childRelative, files);
    } else if (entry.isFile()) {
      files.push(normalizePath(childRelative));
    }
  }
}

export function listNativeHostSourceFiles(repoRoot) {
  const files = [];
  for (const file of NATIVE_HOST_SOURCE_FILES) {
    const absolutePath = join(repoRoot, file);
    if (!existsSync(absolutePath) || !statSync(absolutePath).isFile()) {
      return [];
    }
    files.push(file);
  }
  for (const tree of NATIVE_HOST_SOURCE_TREES) {
    if (!existsSync(join(repoRoot, tree))) {
      return [];
    }
    collectTree(repoRoot, tree, files);
  }
  return [...new Set(files)].sort();
}

export function computeNativeHostSourceSha256(repoRoot) {
  const files = listNativeHostSourceFiles(repoRoot);
  if (files.length === 0) {
    return '';
  }
  const hash = createHash('sha256');
  hash.update('openpath-native-host-source-v1\0');
  for (const relativePath of files) {
    const bytes = readFileSync(join(repoRoot, relativePath));
    hash.update(`${relativePath}\0${bytes.length}\0`);
    hash.update(bytes);
    hash.update('\0');
  }
  return hash.digest('hex');
}

export function readNativeHostVersion(repoRoot) {
  const versionPath = join(repoRoot, 'VERSION');
  if (!existsSync(versionPath)) {
    return '';
  }
  return readFileSync(versionPath, 'utf8').trim();
}

function main() {
  const args = process.argv.slice(2);
  let repoRoot = '.';
  let field = '';
  for (let index = 0; index < args.length; index += 1) {
    if (args[index] === '--repo-root' && args[index + 1]) {
      repoRoot = args[index + 1];
      index += 1;
    } else if (args[index] === '--field' && args[index + 1]) {
      field = args[index + 1];
      index += 1;
    }
  }
  const resolvedRoot = resolve(repoRoot);
  const result = {
    sourceSha256: computeNativeHostSourceSha256(resolvedRoot),
    version: readNativeHostVersion(resolvedRoot),
  };
  if (field) {
    const value = result[field];
    if (typeof value !== 'string') {
      console.error(`unknown field: ${field}`);
      process.exit(1);
    }
    process.stdout.write(`${value}\n`);
    return;
  }
  process.stdout.write(`${JSON.stringify(result)}\n`);
}

if (process.argv[1] && resolve(process.argv[1]) === fileURLToPath(import.meta.url)) {
  main();
}
