// Structured YAML contract tests for GitHub Actions versions, main-only triggers,
// trailer verification, self-hosted runner smoke workflows, and Codecov coverage.
import assert from 'node:assert/strict';
import { existsSync } from 'node:fs';
import { resolve } from 'node:path';
import { describe, test } from 'node:test';
import {
  assertAnyStepRunIncludes,
  assertNoStepRunMatches,
  assertNoTriggers,
  assertNoYamlValueMatches,
  assertTargetsMainOnly,
  getAllSteps,
  getJob,
  getJobEntries,
  getRunsOn,
  getUsedActions,
  hasEnvKey,
  hasTrigger,
  readAction,
  readWorkflow,
  requireStep,
} from './helpers/workflow-yaml.mjs';
import { projectRoot, readText } from './support.mjs';

describe('repository verification contract', () => {
  test('workflow helpers pin Node 24 compatible GitHub Action majors', () => {
    const cases = [
      {
        relativePath: '.github/workflows/ci.yml',
        requiredActions: ['actions/checkout@v6'],
        forbiddenValues: ['actions/checkout@v4'],
      },
      {
        relativePath: '.github/workflows/verify-trailers.yml',
        requiredActions: ['actions/checkout@v6'],
        forbiddenValues: ['actions/checkout@v4'],
      },
      {
        relativePath: '.github/workflows/security.yml',
        requiredActions: [
          'actions/setup-node@v6',
          'aquasecurity/trivy-action@v0.35.0',
          'github/codeql-action/init@v4',
          'github/codeql-action/analyze@v4',
          'github/codeql-action/upload-sarif@v4',
        ],
        requiredRuns: [
          'curl -fsSL --retry 5 --retry-all-errors -o "$archive"',
          'echo "${GITLEAKS_SHA256}  ${archive}" | sha256sum --check',
          'gitleaks dir . --redact --no-banner --no-color --verbose',
          'npm audit --audit-level=high --json > audit-report.json || true',
          'node scripts/check-npm-audit-critical.mjs audit-report.json',
        ],
        forbiddenValues: [
          'actions/setup-node@v4',
          'aquasecurity/trivy-action@master',
          'github/codeql-action/init@v3',
          'github/codeql-action/analyze@v3',
          'github/codeql-action/upload-sarif@v3',
          'gitleaks/gitleaks-action@',
          'gitleaks detect',
          'FORCE_JAVASCRIPT_ACTIONS_TO_NODE24',
        ],
      },
      {
        relativePath: '.github/workflows/release-scripts.yml',
        requiredActions: ['actions/checkout@v6', 'softprops/action-gh-release@v3'],
        forbiddenValues: ['actions/checkout@v4', 'softprops/action-gh-release@v2'],
      },
      {
        relativePath: '.github/workflows/release-extension.yml',
        requiredActions: ['actions/checkout@v6', 'softprops/action-gh-release@v3'],
        forbiddenValues: ['actions/checkout@v4', 'softprops/action-gh-release@v2'],
      },
      {
        relativePath: '.github/workflows/build-deb.yml',
        requiredActions: ['actions/checkout@v6', 'softprops/action-gh-release@v3'],
        forbiddenValues: ['actions/checkout@v4', 'softprops/action-gh-release@v2'],
      },
      {
        relativePath: '.github/workflows/firefox-release-assets.yml',
        requiredActions: ['actions/checkout@v6', 'actions/upload-artifact@v7'],
        forbiddenValues: ['actions/checkout@v4', 'actions/upload-artifact@v4'],
      },
      {
        relativePath: '.github/actions/setup-node/action.yml',
        isAction: true,
        requiredActions: ['actions/setup-node@v6'],
        forbiddenValues: ['actions/setup-node@v4'],
      },
      {
        relativePath: '.github/workflows/reusable-docker.yml',
        requiredActions: ['docker/login-action@v4'],
        forbiddenValues: ['FORCE_JAVASCRIPT_ACTIONS_TO_NODE24', 'docker/login-action@v3'],
      },
      {
        relativePath: '.github/actions/docker-build/action.yml',
        isAction: true,
        requiredActions: ['docker/setup-buildx-action@v4', 'docker/build-push-action@v7'],
        forbiddenValues: ['docker/setup-buildx-action@v3', 'docker/build-push-action@v6'],
      },
    ];

    for (const {
      relativePath,
      isAction,
      requiredActions = [],
      requiredRuns = [],
      forbiddenValues = [],
    } of cases) {
      const parsed = isAction ? readAction(relativePath) : readWorkflow(relativePath);
      const usedActions = getUsedActions(parsed);

      for (const action of requiredActions) {
        assert.ok(usedActions.includes(action), `${relativePath} should use ${action}`);
      }

      for (const snippet of requiredRuns) {
        assertAnyStepRunIncludes(parsed, snippet, `${relativePath} should include ${snippet}`);
      }

      for (const forbidden of forbiddenValues) {
        assertNoYamlValueMatches(
          parsed,
          forbidden,
          `${relativePath} should not include ${forbidden}`
        );
      }

      if (relativePath === '.github/workflows/security.yml') {
        assert.equal(
          parsed.env?.GITLEAKS_VERSION,
          '8.30.1',
          "security.yml should pin env.GITLEAKS_VERSION to '8.30.1'"
        );
        assert.equal(
          hasEnvKey(parsed, 'FORCE_JAVASCRIPT_ACTIONS_TO_NODE24'),
          false,
          'security.yml should not declare FORCE_JAVASCRIPT_ACTIONS_TO_NODE24'
        );
      }

      if (relativePath === '.github/workflows/reusable-docker.yml') {
        assert.equal(
          hasEnvKey(parsed, 'FORCE_JAVASCRIPT_ACTIONS_TO_NODE24'),
          false,
          'reusable-docker.yml should not declare FORCE_JAVASCRIPT_ACTIONS_TO_NODE24'
        );
      }
    }
  });
});

test('OpenPath workflows target main only', () => {
  for (const relativePath of [
    '.github/workflows/security.yml',
    '.github/workflows/installer-contracts.yml',
    '.github/workflows/e2e-tests.yml',
    '.github/workflows/release-extension.yml',
    '.github/workflows/release-scripts.yml',
  ]) {
    const workflow = readWorkflow(relativePath);
    assertTargetsMainOnly(workflow, relativePath);
  }
});

test('verify trailers workflow exempts dependency and release bots while enforcing human pushes', () => {
  const workflow = readWorkflow('.github/workflows/verify-trailers.yml');

  assert.ok(
    hasTrigger(workflow, 'pull_request'),
    'verify-trailers.yml should trigger on pull_request'
  );
  assert.ok(hasTrigger(workflow, 'push'), 'verify-trailers.yml should trigger on push');
  assertTargetsMainOnly(workflow, '.github/workflows/verify-trailers.yml');

  const steps = getAllSteps(workflow);
  const trailerStep = requireStep(
    steps,
    (step) => typeof step?.run === 'string' && step.run.includes('is_exempt_actor'),
    'verify-trailers.yml should define the trailer verification step'
  );

  assert.equal(trailerStep.env?.EVENT_NAME, '${{ github.event_name }}');
  assert.equal(trailerStep.env?.ACTOR, '${{ github.actor }}');
  assert.equal(trailerStep.env?.BEFORE_SHA, '${{ github.event.before }}');
  assert.equal(trailerStep.env?.AFTER_SHA, '${{ github.sha }}');

  for (const required of [
    'dependabot[bot]',
    'github-actions[bot]',
    'is_exempt_actor',
    'is_exempt_commit_author',
    'no-commits',
    'bot-exempt',
    'human-required',
    'Verified-by: pre-commit',
    'Commit $c missing verification marker',
  ]) {
    assert.ok(trailerStep.run.includes(required), `verify-trailers.yml should include ${required}`);
  }

  assert.ok(
    trailerStep.run.includes('git rev-list --no-merges "$BEFORE_SHA..$AFTER_SHA"'),
    'verify-trailers.yml should validate push ranges on main'
  );
  assert.ok(
    trailerStep.run.includes('git rev-list --no-merges "$base_ref"..HEAD'),
    'verify-trailers.yml should validate pull request ranges against the base branch'
  );
});

test('self-hosted Linux runner smoke workflow is manual and pinned to the OpenPath runner', () => {
  const smokeWorkflow = readWorkflow('.github/workflows/self-hosted-linux-runner-smoke.yml');

  assert.ok(
    hasTrigger(smokeWorkflow, 'workflow_dispatch'),
    'self-hosted runner smoke must only be manually dispatched'
  );
  assertNoTriggers(
    smokeWorkflow,
    ['pull_request', 'push'],
    'self-hosted runner smoke must not run on untrusted or automatic repository events'
  );

  const [, job] = getJobEntries(smokeWorkflow)[0] ?? [];
  assert.ok(job, 'self-hosted Linux runner smoke should define a job');
  assert.deepEqual(
    getRunsOn(job),
    ['self-hosted', 'Linux', 'X64', 'proxmox', 'openpath'],
    'self-hosted runner smoke should target only the OpenPath Linux runner labels'
  );
  assertAnyStepRunIncludes(
    job,
    'openpath-linux-102',
    'self-hosted runner smoke should verify the expected OpenPath runner name'
  );
  const checkoutStep = requireStep(
    job,
    (step) => step?.uses === 'actions/checkout@v6',
    'self-hosted runner smoke should use actions/checkout@v6'
  );
  assert.equal(
    checkoutStep.with?.['persist-credentials'],
    false,
    'self-hosted runner smoke should use checkout without persisted credentials'
  );
});

test('self-hosted Windows runner smoke workflow is manual and pinned to the OpenPath runner', () => {
  const smokeWorkflow = readWorkflow('.github/workflows/self-hosted-windows-runner-smoke.yml');

  assert.ok(
    hasTrigger(smokeWorkflow, 'workflow_dispatch'),
    'self-hosted Windows runner smoke must only be manually dispatched'
  );
  assertNoTriggers(
    smokeWorkflow,
    ['pull_request', 'push'],
    'self-hosted Windows runner smoke must not run on untrusted or automatic repository events'
  );

  const [, job] = getJobEntries(smokeWorkflow)[0] ?? [];
  assert.ok(job, 'self-hosted Windows runner smoke should define a job');
  assert.deepEqual(
    getRunsOn(job),
    ['self-hosted', 'Windows', 'X64', 'proxmox', 'openpath'],
    'self-hosted Windows runner smoke should target only the OpenPath Windows runner labels'
  );
  assertAnyStepRunIncludes(
    job,
    'openpath-windows-105',
    'self-hosted Windows runner smoke should verify the expected OpenPath runner name'
  );
  assertAnyStepRunIncludes(
    job,
    'win11-pro-full',
    'self-hosted Windows runner smoke should accept the second pool runner'
  );
  const checkoutStep = requireStep(
    job,
    (step) => step?.uses === 'actions/checkout@v6',
    'self-hosted Windows runner smoke should use actions/checkout@v6'
  );
  assert.equal(
    checkoutStep.with?.['persist-credentials'],
    false,
    'self-hosted Windows runner smoke should use checkout without persisted credentials'
  );
});

test('Codecov coverage uploads stay wired to active workflows and the README badge targets the app UI', () => {
  const readme = readText('README.md');
  const reusableTestWorkflow = readWorkflow('.github/workflows/reusable-test.yml');
  const reactSpaVitestConfig = readText('react-spa/vitest.config.ts');

  assert.ok(
    existsSync(resolve(projectRoot, '.github/workflows/coverage.yml')),
    'the repository should keep an active coverage workflow instead of a badge-only Codecov setup'
  );

  const coverageWorkflow = readWorkflow('.github/workflows/coverage.yml');

  assert.ok(
    readme.includes(
      '[![codecov](https://codecov.io/github/balejosg/openpath/graph/badge.svg)](https://app.codecov.io/github/balejosg/openpath)'
    ),
    'README.md should point the Codecov badge at the current Codecov app URL and GitHub badge path'
  );
  assert.ok(
    getUsedActions(coverageWorkflow).includes('./.github/workflows/reusable-test.yml'),
    'coverage.yml should invoke the reusable coverage test workflow'
  );

  const configuredTestTypes = getJobEntries(coverageWorkflow)
    .map(([, job]) => job?.with?.['test-type'])
    .filter(Boolean);
  for (const testType of ['api', 'web', 'spa', 'shared', 'domain-db', 'extension']) {
    assert.ok(
      configuredTestTypes.includes(testType),
      `coverage.yml should run the ${testType} coverage lane`
    );
  }

  assert.equal(
    reusableTestWorkflow.on?.workflow_call?.inputs?.['test-type']?.description,
    'Coverage lane to run (api, web, spa, shared, domain-db, extension)',
    'reusable-test.yml should restrict the reusable coverage workflow to the active Codecov lanes only'
  );

  const testJob = getJob(reusableTestWorkflow, 'test', 'reusable-test.yml');
  assertAnyStepRunIncludes(
    testJob,
    'case "${{ inputs.test-type }}" in',
    'reusable-test.yml should resolve lane-specific coverage configuration in one place'
  );
  requireStep(
    testJob,
    (step) => step?.run === '${{ steps.lane.outputs.test_command }}',
    'reusable-test.yml should run coverage lanes from the resolved lane configuration instead of per-lane duplicated steps'
  );

  const codecovStep = requireStep(
    testJob,
    (step) => typeof step?.uses === 'string' && step.uses.startsWith('codecov/codecov-action@'),
    'reusable-test.yml should upload coverage to Codecov'
  );
  assert.equal(
    codecovStep.with?.files,
    '${{ steps.lane.outputs.coverage_file }}',
    'reusable-test.yml should upload the Codecov report selected by the resolved lane configuration'
  );
  assert.equal(
    codecovStep.with?.flags,
    '${{ steps.lane.outputs.coverage_flag }}',
    'reusable-test.yml should upload the Codecov flag selected by the resolved lane configuration'
  );
  assert.equal(
    codecovStep.with?.fail_ci_if_error,
    true,
    'reusable-test.yml should fail the coverage lane when Codecov upload fails'
  );

  const uploadArtifactStep = requireStep(
    testJob,
    (step) => typeof step?.uses === 'string' && step.uses.startsWith('actions/upload-artifact@'),
    'reusable-test.yml should upload the coverage artifact directory'
  );
  assert.equal(
    uploadArtifactStep.with?.path,
    '${{ steps.lane.outputs.coverage_dir }}',
    'reusable-test.yml should upload only the coverage artifact directory for the active lane'
  );

  assert.ok(
    reactSpaVitestConfig.includes("reporter: ['text', 'json', 'html', 'lcov']"),
    'react-spa coverage should emit the LCOV file consumed by the Codecov workflow'
  );
  assert.equal(
    testJob.services?.postgres?.image,
    "${{ inputs.test-type == 'api' && 'postgres:16' || '' }}",
    'reusable-test.yml should only provision PostgreSQL for the API coverage lane'
  );

  const migrateStep = requireStep(
    testJob,
    (step) =>
      typeof step?.run === 'string' &&
      step.run.includes('npm run db:migrate --workspace=@openpath/api'),
    'reusable-test.yml should migrate PostgreSQL-backed coverage lanes with versioned migrations'
  );
  assert.equal(
    migrateStep.if,
    "steps.lane.outputs.needs_postgres == 'true'",
    'reusable-test.yml should gate database migrations on the resolved lane configuration'
  );
  assertNoStepRunMatches(
    reusableTestWorkflow,
    'npm run drizzle:push --workspace=@openpath/api',
    'reusable-test.yml should not mix db:push with versioned migrations in the same coverage lane'
  );

  const buildWorkspacesStep = requireStep(
    testJob,
    (step) => step?.uses === './.github/actions/build-workspaces',
    'reusable-test.yml should use ./.github/actions/build-workspaces'
  );
  assert.equal(
    buildWorkspacesStep.with?.['build-shared'],
    '${{ steps.lane.outputs.build_shared }}',
    'reusable-test.yml should derive shared build dependencies from the lane configuration'
  );
  assert.equal(
    buildWorkspacesStep.with?.['build-domain-db'],
    '${{ steps.lane.outputs.build_domain_db }}',
    'reusable-test.yml should derive domain-db build dependencies from the lane configuration'
  );
  assert.equal(
    buildWorkspacesStep.with?.['build-api'],
    '${{ steps.lane.outputs.build_api }}',
    'reusable-test.yml should derive API build dependencies from the lane configuration'
  );
  assert.equal(
    buildWorkspacesStep.with?.['build-extension'],
    '${{ steps.lane.outputs.build_extension }}',
    'reusable-test.yml should derive extension build dependencies from the lane configuration'
  );

  assertAnyStepRunIncludes(
    testJob,
    'test_command=npm run test:coverage --workspace=@openpath/react-spa',
    'reusable-test.yml should collect React SPA coverage before uploading to Codecov'
  );
  assertAnyStepRunIncludes(
    testJob,
    'coverage_flag=dashboard',
    'reusable-test.yml should map the dashboard lane to the dashboard Codecov flag'
  );
  assertAnyStepRunIncludes(
    testJob,
    'coverage_flag=firefox-extension',
    'reusable-test.yml should map the extension lane to the firefox-extension Codecov flag'
  );
  assertAnyStepRunIncludes(
    testJob,
    'build_extension=true',
    'reusable-test.yml should build the Firefox extension assets for the API coverage lane because token-delivery tests assert Windows manifest entries from firefox-extension/dist'
  );
  assertNoYamlValueMatches(
    reusableTestWorkflow,
    "inputs.test-type == 'integration'",
    'reusable-test.yml should stop carrying the old integration lane branches in the coverage workflow'
  );
  assertNoYamlValueMatches(
    reusableTestWorkflow,
    "inputs.test-type == 'bash'",
    'reusable-test.yml should stop carrying the old bash lane branches in the coverage workflow'
  );
  assert.equal(
    hasEnvKey(reusableTestWorkflow, 'JWT_SECRET'),
    false,
    'reusable-test.yml should not override JWT_SECRET in the API coverage lane because auth.test verifies the test-mode fallback secret path'
  );

  const ciWorkflow = readWorkflow('.github/workflows/ci.yml');
  assertAnyStepRunIncludes(
    ciWorkflow,
    'npm run db:migrate --workspace=@openpath/api',
    'ci.yml should bootstrap PostgreSQL-backed API checks with versioned migrations'
  );
  assertNoStepRunMatches(
    ciWorkflow,
    'npm run drizzle:push --workspace=@openpath/api',
    'ci.yml should not mix db:push with db:migrate in the same PostgreSQL setup flow'
  );
});
