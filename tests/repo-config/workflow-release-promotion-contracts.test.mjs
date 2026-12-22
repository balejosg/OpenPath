// Structured YAML contract tests for release-scripts, release-extension,
// prerelease-deb release gating, and publish-promotion-contract workflows.
import assert from 'node:assert/strict';
import { spawnSync } from 'node:child_process';
import { existsSync, mkdirSync, mkdtempSync, readFileSync, rmSync, writeFileSync } from 'node:fs';
import { tmpdir } from 'node:os';
import path from 'node:path';
import { test } from 'node:test';
import { RELEASE_INPUT_DEFINITIONS } from '../../scripts/openpath-release-inputs.mjs';
import {
  assertAnyStepRunIncludes,
  assertMainPushWithoutPathFilter,
  assertNoStepRunMatches,
  assertNoYamlValueMatches,
  assertStepOrder,
  getAllSteps,
  getJob,
  getJobNeeds,
  getRunsOn,
  getSteps,
  getTriggers,
  getUsedActions,
  hasTrigger,
  readWorkflow,
  requireStep,
} from './helpers/workflow-yaml.mjs';
import { readText } from './support.mjs';

test('release artifact workflows wait for same-commit quality evidence before publishing', () => {
  const prereleaseWorkflow = readWorkflow('.github/workflows/prerelease-deb.yml');
  const scriptsReleaseWorkflow = readWorkflow('.github/workflows/release-scripts.yml');
  const extensionReleaseWorkflow = readWorkflow('.github/workflows/release-extension.yml');
  const gateScript = readText('scripts/require-release-quality-gate.mjs');

  assert.ok(
    gateScript.includes('listWorkflowRuns') &&
      gateScript.includes('ghJson') &&
      gateScript.includes("'run',") &&
      gateScript.includes("'view',"),
    'release quality gate should inspect GitHub Actions runs and their summary jobs with gh'
  );
  assert.ok(
    gateScript.includes('--require') &&
      gateScript.includes('workflowName') &&
      gateScript.includes('jobName'),
    'release quality gate should require workflow/job pairs for the same SHA'
  );

  const prereleaseGateJob = getJob(
    prereleaseWorkflow,
    'release-quality-gate',
    'prerelease-deb.yml'
  );
  const prereleaseCiJob = getJob(prereleaseWorkflow, 'ci-success', 'prerelease-deb.yml');
  const prereleaseBuildJob = getJob(prereleaseWorkflow, 'build-prerelease', 'prerelease-deb.yml');
  const prereleasePublishJob = getJob(
    prereleaseWorkflow,
    'publish-prerelease',
    'prerelease-deb.yml'
  );

  assertAnyStepRunIncludes(
    prereleaseCiJob,
    'echo "prerelease_sha=${{ github.event.workflow_run.head_sha }}"',
    'prerelease-deb.yml should preserve the workflow_run CI head SHA'
  );
  assertAnyStepRunIncludes(
    prereleaseGateJob,
    '--sha "${{ needs.ci-success.outputs.prerelease_sha }}"',
    'prerelease-deb.yml should gate the resolved prerelease SHA'
  );
  for (const requirement of [
    '--require "CI::CI Success"',
    '--require "E2E Tests::E2E Summary"',
    '--require "Installer Contracts::Installer Contracts Success"',
  ]) {
    assertAnyStepRunIncludes(
      prereleaseGateJob,
      requirement,
      `prerelease-deb.yml should require ${requirement} before publishing`
    );
  }
  assert.deepEqual(
    getJobNeeds(prereleaseBuildJob),
    ['ci-success', 'release-quality-gate'],
    'prerelease package build should wait for the same-SHA release quality gate so red E2E cannot produce package artifacts'
  );
  assert.deepEqual(
    getJobNeeds(prereleasePublishJob),
    ['build-prerelease', 'release-quality-gate'],
    'prerelease publish should remain blocked on both the package build and the same-SHA release quality gate'
  );
  const prereleaseCheckout = requireStep(
    prereleaseBuildJob,
    (step) => typeof step?.uses === 'string' && step.uses.startsWith('actions/checkout@'),
    'prerelease build should checkout the exact resolved commit'
  );
  assert.equal(
    prereleaseCheckout.with?.ref,
    '${{ needs.ci-success.outputs.prerelease_sha }}',
    'prerelease build should checkout the exact resolved commit that passed the gate'
  );

  for (const [relativePath, workflow] of [
    ['.github/workflows/release-scripts.yml', scriptsReleaseWorkflow],
    ['.github/workflows/release-extension.yml', extensionReleaseWorkflow],
  ]) {
    const releaseJob = getJob(workflow, 'release', relativePath);
    const hasActionsRead =
      workflow.permissions?.actions === 'read' || releaseJob.permissions?.actions === 'read';
    assert.ok(
      hasActionsRead,
      `${relativePath} should grant read access to Actions metadata for the quality gate`
    );
    assertAnyStepRunIncludes(
      releaseJob,
      'node scripts/require-release-quality-gate.mjs',
      `${relativePath} should run the release quality gate`
    );
    assertAnyStepRunIncludes(
      releaseJob,
      '--sha "${{ github.sha }}"',
      `${relativePath} should gate the exact github.sha`
    );
    assertAnyStepRunIncludes(
      releaseJob,
      '--require "CI::CI Success"',
      `${relativePath} should require CI Success`
    );
    assertAnyStepRunIncludes(
      releaseJob,
      '--require "E2E Tests::E2E Summary"',
      `${relativePath} should require E2E Summary`
    );
    assertStepOrder(
      releaseJob,
      (step) =>
        typeof step?.run === 'string' &&
        step.run.includes('node scripts/require-release-quality-gate.mjs'),
      'Create and push tag',
      `${relativePath} should run the quality gate before creating a tag`
    );
    assertStepOrder(
      releaseJob,
      'Create and push tag',
      (step) => step?.uses === 'softprops/action-gh-release@v3',
      `${relativePath} should create the tag only after local package validation and before publishing the GitHub release`
    );
  }

  assertAnyStepRunIncludes(
    scriptsReleaseWorkflow,
    '--require "Installer Contracts::Installer Contracts Success"',
    'release-scripts.yml should require installer contract evidence before publishing installer artifacts'
  );
  assertNoStepRunMatches(
    scriptsReleaseWorkflow,
    'npm run test:installer:contracts',
    'release-scripts.yml should not duplicate installer contract execution after requiring same-SHA installer evidence'
  );
  assertAnyStepRunIncludes(
    extensionReleaseWorkflow,
    'npm test --workspace=@openpath/firefox-extension',
    'release-extension.yml should run the Firefox extension tests in the release job before publishing'
  );
});

test('release train cancels itself when a same-SHA quality requirement fails', () => {
  const workflow = readWorkflow('.github/workflows/release-scripts.yml');
  const watchJob = getJob(workflow, 'quality-watch', 'release-scripts.yml');
  const releaseJob = getJob(workflow, 'release', 'release-scripts.yml');

  assert.deepEqual(
    getJobNeeds(watchJob),
    [],
    'quality-watch should start with the release run instead of waiting for another job'
  );
  assert.deepEqual(
    getRunsOn(watchJob),
    ['ubuntu-latest'],
    'quality-watch should run on a GitHub-hosted Linux runner'
  );
  assert.equal(
    watchJob.permissions?.actions,
    'write',
    'quality-watch needs actions: write in its own job permissions so it can cancel its run'
  );

  const watchStep = requireStep(
    watchJob,
    (step) =>
      typeof step?.run === 'string' &&
      step.run.includes('node scripts/require-release-quality-gate.mjs') &&
      step.run.includes('--mode watch'),
    'quality-watch should run the release quality gate in watch mode'
  );
  const watchScript = watchStep.run;

  for (const requirement of [
    'CI::CI Success',
    'E2E Tests::E2E Summary',
    'Installer Contracts::Installer Contracts Success',
  ]) {
    assertAnyStepRunIncludes(
      releaseJob,
      `--require "${requirement}"`,
      `the release job should keep requiring ${requirement}`
    );
    assert.ok(
      watchScript.includes(`--require "${requirement}"`),
      `quality-watch should require the same ${requirement} pair as the release job`
    );
  }

  const failureBranchStart = watchScript.indexOf('if [ "$status" -eq 2 ]; then');
  const timeoutBranchStart = watchScript.indexOf('if [ "$status" -eq 3 ]; then');
  const failureBranch = watchScript.slice(failureBranchStart, timeoutBranchStart);
  assert.equal(
    watchScript.split('gh run cancel').length - 1,
    1,
    'quality-watch should call gh run cancel exactly once'
  );
  assert.ok(
    failureBranchStart !== -1 && failureBranch.includes('gh run cancel "${{ github.run_id }}"'),
    'quality-watch should cancel the run only inside the exit-code-2 branch'
  );
  assert.ok(
    /if \[ "\$status" -eq 3 \]; then[\s\S]*?exit 0/.test(watchScript),
    'quality-watch should exit clean on timeout so the release job keeps owning the wait'
  );
  assert.equal(
    workflow.permissions?.actions,
    'read',
    'the workflow-level permissions should stay read-only for Actions metadata'
  );
  assert.equal(
    workflow.permissions?.contents,
    'write',
    'the workflow-level permissions should keep contents: write'
  );
});

test('the release-scripts train publishes on push; standalone publishers stay manual-only', () => {
  const prereleaseWorkflow = readWorkflow('.github/workflows/prerelease-deb.yml');
  const scriptsReleaseWorkflow = readWorkflow('.github/workflows/release-scripts.yml');
  const extensionReleaseWorkflow = readWorkflow('.github/workflows/release-extension.yml');
  const templateJob = getJob(
    scriptsReleaseWorkflow,
    'windows-offline-template',
    'release-scripts.yml'
  );
  const prereleasePublishJob = getJob(
    prereleaseWorkflow,
    'publish-prerelease',
    'prerelease-deb.yml'
  );
  const extensionReleaseJob = getJob(extensionReleaseWorkflow, 'release', 'release-extension.yml');
  const manualOnlyCondition = /github\.event_name\s*==\s*'workflow_dispatch'/;

  assert.ok(
    !manualOnlyCondition.test(String(templateJob.if ?? '')),
    'the Windows offline template job must continue running on push so the real EXE E2E remains automatic'
  );
  for (const jobId of [
    'release',
    'release-scripts-success',
    'promotion-state',
    'build-prerelease-deb',
    'publish-prerelease',
    'promotion-contract',
    'dispatch-wedu-lab',
  ]) {
    const job = getJob(scriptsReleaseWorkflow, jobId, 'release-scripts.yml');
    assert.ok(
      !manualOnlyCondition.test(String(job.if ?? '')),
      `release-scripts ${jobId} must also run on main push, not only on workflow_dispatch`
    );
  }
  for (const [jobName, job] of [
    ['prerelease deb publish', prereleasePublishJob],
    ['Firefox extension release', extensionReleaseJob],
  ]) {
    assert.ok(
      manualOnlyCondition.test(String(job.if ?? '')),
      `${jobName} should publish only from an explicit workflow_dispatch run`
    );
  }
});

test('release train keeps publishing when verified reuse skips an ancestor job', () => {
  const releaseWorkflow = readWorkflow('.github/workflows/release-scripts.yml');

  // Without a status function GitHub prepends success() to a job condition, and
  // success() is false as soon as any ancestor was skipped. Reuse skips the
  // Windows qualification and/or the .deb jobs on purpose, so every job after
  // them must opt out and name the results it really requires.
  const requiredResults = {
    release: ['resolve-release-reuse'],
    'promotion-state': ['release-scripts-success'],
    'build-prerelease-deb': ['promotion-state'],
    'publish-prerelease': ['build-prerelease-deb'],
    'promotion-contract': ['promotion-state'],
    'dispatch-wedu-lab': ['release', 'promotion-state'],
  };

  for (const [jobId, requiredJobs] of Object.entries(requiredResults)) {
    const job = getJob(releaseWorkflow, jobId, 'release-scripts.yml');
    const condition = String(job.if ?? '');
    assert.match(
      condition,
      /^\$\{\{ !cancelled\(\) && /,
      `${jobId} should not inherit the implicit success() that skipped ancestors falsify`
    );
    for (const requiredJob of requiredJobs) {
      assert.ok(getJobNeeds(job).includes(requiredJob), `${jobId} should need ${requiredJob}`);
      assert.ok(
        condition.includes(`needs.${requiredJob}.result == 'success'`),
        `${jobId} should still require ${requiredJob} to succeed`
      );
    }
  }
});

test('release train publishes APT, v2 and WEDU only after the canonical Windows proof', () => {
  const releaseWorkflow = readWorkflow('.github/workflows/release-scripts.yml');
  const prereleaseWorkflow = readWorkflow('.github/workflows/prerelease-deb.yml');
  const promotionStateJob = getJob(releaseWorkflow, 'promotion-state', 'release-scripts.yml');
  const buildDebJob = getJob(releaseWorkflow, 'build-prerelease-deb', 'release-scripts.yml');
  const publishPrereleaseJob = getJob(releaseWorkflow, 'publish-prerelease', 'release-scripts.yml');
  const promotionContractJob = getJob(releaseWorkflow, 'promotion-contract', 'release-scripts.yml');
  const weduDispatchJob = getJob(releaseWorkflow, 'dispatch-wedu-lab', 'release-scripts.yml');

  assert.deepEqual(
    getJobNeeds(promotionStateJob),
    ['resolve-release-reuse', 'release', 'release-scripts-success'],
    'the promotion state guard must run only after the canonical release summary job'
  );
  assert.ok(
    String(promotionStateJob.if ?? '').includes(
      "needs.release-scripts-success.result == 'success'"
    ),
    'the promotion state guard must require release-scripts-success to succeed'
  );
  assert.deepEqual(
    getJobNeeds(buildDebJob),
    ['resolve-release-reuse', 'promotion-state'],
    'build-prerelease-deb should depend on promotion-state and the reuse decision'
  );
  assert.ok(
    String(buildDebJob.if ?? '').includes("needs.promotion-state.outputs.v2_exists == 'false'"),
    'the release train should skip APT republication when the exact-SHA v2 contract already exists'
  );
  assert.ok(
    String(buildDebJob.if ?? '').includes(
      "needs.resolve-release-reuse.outputs.reuse_linux_deb != 'true'"
    ),
    'the release train should skip the .deb rebuild when the verified ancestor package is reused'
  );
  assert.equal(
    publishPrereleaseJob.name,
    'Publish Prerelease to APT Repository',
    'the in-run APT publish must keep the canonical check-run name'
  );
  assert.equal(
    publishPrereleaseJob.uses,
    './.github/workflows/reusable-deb-publish.yml',
    'the in-run APT publish must keep the reusable publisher'
  );
  assert.deepEqual(
    getJobNeeds(promotionContractJob),
    ['resolve-release-reuse', 'promotion-state', 'publish-prerelease'],
    'the v2 contract should follow the in-run APT publish and the reuse decision'
  );
  assert.ok(
    String(promotionContractJob.if ?? '').includes(
      "needs.resolve-release-reuse.outputs.reuse_linux_deb == 'true' && needs.publish-prerelease.result == 'skipped'"
    ),
    'the v2 contract should still publish when a reused .deb skipped the APT publish'
  );
  assert.equal(
    promotionContractJob.uses,
    './.github/workflows/publish-promotion-contract.yml',
    'the v2 contract should invoke publish-promotion-contract.yml'
  );
  assert.equal(
    promotionContractJob.with?.openpath_sha,
    '${{ github.sha }}',
    'the v2 contract should publish for the same exact SHA'
  );
  assert.ok(
    String(weduDispatchJob.if ?? '').includes(
      "needs.promotion-state.outputs.wedu_green == 'false'"
    ),
    'WEDU should be dispatched only when no green WEDU evidence exists'
  );
  assert.ok(
    String(weduDispatchJob.if ?? '').includes(
      "needs.promotion-state.outputs.wedu_inherited != 'true'"
    ),
    'WEDU should not be dispatched again when a reused Windows release already has green WEDU evidence'
  );
  assertAnyStepRunIncludes(
    weduDispatchJob,
    '--ref "$TAG"',
    'WEDU should be dispatched on the immutable release tag'
  );
  assertAnyStepRunIncludes(
    weduDispatchJob,
    'wedu-captive-portal-lab.yml',
    'WEDU dispatch should target wedu-captive-portal-lab.yml'
  );
  for (const workflow of [releaseWorkflow, prereleaseWorkflow]) {
    assert.ok(
      getUsedActions(workflow).includes('./.github/actions/build-prerelease-deb'),
      'release and prerelease lanes should share the same prerelease Debian composite action'
    );
  }
});

test('release scripts workflow runs the release train for every main push', () => {
  const scriptsReleaseWorkflow = readWorkflow('.github/workflows/release-scripts.yml');

  assertMainPushWithoutPathFilter(
    scriptsReleaseWorkflow,
    'release-scripts.yml',
    'a push path filter would leave main SHAs without a v2 contract that downstream consumers cannot pin'
  );
  assert.ok(
    hasTrigger(scriptsReleaseWorkflow, 'workflow_dispatch'),
    'release-scripts.yml should support manual workflow_dispatch'
  );
});

test('release-scripts supersedes older push runs while isolating manual dispatches by run id', () => {
  const workflow = readWorkflow('.github/workflows/release-scripts.yml');

  assert.equal(
    workflow.concurrency?.group,
    "release-scripts-${{ github.event_name == 'workflow_dispatch' && github.run_id || github.ref }}",
    'push runs should group by ref, while each manual dispatch keeps its own run_id group'
  );
  assert.equal(
    workflow.concurrency?.['cancel-in-progress'],
    "${{ github.event_name != 'workflow_dispatch' }}",
    'a newer push should cancel the superseded train; manual dispatches neither cancel nor get cancelled'
  );
});

test('personalized HTTP evidence is validated before upload even after lane failure', () => {
  const workflow = readWorkflow('.github/workflows/release-scripts.yml');
  const job = getJob(workflow, 'windows-personalized-http-e2e', 'release-scripts.yml');

  assertStepOrder(
    job,
    'Validate personalized HTTP-to-EXE E2E evidence',
    'Upload personalized HTTP-to-EXE E2E evidence',
    'evidence validation must run before artifact upload'
  );
  assertStepOrder(
    job,
    'Upload personalized HTTP-to-EXE E2E evidence',
    'Upload exact HTTP-generated candidate',
    'the evidence upload should stay before the candidate upload'
  );

  const validateStep = requireStep(job, 'Validate personalized HTTP-to-EXE E2E evidence');
  assert.equal(validateStep.id, 'validate-personalized-evidence');
  assert.equal(validateStep.if, 'always()');
  assert.match(
    String(validateStep.run ?? ''),
    /windows-personalized-offline-installer-evidence\.json/
  );
  assert.match(
    String(validateStep.run ?? ''),
    /node scripts\/validate-windows-personalized-offline-installer-evidence\.mjs/,
    'the job should run the standalone evidence validator'
  );

  const uploadStep = requireStep(job, 'Upload personalized HTTP-to-EXE E2E evidence');
  assert.equal(
    uploadStep.if,
    "always() && steps.validate-personalized-evidence.outcome == 'success'",
    'invalid evidence must not be uploaded even when the lane failed'
  );
});

test('release scripts workflow builds the offline NSIS template on a pinned Windows runner', () => {
  const releaseWorkflow = readWorkflow('.github/workflows/release-scripts.yml');
  const templateJob = getJob(releaseWorkflow, 'windows-offline-template', 'release-scripts.yml');

  assert.deepEqual(getRunsOn(templateJob), ['windows-2025']);
  assert.ok(
    getUsedActions(templateJob).includes('joncloud/makensis-action@v4'),
    'windows-offline-template job should use joncloud/makensis-action@v4'
  );

  for (const required of [
    'choco install nsis --version=3.10',
    'nsis-hashes.json',
    'scripts/verify-nsis.ps1',
    'scripts/build-payload-manifest.mjs',
    'OpenPath-Windows-Setup-Template.exe',
  ]) {
    assertAnyStepRunIncludes(
      templateJob,
      required,
      `windows-offline-template job should include ${required}`
    );
  }

  assertAnyStepRunIncludes(
    templateJob,
    /supply-chain/i,
    'windows-offline-template job should annotate NSIS hash mismatches as supply-chain violations'
  );
  for (const step of getSteps(templateJob)) {
    assert.equal(
      Object.hasOwn(step?.with ?? {}, 'nsis-version'),
      false,
      'windows-offline-template should not pass the unsupported nsis-version action input'
    );
  }
});

test('release scripts Windows installer jobs reuse setup-node npm caching', () => {
  const workflow = readWorkflow('.github/workflows/release-scripts.yml');

  for (const jobId of ['windows-offline-template', 'windows-personalized-http-e2e']) {
    const job = getJob(workflow, jobId, 'release-scripts.yml');
    assert.ok(
      getSteps(job).some((step) => step?.uses === './.github/actions/setup-node'),
      `${jobId} should use ./.github/actions/setup-node for npm caching`
    );
    assert.equal(
      getSteps(job).some((step) => String(step?.run ?? '').trim() === 'npm ci'),
      false,
      `${jobId} should not run an uncached npm ci directly`
    );
  }
});

test('release scripts workflow publishes template assets while retaining the Windows zip', () => {
  const releaseWorkflow = readWorkflow('.github/workflows/release-scripts.yml');
  const releaseJob = getJob(releaseWorkflow, 'release', 'release-scripts.yml');
  const ghReleaseStep = requireStep(
    releaseJob,
    (step) => step?.uses === 'softprops/action-gh-release@v3',
    'release-scripts.yml should declare a GitHub Release step'
  );
  const assets = String(ghReleaseStep.with?.files ?? '');
  assert.ok(assets.length > 0, 'release-scripts.yml should declare release asset files');

  for (const asset of [
    'OpenPath-Windows-Setup-Template.exe',
    'OpenPath-Windows-Setup-Template.exe.sha256',
    'payload-manifest.json',
    'windows-v${{ steps.vars.outputs.version }}.zip',
  ]) {
    assert.ok(assets.includes(asset), `release assets should include ${asset}`);
  }
});

test('release-scripts tag publication is immutable and fail-closed', () => {
  const releaseWorkflow = readWorkflow('.github/workflows/release-scripts.yml');
  const releaseJob = getJob(releaseWorkflow, 'release', 'release-scripts.yml');

  assertStepOrder(
    releaseJob,
    'Create and push tag',
    'Create GitHub Release',
    'Create and push tag must precede Create GitHub Release'
  );

  const tagStep = requireStep(releaseJob, 'Create and push tag');
  assert.notEqual(tagStep['continue-on-error'], true);
  assert.doesNotMatch(String(tagStep.run ?? ''), /\|\|\s*echo/);
  for (const required of [
    'git rev-parse',
    'refs/tags/${{ steps.vars.outputs.tag }}',
    'push origin',
    'different target',
  ]) {
    assert.ok(
      String(tagStep.run ?? '').includes(required),
      `tag publication should include ${required}`
    );
  }
});

test('release-scripts tag push bypasses local hooks only in automation', () => {
  const releaseWorkflow = readWorkflow('.github/workflows/release-scripts.yml');
  const releaseJob = getJob(releaseWorkflow, 'release', 'release-scripts.yml');
  const tagStep = requireStep(releaseJob, 'Create and push tag');

  assert.match(
    String(tagStep.run ?? ''),
    /git -c core\.hooksPath=\/dev\/null push origin "refs\/tags\/\$TAG"/,
    'automation tag pushes should not recursively invoke the repository pre-push hook'
  );
});

test('release-scripts verifies existing GitHub Release assets before idempotent success', () => {
  const releaseWorkflow = readWorkflow('.github/workflows/release-scripts.yml');
  const releaseJob = getJob(releaseWorkflow, 'release', 'release-scripts.yml');

  for (const required of [
    'api.github.com/repos/$GITHUB_REPOSITORY/releases/tags/$TAG',
    'gh release download',
    'scripts/verify-openpath-release-assets.mjs verify-existing-release',
    'release_exists',
  ]) {
    assertAnyStepRunIncludes(
      releaseJob,
      required,
      `release-scripts.yml should include ${required} for existing release verification`
    );
  }

  assert.ok(
    getSteps(releaseJob).some(
      (step) => step?.if === "steps.existing-release.outputs.release_exists != 'true'"
    ),
    'release-scripts.yml should gate release publication on release_exists != true'
  );
});

test('promotion contract workflow uses canonical fingerprints and only publishes physically verified exact-SHA artifacts', () => {
  const workflow = readWorkflow('.github/workflows/publish-promotion-contract.yml');
  const publishJob = getJob(workflow, 'publish', 'publish-promotion-contract.yml');

  assert.ok(
    hasTrigger(workflow, 'workflow_dispatch'),
    'promotion workflow should support workflow_dispatch'
  );
  assert.ok(
    hasTrigger(workflow, 'workflow_call'),
    'promotion workflow should support workflow_call'
  );

  const checkoutStep = requireStep(
    publishJob,
    (step) => step?.uses === 'actions/checkout@v6',
    'promotion workflow should use actions/checkout@v6'
  );
  assert.equal(
    checkoutStep.with?.['fetch-depth'],
    0,
    'promotion workflow should checkout full history'
  );

  for (const required of [
    'scripts/require-release-quality-gate.mjs',
    '--sha "$OPENPATH_SHA"',
    '--require "CI::CI Success"',
    '--require "E2E Tests::E2E Summary"',
    '--require "Installer Contracts::Installer Contracts Success"',
    'scripts/publish-openpath-promotion-contract.mjs prepare',
    'scripts/publish-openpath-promotion-contract.mjs verify-linux-apt',
    'scripts/publish-openpath-promotion-contract.mjs verify-windows-release',
    'scripts/publish-openpath-promotion-contract.mjs',
    'publish-v2',
    'promotion-contracts/v2/',
    'openpath-release-inputs.mjs',
    'changed_components',
  ]) {
    assertAnyStepRunIncludes(publishJob, required, `promotion workflow should include ${required}`);
  }
  assert.ok(
    getSteps(publishJob).some((step) => String(step?.name ?? '').includes('physical')),
    'promotion workflow should verify changed artifacts physically'
  );

  for (const forbidden of [
    'latest.json',
    'current.json',
    'main.json',
    'makensis',
    'dpkg-deb --build',
    'tar -czf',
  ]) {
    assertNoYamlValueMatches(
      workflow,
      forbidden,
      `promotion workflow must not include ${forbidden}`
    );
  }
  assert.ok(
    !getAllSteps(workflow).some((step) => step?.['continue-on-error'] === true),
    'promotion workflow must not include continue-on-error: true'
  );

  assertStepOrder(
    publishJob,
    (step) => typeof step?.run === 'string' && step.run.includes('verify-linux-apt'),
    (step) => typeof step?.run === 'string' && step.run.includes('publish-v2'),
    'Linux physical verification must precede contract publication'
  );
  assertStepOrder(
    publishJob,
    (step) => typeof step?.run === 'string' && step.run.includes('verify-windows-release'),
    (step) => typeof step?.run === 'string' && step.run.includes('publish-v2'),
    'Windows physical verification must precede contract publication'
  );
});

// Runs a workflow step's own script, resolving only the expressions the test
// declares: an expression nobody declared is a contract change, not an empty string.
function runWorkflowScript(script, expressions, { cwd, env = {} }) {
  const resolved = script.replace(/\$\{\{\s*(.+?)\s*\}\}/g, (_match, expression) => {
    assert.ok(Object.hasOwn(expressions, expression), `unexpected expression: ${expression}`);
    return expressions[expression];
  });
  return spawnSync('bash', ['--noprofile', '--norc', '-eo', 'pipefail', '-c', resolved], {
    cwd,
    encoding: 'utf8',
    env: { ...process.env, ...env },
  });
}

function withScratch(callback) {
  const scratch = mkdtempSync(path.join(tmpdir(), 'release-partial-rerun-'));
  try {
    callback(scratch);
  } finally {
    rmSync(scratch, { recursive: true, force: true });
  }
}

const CONTRAST_RUN_ID = '50986328250';

function writeContrastEvidence(scratch, mode, attempt) {
  const name = `windows-policy-converter-contrast-${mode}-evidence-${CONTRAST_RUN_ID}-${attempt}`;
  const directory = path.join(scratch, 'contrast-evidence', name);
  mkdirSync(directory, { recursive: true });
  writeFileSync(path.join(directory, `contrast-${mode.toLowerCase()}-aggregate.json`), '{}');
  return directory;
}

function selectContrastEvidence(scratch) {
  const workflow = readWorkflow('.github/workflows/release-scripts.yml');
  const job = getJob(workflow, 'policy-converter-contrast-bundle', 'release-scripts.yml');
  const outputPath = path.join(scratch, 'github-output');
  writeFileSync(outputPath, '');
  const result = runWorkflowScript(
    requireStep(job, 'Keep the newest evidence of each contrast mode').run,
    { 'github.run_id': CONTRAST_RUN_ID },
    { cwd: scratch, env: { GITHUB_OUTPUT: outputPath } }
  );
  return { result, output: readFileSync(outputPath, 'utf8').trim().split('\n') };
}

test('contrast bundle pairs a rerun mode with the mode that already passed', () => {
  const workflow = readWorkflow('.github/workflows/release-scripts.yml');
  const job = getJob(workflow, 'policy-converter-contrast-bundle', 'release-scripts.yml');
  assert.equal(
    requireStep(job, 'Download both same-run contrast evidence artifacts').with?.pattern,
    'windows-policy-converter-contrast-*-evidence-${{ github.run_id }}-*',
    'a mode that passed in an earlier attempt of this run must still be downloaded'
  );
  assertStepOrder(
    job,
    'Keep the newest evidence of each contrast mode',
    'Require both contrast modes',
    'superseded evidence must be dropped before each mode is counted'
  );

  withScratch((scratch) => {
    const untouched = writeContrastEvidence(scratch, 'Untouched', 2);
    const failed = writeContrastEvidence(scratch, 'Started', 9);
    const rerun = writeContrastEvidence(scratch, 'Started', 10);

    const { result, output } = selectContrastEvidence(scratch);

    assert.equal(result.status, 0, result.stderr);
    assert.deepEqual(output, ['untouched-run-attempt=2', 'started-run-attempt=10']);
    assert.equal(existsSync(untouched), true);
    assert.equal(existsSync(rerun), true);
    assert.equal(existsSync(failed), false, 'superseded evidence must not reach the bundle');
  });
});

test('contrast bundle fails closed when a mode has no evidence', () => {
  withScratch((scratch) => {
    writeContrastEvidence(scratch, 'Untouched', 1);
    assert.notEqual(selectContrastEvidence(scratch).result.status, 0);
  });
});

test('release validates each evidence against the attempt that produced it', () => {
  const workflow = readWorkflow('.github/workflows/release-scripts.yml');
  const survivalJob = getJob(workflow, 'windows-desktop-survival', 'release-scripts.yml');
  const bundleJob = getJob(workflow, 'policy-converter-contrast-bundle', 'release-scripts.yml');
  const releaseJob = getJob(workflow, 'release', 'release-scripts.yml');

  assert.equal(
    survivalJob.outputs?.['evidence-run-attempt'],
    '${{ github.run_attempt }}',
    'a job kept from an earlier attempt must report the attempt it ran in'
  );
  const selectStep = requireStep(bundleJob, 'Keep the newest evidence of each contrast mode');
  for (const mode of ['untouched', 'started']) {
    assert.equal(
      bundleJob.outputs?.[`${mode}-run-attempt`],
      `\${{ steps.${selectStep.id}.outputs.${mode}-run-attempt }}`
    );
  }

  withScratch((scratch) => {
    for (const file of [
      'release-windows-desktop-survival/aggregate.json',
      'release-windows-binaries/OpenPath-Windows-Setup-Template.exe',
      'release-windows-http-candidate/OpenPath-personalized-download.exe',
      'release-windows-policy-converter-contrast/u/contrast-untouched-aggregate.json',
      'release-windows-policy-converter-contrast/s/contrast-started-aggregate.json',
    ]) {
      mkdirSync(path.join(scratch, path.dirname(file)), { recursive: true });
      writeFileSync(path.join(scratch, file), '{}');
    }
    // A stand-in node records which attempt each validator is asked to accept.
    const calls = path.join(scratch, 'calls');
    writeFileSync(path.join(scratch, 'node'), '#!/usr/bin/env bash\necho "$*" >> "$CALLS"\n', {
      mode: 0o755,
    });

    const result = runWorkflowScript(
      requireStep(releaseJob, 'Validate exact same-run Windows qualification bundle').run,
      {
        'github.sha': 'a'.repeat(40),
        'github.run_id': CONTRAST_RUN_ID,
        'needs.windows-desktop-survival.outputs.evidence-run-attempt': '3',
        'needs.policy-converter-contrast-bundle.outputs.untouched-run-attempt': '1',
        'needs.policy-converter-contrast-bundle.outputs.started-run-attempt': '2',
      },
      { cwd: scratch, env: { PATH: `${scratch}:${process.env.PATH ?? ''}`, CALLS: calls } }
    );

    assert.equal(result.status, 0, result.stderr);
    assert.deepEqual(
      readFileSync(calls, 'utf8')
        .trim()
        .split('\n')
        .map((call) => [
          /validate-windows-(.+)-evidence\.mjs/.exec(call)?.[1],
          /--mode (\w+)/.exec(call)?.[1],
          /--run-attempt (\S+)/.exec(call)?.[1],
        ]),
      [
        ['desktop-survival', undefined, '3'],
        ['policy-converter-contrast', 'Untouched', '1'],
        ['policy-converter-contrast', 'Started', '2'],
      ]
    );
  });
});

test('promotion contract publication requires the canonical same-SHA Windows release proof', () => {
  const promotionWorkflow = readWorkflow('.github/workflows/publish-promotion-contract.yml');
  const releaseWorkflow = readWorkflow('.github/workflows/release-scripts.yml');
  const releaseChecklist = readText('.github/RELEASE_CHECKLIST.md');
  const releaseJob = getJob(releaseWorkflow, 'release', 'release-scripts.yml');
  const successJob = getJob(releaseWorkflow, 'release-scripts-success', 'release-scripts.yml');

  assertAnyStepRunIncludes(
    promotionWorkflow,
    '--require "Release Installation Scripts::Release Scripts Success"',
    'promotion publication must require the canonical release workflow summary for the exact target SHA'
  );
  assert.equal(successJob.name, 'Release Scripts Success');

  const successNeeds = getJobNeeds(successJob);
  for (const requiredJob of [
    'windows-offline-template',
    'policy-converter-contrast',
    'policy-converter-contrast-bundle',
    'windows-personalized-http-e2e',
    'windows-desktop-survival',
    'release',
  ]) {
    assert.ok(
      successNeeds.includes(requiredJob),
      `the canonical release summary must depend on ${requiredJob}`
    );
  }
  assert.equal(successJob.if, '${{ always() }}');
  for (const requiredJob of [
    'windows-offline-template',
    'policy-converter-contrast',
    'windows-personalized-http-e2e',
    'release',
  ]) {
    assertAnyStepRunIncludes(
      successJob,
      `needs.${requiredJob}.result }}" != "success"`,
      `the canonical release summary must fail closed unless ${requiredJob} succeeded`
    );
  }

  const releaseNeeds = getJobNeeds(releaseJob);
  for (const requiredJob of [
    'windows-offline-template',
    'policy-converter-contrast',
    'policy-converter-contrast-bundle',
    'windows-personalized-http-e2e',
    'windows-desktop-survival',
  ]) {
    assert.ok(
      releaseNeeds.includes(requiredJob),
      `release publication must wait for ${requiredJob}`
    );
  }

  for (const requiredState of ['SOURCE FIXED', 'PROMOTED', 'DOWNSTREAM SHIPPED']) {
    assert.ok(
      releaseChecklist.includes(requiredState),
      `release completion reporting must distinguish ${requiredState}`
    );
  }
  for (const requiredIdentity of [
    'OpenPath target SHA',
    'promotion contract URL',
    'contract SHA-256',
    'Windows component source SHA',
    'Windows release tag',
    'Windows template SHA-256',
    'payload manifest SHA-256',
  ]) {
    assert.ok(
      releaseChecklist.includes(requiredIdentity),
      `promoted completion reporting must record ${requiredIdentity}`
    );
  }
});

test('promotion workflow keeps runner paths in step-level environments', () => {
  const workflow = readWorkflow('.github/workflows/publish-promotion-contract.yml');
  const publishJob = getJob(workflow, 'publish', 'publish-promotion-contract.yml');

  assert.ok(
    publishJob.env && typeof publishJob.env === 'object',
    'publish job should define an env block'
  );
  assertNoYamlValueMatches(
    publishJob.env,
    /runner\.temp/,
    'runner context is unavailable in jobs.<job_id>.env'
  );

  const fingerprintStep = requireStep(
    publishJob,
    (step) => String(step?.name ?? '').startsWith('Calculate canonical component fingerprints'),
    'publish job should define the canonical component fingerprints step'
  );
  assert.match(
    String(fingerprintStep.env?.PREPARATION_PATH ?? ''),
    /^\$\{\{ runner\.temp \}\}/,
    'preparation path should use runner.temp in step scope'
  );

  const verifyLinuxStep = requireStep(publishJob, 'Verify changed Linux artifact physically');
  assert.match(
    String(verifyLinuxStep.env?.EVIDENCE_ROOT ?? ''),
    /^\$\{\{ runner\.temp \}\}/,
    'evidence path should use runner.temp in step scope'
  );
});

test('canonical release input definitions are referenced by the promotion workflow and cover producer roots', () => {
  const workflow = readWorkflow('.github/workflows/publish-promotion-contract.yml');
  const releaseWorkflow = readWorkflow('.github/workflows/release-scripts.yml');

  assertAnyStepRunIncludes(
    workflow,
    'scripts/openpath-release-inputs.mjs',
    'promotion workflow should use the canonical release-input module'
  );
  for (const component of Object.keys(RELEASE_INPUT_DEFINITIONS)) {
    assertAnyStepRunIncludes(workflow, component, `promotion workflow should name ${component}`);
  }
  assertMainPushWithoutPathFilter(
    releaseWorkflow,
    'release-scripts.yml',
    'release-scripts.yml should stay triggered by every main push, covering every canonical producer root'
  );
});

test('release-scripts reuses verified ancestor artifacts fail-closed without skipping the same-SHA gate', () => {
  const workflow = readWorkflow('.github/workflows/release-scripts.yml');
  const resolveJob = getJob(workflow, 'resolve-release-reuse', 'release-scripts.yml');
  const releaseJob = getJob(workflow, 'release', 'release-scripts.yml');
  const successJob = getJob(workflow, 'release-scripts-success', 'release-scripts.yml');
  const triggers = getTriggers(workflow);

  assert.equal(
    triggers.workflow_dispatch?.inputs?.force_rebuild?.type,
    'boolean',
    'manual dispatches should declare an explicit force_rebuild boolean input'
  );
  assert.equal(
    triggers.workflow_dispatch?.inputs?.force_rebuild?.default,
    true,
    'manual dispatches should default to an explicit rebuild'
  );
  assert.deepEqual(
    getJobNeeds(resolveJob),
    [],
    'the reuse decision should start with the release run and never depend on skipped jobs'
  );
  assert.equal(
    String(resolveJob.if ?? '').trim(),
    '',
    'the reuse decision must run on every push; an empty reuse value would silently fail closed into a rebuild'
  );
  assert.ok(
    getSteps(resolveJob).some(
      (step) => step?.uses === 'actions/checkout@v6' && String(step?.with?.ref ?? '') === 'gh-pages'
    ),
    'the reuse decision should read the published v2 contracts and APT metadata from gh-pages'
  );
  assertAnyStepRunIncludes(
    resolveJob,
    'scripts/resolve-openpath-release-reuse.mjs resolve',
    'the reuse decision should call the fail-closed resolver'
  );
  assertAnyStepRunIncludes(
    resolveJob,
    '--force-rebuild "${{ inputs.force_rebuild == true }}"',
    'only an explicit workflow_dispatch force_rebuild input may force the full Windows rebuild'
  );
  for (const output of [
    'reuse_windows_release',
    'reuse_linux_deb',
    'reuse_source_sha',
    'reuse_source_tag',
  ]) {
    assert.equal(
      resolveJob.outputs?.[output],
      `\${{ steps.reuse.outputs.${output} }}`,
      `resolve-release-reuse should publish the ${output} output`
    );
  }

  for (const jobId of [
    'windows-offline-template',
    'windows-personalized-http-e2e',
    'policy-converter-contrast',
    'policy-converter-contrast-bundle',
    'windows-desktop-survival',
  ]) {
    const job = getJob(workflow, jobId, 'release-scripts.yml');
    assert.ok(
      getJobNeeds(job).includes('resolve-release-reuse'),
      `${jobId} should wait for the reuse decision`
    );
    assert.ok(
      String(job.if ?? '').includes(
        "needs.resolve-release-reuse.outputs.reuse_windows_release != 'true'"
      ),
      `${jobId} should run only when the reuse decision did not reuse verified Windows artifacts`
    );
  }

  const qualificationSteps = getSteps(releaseJob).filter((step) =>
    String(step?.name ?? '').startsWith('Download exact same-run')
  );
  assert.equal(qualificationSteps.length, 4, 'release should download the four same-run artifacts');
  for (const step of qualificationSteps) {
    assert.equal(
      step.if,
      "needs.resolve-release-reuse.outputs.reuse_windows_release != 'true'",
      `${step.name} should be skipped on the verified reuse path`
    );
  }
  const reuseStep = requireStep(
    releaseJob,
    'Materialize verified Windows artifacts from the reused release tag',
    'release should download the verified Windows assets from the ancestor tag on the reuse path'
  );
  assert.equal(reuseStep.if, "needs.resolve-release-reuse.outputs.reuse_windows_release == 'true'");
  assert.match(String(reuseStep.run ?? ''), /gh release download "\$REUSE_SOURCE_TAG"/);
  assertStepOrder(
    releaseJob,
    'Materialize verified Windows artifacts from the reused release tag',
    'Create and push tag',
    'reused assets should be materialized before the immutable tag is created'
  );
  const buildWorkspacesStep = requireStep(
    releaseJob,
    'Build Firefox Extension',
    'release must build @openpath/shared before recreating the reused personalized installer'
  );
  assert.equal(buildWorkspacesStep.uses, './.github/actions/build-workspaces');
  assert.equal(
    String(buildWorkspacesStep.with?.['build-shared']),
    'true',
    'create-personalized-test-installer imports @openpath/shared/windows-offline-installer on the reuse path'
  );
  assertStepOrder(
    releaseJob,
    'Build Firefox Extension',
    'Recreate the personalized installer from the reused verified template',
    '@openpath/shared must be built before recreating the reused personalized installer'
  );
  const recreateStep = requireStep(
    releaseJob,
    'Recreate the personalized installer from the reused verified template',
    'the reuse path should recreate windows-personalized-exe so windows-first-visit-lab keeps resolving the newest successful run'
  );
  assert.equal(
    recreateStep.if,
    "needs.resolve-release-reuse.outputs.reuse_windows_release == 'true'"
  );
  assert.match(String(recreateStep.run ?? ''), /create-personalized-test-installer\.mjs/);
  for (const [stepName, artifactName] of [
    ['Upload reused Windows template artifact', 'windows-offline-template'],
    ['Upload reused personalized executable artifact', 'windows-personalized-exe'],
  ]) {
    const uploadStep = requireStep(
      releaseJob,
      stepName,
      `the reuse path should upload the ${artifactName} artifact consumed by the first-visit lane`
    );
    assert.equal(
      uploadStep.if,
      "needs.resolve-release-reuse.outputs.reuse_windows_release == 'true'"
    );
    assert.equal(uploadStep.uses, 'actions/upload-artifact@v7');
    assert.equal(uploadStep.with?.name, artifactName);
  }

  const gateStep = requireStep(
    releaseJob,
    (step) =>
      typeof step?.run === 'string' &&
      step.run.includes('node scripts/require-release-quality-gate.mjs'),
    'release should keep its same-SHA quality gate'
  );
  assert.equal(
    gateStep.if,
    undefined,
    'the same-SHA quality gate must run on both the rebuild and the reuse path'
  );

  for (const jobId of [
    'windows-offline-template',
    'windows-personalized-http-e2e',
    'policy-converter-contrast',
    'policy-converter-contrast-bundle',
    'windows-desktop-survival',
  ]) {
    assertAnyStepRunIncludes(
      successJob,
      `needs.${jobId}.result }}" != "success"`,
      `the canonical release summary must keep failing closed on ${jobId}`
    );
    assertAnyStepRunIncludes(
      successJob,
      `[[ "$reuse" != "true" || "\${{ needs.${jobId}.result }}" != "skipped" ]]`,
      `the canonical release summary may accept ${jobId} skipped only when verified artifacts are reused`
    );
  }
  assertAnyStepRunIncludes(
    successJob,
    'if [[ "${{ needs.release.result }}" != "success" ]]; then',
    'the release job itself must always succeed, even on the reuse path'
  );
  assertAnyStepRunIncludes(
    successJob,
    'if [[ "${{ needs.resolve-release-reuse.result }}" != "success" ]]; then',
    'an incomplete reuse decision must fail the canonical release summary'
  );
});
