import { existsSync, readFileSync, writeFileSync } from 'node:fs';
import { dirname, resolve } from 'node:path';
import { fileURLToPath } from 'node:url';

const scriptPath = fileURLToPath(import.meta.url);
export const projectRoot = resolve(dirname(scriptPath), '..');

export const RECOVERY_SCRIPT = 'windows/scripts/Recover-OpenPathAgentUpdate.ps1';

export const REGIONS = [
  {
    name: 'EndpointLocks core',
    source: 'windows/lib/internal/EndpointLocks.ps1',
    begin:
      '# BEGIN GENERATED: EndpointLocks core. Source: lib/internal/EndpointLocks.ps1. Run: npm run windows:recovery-core',
    end: '# END GENERATED: EndpointLocks core',
  },
  {
    name: 'AgentUpdate.Transaction core',
    source: 'windows/lib/internal/AgentUpdate.Transaction.ps1',
    begin:
      '# BEGIN GENERATED: AgentUpdate.Transaction core. Source: lib/internal/AgentUpdate.Transaction.ps1. Run: npm run windows:recovery-core',
    end: '# END GENERATED: AgentUpdate.Transaction core',
  },
];

function normalize(text) {
  return text.replace(/\r\n/g, '\n').replace(/\r/g, '\n');
}

function detectNewline(text) {
  return text.includes('\r\n') ? '\r\n' : '\n';
}

function toTargetNewlines(text, newline) {
  return normalize(text).split('\n').join(newline);
}

export function replaceRegion(targetText, region, sourceText) {
  const newline = detectNewline(targetText);
  const lines = normalize(targetText).split('\n');
  const begin = lines.indexOf(region.begin);
  const end = lines.indexOf(region.end);
  if (begin < 0 || end < 0) {
    throw new Error(`Missing generated marker for ${region.name}`);
  }
  if (end < begin) {
    throw new Error(`Generated markers out of order for ${region.name}`);
  }
  if (lines.indexOf(region.begin, begin + 1) >= 0 || lines.indexOf(region.end, end + 1) >= 0) {
    throw new Error(`Duplicate generated marker for ${region.name}`);
  }
  const replacement = ['', ...normalize(sourceText).replace(/\n$/, '').split('\n'), ''];
  const next = [...lines.slice(0, begin + 1), ...replacement, ...lines.slice(end)];
  return toTargetNewlines(next.join('\n'), newline);
}

export function buildRecoveryScript(rootDir = projectRoot) {
  const targetPath = resolve(rootDir, RECOVERY_SCRIPT);
  let target = readFileSync(targetPath, 'utf8');
  for (const region of REGIONS) {
    const source = readFileSync(resolve(rootDir, region.source), 'utf8');
    target = replaceRegion(target, region, source);
  }
  return target;
}

export function syncRecoveryCore(rootDir = projectRoot, { check = false } = {}) {
  const targetPath = resolve(rootDir, RECOVERY_SCRIPT);
  const current = existsSync(targetPath) ? readFileSync(targetPath, 'utf8') : '';
  const next = buildRecoveryScript(rootDir);
  if (current === next) {
    return false;
  }
  if (check) {
    throw new Error(`${RECOVERY_SCRIPT} is out of date; run npm run windows:recovery-core`);
  }
  writeFileSync(targetPath, next);
  return true;
}

if (process.argv[1] && resolve(process.argv[1]) === scriptPath) {
  const changed = syncRecoveryCore(projectRoot, { check: process.argv.includes('--check') });
  if (changed) {
    console.log('Updated the generated recovery core regions.');
  }
}
