// Structured YAML contract tests for Firefox AMO signing, Debian package
// workflows, prerelease-deb, and reusable APT/Pages publishing.
import assert from 'node:assert/strict';
import { readFileSync } from 'node:fs';
import { resolve } from 'node:path';
import { test } from 'node:test';
import {
  assertAnyStepRunIncludes,
  assertNoStepRunMatches,
  assertNoYamlValueMatches,
  assertStepOrder,
  getAllSteps,
  getJob,
  getJobNeeds,
  getUsedActions,
  hasTrigger,
  readAction,
  readWorkflow,
  requireStep,
} from './helpers/workflow-yaml.mjs';
import { projectRoot, readText } from './support.mjs';

test('prerelease deb publish keys off the CI Success summary job instead of the workflow conclusion', () => {
  const prereleaseWorkflow = readWorkflow('.github/workflows/prerelease-deb.yml');
  const ciSuccessJob = getJob(prereleaseWorkflow, 'ci-success', 'prerelease-deb.yml');

  assert.equal(
    ciSuccessJob.name,
    'Inspect CI Success summary job',
    'prerelease-deb.yml should inspect the CI Success summary job before building prerelease artifacts'
  );
  const inspectStep = requireStep(
    ciSuccessJob,
    (step) => typeof step?.run === 'string' && step.run.includes('select(.name == "CI Success")'),
    'prerelease-deb.yml should query the triggering CI workflow jobs to recover CI Success'
  );
  assert.ok(
    inspectStep.run.includes('actions/runs/${{ github.event.workflow_run.id }}/jobs'),
    'prerelease-deb.yml should query the triggering CI workflow jobs so it can recover the canonical CI Success result'
  );
  assert.ok(
    inspectStep.run.includes('select(.name == "CI Success")'),
    'prerelease-deb.yml should key prerelease publishing off the CI Success summary job'
  );
  assert.ok(
    Object.hasOwn(ciSuccessJob.outputs ?? {}, 'ci_success_conclusion'),
    'prerelease-deb.yml should expose the recovered CI Success job conclusion as an output'
  );

  const buildJob = getJob(prereleaseWorkflow, 'build-prerelease', 'prerelease-deb.yml');
  assert.ok(
    String(buildJob.if ?? '').includes(
      "needs.ci-success.outputs.ci_success_conclusion == 'success'"
    ),
    'prerelease-deb.yml should allow prerelease publishing when the CI Success summary job passed'
  );
  assertNoYamlValueMatches(
    prereleaseWorkflow,
    "github.event.workflow_run.conclusion == 'success'",
    'prerelease-deb.yml should depend on the canonical CI Success summary rather than a broad workflow conclusion'
  );
});

test('prerelease deb supports generic workflow dispatch from the dispatched ref', () => {
  const prereleaseWorkflow = readWorkflow('.github/workflows/prerelease-deb.yml');
  const ciSuccessJob = getJob(prereleaseWorkflow, 'ci-success', 'prerelease-deb.yml');
  const buildJob = getJob(prereleaseWorkflow, 'build-prerelease', 'prerelease-deb.yml');
  const releaseGateJob = getJob(prereleaseWorkflow, 'release-quality-gate', 'prerelease-deb.yml');

  assert.ok(
    hasTrigger(prereleaseWorkflow, 'workflow_dispatch') &&
      hasTrigger(prereleaseWorkflow, 'workflow_run'),
    'prerelease-deb.yml should allow generic manual dispatch while preserving workflow_run triggering'
  );
  assert.ok(
    Object.hasOwn(ciSuccessJob.outputs ?? {}, 'prerelease_sha'),
    'prerelease-deb.yml should expose one resolved prerelease SHA for all downstream jobs'
  );
  assertAnyStepRunIncludes(
    ciSuccessJob,
    'echo "prerelease_sha=${{ github.sha }}"',
    'workflow_dispatch prerelease runs should resolve the dispatched ref SHA from github.sha'
  );
  assertAnyStepRunIncludes(
    ciSuccessJob,
    'echo "prerelease_sha=${{ github.event.workflow_run.head_sha }}"',
    'workflow_run prerelease runs should keep using the triggering CI workflow head SHA'
  );
  const checkoutStep = requireStep(
    buildJob,
    (step) => typeof step?.uses === 'string' && step.uses.startsWith('actions/checkout@'),
    'prerelease build should checkout the resolved prerelease SHA'
  );
  assert.equal(
    checkoutStep.with?.ref,
    '${{ needs.ci-success.outputs.prerelease_sha }}',
    'prerelease build should checkout the resolved prerelease SHA'
  );
  assertAnyStepRunIncludes(
    releaseGateJob,
    '--sha "${{ needs.ci-success.outputs.prerelease_sha }}"',
    'prerelease release gate should require evidence for the resolved prerelease SHA'
  );
});

test('Debian package workflows block package creation behind the Release Quality Gate', () => {
  const buildDebWorkflow = readWorkflow('.github/workflows/build-deb.yml');
  const prereleaseWorkflow = readWorkflow('.github/workflows/prerelease-deb.yml');

  for (const [name, workflow] of [
    ['build-deb.yml', buildDebWorkflow],
    ['prerelease-deb.yml', prereleaseWorkflow],
  ]) {
    const releaseGateJob = getJob(workflow, 'release-quality-gate', name);
    const packageJob =
      name === 'build-deb.yml'
        ? getJob(workflow, 'build', name)
        : getJob(workflow, 'build-prerelease', name);

    assert.equal(
      releaseGateJob.name,
      'Release Quality Gate',
      `${name} should concentrate missing E2E/installer evidence in a Release Quality Gate job`
    );
    assertAnyStepRunIncludes(
      releaseGateJob,
      'scripts/require-release-quality-gate.mjs',
      `${name} should use the shared release quality gate helper`
    );
    assertAnyStepRunIncludes(
      releaseGateJob,
      '--require "E2E Tests::E2E Summary"',
      `${name} should require green E2E evidence before package jobs run`
    );
    assertAnyStepRunIncludes(
      releaseGateJob,
      '--require "Installer Contracts::Installer Contracts Success"',
      `${name} should require green installer evidence before package jobs run`
    );
    assert.ok(
      getJobNeeds(packageJob).includes('release-quality-gate'),
      `${name} package creation should wait for Release Quality Gate`
    );
  }
});

test('Firefox release signing workflows are resilient to AMO throttling and reruns', () => {
  const buildDebWorkflow = readWorkflow('.github/workflows/build-deb.yml');
  const prereleaseWorkflow = readWorkflow('.github/workflows/prerelease-deb.yml');
  const firefoxAssetsWorkflow = readWorkflow('.github/workflows/firefox-release-assets.yml');
  const prepareAction = readAction('.github/actions/prepare-firefox-release-artifacts/action.yml');
  const buildPrereleaseDebAction = readAction('.github/actions/build-prerelease-deb/action.yml');

  assert.ok(
    prereleaseWorkflow.concurrency && typeof prereleaseWorkflow.concurrency === 'object',
    'prerelease-deb.yml should cancel obsolete prerelease signing waits instead of queueing them'
  );
  assert.equal(
    prereleaseWorkflow.concurrency['cancel-in-progress'],
    true,
    'prerelease-deb.yml should keep only the newest prerelease run active for the branch'
  );

  for (const [name, workflow] of [
    ['build-deb.yml', buildDebWorkflow],
    ['prerelease-deb.yml', prereleaseWorkflow],
  ]) {
    assertNoYamlValueMatches(
      workflow,
      '2.0.${{ github.run_number }}.${{ github.run_attempt }}',
      `${name} should let the Firefox release action derive stable AMO versions from the payload hash`
    );
    assertNoYamlValueMatches(
      workflow,
      '2.0.${{ github.run_number }}"',
      `${name} should not reuse the same AMO version across reruns`
    );
    assertNoStepRunMatches(
      workflow,
      'npm run sign:firefox-release',
      `${name} should not call AMO signing directly from the Debian workflow`
    );
  }

  assert.ok(
    getUsedActions(buildDebWorkflow).includes(
      './.github/actions/prepare-firefox-release-artifacts'
    ),
    'build-deb.yml should prepare Firefox release artifacts through the cache-aware action'
  );
  assert.ok(
    getUsedActions(prereleaseWorkflow).includes('./.github/actions/build-prerelease-deb'),
    'prerelease-deb.yml should build the prerelease package through the shared composite action'
  );

  const prereleasePrepareStep = requireStep(
    buildPrereleaseDebAction,
    (step) => step?.uses === './.github/actions/prepare-firefox-release-artifacts',
    'build-prerelease-deb should prepare Firefox release artifacts through the cache-aware action'
  );
  assert.equal(
    String(prereleasePrepareStep.with?.['sign-on-cache-miss']),
    'false',
    'prerelease publishing should reuse cached signed Firefox assets but avoid new AMO signing waits'
  );
  assert.equal(
    String(prereleasePrepareStep.with?.['require-signed-artifacts']),
    'false',
    'prerelease publishing should allow fallback browser assets while runtime health rejects disabled Firefox extensions'
  );

  const buildDebRequireStep = getAllSteps(buildDebWorkflow).find(
    (step) => String(step?.env?.OPENPATH_REQUIRE_FIREFOX_RELEASE_ARTIFACTS) === '1'
  );
  assert.ok(
    buildDebRequireStep ||
      String(buildDebWorkflow.env?.OPENPATH_REQUIRE_FIREFOX_RELEASE_ARTIFACTS) === '1',
    'stable Debian publishing should still require signed Firefox release artifacts in the Debian package'
  );
  assertNoYamlValueMatches(
    prereleaseWorkflow,
    'OPENPATH_REQUIRE_FIREFOX_RELEASE_ARTIFACTS',
    'prerelease publishing should not block unstable Linux packages on AMO approval'
  );

  assertAnyStepRunIncludes(
    prepareAction,
    'firefox-release-payload-hash.mjs',
    'cache-aware Firefox release action should key reuse by the release payload hash'
  );
  assertStepOrder(
    prepareAction,
    (step) =>
      typeof step?.run === 'string' && step.run.includes('firefox-release-payload-hash.mjs'),
    (step) => typeof step?.run === 'string' && step.run.includes('firefox-release-amo-version.mjs'),
    'cache-aware Firefox release action should derive the AMO version after computing the payload hash'
  );
  assert.equal(
    prepareAction.inputs?.['amo-version']?.required,
    false,
    'cache-aware Firefox release action should make amo-version an optional override'
  );
  assertAnyStepRunIncludes(
    prepareAction,
    'firefox-release-amo-version.mjs',
    'cache-aware Firefox release action should derive amo-version when omitted'
  );
  assert.ok(
    getUsedActions(prepareAction).includes('actions/cache/restore@v5'),
    'cache-aware Firefox release action should restore previously signed release artifacts with the current cache restore major'
  );
  assert.ok(
    getUsedActions(prepareAction).includes('actions/cache/save@v5'),
    'cache-aware Firefox release action should save newly signed release artifacts with the current cache save major'
  );
  assertNoYamlValueMatches(
    prepareAction,
    'actions/cache/restore@v4',
    'cache-aware Firefox release action should not use the previous cache restore major'
  );
  assertNoYamlValueMatches(
    prepareAction,
    'actions/cache/save@v4',
    'cache-aware Firefox release action should not use the previous cache save major'
  );
  assertAnyStepRunIncludes(
    prepareAction,
    'verify-firefox-release-artifacts.mjs',
    'cache-aware Firefox release action should verify restored and newly signed artifacts'
  );
  assertAnyStepRunIncludes(
    prepareAction,
    'npm run sign:firefox-release',
    'cache-aware Firefox release action should still sign through AMO when the cache misses'
  );
  assertAnyStepRunIncludes(
    prepareAction,
    'npm run build:firefox-source',
    'cache-aware Firefox release action should build source archive for AMO submissions'
  );
  assertAnyStepRunIncludes(
    prepareAction,
    'npm run verify:amo-submission',
    'cache-aware Firefox release action should verify AMO submission metadata'
  );

  const signStep = requireStep(
    prepareAction,
    (step) => step?.id === 'sign-firefox-release',
    'cache-aware Firefox release action should define id: sign-firefox-release'
  );
  assert.equal(
    signStep['continue-on-error'],
    true,
    'cache-aware Firefox release action should inspect failed AMO signing before applying the release gate'
  );
  assert.ok(
    Object.hasOwn(signStep.env ?? {}, 'WEB_EXT_SIGN_SOURCE_CODE_ARCHIVE') &&
      Object.hasOwn(signStep.env ?? {}, 'WEB_EXT_AMO_METADATA'),
    'cache-aware Firefox release action should attach source and reviewer metadata to AMO submissions'
  );
  assert.equal(
    signStep.env?.WEB_EXT_SIGN_MAX_THROTTLE_WAIT_SECONDS,
    '${{ inputs.max-throttle-wait-seconds }}',
    'cache-aware Firefox release action should wire the throttle wait input into signing'
  );
  assert.equal(
    signStep.env?.WEB_EXT_SIGN_RETRY_BUFFER_SECONDS,
    '${{ inputs.retry-buffer-seconds }}',
    'cache-aware Firefox release action should wire the retry buffer input into signing'
  );
  assert.equal(
    signStep.env?.WEB_EXT_SIGN_MAX_RETRIES,
    '${{ inputs.max-retries }}',
    'cache-aware Firefox release action should wire the retry count input into signing'
  );
  assert.equal(
    signStep.env?.WEB_EXT_SIGN_APPROVAL_TIMEOUT_SECONDS,
    '${{ inputs.approval-timeout-seconds }}',
    'cache-aware Firefox release action should wire the approval timeout input into signing'
  );
  assert.equal(
    signStep.env?.WEB_EXT_SIGN_TOTAL_TIMEOUT_SECONDS,
    '${{ inputs.total-timeout-seconds }}',
    'cache-aware Firefox release action should wire the total timeout input into signing'
  );
  assert.equal(
    signStep.env?.WEB_EXT_SIGN_PROCESS_TIMEOUT_BUFFER_SECONDS,
    '${{ inputs.process-timeout-buffer-seconds }}',
    'cache-aware Firefox release action should wire the process timeout buffer input into signing'
  );

  assert.equal(
    String(prepareAction.inputs?.['approval-timeout-seconds']?.default),
    '1200',
    'cache-aware Firefox release action should leave 10 minutes of the 30-minute budget for AMO recovery'
  );
  assert.equal(
    String(prepareAction.inputs?.['total-timeout-seconds']?.default),
    '1800',
    'cache-aware Firefox release action should bound total AMO signing time to 30 minutes by default'
  );
  assert.equal(
    String(prepareAction.inputs?.['process-timeout-buffer-seconds']?.default),
    '120',
    'cache-aware Firefox release action should keep a bounded web-ext parent-process buffer'
  );
  assert.equal(
    String(prepareAction.inputs?.['max-throttle-wait-seconds']?.default),
    '2700',
    'cache-aware Firefox release action should keep the long throttle wait as the stable default'
  );
  assert.equal(
    String(prepareAction.inputs?.['max-retries']?.default),
    '2',
    'cache-aware Firefox release action should keep two AMO retries as the stable default'
  );
  assert.equal(
    String(prepareAction.inputs?.['retry-buffer-seconds']?.default),
    '30',
    'cache-aware Firefox release action should keep the retry buffer as the stable default'
  );
  assert.equal(
    String(prepareAction.inputs?.['sign-on-cache-miss']?.default),
    'true',
    'cache-aware Firefox release action should default to signing on cache miss for stable release safety'
  );
  assert.equal(
    String(prepareAction.inputs?.['require-signed-artifacts']?.default),
    'true',
    'cache-aware Firefox release action should default to requiring signed artifacts for stable release safety'
  );
  assert.ok(
    Object.hasOwn(prepareAction.outputs ?? {}, 'artifact-source') &&
      Object.hasOwn(prepareAction.outputs ?? {}, 'signed-artifacts-present') &&
      Object.hasOwn(prepareAction.outputs ?? {}, 'release-state'),
    'cache-aware Firefox release action should report whether artifacts came from cache, signing, or were skipped'
  );
  assertAnyStepRunIncludes(
    prepareAction,
    'steps.sign-firefox-release.outcome',
    'cache-aware Firefox release action should inspect failed AMO signing before applying the release gate'
  );
  for (const state of [
    'cache-hit',
    'fresh-signing',
    'manual-review-required',
    'timeout',
    'hard-failure',
  ]) {
    assertAnyStepRunIncludes(
      prepareAction,
      state,
      `cache-aware Firefox release action should surface ${state} as an explicit release state`
    );
  }
  assertAnyStepRunIncludes(
    prepareAction,
    'amo-signing-state.json',
    'cache-aware Firefox release action should read amo-signing-state.json'
  );
  assertAnyStepRunIncludes(
    prepareAction,
    'fileStatus=unreviewed',
    'cache-aware Firefox release action should detect repeated AMO unreviewed status'
  );
  assertAnyStepRunIncludes(
    prepareAction,
    'Manual AMO review required',
    'cache-aware Firefox release action should turn repeated AMO unreviewed status into a manual-review-required action error'
  );
  assertAnyStepRunIncludes(
    prepareAction,
    'Skipping AMO signing',
    'cache-aware Firefox release action should have an explicit non-blocking cache-miss path'
  );
  assert.ok(
    buildPrereleaseDebAction.outputs?.['artifact-source']?.value?.includes(
      'steps.firefox-release.outputs.artifact-source'
    ) ||
      getAllSteps(buildPrereleaseDebAction).some(
        (step) =>
          typeof step?.run === 'string' &&
          step.run.includes('steps.firefox-release.outputs.artifact-source')
      ),
    'prerelease publishing should summarize whether signed Firefox assets were cached or skipped'
  );

  assert.deepEqual(
    firefoxAssetsWorkflow.on?.workflow_run?.workflows,
    ['CI'],
    'Firefox release assets should be seeded after main CI'
  );
  assert.ok(
    hasTrigger(firefoxAssetsWorkflow, 'workflow_dispatch'),
    'Firefox release assets should allow manual reseeding'
  );
  assertAnyStepRunIncludes(
    firefoxAssetsWorkflow,
    'select(.name == "CI Success")',
    'Firefox release asset seeding should wait for the canonical CI Success job'
  );
  assert.ok(
    Object.values(firefoxAssetsWorkflow.jobs ?? {}).some((job) =>
      String(job?.if ?? '').includes("ci_success_conclusion == 'success'")
    ),
    'Firefox release asset seeding should gate on ci_success_conclusion == success'
  );

  const seedPrepareStep = requireStep(
    getAllSteps(firefoxAssetsWorkflow),
    (step) => step?.uses === './.github/actions/prepare-firefox-release-artifacts',
    'Firefox release asset seeding should reuse the cache-aware signing action'
  );
  assert.equal(
    seedPrepareStep.with?.['amo-version'],
    '${{ needs.resolve-source.outputs.amo_version }}',
    'Firefox release asset seeding should forward manual AMO version override'
  );
  assertAnyStepRunIncludes(
    firefoxAssetsWorkflow,
    'github.event.inputs.amo-version',
    'Firefox release asset seeding should allow manual AMO version override for stuck AMO recoveries'
  );
  assertNoYamlValueMatches(
    firefoxAssetsWorkflow,
    '2.0.${{ github.run_number }}.${{ github.run_attempt }}',
    'Firefox release asset seeding should use payload-stable AMO versions instead of creating a new version per run'
  );

  const uploadAssetsStep = requireStep(
    getAllSteps(firefoxAssetsWorkflow),
    (step) => step?.uses === 'actions/upload-artifact@v7',
    'Firefox release asset seeding should upload reusable payload-hash artifacts'
  );
  assert.equal(
    uploadAssetsStep.with?.name,
    'openpath-firefox-release-assets-${{ steps.firefox-release.outputs.payload-hash }}',
    'Firefox release asset seeding should publish reusable payload-hash artifacts'
  );
  const uploadPath = String(uploadAssetsStep.with?.path ?? '');
  assert.ok(
    uploadPath.includes('firefox-extension/payload-hash.txt') &&
      uploadPath.includes('firefox-extension/dist/**') &&
      uploadPath.includes('firefox-extension/build/firefox-release/**'),
    'Firefox release asset seeding should publish dist and signed release files'
  );
  assertNoYamlValueMatches(
    firefoxAssetsWorkflow,
    '--fallback-repo',
    'OpenPath Firefox release asset seeding must stay generic and avoid downstream wrapper fallback logic'
  );
  assertNoYamlValueMatches(
    firefoxAssetsWorkflow,
    'source_repo',
    'OpenPath Firefox release asset seeding must stay generic and avoid downstream wrapper fallback logic'
  );

  const buildDebPrepareStep = requireStep(
    getAllSteps(buildDebWorkflow),
    (step) => step?.uses === './.github/actions/prepare-firefox-release-artifacts',
    'build-deb.yml should invoke prepare-firefox-release-artifacts'
  );
  assert.notEqual(
    String(buildDebPrepareStep.with?.['approval-timeout-seconds'] ?? ''),
    '0',
    'stable Debian publishing should not disable the web-ext approval timeout'
  );

  const firefoxPackageJson = JSON.parse(
    readFileSync(resolve(projectRoot, 'firefox-extension/package.json'), 'utf8')
  );
  assert.equal(
    firefoxPackageJson.devDependencies?.['web-ext'],
    '10.10.0',
    'Firefox AMO signing should use a pinned repo-local web-ext version'
  );

  const signingScript = readText('firefox-extension/sign-firefox-release.mjs');
  assert.ok(
    signingScript.includes("'--no-install'"),
    'Firefox AMO signing should not let npx install or float web-ext at runtime'
  );
  assert.ok(
    signingScript.includes('timeout: attemptTimeoutMs'),
    'Firefox AMO signing should enforce a parent process timeout around web-ext'
  );
});

test('APT publisher retries a transient GitHub Pages deploy failure once', () => {
  const workflow = readWorkflow('.github/workflows/reusable-deb-publish.yml');
  const deployJob = getJob(workflow, 'publish', 'reusable-deb-publish.yml');

  assertStepOrder(
    deployJob,
    'Deploy to GitHub Pages',
    'Wait before retrying the GitHub Pages deploy',
    'the Pages deploy must be followed by a wait step before retry'
  );
  assertStepOrder(
    deployJob,
    'Wait before retrying the GitHub Pages deploy',
    'Retry GitHub Pages deploy after a transient failure',
    'the wait step must precede the retry step'
  );
  assertStepOrder(
    deployJob,
    'Retry GitHub Pages deploy after a transient failure',
    'Sync deployed Pages source back to gh-pages',
    'the Pages deploy must be followed by a single retry before the gh-pages sync'
  );

  const firstAttempt = requireStep(deployJob, 'Deploy to GitHub Pages');
  assert.equal(firstAttempt.id, 'deployment');
  assert.equal(firstAttempt['continue-on-error'], true);
  assert.equal(firstAttempt.uses, 'actions/deploy-pages@v4');

  const waitStep = requireStep(deployJob, 'Wait before retrying the GitHub Pages deploy');
  assert.equal(waitStep.if, "steps.deployment.outcome == 'failure'");
  assert.equal(String(waitStep.run ?? '').trim(), 'sleep 60');

  const retryStep = requireStep(deployJob, 'Retry GitHub Pages deploy after a transient failure');
  assert.equal(retryStep.if, "steps.deployment.outcome == 'failure'");
  assert.equal(retryStep.uses, 'actions/deploy-pages@v4');
  assert.equal(
    Object.hasOwn(retryStep, 'continue-on-error'),
    false,
    'a second failure must fail the job'
  );
});
