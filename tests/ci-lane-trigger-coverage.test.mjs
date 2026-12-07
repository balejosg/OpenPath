import assert from 'node:assert/strict';
import { test } from 'node:test';

import { CI_LANE_CATALOG } from '../scripts/lib/ci-lane-catalog.mjs';
import { readText } from './repo-config/support.mjs';

const WORKFLOW_FILES = {
  'e2e-tests': '.github/workflows/e2e-tests.yml',
  ci: '.github/workflows/ci.yml',
};

function parseOnPaths(workflowText, workflowFile, event) {
  const lines = workflowText.split('\n');
  const onIndex = lines.indexOf('on:');
  assert.notEqual(onIndex, -1, `${workflowFile} should declare on:`);
  const eventIndex = lines.indexOf(`  ${event}:`, onIndex);
  assert.notEqual(eventIndex, -1, `${workflowFile} should declare on.${event}`);

  let pathsIndex = eventIndex + 1;
  while (pathsIndex < lines.length && lines[pathsIndex] !== '    paths:') {
    assert.ok(
      lines[pathsIndex].startsWith('    ') || lines[pathsIndex] === '',
      `${workflowFile} on.${event} should not have unexpected content before paths:`
    );
    pathsIndex += 1;
  }
  assert.notEqual(pathsIndex, lines.length, `${workflowFile} on.${event}.paths should exist`);

  const paths = [];
  for (let index = pathsIndex + 1; index < lines.length; index += 1) {
    const line = lines[index];
    if (line === '') {
      continue;
    }
    if (!line.startsWith('      - ')) {
      break;
    }

    let value = line.slice(8).trim();
    if (
      (value.startsWith("'") && value.endsWith("'")) ||
      (value.startsWith('"') && value.endsWith('"'))
    ) {
      value = value.slice(1, -1);
    }
    paths.push(value);
  }

  return paths;
}

function matchesTriggerEntry(file, entry) {
  if (entry.endsWith('/**')) {
    return file.startsWith(entry.slice(0, -3));
  }
  if (entry.includes('*')) {
    throw new Error(`unsupported on.*.paths form: ${entry}`);
  }

  return file === entry;
}

test('every lane example is covered by its workflow push and pull_request triggers', () => {
  for (const [workflow, workflowFile] of Object.entries(WORKFLOW_FILES)) {
    const workflowText = readText(workflowFile);
    const pushPaths = parseOnPaths(workflowText, workflowFile, 'push');
    const pullRequestPaths =
      workflow === 'ci' ? parseOnPaths(workflowText, workflowFile, 'pull_request') : null;

    if (pullRequestPaths) {
      assert.deepEqual(
        [...pullRequestPaths].sort(),
        [...pushPaths].sort(),
        'ci.yml on.pull_request.paths should mirror on.push.paths'
      );
    }

    for (const lane of CI_LANE_CATALOG[workflow].lanes) {
      for (const example of lane.examples.positive) {
        assert.ok(
          pushPaths.some((entry) => matchesTriggerEntry(example, entry)),
          `${workflow} should trigger on ${example}, which selects ${lane.output}`
        );
        if (pullRequestPaths) {
          assert.ok(
            pullRequestPaths.some((entry) => matchesTriggerEntry(example, entry)),
            `${workflow} should trigger pull requests on ${example}, which selects ${lane.output}`
          );
        }
      }
    }
  }
});

test('the trigger parser rejects unsupported glob forms', () => {
  assert.equal(matchesTriggerEntry('api/src/app.ts', 'api/**'), true);
  assert.equal(matchesTriggerEntry('api/src/app.ts', 'package.json'), false);
  assert.throws(() => matchesTriggerEntry('api/src/app.ts', 'api/*.ts'), /unsupported/);
});
