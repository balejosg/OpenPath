import assert from 'node:assert/strict';
import test from 'node:test';

import {
  classifyRequirementState,
  watchRequirements,
} from '../../scripts/require-release-quality-gate.mjs';

const sha = '93f8d1d585c87342b62d003c4377b65dd0d3ad8e';
const ciRequirement = { workflowName: 'CI', jobName: 'CI Success' };
const e2eRequirement = { workflowName: 'E2E Tests', jobName: 'E2E Summary' };

function runDetails({ status = 'completed', conclusion = null, jobs = [] } = {}) {
  return {
    status,
    conclusion,
    jobs,
    url: 'https://example.invalid/run',
    workflowName: 'CI',
  };
}

function workflowRun({ databaseId, workflowName, status, conclusion }) {
  return {
    databaseId,
    status,
    conclusion,
    headSha: sha,
    createdAt: '2026-12-09T10:00:00Z',
    url: `https://example.invalid/runs/${databaseId}`,
    workflowName,
  };
}

function fakeGh({ runsByWorkflow = {}, detailsByRunId = {}, calls = [] } = {}) {
  return (args) => {
    calls.push(args);

    if (args[0] === 'run' && args[1] === 'list') {
      const workflowName = args[args.indexOf('--workflow') + 1];
      return runsByWorkflow[workflowName] ?? [];
    }
    if (args[0] === 'run' && args[1] === 'view') {
      return detailsByRunId[args[2]];
    }

    throw new Error(`unexpected gh call: ${args.join(' ')}`);
  };
}

test('classifyRequirementState returns pending for an in-progress run', () => {
  assert.equal(
    classifyRequirementState(runDetails({ status: 'in_progress' }), 'CI Success'),
    'pending'
  );
});

test('classifyRequirementState returns the summary job conclusion', () => {
  const cases = [
    ['success', 'success'],
    ['failure', 'failure'],
    ['cancelled', 'failure'],
  ];

  for (const [jobConclusion, expected] of cases) {
    assert.equal(
      classifyRequirementState(
        runDetails({
          status: 'completed',
          conclusion: jobConclusion,
          jobs: [{ name: 'CI Success', status: 'completed', conclusion: jobConclusion }],
        }),
        'CI Success'
      ),
      expected,
      `summary job conclusion ${jobConclusion} should classify as ${expected}`
    );
  }
});

test('classifyRequirementState fails when the summary job is missing', () => {
  assert.equal(
    classifyRequirementState(runDetails({ status: 'completed', jobs: [] }), 'CI Success'),
    'failure'
  );
});

test('watchRequirements stops at the first terminal failure', async () => {
  const calls = [];
  const sleeps = [];
  const detailsByRunId = {
    101: runDetails({
      status: 'in_progress',
      jobs: [{ name: 'CI Success', status: 'in_progress', conclusion: null }],
    }),
    202: runDetails({
      status: 'completed',
      conclusion: 'failure',
      jobs: [{ name: 'E2E Summary', status: 'completed', conclusion: 'failure' }],
    }),
  };
  const result = await watchRequirements({
    repo: 'balejosg/OpenPath',
    sha,
    requirements: [ciRequirement, e2eRequirement],
    timeoutAt: 5000,
    pollSeconds: 30,
    ghJson: fakeGh({
      calls,
      runsByWorkflow: {
        CI: [workflowRun({ databaseId: 101, workflowName: 'CI', status: 'in_progress' })],
        'E2E Tests': [
          workflowRun({
            databaseId: 202,
            workflowName: 'E2E Tests',
            status: 'completed',
            conclusion: 'failure',
          }),
        ],
      },
      detailsByRunId,
    }),
    sleep: async (ms) => sleeps.push(ms),
    now: () => 1000,
  });

  assert.deepEqual(result, {
    outcome: 'terminal_failure',
    failures: [
      {
        workflowName: 'E2E Tests',
        jobName: 'E2E Summary',
        conclusion: 'failure',
        url: 'https://example.invalid/run',
      },
    ],
  });
  assert.deepEqual(sleeps, [], 'a terminal failure must not wait for another poll');
});

test('watchRequirements times out without a run', async () => {
  let currentTime = 1000;
  const result = await watchRequirements({
    repo: 'balejosg/OpenPath',
    sha,
    requirements: [ciRequirement],
    timeoutAt: 1500,
    pollSeconds: 30,
    ghJson: fakeGh(),
    sleep: () => Promise.resolve(),
    now: () => {
      const value = currentTime;
      currentTime += 1000;
      return value;
    },
  });

  assert.deepEqual(result, { outcome: 'timeout', failures: [] });
});

test('watchRequirements succeeds when every summary is green', async () => {
  const sleeps = [];
  const result = await watchRequirements({
    repo: 'balejosg/OpenPath',
    sha,
    requirements: [ciRequirement, e2eRequirement],
    timeoutAt: 5000,
    pollSeconds: 30,
    ghJson: fakeGh({
      runsByWorkflow: {
        CI: [
          workflowRun({
            databaseId: 101,
            workflowName: 'CI',
            status: 'completed',
            conclusion: 'success',
          }),
        ],
        'E2E Tests': [
          workflowRun({
            databaseId: 202,
            workflowName: 'E2E Tests',
            status: 'completed',
            conclusion: 'success',
          }),
        ],
      },
      detailsByRunId: {
        101: runDetails({
          status: 'completed',
          conclusion: 'success',
          jobs: [{ name: 'CI Success', status: 'completed', conclusion: 'success' }],
        }),
        202: runDetails({
          status: 'completed',
          conclusion: 'success',
          jobs: [{ name: 'E2E Summary', status: 'completed', conclusion: 'success' }],
        }),
      },
    }),
    sleep: async (ms) => sleeps.push(ms),
    now: () => 1000,
  });

  assert.deepEqual(result, { outcome: 'success', failures: [] });
  assert.deepEqual(sleeps, [], 'all-green requirements must not sleep');
});
