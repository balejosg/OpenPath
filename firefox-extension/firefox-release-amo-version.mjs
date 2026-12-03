#!/usr/bin/env node

import fs from 'node:fs';

import { deriveAmoVersion } from './sign-firefox-release.mjs';

function parseCliArgs(argv) {
  for (let index = 0; index < argv.length; index += 1) {
    const arg = argv[index] ?? '';
    const next = argv[index + 1] ?? '';

    switch (arg) {
      case '--payload-hash':
        return next;
      case '--help':
      case '-h':
        console.log(`Usage:
  node firefox-release-amo-version.mjs --payload-hash <sha256>
`);
        process.exit(0);
        break;
      default:
        if (!arg.startsWith('-')) {
          return arg;
        }
        throw new Error(`Unknown argument: ${arg}`);
    }
  }

  return '';
}

try {
  const payloadHash = parseCliArgs(process.argv.slice(2));
  const manifest = JSON.parse(fs.readFileSync(new URL('./manifest.json', import.meta.url), 'utf8'));
  process.stdout.write(deriveAmoVersion({ payloadHash, baseVersion: manifest.version }));
} catch (error) {
  console.error(
    `[firefox-release-amo-version] ${error instanceof Error ? error.message : String(error)}`
  );
  process.exitCode = 1;
}
