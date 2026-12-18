import assert from 'node:assert/strict';
import { describe, test } from 'node:test';
import {
  assertAnyStepRunIncludes,
  assertMainPushWithoutPathFilter,
  assertNoStepRunMatches,
  assertNoTriggers,
  assertNoYamlValueMatches,
  assertStepOrder,
  assertTargetsMainOnly,
  collectYamlScalars,
  findStep,
  findStepIndex,
  getAllSteps,
  getJob,
  getJobEntries,
  getJobNeeds,
  getRunsOn,
  getStepRuns,
  getSteps,
  getTriggers,
  getUsedActions,
  hasEnvKey,
  hasTrigger,
  parseWorkflowYaml,
  readYamlFile,
  requireStep,
} from './helpers/workflow-yaml.mjs';

describe('workflow-yaml helper unit tests', () => {
  test('eliminates the comment trap for negative and positive guards', () => {
    const workflow = parseWorkflowYaml(
      `
name: Comment Trap Sample
on:
  push:
    branches: [main]
  workflow_dispatch:
jobs:
  build:
    runs-on: ubuntu-latest
    # actions/checkout@v4
    # github.event.before
    # continue-on-error: true
    steps:
      # actions/checkout@v6
      - name: Run check
        run: echo ok
`,
      'comment-trap.yml'
    );

    assertNoYamlValueMatches(
      workflow,
      'actions/checkout@v4',
      'YAML comments mentioning forbidden actions must not trigger negative guards'
    );
    assertNoYamlValueMatches(
      workflow,
      'github.event.before',
      'YAML comments mentioning github.event.before must not trigger negative guards'
    );
    assertNoYamlValueMatches(
      workflow,
      'continue-on-error',
      'YAML comments mentioning continue-on-error must not trigger negative guards'
    );

    const usedActions = getUsedActions(workflow);
    assert.ok(
      !usedActions.includes('actions/checkout@v6'),
      'YAML comments mentioning actions/checkout@v6 must not satisfy positive action guards'
    );
  });

  test('real negative guards block forbidden values in uses, run, env, with, if, runs-on, and on.push.paths', () => {
    const workflow = parseWorkflowYaml(
      `
name: Real Forbidden Values
on:
  push:
    branches: [main]
    paths:
      - 'api/**'
jobs:
  test:
    runs-on: windows-2022
    env:
      JWT_SECRET: hardcoded
    steps:
      - name: Checkout
        uses: actions/checkout@v4
        with:
          persist-credentials: true
      - name: Script
        if: github.event.before != ''
        run: echo "gitleaks detect"
`,
      'forbidden-values.yml'
    );

    assert.throws(() =>
      assertMainPushWithoutPathFilter(workflow, 'forbidden-values.yml', 'no paths allowed')
    );
    assert.throws(() =>
      assertNoYamlValueMatches(workflow, 'actions/checkout@v4', 'no checkout@v4')
    );
    assert.throws(() =>
      assertNoYamlValueMatches(workflow, 'gitleaks detect', 'no gitleaks detect')
    );
    assert.throws(() =>
      assertNoYamlValueMatches(workflow, 'github.event.before', 'no event.before')
    );
    assert.throws(() => assertNoYamlValueMatches(workflow, 'windows-2022', 'no windows-2022'));
    assert.throws(() => assertNoStepRunMatches(workflow, 'gitleaks detect', 'no gitleaks detect'));
    assert.equal(hasEnvKey(workflow, 'JWT_SECRET'), true);
    assert.equal(getJob(workflow, 'test').steps[0].with['persist-credentials'], true);
  });

  test('resilient to YAML formatting, flow vs block lists, null triggers, reordered keys, and inline comments', () => {
    const flowWorkflow = parseWorkflowYaml(
      `
name: Flow Style
on:
  push:
    branches: [main]
  workflow_dispatch:
jobs:
  a:
    runs-on: [self-hosted, Windows, X64]
    steps:
      - id: step-a
        if: always()
        name: Step A
        run: echo a
  b:
    needs: a
    runs-on: ubuntu-latest
    strategy:
      fail-fast: false
      # comment between strategy keys
      max-parallel: 1
    steps:
      - name: Step B
        run: echo b
`,
      'flow.yml'
    );

    const blockWorkflow = parseWorkflowYaml(
      `
name: Block Style
on:
  push:
    branches:
      - main
  workflow_dispatch: {}
jobs:
  a:
    runs-on:
      - self-hosted
      - Windows
      - X64
    steps:
      - name: Step A
        id: step-a
        if: always()
        run: echo a
  b:
    needs:
      - a
    runs-on: ubuntu-latest
    strategy:
      max-parallel: 1
      fail-fast: false
    steps:
      - name: Step B
        run: echo b
`,
      'block.yml'
    );

    for (const wf of [flowWorkflow, blockWorkflow]) {
      assert.equal(hasTrigger(wf, 'workflow_dispatch'), true);
      assert.equal(hasTrigger(wf, 'pull_request'), false);
      assertNoTriggers(wf, ['pull_request', 'schedule'], 'no PR or schedule');
      assertTargetsMainOnly(wf, 'sample.yml');
      assertMainPushWithoutPathFilter(wf, 'sample.yml', 'no paths');
      assert.deepEqual(Object.keys(getTriggers(wf)).sort(), ['push', 'workflow_dispatch']);

      const jobA = getJob(wf, 'a');
      const jobB = getJob(wf, 'b');
      assert.deepEqual(getRunsOn(jobA), ['self-hosted', 'Windows', 'X64']);
      assert.deepEqual(getRunsOn(jobB), ['ubuntu-latest']);
      assert.deepEqual(getJobNeeds(jobA), []);
      assert.deepEqual(getJobNeeds(jobB), ['a']);
      assert.equal(jobB.strategy['fail-fast'], false);
      assert.equal(jobB.strategy['max-parallel'], 1);

      const stepA = requireStep(jobA, 'Step A');
      assert.equal(stepA.id, 'step-a');
      assert.equal(stepA.if, 'always()');
      assert.equal(getJobEntries(wf).length, 2);
      assert.equal(getAllSteps(wf).length, 2);
      assert.deepEqual(getStepRuns(wf), ['echo a', 'echo b']);
      assertAnyStepRunIncludes(wf, 'echo b', 'should include echo b');
      assert.ok(collectYamlScalars(wf).length > 0);
    }
  });

  test('enforces step ordering by real steps[] index even when earlier comments mention later steps', () => {
    const orderedJob = parseWorkflowYaml(
      `
name: Ordered
on: workflow_dispatch
jobs:
  run:
    runs-on: ubuntu-latest
    steps:
      - name: First step
        run: echo first
      - name: Second step
        run: echo second
`,
      'ordered.yml'
    ).jobs.run;

    assertStepOrder(orderedJob, 'First step', 'Second step', 'First must precede Second');
    assert.equal(findStepIndex(orderedJob, 'First step'), 0);
    assert.equal(findStep(orderedJob, (s) => s.run === 'echo second')?.name, 'Second step');

    const reversedJob = parseWorkflowYaml(
      `
name: Reversed
on: workflow_dispatch
jobs:
  run:
    runs-on: ubuntu-latest
    steps:
      # - name: First step
      - name: Second step
        run: |
          # First step
          echo second
      - name: First step
        run: echo first
`,
      'reversed.yml'
    ).jobs.run;

    assert.throws(() =>
      assertStepOrder(reversedJob, 'First step', 'Second step', 'First must precede Second')
    );
    assert.throws(() =>
      assertStepOrder(reversedJob, 'Missing step', 'Second step', 'Missing step must fail')
    );
  });

  test('reads non-workflow YAML files through readYamlFile', () => {
    const compose = readYamlFile('api/docker-compose.yml');

    assert.equal(typeof compose.services, 'object');
    assert.ok(compose.services.api, 'docker-compose.yml should expose the api service');
    assert.ok(
      compose.services['windows-offline-installer-provision'],
      'docker-compose.yml should expose the provisioner service'
    );
    assert.equal(typeof compose.services, 'object');
  });

  test('supports composite actions via runs.steps', () => {
    const action = parseWorkflowYaml(
      `
name: Sample Action
runs:
  using: composite
  steps:
    - name: Restore cache
      uses: actions/cache/restore@v5
    - name: Save cache
      uses: actions/cache/save@v5
`,
      'action.yml'
    );

    assert.equal(getSteps(action).length, 2);
    assert.deepEqual(getUsedActions(action), ['actions/cache/restore@v5', 'actions/cache/save@v5']);
    assertStepOrder(action, 'Restore cache', 'Save cache', 'Restore must precede Save');
  });
});
