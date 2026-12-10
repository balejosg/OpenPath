import assert from 'node:assert/strict';
import { test } from 'node:test';

import { CI_LANE_CATALOG } from '../scripts/lib/ci-lane-catalog.mjs';
import { readText } from './repo-config/support.mjs';

const WORKFLOW_FILES = {
  'e2e-tests': '.github/workflows/e2e-tests.yml',
  ci: '.github/workflows/ci.yml',
};

function parseOnEventBlock(workflowText, workflowFile, event) {
  const lines = workflowText.split('\n');
  const onIndex = lines.indexOf('on:');
  assert.notEqual(onIndex, -1, `${workflowFile} should declare on:`);
  const eventIndex = lines.indexOf(`  ${event}:`, onIndex);
  assert.notEqual(eventIndex, -1, `${workflowFile} should declare on.${event}`);

  let endIndex = eventIndex + 1;
  while (endIndex < lines.length) {
    const line = lines[endIndex];
    if (line !== '' && !line.startsWith('    ')) {
      break;
    }
    endIndex += 1;
  }

  return lines.slice(eventIndex + 1, endIndex);
}

function parseOnPaths(workflowText, workflowFile, event) {
  const block = parseOnEventBlock(workflowText, workflowFile, event);
  const pathsIndex = block.indexOf('    paths:');
  if (pathsIndex === -1) {
    return null;
  }

  const paths = [];
  for (let index = pathsIndex + 1; index < block.length; index += 1) {
    const line = block[index];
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

function uncoveredLaneExamples(catalog, pushPaths, pullRequestPaths) {
  const uncovered = [];

  for (const lane of catalog.lanes) {
    for (const example of lane.examples.positive) {
      if (pushPaths !== null && !pushPaths.some((entry) => matchesTriggerEntry(example, entry))) {
        uncovered.push({ example, lane: lane.output, event: 'push' });
      }
      if (
        pullRequestPaths !== null &&
        !pullRequestPaths.some((entry) => matchesTriggerEntry(example, entry))
      ) {
        uncovered.push({ example, lane: lane.output, event: 'pull_request' });
      }
    }
  }

  return uncovered;
}

test('every lane example is covered by its workflow push and pull_request triggers', () => {
  for (const [workflow, workflowFile] of Object.entries(WORKFLOW_FILES)) {
    const workflowText = readText(workflowFile);
    const pushPaths = parseOnPaths(workflowText, workflowFile, 'push');
    const pullRequestPaths =
      workflow === 'ci' ? parseOnPaths(workflowText, workflowFile, 'pull_request') : null;

    if (pushPaths !== null && pullRequestPaths !== null) {
      assert.deepEqual(
        [...pullRequestPaths].sort(),
        [...pushPaths].sort(),
        'ci.yml on.pull_request.paths should mirror on.push.paths'
      );
    }

    const uncovered = uncoveredLaneExamples(CI_LANE_CATALOG[workflow], pushPaths, pullRequestPaths);
    assert.deepEqual(
      uncovered,
      [],
      `${workflow} is missing triggers for ${uncovered
        .map(({ event, example, lane }) => `${example} (${event}, ${lane})`)
        .join(', ')}`
    );
  }
});

test('a workflow without on.<event>.paths covers every lane example', () => {
  const workflowText = [
    'on:',
    '  push:',
    '    branches: [main]',
    '  workflow_dispatch:',
    'jobs: {}',
    '',
  ].join('\n');

  const pushPaths = parseOnPaths(workflowText, 'synthetic.yml', 'push');

  assert.equal(pushPaths, null);
  assert.deepEqual(uncoveredLaneExamples(CI_LANE_CATALOG.ci, pushPaths, null), []);
});

test('a paths list that misses a positive example still fails', () => {
  const workflowText = [
    'on:',
    '  push:',
    '    branches: [main]',
    '    paths:',
    "      - 'linux/**'",
    'jobs: {}',
    '',
  ].join('\n');
  const catalog = {
    lanes: [
      {
        output: 'delivery_contracts',
        examples: { positive: ['api/src/routes/health.ts'], negative: [] },
      },
    ],
  };

  const pushPaths = parseOnPaths(workflowText, 'synthetic.yml', 'push');

  assert.deepEqual(uncoveredLaneExamples(catalog, pushPaths, null), [
    { example: 'api/src/routes/health.ts', lane: 'delivery_contracts', event: 'push' },
  ]);
});

test('ci and e2e workflows run on every main push', () => {
  for (const [workflow, workflowFile] of Object.entries(WORKFLOW_FILES)) {
    const workflowText = readText(workflowFile);
    const pushBlock = parseOnEventBlock(workflowText, workflowFile, 'push').join('\n');

    assert.equal(
      parseOnPaths(workflowText, workflowFile, 'push'),
      null,
      `${workflowFile} should not filter main pushes with on.push.paths`
    );
    assert.match(pushBlock, /branches: \[main\]/, `${workflowFile} should push on main`);

    if (workflow === 'ci') {
      assert.equal(
        parseOnPaths(workflowText, workflowFile, 'pull_request'),
        null,
        'ci.yml should not filter pull requests with on.pull_request.paths'
      );
    }
  }
});

test('the trigger parser rejects unsupported glob forms', () => {
  assert.equal(matchesTriggerEntry('api/src/app.ts', 'api/**'), true);
  assert.equal(matchesTriggerEntry('api/src/app.ts', 'package.json'), false);
  assert.throws(() => matchesTriggerEntry('api/src/app.ts', 'api/*.ts'), /unsupported/);
});
