// Structured YAML contract tests for E2E workflows, Playwright/npm caching,
// push diff-base recovery, Firefox readiness gates, and profileless PowerShell evidence.
import assert from 'node:assert/strict';
import { test } from 'node:test';
import {
  assertAnyStepRunIncludes,
  assertMainPushWithoutPathFilter,
  assertNoStepRunMatches,
  assertNoYamlValueMatches,
  assertStepOrder,
  getAllSteps,
  getJob,
  getJobEntries,
  getRunsOn,
  getSteps,
  readAction,
  readWorkflow,
  requireStep,
} from './helpers/workflow-yaml.mjs';
import { assertUploadsBothRustExecutables, readText } from './support.mjs';

test('Windows browser-boundary probes run under Windows PowerShell', () => {
  for (const relativePath of [
    '.github/workflows/e2e-tests.yml',
    '.github/workflows/e2e-hosted-pilot.yml',
  ]) {
    const workflow = readWorkflow(relativePath);
    const step = requireStep(
      getAllSteps(workflow),
      'Run Windows browser boundary probes',
      `${relativePath} should define the browser-boundary step`
    );

    assert.match(
      String(step.run ?? ''),
      /powershell\.exe -NoProfile -ExecutionPolicy Bypass -File tests\/e2e\/ci\/run-windows-browser-boundary-ci\.ps1/,
      `${relativePath} should invoke the boundary harness with Windows PowerShell`
    );
    assert.doesNotMatch(
      String(step.run ?? ''),
      /pwsh -NoProfile -ExecutionPolicy Bypass -File tests\/e2e\/ci\/run-windows-browser-boundary-ci\.ps1/,
      `${relativePath} should not invoke the AppLocker boundary harness through PowerShell 7`
    );
  }
});

test('Linux E2E lanes restore the shared Playwright browser cache', () => {
  const setupNodeAction = readAction('.github/actions/setup-node/action.yml');
  const e2eWorkflow = readWorkflow('.github/workflows/e2e-tests.yml');

  assert.ok(
    Object.hasOwn(setupNodeAction.inputs ?? {}, 'cache-playwright'),
    'setup-node should expose an opt-in Playwright browser cache'
  );
  const cacheStep = requireStep(
    setupNodeAction,
    (step) => step?.with?.path === '~/.cache/ms-playwright',
    'setup-node should cache the standard Linux Playwright browser directory'
  );
  assert.equal(
    cacheStep.with?.key,
    "${{ runner.os }}-playwright-${{ hashFiles('package-lock.json', 'react-spa/package.json') }}",
    'setup-node should key the Playwright cache from the lockfile and browser-owning workspace manifest'
  );
  assert.ok(
    getAllSteps(e2eWorkflow).some(
      (step) =>
        step?.uses === './.github/actions/setup-node' &&
        (step?.with?.['cache-playwright'] === true || step?.with?.['cache-playwright'] === 'true')
    ),
    'Linux E2E jobs should opt into the shared Playwright browser cache'
  );
});

test('setup-node supports extra lockfiles for npm cache keys', () => {
  const setupNodeAction = readAction('.github/actions/setup-node/action.yml');
  const e2eWorkflow = readWorkflow('.github/workflows/e2e-tests.yml');
  const windowsStudentPolicyJob = getJob(e2eWorkflow, 'windows-student-policy', 'e2e-tests.yml');

  assert.equal(
    setupNodeAction.inputs?.['cache-dependency-path']?.default,
    './package-lock.json',
    'setup-node should expose a defaulted cache-dependency-path input'
  );
  const upstreamSetupNode = requireStep(
    setupNodeAction,
    (step) => typeof step?.uses === 'string' && step.uses.startsWith('actions/setup-node@'),
    'setup-node should invoke actions/setup-node'
  );
  assert.equal(
    upstreamSetupNode.with?.['cache-dependency-path'],
    '${{ inputs.cache-dependency-path }}',
    'setup-node should forward the cache-dependency-path input to actions/setup-node'
  );

  const studentSetupNode = requireStep(
    windowsStudentPolicyJob,
    (step) => step?.uses === './.github/actions/setup-node',
    'windows-student-policy should use ./.github/actions/setup-node'
  );
  const cacheDepPath = String(studentSetupNode.with?.['cache-dependency-path'] ?? '');
  assert.ok(
    cacheDepPath.includes('package-lock.json') &&
      cacheDepPath.includes('tests/selenium/package-lock.json'),
    'Windows student-policy should include both root and Selenium lockfiles in the npm cache key'
  );
});

test('setup-node reuses installed dependencies only on the persistent Windows runner', () => {
  const setupNodeAction = readAction('.github/actions/setup-node/action.yml');
  const e2eWorkflow = readWorkflow('.github/workflows/e2e-tests.yml');
  const windowsStudentPolicyJob = getJob(e2eWorkflow, 'windows-student-policy', 'e2e-tests.yml');

  assert.equal(
    setupNodeAction.inputs?.['reuse-installed-deps']?.default,
    'false',
    'setup-node should keep the installed-dependency reuse opt-in for hosted runners'
  );
  const upstreamSetupNode = requireStep(
    setupNodeAction,
    (step) => typeof step?.uses === 'string' && step.uses.startsWith('actions/setup-node@'),
    'setup-node should invoke actions/setup-node'
  );
  assert.equal(
    upstreamSetupNode.with?.cache,
    "${{ inputs.reuse-installed-deps != 'true' && 'npm' || '' }}",
    'setup-node should skip the GitHub Actions npm cache restore on the reuse path while hosted jobs keep it'
  );
  assert.equal(
    upstreamSetupNode.with?.['package-manager-cache'],
    "${{ inputs.reuse-installed-deps != 'true' }}",
    'setup-node should also disable setup-node v6 auto package-manager caching on the reuse path'
  );

  const installStep = requireStep(
    setupNodeAction,
    (step) => step?.name === 'Install dependencies',
    'setup-node should define the dependency install step'
  );
  const installScript = String(installStep.run ?? '');
  assert.ok(
    installScript.includes('node_modules/.openpath-lock-hash') &&
      installScript.includes("createHash('sha256')") &&
      installScript.includes('package-lock.json'),
    'setup-node should key the reuse marker on the package-lock.json hash and the Node.js runtime'
  );
  assert.ok(
    installScript.includes('npm ci --prefer-offline --no-audit --fund=false'),
    'the reuse path should install with the offline-friendly npm ci flags'
  );

  const checkoutStep = requireStep(
    windowsStudentPolicyJob,
    (step) => step?.name === 'Checkout code',
    'windows-student-policy should keep its checkout step'
  );
  assert.equal(
    checkoutStep.with?.clean,
    false,
    'windows-student-policy should keep node_modules across runs instead of cleaning the checkout'
  );

  const resetStep = requireStep(
    windowsStudentPolicyJob,
    (step) => step?.name === 'Reset worktree without the dependency caches',
    'windows-student-policy should reset the preserved worktree right after checkout'
  );
  assert.match(
    String(resetStep.run ?? ''),
    /git reset --hard HEAD[\s\S]*git clean -fdx -e node_modules -e tests\/selenium\/node_modules/,
    'the post-checkout reset should restore tracked files and drop every other untracked path'
  );

  const studentSetupNode = requireStep(
    windowsStudentPolicyJob,
    (step) => step?.uses === './.github/actions/setup-node',
    'windows-student-policy should use ./.github/actions/setup-node'
  );
  assert.equal(
    studentSetupNode.with?.['reuse-installed-deps'],
    'true',
    'windows-student-policy should opt into reusing installed dependencies'
  );

  const reuseJobs = getJobEntries(e2eWorkflow)
    .filter(([, job]) =>
      getSteps(job).some(
        (step) =>
          step?.uses === './.github/actions/setup-node' &&
          step?.with?.['reuse-installed-deps'] === 'true'
      )
    )
    .map(([jobId]) => jobId);
  assert.deepEqual(
    reuseJobs,
    ['windows-student-policy'],
    'only the persistent Windows runner should reuse installed dependencies'
  );
});

test('E2E workflow gates expensive platform lanes on targeted changed paths', () => {
  const e2eWorkflow = readWorkflow('.github/workflows/e2e-tests.yml');
  const detectJob = getJob(e2eWorkflow, 'detect-relevant-changes', 'e2e-tests.yml');
  const linuxE2eJob = getJob(e2eWorkflow, 'linux-e2e', 'e2e-tests.yml');
  const windowsE2eJob = getJob(e2eWorkflow, 'windows-e2e', 'e2e-tests.yml');
  const linuxStudentPolicyJob = getJob(e2eWorkflow, 'linux-student-policy', 'e2e-tests.yml');
  const windowsStudentPolicyJob = getJob(e2eWorkflow, 'windows-student-policy', 'e2e-tests.yml');
  const windowsCaptivePortalJob = getJob(
    e2eWorkflow,
    'windows-captive-portal-navigation',
    'e2e-tests.yml'
  );
  const linuxContractJob = getJob(e2eWorkflow, 'linux-contract-scenarios', 'e2e-tests.yml');
  const windowsContractJob = getJob(e2eWorkflow, 'windows-contract-scenarios', 'e2e-tests.yml');
  const summaryJob = getJob(e2eWorkflow, 'e2e-summary', 'e2e-tests.yml');

  const dispatchInputs = e2eWorkflow.on?.workflow_dispatch?.inputs ?? {};
  assert.equal(
    dispatchInputs.platform?.default,
    'windows',
    'manual E2E diagnostics should expose a platform selector defaulting to Windows'
  );
  assert.deepEqual(dispatchInputs.platform?.options, ['all', 'linux', 'windows']);

  assert.equal(
    dispatchInputs.suite?.default,
    'student-policy',
    'manual E2E diagnostics should expose a suite selector defaulting to student-policy'
  );
  assert.ok(
    Array.isArray(dispatchInputs.suite?.options) &&
      ['all', 'e2e', 'student-policy', 'captive-portal'].every((opt) =>
        dispatchInputs.suite.options.includes(opt)
      ),
    'manual E2E diagnostics should expose the synthetic captive-portal suite'
  );

  assert.equal(
    dispatchInputs.student_policy_sse_group?.default,
    'auto',
    'manual Windows student-policy diagnostics should expose an SSE scenario group selector defaulting to auto'
  );
  assert.deepEqual(dispatchInputs.student_policy_sse_group?.options, [
    'auto',
    'full',
    'request-lifecycle',
    'path-blocking',
    'exemptions',
  ]);

  for (const outputName of [
    'linux_e2e',
    'windows_e2e',
    'linux_student_policy',
    'windows_student_policy',
    'windows_captive_portal',
    'linux_contract_scenarios',
    'windows_contract_scenarios',
    'release_infra_only',
    'windows_student_policy_sse_group',
    'windows_student_policy_sse_reason',
  ]) {
    assert.equal(
      detectJob.outputs?.[outputName],
      `\${{ steps.filter.outputs.${outputName} }}`,
      `e2e-tests.yml should expose ${outputName} from Detect Relevant Changes`
    );
  }

  assertAnyStepRunIncludes(
    detectJob,
    'node scripts/select-ci-lanes.mjs',
    'e2e-tests.yml should route changed paths through the lane selector'
  );
  assertAnyStepRunIncludes(detectJob, '--workflow e2e-tests', 'should pass --workflow e2e-tests');
  assertAnyStepRunIncludes(
    detectJob,
    '--output "$GITHUB_OUTPUT"',
    'should pass --output "$GITHUB_OUTPUT"'
  );
  assertAnyStepRunIncludes(
    detectJob,
    '--summary "$GITHUB_STEP_SUMMARY"',
    'should pass --summary "$GITHUB_STEP_SUMMARY"'
  );
  assertNoStepRunMatches(
    detectJob,
    'grep -Eq',
    'the E2E detect job should not keep inline lane rules after moving to the selector'
  );

  const filterStep = requireStep(
    detectJob,
    (step) => step?.id === 'filter',
    'e2e-tests.yml should define the filter step'
  );
  assert.equal(filterStep.env?.PUSH_DIFF_BASE_SHA, '${{ steps.diff-base.outputs.base_sha }}');
  assert.equal(filterStep.env?.PUSH_DIFF_BASE_REASON, '${{ steps.diff-base.outputs.base_reason }}');
  assert.equal(filterStep.env?.EVENT_NAME, '${{ github.event_name }}');
  assert.equal(filterStep.env?.PR_BASE_SHA, '${{ github.event.pull_request.base.sha }}');
  assert.equal(filterStep.env?.PR_HEAD_SHA, '${{ github.event.pull_request.head.sha }}');
  assert.equal(filterStep.env?.HEAD_SHA, '${{ github.sha }}');
  assert.equal(filterStep.env?.MANUAL_PLATFORM, '${{ github.event.inputs.platform }}');
  assert.equal(filterStep.env?.MANUAL_SUITE, '${{ github.event.inputs.suite }}');
  assert.equal(
    filterStep.env?.MANUAL_SSE_GROUP,
    '${{ github.event.inputs.student_policy_sse_group }}'
  );

  assert.ok(
    String(linuxE2eJob.if ?? '').includes(
      "needs.detect-relevant-changes.outputs.linux_e2e == 'true'"
    ),
    'linux-e2e should run only for Linux E2E relevant changes'
  );
  assertMainPushWithoutPathFilter(
    e2eWorkflow,
    'e2e-tests.yml',
    'E2E should run on every main push, including Debian package and tests/** changes, so release quality gates always find the same-commit E2E Summary'
  );
  assert.ok(
    String(windowsE2eJob.if ?? '').includes(
      "needs.detect-relevant-changes.outputs.windows_e2e == 'true'"
    ),
    'windows-e2e should run only for Windows E2E relevant changes'
  );
  assert.deepEqual(
    getRunsOn(windowsE2eJob),
    ['self-hosted', 'Windows', 'X64', 'proxmox', 'openpath'],
    'windows-e2e should run on the pinned OpenPath self-hosted Windows runner'
  );
  assert.equal(
    Object.hasOwn(windowsE2eJob.strategy ?? {}, 'matrix'),
    false,
    'windows-e2e should not keep a hosted-runner matrix after moving to the pinned self-hosted Windows runner'
  );
  assertNoYamlValueMatches(
    windowsE2eJob,
    '${{ matrix.os }}',
    'windows-e2e should not reference matrix.os'
  );
  requireStep(windowsE2eJob, 'Prepare self-hosted Windows runner state');
  requireStep(windowsE2eJob, 'Restore self-hosted Windows runner state');
  assertAnyStepRunIncludes(
    windowsE2eJob,
    'tests/e2e/ci/reset-self-hosted-windows-runner.ps1',
    'windows-e2e should reset persistent self-hosted Windows state before and after the installer flow'
  );

  assert.ok(
    String(linuxStudentPolicyJob.if ?? '').includes(
      "needs.detect-relevant-changes.outputs.linux_student_policy == 'true'"
    ),
    'linux-student-policy should run only for Linux student-policy relevant changes'
  );
  assert.ok(
    String(windowsStudentPolicyJob.if ?? '').includes(
      "needs.detect-relevant-changes.outputs.windows_student_policy == 'true'"
    ),
    'windows-student-policy should run only for Windows student-policy relevant changes'
  );
  assert.ok(
    String(windowsCaptivePortalJob.if ?? '').includes(
      "needs.detect-relevant-changes.outputs.windows_captive_portal == 'true'"
    ),
    'windows-captive-portal-navigation should run only for captive-portal relevant changes'
  );

  for (const [selector, result] of [
    ['windows_e2e', 'windows-e2e'],
    ['windows_student_policy', 'windows-student-policy'],
    ['windows_contract_scenarios', 'windows-contract-scenarios'],
  ]) {
    assertAnyStepRunIncludes(
      summaryJob,
      `"\${{ needs.detect-relevant-changes.outputs.${selector} }}" == "true" && "\${{ needs.${result}.result }}" != "success"`,
      `a selected ${result} security lane must fail the summary for skipped or any non-success result`
    );
  }

  assert.ok(
    getSteps(windowsStudentPolicyJob).some(
      (step) =>
        step?.env?.OPENPATH_WINDOWS_STUDENT_SSE_GROUP ===
        '${{ needs.detect-relevant-changes.outputs.windows_student_policy_sse_group }}'
    ) ||
      windowsStudentPolicyJob.env?.OPENPATH_WINDOWS_STUDENT_SSE_GROUP ===
        '${{ needs.detect-relevant-changes.outputs.windows_student_policy_sse_group }}',
    'windows-student-policy should pass the selected SSE group to the runner'
  );
  assert.deepEqual(
    getRunsOn(windowsStudentPolicyJob),
    ['self-hosted', 'Windows', 'X64', 'full-windows'],
    'windows-student-policy should run on the pinned full Windows client runner'
  );
  assert.equal(
    windowsStudentPolicyJob['timeout-minutes'],
    70,
    'windows-student-policy should leave enough job budget for full Windows Selenium, fallback propagation, and browser-boundary probes'
  );

  assert.deepEqual(
    getRunsOn(windowsCaptivePortalJob),
    ['self-hosted', 'Windows', 'X64', 'proxmox', 'openpath'],
    'windows-captive-portal-navigation should run on the pinned OpenPath self-hosted Windows runner'
  );
  requireStep(windowsCaptivePortalJob, 'Acquire shared Windows runner lock');
  requireStep(windowsCaptivePortalJob, 'Release shared Windows runner lock');
  assertAnyStepRunIncludes(
    windowsCaptivePortalJob,
    'tests/e2e/ci/acquire-shared-windows-runner-lock.ps1',
    'windows-captive-portal-navigation should acquire the shared Windows runner lock'
  );
  assertAnyStepRunIncludes(
    windowsCaptivePortalJob,
    'tests/e2e/ci/release-shared-windows-runner-lock.ps1',
    'windows-captive-portal-navigation should release the shared Windows runner lock'
  );
  requireStep(windowsCaptivePortalJob, 'Prepare self-hosted Windows runner state');
  requireStep(windowsCaptivePortalJob, 'Restore self-hosted Windows runner state');
  assertAnyStepRunIncludes(
    windowsCaptivePortalJob,
    'tests/e2e/ci/reset-self-hosted-windows-runner.ps1',
    'windows-captive-portal-navigation should reset persistent self-hosted Windows state before and after the direct diagnostic'
  );
  assertAnyStepRunIncludes(
    windowsCaptivePortalJob,
    'pwsh -NoProfile -ExecutionPolicy Bypass -File tests/e2e/ci/run-windows-captive-portal-navigation.ps1',
    'windows-captive-portal-navigation should run the synthetic captive-portal harness directly'
  );
  assertAnyStepRunIncludes(
    windowsCaptivePortalJob,
    '-ArtifactsRoot tests/e2e/artifacts/windows-captive-portal-navigation',
    'windows-captive-portal-navigation should write artifacts to the expected directory'
  );
  assertNoStepRunMatches(
    windowsCaptivePortalJob,
    'npm run diagnostics:windows:direct',
    'windows-captive-portal-navigation should run the synthetic captive-portal harness directly on the locked Windows runner'
  );
  const captiveUpload = requireStep(
    windowsCaptivePortalJob,
    (step) => step?.uses === 'actions/upload-artifact@v7',
    'windows-captive-portal-navigation should upload direct diagnostic artifacts'
  );
  assert.ok(
    String(captiveUpload.with?.path ?? '').includes(
      'tests/e2e/artifacts/windows-captive-portal-navigation'
    ) && String(captiveUpload.with?.name ?? '').includes('captive-portal-navigation'),
    'windows-captive-portal-navigation should upload direct diagnostic artifacts'
  );

  assert.ok(
    String(linuxContractJob.if ?? '').includes(
      "needs.detect-relevant-changes.outputs.linux_contract_scenarios == 'true'"
    ),
    'linux-contract-scenarios should run only for contract-scenario relevant changes'
  );
  assert.ok(
    String(windowsContractJob.if ?? '').includes(
      "needs.detect-relevant-changes.outputs.windows_contract_scenarios == 'true'"
    ),
    'windows-contract-scenarios should run only for contract-scenario relevant changes'
  );
  assert.ok(
    String(windowsContractJob.env?.OPENPATH_CONTRACT_REAL_FIREWALL) === '1' ||
      getSteps(windowsContractJob).some(
        (step) => String(step?.env?.OPENPATH_CONTRACT_REAL_FIREWALL) === '1'
      ),
    'only the lab job may arm the real-firewall guard for the live contract rung'
  );
  assertAnyStepRunIncludes(
    windowsContractJob,
    'acquire-shared-windows-runner-lock.ps1',
    'windows-contract-scenarios must acquire the shared runner lock'
  );
  assertAnyStepRunIncludes(
    windowsContractJob,
    'release-shared-windows-runner-lock.ps1',
    'windows-contract-scenarios must release the shared runner lock'
  );
  assertAnyStepRunIncludes(
    windowsContractJob,
    'reset-self-hosted-windows-runner.ps1',
    'windows-contract-scenarios must reset the shared runner'
  );
  assert.deepEqual(
    getRunsOn(windowsContractJob),
    ['self-hosted', 'Windows', 'X64', 'proxmox', 'openpath'],
    'windows-contract-scenarios should run on the pinned OpenPath self-hosted Windows runner'
  );
  assertAnyStepRunIncludes(
    windowsContractJob,
    'run-windows-contract-scenarios.ps1',
    'windows-contract-scenarios should invoke the guarded live contract-scenario harness'
  );
  const contractUpload = requireStep(
    windowsContractJob,
    (step) => step?.uses === 'actions/upload-artifact@v7',
    'windows-contract-scenarios should upload live contract-scenario evidence artifacts'
  );
  assert.ok(
    String(contractUpload.with?.path ?? '').includes(
      'tests/e2e/artifacts/windows-contract-scenarios'
    ),
    'windows-contract-scenarios should upload live contract-scenario evidence artifacts'
  );
  const windowsContractRunStep = requireStep(
    windowsContractJob,
    (step) => String(step?.name ?? '').startsWith('Run Windows contract scenarios'),
    'windows-contract-scenarios should have a Run Windows contract scenarios step'
  );
  assert.equal(
    Object.hasOwn(windowsContractRunStep, 'continue-on-error'),
    false,
    'windows-contract-scenarios test step must not swallow failures with continue-on-error'
  );

  assertAnyStepRunIncludes(
    summaryJob,
    'needs.windows-contract-scenarios.result',
    'E2E summary should gate the Windows contract-scenarios lab lane'
  );
  assertAnyStepRunIncludes(
    summaryJob,
    'Windows Contract Scenarios',
    'E2E summary should report the Windows contract-scenarios lab lane'
  );

  requireStep(windowsStudentPolicyJob, 'Prepare self-hosted Windows runner state');
  requireStep(windowsStudentPolicyJob, 'Restore self-hosted Windows runner state');
  assertAnyStepRunIncludes(
    windowsStudentPolicyJob,
    'tests/e2e/ci/reset-self-hosted-windows-runner.ps1',
    'windows-student-policy should reset persistent self-hosted Windows state before and after the Selenium flow'
  );
  assertStepOrder(
    windowsStudentPolicyJob,
    'Restore self-hosted Windows runner state',
    'Upload Windows student-policy diagnostics',
    'windows-student-policy should restore external DNS before uploading diagnostics artifacts'
  );

  for (const [, job] of getJobEntries(e2eWorkflow)) {
    assert.ok(
      !getRunsOn(job).includes('windows-2022'),
      'e2e-tests.yml should stop using hosted windows-2022 runners for Windows lanes'
    );
  }
  assertAnyStepRunIncludes(
    summaryJob,
    'SKIPPED',
    'E2E summary should report skipped lanes explicitly instead of printing them as failures'
  );
  assertAnyStepRunIncludes(
    summaryJob,
    'Windows Captive Portal Navigation',
    'E2E summary should report the Windows captive-portal lane'
  );
  assertAnyStepRunIncludes(
    summaryJob,
    'needs.windows-captive-portal-navigation.result',
    'E2E summary should gate the Windows captive-portal lane'
  );
  assertAnyStepRunIncludes(
    summaryJob,
    'needs.detect-relevant-changes.result',
    'E2E summary should fail if changed-path detection fails before lane gating'
  );
});

test('E2E push diff base recovers coverage from the last successful main push run', () => {
  const e2eWorkflow = readWorkflow('.github/workflows/e2e-tests.yml');
  const detectJob = getJob(e2eWorkflow, 'detect-relevant-changes', 'e2e-tests.yml');

  assert.equal(
    detectJob.permissions?.actions,
    'read',
    'push run-history lookup needs actions: read while checkout keeps contents: read'
  );
  assert.equal(
    detectJob.permissions?.contents,
    'read',
    'push run-history lookup needs contents: read for checkout'
  );

  const diffBaseStep = requireStep(
    detectJob,
    'Resolve push diff base',
    'push lane selection should resolve the diff base from the workflow run history'
  );
  assert.equal(diffBaseStep.if, "github.event_name == 'push'");
  assert.ok(
    diffBaseStep.run.includes('scripts/select-e2e-tests-diff-base.mjs') &&
      diffBaseStep.run.includes('--head-sha "${{ github.sha }}"') &&
      diffBaseStep.run.includes('--repo "${{ github.repository }}"') &&
      diffBaseStep.run.includes('--output "$GITHUB_OUTPUT"'),
    'push lane selection should resolve the diff base from the workflow run history before reading changed paths'
  );

  const filterStep = requireStep(detectJob, (step) => step?.id === 'filter');
  assert.equal(filterStep.env?.PUSH_DIFF_BASE_SHA, '${{ steps.diff-base.outputs.base_sha }}');
  assert.equal(filterStep.env?.PUSH_DIFF_BASE_REASON, '${{ steps.diff-base.outputs.base_reason }}');

  for (const workflowFile of [
    '.github/workflows/e2e-tests.yml',
    '.github/workflows/ci.yml',
    '.github/workflows/installer-contracts.yml',
  ]) {
    assertNoYamlValueMatches(
      readWorkflow(workflowFile),
      'github.event.before',
      `${workflowFile} must not fall back to the previous push SHA, which drops coverage after failed runs`
    );
  }

  assertAnyStepRunIncludes(
    detectJob,
    'node scripts/select-ci-lanes.mjs',
    'push, pull_request and workflow_dispatch routing should be decided by the selector'
  );
  assertAnyStepRunIncludes(detectJob, '--workflow e2e-tests', 'should pass --workflow e2e-tests');
  assertAnyStepRunIncludes(detectJob, '--event "$EVENT_NAME"', 'should pass --event "$EVENT_NAME"');
  assertAnyStepRunIncludes(
    detectJob,
    '--pr-base-sha "$PR_BASE_SHA"',
    'should pass --pr-base-sha "$PR_BASE_SHA"'
  );
  assertAnyStepRunIncludes(
    detectJob,
    '--pr-head-sha "$PR_HEAD_SHA"',
    'should pass --pr-head-sha "$PR_HEAD_SHA"'
  );
  assertNoStepRunMatches(
    detectJob,
    'grep -Eq',
    'the E2E detect job should not keep inline lane rules after moving to the selector'
  );
  assertMainPushWithoutPathFilter(
    e2eWorkflow,
    'e2e-tests.yml',
    'E2E should run on every main push, including pushes that change the diff-base resolver'
  );
});

test('Firefox runtime extension changes exercise platform readiness gates before release evidence', () => {
  const e2eWorkflow = readWorkflow('.github/workflows/e2e-tests.yml');
  const linuxStudentPolicyJob = getJob(e2eWorkflow, 'linux-student-policy', 'e2e-tests.yml');
  const windowsStudentPolicyJob = getJob(e2eWorkflow, 'windows-student-policy', 'e2e-tests.yml');

  assertAnyStepRunIncludes(
    linuxStudentPolicyJob,
    'run-linux-student-flow.sh',
    'Linux student-policy workflow should continue using the runner that gates Selenium on DNS and Firefox readiness'
  );
  assertAnyStepRunIncludes(
    windowsStudentPolicyJob,
    'run-windows-student-flow.ps1',
    'Windows student-policy workflow should continue using the runner that gates Selenium on Acrylic and Firefox readiness'
  );
});

test('E2E concurrency serializes only the physical full Windows runner by ref', () => {
  const e2eWorkflow = readWorkflow('.github/workflows/e2e-tests.yml');
  const windowsStudentPolicyJob = getJob(e2eWorkflow, 'windows-student-policy', 'e2e-tests.yml');

  assert.equal(
    Object.hasOwn(e2eWorkflow, 'concurrency'),
    false,
    'e2e-tests.yml should not keep the 3221d097 workflow-level ref lock that queued detection behind Windows lanes'
  );
  assert.equal(
    windowsStudentPolicyJob.concurrency?.group,
    'e2e-win11-pro-full-${{ github.ref }}',
    'the full Windows client lane should serialize per physical runner and ref'
  );
  assert.equal(
    windowsStudentPolicyJob.concurrency?.['cancel-in-progress'],
    false,
    'a newer push should queue behind in-flight Windows Student Policy evidence instead of cancelling it'
  );

  for (const freeJobId of [
    'detect-relevant-changes',
    'linux-e2e',
    'linux-student-policy',
    'linux-contract-scenarios',
    'e2e-summary',
  ]) {
    const job = getJob(e2eWorkflow, freeJobId, 'e2e-tests.yml');
    assert.equal(
      Object.hasOwn(job, 'concurrency'),
      false,
      `${freeJobId} should not share a Windows runner concurrency group`
    );
  }

  for (const labJobId of [
    'windows-e2e',
    'windows-captive-portal-navigation',
    'windows-contract-scenarios',
  ]) {
    const job = getJob(e2eWorkflow, labJobId, 'e2e-tests.yml');
    assert.equal(
      Object.hasOwn(job, 'concurrency'),
      false,
      `${labJobId} should rely on the single self-hosted Windows runner and shared lock rather than a job group that could cancel a sibling job in the same run`
    );
  }

  const groups = getJobEntries(e2eWorkflow)
    .map(([, job]) => job?.concurrency?.group)
    .filter(Boolean);
  assert.equal(
    new Set(groups).size,
    groups.length,
    'sibling E2E jobs must never share a concurrency group because GitHub keeps only one pending job per group'
  );
});

test('Windows profileless PowerShell evidence is mandatory and source-bound', () => {
  const e2eWorkflow = readWorkflow('.github/workflows/e2e-tests.yml');
  const windowsStudentPolicyJob = getJob(e2eWorkflow, 'windows-student-policy', 'e2e-tests.yml');

  assertAnyStepRunIncludes(
    e2eWorkflow,
    'node scripts/select-ci-lanes.mjs',
    'Windows security harness routing should live in the lane selector'
  );
  const evidenceStep = requireStep(
    windowsStudentPolicyJob,
    'Require profileless PowerShell installation evidence',
    'windows-student-policy should require profileless PowerShell installation evidence'
  );
  const script = String(evidenceStep.run ?? '');
  assert.match(script, /windows-profileless-powershell-install-evidence\.json/);
  assert.match(script, /sourceCommitSha[\s\S]*github\.sha/);
  assert.match(script, /installerSha256/);
});

test('E2E jobs never select the Pester-only runner label', () => {
  const e2eWorkflow = readWorkflow('.github/workflows/e2e-tests.yml');
  for (const [jobId, job] of getJobEntries(e2eWorkflow)) {
    assert.ok(
      !getRunsOn(job).includes('openpath-pester'),
      `e2e-tests.yml:${jobId} must not use openpath-pester, which a part-time runner also has`
    );
  }
});

test('every Windows job that can land on win11-pro-full keeps the dependency caches', () => {
  for (const [file, jobId] of [
    ['e2e-tests.yml', 'windows-e2e'],
    ['e2e-tests.yml', 'windows-captive-portal-navigation'],
    ['e2e-tests.yml', 'windows-contract-scenarios'],
    ['windows-runner-pester.yml', 'test-windows'],
    ['self-hosted-windows-runner-smoke.yml', 'smoke'],
  ]) {
    const job = getJob(readWorkflow(`.github/workflows/${file}`), jobId, file);
    const steps = getSteps(job);
    const checkout = steps.findIndex((step) => step?.uses === 'actions/checkout@v6');
    assert.equal(
      steps[checkout]?.with?.clean,
      false,
      `${file}:${jobId} must not clean on checkout`
    );
    assert.match(
      String(steps[checkout + 1]?.run),
      /git reset --hard HEAD[\s\S]*git clean -fdx -e node_modules -e tests\/selenium\/node_modules/,
      `${file}:${jobId} must reset the worktree right after checkout`
    );
  }
});

test('Windows Pester entry points stay on Pester 5 even when a runner also has a newer major', () => {
  for (const script of [
    'run-windows-pester-isolated.ps1',
    'run-windows-e2e.ps1',
    'run-windows-contract-scenarios.ps1',
  ]) {
    const source = readText(`tests/e2e/ci/${script}`);
    const imports = source.match(/^.*Import-Module (?:-Name )?Pester\b.*$/gmu) ?? [];
    assert.ok(imports.length > 0, `${script} should import Pester explicitly`);
    for (const line of imports) {
      assert.match(line, /-MaximumVersion/u, `${script} must not import Pester 6`);
    }
    assert.match(source, /\[version\]'5\.99\.99'/u, `${script} should cap Pester below 6`);
  }
});

test('the hosted E2E build job hands both Rust executables to the self-hosted runner', () => {
  const job = getJob(
    readWorkflow('.github/workflows/e2e-tests.yml'),
    'build-rust-windows-native-host',
    'e2e-tests.yml'
  );
  assertUploadsBothRustExecutables(
    requireStep(
      job,
      (step) => step?.uses === 'actions/upload-artifact@v7',
      'the hosted job should upload the Rust executables'
    )
  );
});
